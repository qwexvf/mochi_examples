//// One declaration per field; the GraphQL type, the decoder, the encoder and
//// the columns to select are all derived from it.
////
//// Reads like `gleam/dynamic/decode`, so the shape is already familiar:
////
////     fn user_codec() -> codec.Codec(UserRow) {
////       use id <- codec.field("id", codec.id, fn(u: UserRow) { u.id })
////       use email <- codec.field("email", codec.string, fn(u: UserRow) { u.email })
////       use full <- codec.field(
////         "fullName",
////         codec.string |> codec.reads(["first_name", "last_name"]),
////         fn(u: UserRow) { u.full_name },
////       )
////       codec.done(UserRow(id:, email:, full_name: full))
////     }
////
//// Two properties worth knowing:
////
////   - The `codec.done(...)` call is the exhaustiveness check. Add a field to the
////     record and forget the declaration, and this call no longer type-checks.
////     Always construct with labels (`UserRow(id:, email:)`) — two same-typed
////     fields in the wrong order would otherwise type-check.
////   - Nullability comes from the Gleam type: a `String` field is `String!`, and
////     `Option(String)` is `String`. Nothing to state twice.
////
//// The chain body is walked once with placeholder values to collect the
//// declarations, so keep it free of side effects.

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import mochi/schema.{type ExecutionContext, type FieldType, type ObjectType}
import mochi/types

// ── Kinds: a GraphQL type, a codec and a column plan, as one value ────────────

/// Describes one field's value: how it appears in GraphQL, how to read and write
/// it, and which columns back it. Composable — `nullable`, `list`, `reads` and
/// `computed` all return a new Kind.
pub opaque type Kind(value) {
  Kind(
    field_type: FieldType,
    decoder: decode.Decoder(value),
    encode: fn(value) -> Dynamic,
    /// Stands in for a real value while the declarations are collected. Never
    /// reaches a caller.
    placeholder: value,
    columns: ColumnPlan,
  )
}

type ColumnPlan {
  /// The column is the field's own name in snake_case.
  FromName
  Fixed(columns: List(String))
  /// Backed by no column of its own — a join, or a value computed from columns
  /// other fields already claim.
  NoColumn
}

pub const string: Kind(String) = Kind(
  field_type: schema.NonNull(schema.Named("String")),
  decoder: decode_string,
  encode: to_dynamic,
  placeholder: "",
  columns: FromName,
)

pub const id: Kind(String) = Kind(
  field_type: schema.NonNull(schema.Named("ID")),
  decoder: decode_string,
  encode: to_dynamic,
  placeholder: "",
  columns: FromName,
)

pub const int: Kind(Int) = Kind(
  field_type: schema.NonNull(schema.Named("Int")),
  decoder: decode_int,
  encode: to_dynamic,
  placeholder: 0,
  columns: FromName,
)

pub const float: Kind(Float) = Kind(
  field_type: schema.NonNull(schema.Named("Float")),
  decoder: decode_float,
  encode: to_dynamic,
  placeholder: 0.0,
  columns: FromName,
)

pub const bool: Kind(Bool) = Kind(
  field_type: schema.NonNull(schema.Named("Boolean")),
  decoder: decode_bool,
  encode: to_dynamic,
  placeholder: False,
  columns: FromName,
)

/// `Option(a)` — drops the `!` from the GraphQL type.
pub fn nullable(kind: Kind(value)) -> Kind(Option(value)) {
  Kind(
    field_type: unwrap_non_null(kind.field_type),
    decoder: decode.optional(kind.decoder),
    encode: fn(value) {
      case value {
        Some(inner) -> kind.encode(inner)
        None -> types.to_dynamic(Nil)
      }
    },
    placeholder: None,
    columns: kind.columns,
  )
}

/// `List(a)` — `[a]!` in GraphQL.
pub fn list(kind: Kind(value)) -> Kind(List(value)) {
  Kind(
    field_type: schema.NonNull(schema.List(kind.field_type)),
    decoder: decode.list(kind.decoder),
    encode: fn(values) { types.to_dynamic(list.map(values, kind.encode)) },
    placeholder: [],
    columns: kind.columns,
  )
}

