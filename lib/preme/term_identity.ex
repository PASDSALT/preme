defmodule Preme.TermIdentity do
  @moduledoc """
  Single internal wrapper around BEAM pointer-identity checks (`:erts_debug.same/2`).

  Centralizes `:erts_debug` usage so no other module calls it directly. Used by
  `Preme.Layers` (and its `ObjectCache` and `CardMeta` helpers) for O(1)
  immutable-term cache hit checks, and by `Preme.Stack.UndoDiff` to skip
  unchanged subtrees when computing CR 734.1 rollback diffs.
  """

  @compile {:inline, same?: 2}

  @doc """
  Returns `true` if `a` and `b` share the exact same BEAM term representation
  (pointer identity for boxed terms, value identity for immediates).

  Structurally equal terms on distinct heap allocations return `false`, so
  callers must use `same?/2` only as a sound fast path and fall back to value
  comparison or recomputation when it returns `false`.
  """
  @spec same?(term(), term()) :: boolean()
  def same?(a, b), do: :erts_debug.same(a, b)
end
