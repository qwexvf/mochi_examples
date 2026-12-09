// Step 11: Selection Projection — fetch only the columns the client asked for
//
// A resolver can read the client's selection off the ExecutionContext, so
// `{ users { fullName } }` becomes `select first_name, last_name` instead of
// `select *`. Every "SQL" statement is printed as it runs, and any column the
// query didn't select comes back as "<not fetched>".
//
// The column each field needs is declared next to the field in the schema, so
// there is no field-to-column table to maintain. `query.check_columns` verifies
// those declarations against the real table — the last two demos show it passing
// and failing.
//
// Run with: gleam run -m step11_projection

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import mochi/executor
import mochi/query
import mochi/response
import mochi/schema
import mochi/selection
import mochi/types

// ── The "database" ────────────────────────────────────────────────────────────

/// A users row. `posts` is empty until something joins them in; every column the
/// query didn't select holds a sentinel instead of data.
pub type UserRow {
  UserRow(
    id: String,
    first_name: String,
    last_name: String,
    email: String,
    created_at: String,
    bio: String,
    posts: List(PostRow),
  )
}

pub type PostRow {
  PostRow(id: String, user_id: String, title: String, body: String)
}

const not_fetched = "<not fetched>"

fn users_table() -> List(UserRow) {
  [
    UserRow(
      "1",
      "Ada",
      "Lovelace",
      "ada@example.com",
      "1843-10-01",
      "first programmer",
      [],
    ),
    UserRow(
      "2",
      "Alan",
      "Turing",
      "alan@example.com",
      "1936-05-28",
      "halting problems",
      [],
    ),
  ]
}

fn posts_table() -> List(PostRow) {
  [
    PostRow("p1", "1", "Notes on the Analytical Engine", "..."),
    PostRow("p2", "1", "On Bernoulli numbers", "..."),
    PostRow("p3", "2", "Computable Numbers", "..."),
  ]
}

/// Stands in for a real driver: logs the statement, then blanks every column
/// that wasn't selected.
fn select_users(columns: List(String)) -> List(UserRow) {
  log_sql("select " <> string.join(columns, ", ") <> " from users")
  list.map(users_table(), fn(row) {
    UserRow(
      id: keep(columns, "id", row.id),
      first_name: keep(columns, "first_name", row.first_name),
      last_name: keep(columns, "last_name", row.last_name),
      email: keep(columns, "email", row.email),
      created_at: keep(columns, "created_at", row.created_at),
      bio: keep(columns, "bio", row.bio),
      posts: [],
    )
  })
}

/// Posts for one user — the N+1 shape, fired once per parent row.
fn select_posts_for(columns: List(String), user_id: String) -> List(PostRow) {
  log_sql(
    "select "
    <> string.join(columns, ", ")
    <> " from posts where user_id = "
    <> user_id,
  )
  posts_table()
  |> list.filter(fn(p) { p.user_id == user_id })
  |> list.map(blank_post(columns, _))
}

/// Posts for many users at once, capped per user — one statement for the page.
fn select_posts_batched(
  columns: List(String),
  user_ids: List(String),
  limit: Int,
) -> List(PostRow) {
  log_sql(
    "select "
    <> string.join(list.unique(["user_id", ..columns]), ", ")
    <> " from posts where user_id in ("
    <> string.join(user_ids, ", ")
    <> ") limit "
    <> int.to_string(limit)
    <> " per user",
  )
  user_ids
  |> list.flat_map(fn(uid) {
    posts_table()
    |> list.filter(fn(p) { p.user_id == uid })
    |> list.take(limit)
  })
  |> list.map(blank_post(columns, _))
}

fn blank_post(columns: List(String), row: PostRow) -> PostRow {
  PostRow(
    id: keep(columns, "id", row.id),
    user_id: row.user_id,
    title: keep(columns, "title", row.title),
    body: keep(columns, "body", row.body),
  )
}

fn keep(columns: List(String), column: String, value: String) -> String {
  case list.contains(columns, column) {
    True -> value
    False -> not_fetched
  }
}

fn log_sql(sql: String) -> Nil {
  io.println("  [sql] " <> sql)
}

// ── Resolvers ─────────────────────────────────────────────────────────────────