/// A nested record, resolved through its own codec.
pub fn object(inner: Codec(inner), named type_name: String) -> Kind(inner) {
  Kind(
    field_type: schema.NonNull(schema.Named(type_name)),
    decoder: decoder(inner),
    // the executor hands the record itself to the nested field resolvers
    encode: to_dynamic,
    placeholder: placeholder_of(inner),
    columns: NoColumn,
  )
}

/// Point a field at differently named columns. One field may need several.
pub fn reads(kind: Kind(value), columns: List(String)) -> Kind(value) {
  Kind(..kind, columns: Fixed(columns))
}

/// The field needs no column of its own.
pub fn computed(kind: Kind(value)) -> Kind(value) {
  Kind(..kind, columns: NoColumn)
}

/// A type mochi does not know about. `placeholder` is only used while collecting
/// declarations, so any value of the type will do.
pub fn custom(
  graphql type_name: String,
  decode value_decoder: decode.Decoder(value),
  encode encode_value: fn(value) -> Dynamic,
  placeholder placeholder: value,
) -> Kind(value) {
  Kind(
    field_type: schema.NonNull(schema.Named(type_name)),
    decoder: value_decoder,
    encode: encode_value,
    placeholder: placeholder,
    columns: FromName,
  )
}

fn unwrap_non_null(field_type: FieldType) -> FieldType {
  case field_type {
    schema.NonNull(inner) -> inner
    other -> other
  }
}

// ── The chain ─────────────────────────────────────────────────────────────────

type FieldSpec(record) {
  FieldSpec(
    name: String,
    field_type: FieldType,
    columns: List(String),
    resolve: schema.Resolver,
    encode: fn(record) -> Dynamic,
  )
}

pub opaque type Codec(record) {
  Codec(
    /// Deferred on purpose: the decode path builds one Codec per field per row,
    /// so collecting declarations must not happen along the way. Forced only by
    /// `to_type`, `all_columns`, `encode` and nested placeholders.
    fields: fn() -> List(FieldSpec(record)),
    decoder: decode.Decoder(record),
    placeholder: fn() -> record,
  )
}

/// Close the chain with the record built from the declared fields. Construct
/// with labels so a reordering cannot slip through.
pub fn done(record: record) -> Codec(record) {
  Codec(fields: fn() { [] }, decoder: decode.success(record), placeholder: fn() {
    record
  })
}

/// Declare a field: its GraphQL name, its kind, and how to read it off the
/// record.
pub fn field(
  name: String,
  kind: Kind(value),
  get: fn(record) -> value,
  next: fn(value) -> Codec(record),
) -> Codec(record) {
  Codec(
    fields: fn() {
      let read = fn(record) { kind.encode(get(record)) }
      [
        FieldSpec(
          name: name,
          field_type: kind.field_type,
          columns: columns_of(kind.columns, name),
          resolve: resolver_reading(name, read),
          encode: read,
        ),
        ..field_specs(next(kind.placeholder))
      ]
    },
    decoder: decode.field(name, kind.decoder, fn(value) {
      { next(value) }.decoder
    }),
    placeholder: fn() { { next(kind.placeholder) }.placeholder() },
  )
}

/// Add a field backed by another table rather than by this record: the resolver
/// receives the parent record and the execution context. `on` names the columns
/// the join needs, so selecting the relation pulls them in.
pub fn relation(
  codec: Codec(record),
  name: String,
  of type_name: String,
  on needs: List(String),
  resolve resolve: fn(record, ExecutionContext) -> Result(Dynamic, String),
) -> Codec(record) {
  let spec =
    FieldSpec(
      name: name,
      field_type: schema.NonNull(
        schema.List(schema.NonNull(schema.Named(type_name))),
      ),
      columns: needs,
      resolve: fn(info: schema.ResolverInfo) {
        use parent <- result.try(option.to_result(
          info.parent,
          "no parent record for relation '" <> name <> "'",
        ))
        resolve(coerce(parent), info.context)
      },
      // a relation is not part of the record, so it contributes nothing here
      encode: fn(_record) { types.to_dynamic(Nil) },
    )
  Codec(..codec, fields: fn() { list.append(field_specs(codec), [spec]) })
}

