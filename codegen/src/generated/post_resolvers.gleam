// TODO: Implement resolver functions

import gleam/dict
import mochi/schema.{type ExecutionContext}
import gleam/dynamic.{type Dynamic}
import mochi/types
import generated/models.{type Post, type User}

pub fn post_type() {
  types.object("Post")
  |> types.id("id", fn(post: Post) { post.id })
  |> types.non_null_string("title", fn(post: Post) { post.title })
  |> types.non_null_string("body", fn(post: Post) { post.body })
  |> types.non_null_bool("published", fn(post: Post) { post.published })
  // TODO: register non-null field "author" of type User
  |> types.build(decode_post)
}

fn decode_post(_value: Dynamic) -> Result(Post, String) {
  todo as "decode a Post from the value its parent resolver returns"
}
