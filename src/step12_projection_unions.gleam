// Step 12: Projection across a union — search over two tables
//
// `search` returns a SearchHit union of Article | Author, each backed by its own
// table. Fields selected inside a fragment remember which types the fragment
// covers, so the resolver can ask "what did the client want *from Article*" and
// skip a table entirely when nothing asks for it. Columns are declared per field
// in the schema, so each type carries its own mapping.
//
// Every statement is logged. Watch the third and fourth demos: one table is
// never touched.
//
// Run with: gleam run -m step12_projection_unions

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import mochi/args.{type Args}
import mochi/executor
import mochi/query
import mochi/response
import mochi/schema
import mochi/selection
import mochi/types

// ── Two tables ────────────────────────────────────────────────────────────────

pub type ArticleRow {
  ArticleRow(id: String, headline: String, body: String, published_at: String)
}

pub type AuthorRow {
  AuthorRow(id: String, display_name: String, bio: String, follower_count: Int)
}

const not_fetched = "<not fetched>"

fn articles_table() -> List(ArticleRow) {
  [
    ArticleRow(
      "a1",
      "Gleam hits 1.0",
      "The BEAM gets a statically typed language with a real 1.0 promise.",
      "2024-03-04",
    ),
    ArticleRow(
      "a2",
      "Types for the BEAM",
      "Pattern matching, exhaustiveness, and no runtime type errors.",
      "2024-06-11",
    ),
  ]
}

fn authors_table() -> List(AuthorRow) {
  [AuthorRow("u1", "Ada Lovelace", "first programmer", 4200)]
}

fn select_articles(columns: List(String), term: String) -> List(ArticleRow) {
  log_sql("articles", columns, term)
  list.map(articles_table(), fn(row) {
    ArticleRow(
      id: keep(columns, "id", row.id),
      headline: keep(columns, "headline", row.headline),
      body: keep(columns, "body", row.body),
      published_at: keep(columns, "published_at", row.published_at),
    )
  })
}

fn select_authors(columns: List(String), term: String) -> List(AuthorRow) {
  log_sql("authors", columns, term)
  list.map(authors_table(), fn(row) {
    AuthorRow(
      id: keep(columns, "id", row.id),
      display_name: keep(columns, "display_name", row.display_name),
      bio: keep(columns, "bio", row.bio),
      follower_count: row.follower_count,
    )
  })
}

fn keep(columns: List(String), column: String, value: String) -> String {
  case list.contains(columns, column) {
    True -> value
    False -> not_fetched
  }
}

fn log_sql(table: String, columns: List(String), term: String) -> Nil {
  io.println(
    "  [sql] select "
    <> string.join(columns, ", ")
    <> " from "
    <> table
    <> " where search_vector @@ '"
    <> term
    <> "'",
  )
}

// ── The search resolver ───────────────────────────────────────────────────────

pub type SearchHit {
  ArticleHit(ArticleRow)
  AuthorHit(AuthorRow)
}

/// Reads the selection twice, once narrowed to each member of the union. A type
/// nobody asked about contributes no fields, so its table is never queried.
fn search_resolver(
  args: Args,
  ctx: schema.ExecutionContext,
) -> Result(List(SearchHit), a) {
  let term = query.get_string(args, "term") |> result.unwrap("")

  let selected = schema.selection(ctx)

  let articles = case selection.for_type(selected, "Article") {
    [] -> []
    _ -> {
      let columns =
        selection.for_type(selected, "Article")
        |> selection.columns(always: ["id"])
      list.map(select_articles(columns, term), ArticleHit)
    }
  }

  let authors = case selection.for_type(selected, "Author") {
    [] -> []
    _ -> {
      let columns =
        selection.for_type(selected, "Author")
        |> selection.columns(always: ["id"])
      list.map(select_authors(columns, term), AuthorHit)
    }
  }

  Ok(list.append(articles, authors))
}

// ── Schema ────────────────────────────────────────────────────────────────────