fn resolver_reading(
  name: String,
  read: fn(record) -> Dynamic,
) -> schema.Resolver {
  fn(info: schema.ResolverInfo) {
    case info.parent {
      Some(parent) -> Ok(read(coerce(parent)))
      None -> Error("no parent record for field '" <> name <> "'")
    }
  }
}

fn columns_of(plan: ColumnPlan, field_name: String) -> List(String) {
  case plan {
    FromName -> [schema.snake_case(field_name)]
    Fixed(columns) -> columns
    NoColumn -> []
  }
}

fn field_specs(codec: Codec(record)) -> List(FieldSpec(record)) {
  codec.fields()
}

fn placeholder_of(codec: Codec(record)) -> record {
  codec.placeholder()
}

// ── What the declarations derive ──────────────────────────────────────────────

/// The GraphQL object type: a resolver and a column declaration per field.
pub fn to_type(codec: Codec(record), named name: String) -> ObjectType {
  list.fold(field_specs(codec), schema.object(name), fn(obj, spec) {
    schema.field(
      obj,
      schema.field_def(spec.name, spec.field_type)
        |> schema.resolver(spec.resolve)
        |> schema.field_columns(spec.columns),
    )
  })
}

/// Decoder for the record, in declaration order.
pub fn decoder(codec: Codec(record)) -> decode.Decoder(record) {
  codec.decoder
}

/// Decode one row into the record.
pub fn from_row(codec: Codec(record), row: Dynamic) -> Result(record, String) {
  decode.run(row, codec.decoder)
  |> result.replace_error("row does not match the codec")
}

/// The record as a GraphQL-shaped value, keyed by field name. Resolvers can
/// return records directly, so this is for tests and for handing values to
/// something outside the executor.
pub fn encode(codec: Codec(record), record: record) -> Dynamic {
  types.to_dynamic(
    list.fold(field_specs(codec), dict.new(), fn(acc, spec) {
      dict.insert(acc, spec.name, spec.encode(record))
    }),
  )
}

/// Every column the declarations claim — pair with `query.check_columns` to
/// verify them against the real table.
pub fn all_columns(codec: Codec(record)) -> List(String) {
  list.flat_map(field_specs(codec), fn(spec) { spec.columns })
  |> list.unique
}

/// The GraphQL field names, in declaration order.
pub fn field_names(codec: Codec(record)) -> List(String) {
  list.map(field_specs(codec), fn(spec) { spec.name })
}

// ── Plumbing ──────────────────────────────────────────────────────────────────

const decode_string: decode.Decoder(String) = decode.string

const decode_int: decode.Decoder(Int) = decode.int

const decode_float: decode.Decoder(Float) = decode.float

const decode_bool: decode.Decoder(Bool) = decode.bool

fn to_dynamic(value: value) -> Dynamic {
  types.to_dynamic(value)
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: Dynamic) -> a
// ── Status ────────────────────────────────────────────────────────────────────
//
// A recipe, not part of mochi. Before it could move into the library, two things
// need deciding:
//
//   - Where it lives. mochi already offers two ways to define a type
//     (`schema.gleam` directly, `types.gleam`'s builder). Shipping a third in
//     parallel is worse than shipping two, so this should either replace the
//     `types.gleam` builder or stay outside the library.
//   - The unsafe coercion in `resolver_reading` / `relation`. The parent Dynamic
//     is coerced to the record without checking, so a resolver returning
//     something else crashes the BEAM instead of producing a GraphQL error.
//     `types.gleam` has the same hole today, but a new API should not inherit it.
