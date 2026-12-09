// TODO: Implement resolver functions

import gleam/dict
import mochi/schema.{type ExecutionContext}
import gleam/dynamic.{type Dynamic}
import mochi/types
import generated/models.{type User, type Role, type Post}

pub fn user_type() {
  types.object("User")
  |> types.id("id", fn(user: User) { user.id })
  |> types.non_null_string("name", fn(user: User) { user.name })
  |> types.non_null_string("email", fn(user: User) { user.email })
  // TODO: register non-null field "role" of type Role
  |> types.optional_int("age", fn(user: User) { user.age })
  |> types.list_object("posts", "Post", fn(user: User) { todo })
  |> types.build(decode_user)
}

fn decode_user(_value: Dynamic) -> Result(User, String) {
  todo as "decode a User from the value its parent resolver returns"
}
