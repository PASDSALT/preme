defmodule Preme.EventPipeline.Dredge do
  @moduledoc """
  Dredge draw-replacement flow (CR 702.52) for `Preme.EventPipeline`.

  Enumerates eligible dredge cards in the drawing player's graveyard, replaces
  a single draw by milling `n` cards through `Preme.EventPipeline` before
  returning the dredged card to hand, and resumes the caller's continuation
  with the combined replacement events.
  """

  alias Preme.Characteristics
  alias Preme.Effects.LibraryActions
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.Zones

  @doc """
  Lists `{:dredge, object_id, n}` options for every card in `pid`'s graveyard
  that currently has `{:dredge, n}` when `pid`'s library holds at least `n`
  cards (CR 702.52a).

  Two copies with the same name produce distinct options keyed by object ID.
  """
  def options(state, pid) do
    count = length(Zones.card_ids(state, {:library, pid}))

    for oid <- Zones.card_ids(state, {:graveyard, pid}),
        {:dredge, n} <- Characteristics.get!(state, oid).keywords,
        n <= count do
      {:dredge, oid, n}
    end
  end

  @doc """
  Replaces `pid`'s draw with the chosen `{:dredge, oid, n}` option by milling
  `n` cards first and queuing the return to hand in `after_mill/4` (CR 702.52a).
  """
  def replace_draw(state, pid, {:dredge, oid, n}, ctx) do
    mill = LibraryActions.mill_events_for_player(state, pid, n)

    return = %Events.MoveZone{
      object_id: oid,
      to: {:hand, pid},
      controller_id: pid,
      reason: :dredge
    }

    EventPipeline.apply_all_with_batch_events(
      state,
      mill,
      {__MODULE__, :after_mill, Map.put(ctx, :return, return)}
    )
  end

  # Serialized continuation after milling: finishes mill replacements and
  # CR 404.3 graveyard ordering before returning the dredged card. A player
  # departure or replacement during the mill can already have removed it.
  @doc false
  def after_mill(state, %{return: move} = ctx, events, batch) do
    if move.object_id in Zones.card_ids(state, {:graveyard, move.controller_id}) do
      EventPipeline.apply_all_with_batch_events(
        state,
        [move],
        {__MODULE__, :after_return, Map.put(ctx, :mill, batch)},
        events
      )
    else
      resume(state, ctx, events, batch)
    end
  end

  # Serialized continuation after the hand-return batch finishes: combines mill
  # and return events before resuming the outer caller.
  @doc false
  def after_return(state, ctx, events, batch) do
    resume(state, ctx, events, ctx.mill ++ batch)
  end

  @doc """
  Invokes the caller's continuation in `ctx.k`, passing `batch` as the fourth
  argument when `ctx.with_batch?` is `true`.

  Carries the full replacement batch for lexical bindings even when an earlier
  graveyard-ordering pause already delivered the mill events to the driver.
  """
  def resume(state, %{k: {mod, fun, kctx}, with_batch?: true}, events, batch),
    do: apply(mod, fun, [state, kctx, events, batch])

  def resume(state, %{k: {mod, fun, kctx}}, events, _batch),
    do: apply(mod, fun, [state, kctx, events])
end
