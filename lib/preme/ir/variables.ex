defmodule Preme.IR.Variables do
  @moduledoc """
  Environment storage keys for lexical IR variables (`:let`, `:let_objects`,
  `:let_int`).

  Any atom is a valid lexical variable name, including atoms that match
  internal effect-VM bookkeeping keys (`:"$let_stack"`, `:"$illegal_vars"`,
  `:"$moved_objects"`). Only those colliding names are wrapped as
  `{:variable, name}` so ordinary bindings and serialized prompt continuations
  retain their flat atom keys.

  Shared by `Preme.Effects.Bindings`, `Preme.Effects.VM`,
  `Preme.Effects.Movement`, and `Preme.IR.Eval`.
  """

  @doc """
  Maps lexical variable `name` to its storage key in the effect VM `env` map.

  Escapes the reserved VM bookkeeping keys (`:"$let_stack"`, `:"$illegal_vars"`,
  `:"$moved_objects"`) as `{:variable, name}` and returns all other names
  unchanged.
  """
  def key(name) when name in [:"$let_stack", :"$illegal_vars", :"$moved_objects"],
    do: {:variable, name}

  def key(name), do: name

  @doc """
  Looks up lexical variable `name` in effect VM `env` using `key/1`, returning
  `default` (`nil` if omitted) when unbound.
  """
  def get(env, name, default \\ nil), do: Map.get(env, key(name), default)
end