/// The columns come from the schema: each field declares its own with
/// `types.from_columns` / `types.no_columns`, so there is no mapping table to
/// keep in sync. `always: ["id"]` keeps the primary key even when nothing
/// selects `id`, since the posts join needs something to join on.
fn users_resolver(ctx: schema.ExecutionContext) -> Result(List(UserRow), a) {
  Ok(select_users(query.selected_columns(ctx, always: ["id"])))
}

/// Nested resolver: reads the rows the parent prefetched when there are any,
/// otherwise queries for this one parent.
fn posts_resolver(
  parent: UserRow,
  ctx: schema.ExecutionContext,
) -> Result(List(PostRow), a) {
  let columns = query.selected_columns(ctx, always: ["id"])
  case parent.posts {
    [] -> Ok(select_posts_for(columns, parent.id))
    prefetched -> Ok(prefetched)
  }
}

/// Reads the nested `posts` selection before resolving, so it can skip the join
/// entirely, project the child's columns, and honour the client's `first:`.
fn feed_resolver(ctx: schema.ExecutionContext) -> Result(List(UserRow), a) {
  let columns = query.selected_columns(ctx, always: ["id"])

  case selection.find(schema.selection(ctx), "posts") {
    // posts not selected — one statement, no join
    [] -> Ok(select_users(columns))
    [posts, ..] -> {
      let limit = selection.int_argument(posts, "first") |> option.unwrap(10)
      // the nested field's own columns, straight off its sub-selection
      let post_cols = selection.columns(posts.children, always: ["id"])
      let rows = select_users(columns)
      let all_posts =
        select_posts_batched(post_cols, list.map(rows, fn(r) { r.id }), limit)
      Ok(
        list.map(rows, fn(row) {
          UserRow(
            ..row,
            posts: list.filter(all_posts, fn(p) { p.user_id == row.id }),
          )
        }),
      )
    }
  }
}

// ── Schema ────────────────────────────────────────────────────────────────────

fn encode_user(u: UserRow) -> Dynamic {
  types.record([
    types.field("id", u.id),
    types.field("first_name", u.first_name),
    types.field("last_name", u.last_name),
    types.field("email", u.email),
    types.field("created_at", u.created_at),
    types.field("bio", u.bio),
    types.field("posts", list.map(u.posts, encode_post)),
  ])
}

fn decode_user(dyn: Dynamic) -> Result(UserRow, String) {
  decode.run(dyn, {
    use id <- decode.field("id", decode.string)
    use first_name <- decode.field("first_name", decode.string)
    use last_name <- decode.field("last_name", decode.string)
    use email <- decode.field("email", decode.string)
    use created_at <- decode.field("created_at", decode.string)
    use bio <- decode.field("bio", decode.string)
    use posts <- decode.field("posts", decode.list(post_decoder()))
    decode.success(UserRow(
      id,
      first_name,
      last_name,
      email,
      created_at,
      bio,
      posts,
    ))
  })
  |> result.map_error(fn(_) { "failed to decode UserRow" })
}

fn encode_post(p: PostRow) -> Dynamic {
  types.record([
    types.field("id", p.id),
    types.field("user_id", p.user_id),
    types.field("title", p.title),
    types.field("body", p.body),
  ])
}

fn post_decoder() -> decode.Decoder(PostRow) {
  use id <- decode.field("id", decode.string)
  use user_id <- decode.field("user_id", decode.string)
  use title <- decode.field("title", decode.string)
  use body <- decode.field("body", decode.string)
  decode.success(PostRow(id, user_id, title, body))
}

fn decode_post(dyn: Dynamic) -> Result(PostRow, String) {
  decode.run(dyn, post_decoder())
  |> result.map_error(fn(_) { "failed to decode PostRow" })
}

fn post_type() {
  types.object("Post")
  |> types.id("id", fn(p: PostRow) { p.id })
  |> types.string("title", fn(p: PostRow) { p.title })
  |> types.string("body", fn(p: PostRow) { p.body })
  |> types.build(decode_post)
}

