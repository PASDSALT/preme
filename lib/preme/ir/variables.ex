defmodule Preme.IR.Variables do
  @moduledoc """
  Storage keys for lexical variables. Any atom can be a name, including
  VM bookkeeping keys. Escape only collisions so ordinary bindings and
  existing prompt continuations keep their representation.
  """
  def key(name) when name in [:"$let_stack", :"$illegal_vars", :"$moved_objects"],
    do: {:variable, name}

  def key(name), do: name

  def get(env, name, default \\ nil), do: Map.get(env, key(name), default)
end
