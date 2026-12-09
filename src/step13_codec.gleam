// Step 13: One declaration per field
//
// `codec` collapses what used to be spread over five places — the record field,
// the extractor, the column declaration, the decoder and the encoder — into a
// single declaration per field, and derives the rest.
//
// Nullability comes from the Gleam type: `String` is `String!`, `Option(String)`
// is `String`. Watch the printed SDL and the projected columns.
//
// This is a recipe, not part of mochi yet — see the note at the bottom of
// codec.gleam.
//
// Run with: gleam run -m step13_codec
import codec
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import mochi/executor
import mochi/query
import mochi/response
import mochi/schema
import mochi/types
import mochi_codegen

pub type PostRow {
  PostRow(id: String, user_id: String, title: String)
}

pub type UserRow {
  UserRow(
    id: String,
    email: String,
    full_name: String,
    member_since: String,
    post_count: Int,
    nickname: Option(String),
    tags: List(String),
  )
}

// ── 宣言はここだけ ────────────────────────────────────────────────────────────

fn post_codec() -> codec.Codec(PostRow) {
  use id <- codec.field("id", codec.id, fn(p: PostRow) { p.id })
  use title <- codec.field("title", codec.string, fn(p: PostRow) { p.title })
  codec.done(PostRow(id:, user_id: "", title:))
}

fn user_codec() -> codec.Codec(UserRow) {
  use id <- codec.field("id", codec.id, fn(u: UserRow) { u.id })
  use email <- codec.field("email", codec.string, fn(u: UserRow) { u.email })
  // 1 field が 2 列を要求する
  use full_name <- codec.field(
    "fullName",
    codec.string |> codec.reads(["first_name", "last_name"]),
    fn(u: UserRow) { u.full_name },
  )
  // 列名が field 名と違う
  use member_since <- codec.field(
    "memberSince",
    codec.string |> codec.reads(["created_at"]),
    fn(u: UserRow) { u.member_since },
  )
  // 集計なので列を持たない
  use post_count <- codec.field(
    "postCount",
    codec.int |> codec.computed,
    fn(u: UserRow) { u.post_count },
  )
  // Option(String) -> GraphQL では nullable
  use nickname <- codec.field(
    "nickname",
    codec.nullable(codec.string),
    fn(u: UserRow) { u.nickname },
  )
  // List(String) -> [String!]!
  use tags <- codec.field("tags", codec.list(codec.string), fn(u: UserRow) {
    u.tags
  })
  // ラベル付き構築。順序ドリフトがすり抜けない
  codec.done(UserRow(
    id:,
    email:,
    full_name:,
    member_since:,
    post_count:,
    nickname:,
    tags:,
  ))
}

/// リレーションはチェーンの外で足す。join に必要な列を宣言する
fn user_codec_with_posts() -> codec.Codec(UserRow) {
  user_codec()
  |> codec.relation(
    "posts",
    of: "Post",
    on: ["id"],
    resolve: fn(u: UserRow, ctx) {
      let columns = query.selected_columns(ctx, always: ["id"])
      log(
        "select "
        <> string.join(columns, ", ")
        <> " from posts where user_id = "
        <> u.id,
      )
      Ok(types.to_dynamic(
        posts() |> list.filter(fn(p: PostRow) { p.user_id == u.id }),
      ))
    },
  )
}

// ── 偽ドライバ ────────────────────────────────────────────────────────────────

fn posts() -> List(PostRow) {
  [
    PostRow("p1", "1", "Analytical Engine"),
    PostRow("p2", "2", "Computable Numbers"),
  ]
}

fn fetch(columns: List(String)) -> List(UserRow) {
  log("select " <> string.join(columns, ", ") <> " from users")
  [
    UserRow(
      "1",
      "ada@example.com",
      "Ada Lovelace",
      "1843-10-01",
      2,
      Some("Ada"),
      ["math"],
    ),
    UserRow("2", "alan@example.com", "Alan Turing", "1936-05-28", 1, None, [
      "cs",
      "crypto",
    ]),
  ]
}

fn log(sql: String) -> Nil {
  io.println("  [sql] " <> sql)
}

pub fn main() {
  let user = user_codec_with_posts()

  let users =
    query.query(
      name: "users",
      returns: schema.list_type(schema.named_type("User")),
      resolve: fn(ctx) {
        Ok(fetch(query.selected_columns(ctx, always: ["id"])))
      },
    )
    // レコードをそのまま渡す。field の resolver が codec 由来の extractor で読む
    |> query.with_encoder(types.to_dynamic)

  let my_schema =
    query.new()
    |> query.add_query(users)
    |> query.add_types([
      codec.to_type(user, named: "User"),
      codec.to_type(post_codec(), named: "Post"),
    ])
    |> query.build

  [
    "{ users { id email } }",
    "{ users { fullName } }",
    "{ users { memberSince postCount } }",
    "{ users { nickname tags } }",
    "{ users { fullName posts { title } } }",
    "{ users { ...Card } } fragment Card on User { fullName email }",
  ]
  |> list.each(fn(q) {
    io.println("\n> " <> q)
    executor.execute_query(my_schema, q)
    |> response.from_execution_result
    |> response.to_json
    |> io.println
  })

  io.println("\n── 導出された SDL ──")
  io.println(mochi_codegen.to_sdl(my_schema))

  io.println("\nfields: " <> string.join(codec.field_names(user), ", "))
  io.println("columns: " <> string.join(codec.all_columns(user), ", "))
  io.println(
    "check_columns: "
    <> string.inspect(
      query.check_columns(my_schema, "User", table: [
        "id", "email", "first_name", "last_name", "created_at", "nickname",
        "tags",
      ]),
    ),
  )
}