fn user_type() {
  let posts_field =
    query.field_with_args(
      name: "posts",
      args: [query.arg("first", schema.named_type("Int"))],
      returns: schema.list_type(schema.named_type("Post")),
      decode: decode_user,
      resolve: fn(parent: UserRow, _args, ctx) { posts_resolver(parent, ctx) },
    )
    |> query.with_encoder(fn(ps) { types.to_dynamic(list.map(ps, encode_post)) })

  types.object("User")
  // undeclared fields ask for their own name in snake_case, so `id` and `email`
  // need nothing said about them
  |> types.id("id", fn(u: UserRow) { u.id })
  |> types.string("email", fn(u: UserRow) { u.email })
  // one field, two columns
  |> types.string("fullName", fn(u: UserRow) {
    u.first_name <> " " <> u.last_name
  })
  |> types.from_columns(["first_name", "last_name"])
  // computed from the same two columns — it must claim them itself, since
  // fullName might not be selected
  |> types.string("initials", fn(u: UserRow) {
    string.slice(u.first_name, 0, 1) <> string.slice(u.last_name, 0, 1)
  })
  |> types.from_columns(["first_name", "last_name"])
  // the column is spelled differently from the field
  |> types.string("memberSince", fn(u: UserRow) { u.created_at })
  |> types.from_columns(["created_at"])
  |> types.string("bio", fn(u: UserRow) { u.bio })
  |> types.build(decode_user)
  // a join, not a column
  |> schema.field(query.to_field_def(posts_field) |> schema.field_no_columns)
}

/// The columns every field claims must exist in the table. Run this in a test or
/// at boot and a rename fails there, not at query time.
fn column_check() -> Result(Nil, List(String)) {
  query.check_columns(build_schema(), "User", table: [
    "id", "first_name", "last_name", "email", "created_at", "bio",
  ])
}

fn build_schema() {
  let users =
    query.query(
      name: "users",
      returns: schema.list_type(schema.named_type("User")),
      resolve: users_resolver,
    )
    |> query.with_encoder(fn(us) { types.to_dynamic(list.map(us, encode_user)) })

  let feed =
    query.query(
      name: "feed",
      returns: schema.list_type(schema.named_type("User")),
      resolve: feed_resolver,
    )
    |> query.with_encoder(fn(us) { types.to_dynamic(list.map(us, encode_user)) })

  query.new()
  |> query.add_queries([users, feed])
  |> query.add_types([user_type(), post_type()])
  |> query.build
}

// ── Runner ────────────────────────────────────────────────────────────────────

fn run(my_schema, label: String, gql: String) -> Nil {
  io.println("\n── " <> label <> " ──")
  io.println("> " <> gql)
  executor.execute_query(my_schema, gql)
  |> response.from_execution_result
  |> response.to_json
  |> io.println
}

pub fn main() {
  let my_schema = build_schema()

  run(my_schema, "two fields, two columns", "{ users { id fullName } }")

  run(
    my_schema,
    "different fields, different columns",
    "{ users { email memberSince } }",
  )

  run(my_schema, "one field, two columns", "{ users { initials } }")

  run(
    my_schema,
    "aliases don't change the columns",
    "{ users { who: fullName mail: email } }",
  )

  run(
    my_schema,
    "@skip drops the column too",
    "{ users { fullName bio @skip(if: true) } }",
  )

  run(
    my_schema,
    "fragments are expanded before projecting",
    "{ users { ...Card } } fragment Card on User { fullName email }",
  )

  run(
    my_schema,
    "nested field, resolved per row — N+1",
    "{ users { fullName posts { title } } }",
  )

  run(
    my_schema,
    "same query, parent prefetches from the nested selection",
    "{ feed { fullName posts { title } } }",
  )

  run(
    my_schema,
    "nested first: is visible to the parent resolver",
    "{ feed { fullName posts(first: 1) { title } } }",
  )

  run(my_schema, "posts not selected — no join at all", "{ feed { fullName } }")

  io.println("\n── the safety net: every claimed column must exist ──")
  case column_check() {
    Ok(Nil) -> io.println("column check: ok")
    Error(problems) ->
      io.println("column check: " <> string.join(problems, "; "))
  }

  io.println("\n── the same check against a table that renamed a column ──")
  case
    query.check_columns(my_schema, "User", table: [
      "id", "first_name", "last_name", "email", "joined_at", "bio",
    ])
  {
    Ok(Nil) -> io.println("column check: ok")
    Error(problems) ->
      io.println("column check: " <> string.join(problems, "; "))
  }
}
