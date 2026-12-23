defmodule Preme.Stack.PaymentRecovery do
  @moduledoc """
  Pure decision predicates for resuming and rolling back interrupted payment
  prompts (CR 601.2g, CR 734.1, CR 800.4a).

  Board inspection and state restoration are owned by the callers
  (`Preme.Prompt.Announcement`, `Preme.Stack.ManaRollback`, and
  `Preme.Stack.RollbackPlan`).
  """

  @doc """
  CR 601.2g: Decides whether a rebuilt payment prompt remains completable
  relative to the original announcement.

  Calls `reachable?.(board, goal)` with `board` in `[:now, :before]` and `goal`
  in `[:commit, :payment]`. Returns `true` if `:commit` is reachable on `:now`,
  or if `:payment` is still reachable on `:now` and `:commit` was already
  unreachable on `:before` (a pre-existing shortfall does not force
  cancellation). Short-circuits so `:before` is queried only when needed.
  """
  @spec completable?((:now | :before, :commit | :payment -> boolean())) :: boolean()
  def completable?(reachable?) do
    reachable?.(:now, :commit) or
      (reachable?.(:now, :payment) and not reachable?.(:before, :commit))
  end

  @doc """
  CR 734.1: Returns `true` if an activation `entry` must survive cancellation,
  either because it is marked irreversible (`reversible?: false`) or because
  `keep` requests keeping all activations (`:all`) or includes `entry.object_id`.
  """
  def retain?(entry, keep) do
    not Map.get(entry, :reversible?, true) or keep == :all or entry.object_id in keep
  end

  @doc """
  CR 734.1 / CR 800.4a: Returns `true` when cancellation may restore the
  pre-action snapshot wholesale instead of selectively reversing activations.

  Whole-snapshot restore is forbidden whenever a player left the game after the
  snapshot (`departed?`), the action already crossed an irreversible step
  (`irreversible?`), or any entry in `entries` must be retained per `retain?/2`.
  """
  def restore_snapshot?(entries, keep, irreversible?, departed?) do
    not departed? and not irreversible? and not Enum.any?(entries, &retain?(&1, keep))
  end
end
