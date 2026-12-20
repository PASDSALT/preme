defmodule Preme.TermIdentity do
  @moduledoc false
  # Single internal wrapper around BEAM pointer-identity checks used by
  # process-local immutable-term caches and state diffs.

  @compile {:inline, same?: 2}

  @spec same?(term(), term()) :: boolean()
  def same?(a, b), do: :erts_debug.same(a, b)
end