fn encode_hit(hit: SearchHit) -> Dynamic {
  case hit {
    ArticleHit(a) ->
      types.record([
        types.field("__kind", "Article"),
        types.field("id", a.id),
        types.field("headline", a.headline),
        types.field("body", a.body),
        types.field("published_at", a.published_at),
      ])
    AuthorHit(u) ->
      types.record([
        types.field("__kind", "Author"),
        types.field("id", u.id),
        types.field("display_name", u.display_name),
        types.field("bio", u.bio),
        types.field("follower_count", u.follower_count),
      ])
  }
}

/// The union needs to know which concrete type a value is. The encoder tags each
/// row with `__kind`, which is all this has to read.
fn resolve_hit_type(value: Dynamic) -> Result(String, String) {
  decode.run(value, decode.at(["__kind"], decode.string))
  |> result.map_error(fn(_) { "could not tell an Article from an Author" })
}

fn decode_article(dyn: Dynamic) -> Result(ArticleRow, String) {
  decode.run(dyn, {
    use id <- decode.field("id", decode.string)
    use headline <- decode.field("headline", decode.string)
    use body <- decode.field("body", decode.string)
    use published_at <- decode.field("published_at", decode.string)
    decode.success(ArticleRow(id, headline, body, published_at))
  })
  |> result.map_error(fn(_) { "failed to decode ArticleRow" })
}

fn decode_author(dyn: Dynamic) -> Result(AuthorRow, String) {
  decode.run(dyn, {
    use id <- decode.field("id", decode.string)
    use display_name <- decode.field("display_name", decode.string)
    use bio <- decode.field("bio", decode.string)
    use follower_count <- decode.field("follower_count", decode.int)
    decode.success(AuthorRow(id, display_name, bio, follower_count))
  })
  |> result.map_error(fn(_) { "failed to decode AuthorRow" })
}

fn article_type() {
  types.object("Article")
  |> types.id("id", fn(a: ArticleRow) { a.id })
  |> types.string("headline", fn(a: ArticleRow) { a.headline })
  |> types.string("excerpt", fn(a: ArticleRow) { string.slice(a.body, 0, 40) })
  |> types.from_columns(["body"])
  |> types.string("publishedAt", fn(a: ArticleRow) { a.published_at })
  |> types.build(decode_article)
}

fn author_type() {
  types.object("Author")
  |> types.id("id", fn(u: AuthorRow) { u.id })
  |> types.string("displayName", fn(u: AuthorRow) { u.display_name })
  |> types.string("bio", fn(u: AuthorRow) { u.bio })
  |> types.int("followers", fn(u: AuthorRow) { u.follower_count })
  |> types.from_columns(["follower_count"])
  |> types.build(decode_author)
}

fn build_schema() {
  let hit_union =
    schema.union("SearchHit")
    |> schema.union_member(article_type())
    |> schema.union_member(author_type())
    |> schema.union_resolve_type(resolve_hit_type)

  let search =
    query.query_with_args(
      name: "search",
      args: [query.arg("term", schema.non_null(schema.named_type("String")))],
      returns: schema.list_type(schema.named_type("SearchHit")),
      resolve: search_resolver,
    )
    |> query.with_encoder(fn(hits) {
      types.to_dynamic(list.map(hits, encode_hit))
    })

  query.new()
  |> query.add_query(search)
  |> query.add_types([article_type(), author_type()])
  |> query.add_union(hit_union)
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

  run(
    my_schema,
    "both types — each table gets only its own columns",
    "{ search(term: \"gleam\") { __typename ... on Article { headline } ... on Author { displayName } } }",
  )

  run(
    my_schema,
    "more fields on one type — only that table's column list grows",
    "{ search(term: \"gleam\") { ... on Article { headline excerpt publishedAt } ... on Author { displayName } } }",
  )

  run(
    my_schema,
    "only Article asked for — the authors table is never queried",
    "{ search(term: \"gleam\") { ... on Article { headline } } }",
  )

  run(
    my_schema,
    "only Author asked for — the articles table is never queried",
    "{ search(term: \"ada\") { ... on Author { displayName followers } } }",
  )

  run(
    my_schema,
    "named fragments work the same as inline ones",
    "{ search(term: \"gleam\") { ...ArticleCard } } fragment ArticleCard on Article { headline publishedAt }",
  )
}
