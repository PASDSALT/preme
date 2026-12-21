defmodule Preme.Stack.PaymentRecovery do
  @moduledoc """
  Decisions about resuming and undoing interrupted payments. Board checks
  and restoration belong to the callers.
  """

  @doc """
  CR 601.2g. Only after checking sources and rebuilding the question,
  compare the new payment window to the original announcement. A prior
  shortfall is allowed. Query the previous board only if it can matter.
  """
  @spec completable?((:now | :before, :commit | :payment -> boolean())) :: boolean()
  def completable?(reachable?) do
    reachable?.(:now, :commit) or
      (reachable?.(:now, :payment) and not reachable?.(:before, :commit))
  end

  @doc "CR 734.1. A requested or irreversible activation survives cancellation."
  def retain?(entry, keep) do
    not Map.get(entry, :reversible?, true) or keep == :all or entry.object_id in keep
  end

  @doc """
  CR 800.4a. Restoring the whole snapshot would also undo an independent
  departure or a retained action. Those cases require selective reversal.
  """
  def restore_snapshot?(entries, keep, irreversible?, departed?) do
    not departed? and not irreversible? and not Enum.any?(entries, &retain?(&1, keep))
  end
end
