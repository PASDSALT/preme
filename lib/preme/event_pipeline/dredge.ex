defmodule Preme.EventPipeline.Dredge do
  @moduledoc false

  alias Preme.Characteristics
  alias Preme.Effects.LibraryActions
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.Zones

  # CR 702.52: only the affected player's current graveyard and library
  # count matter. Two copies with the same name are distinct options.
  def options(state, pid) do
    count = length(Zones.card_ids(state, {:library, pid}))

    for oid <- Zones.card_ids(state, {:graveyard, pid}),
        {:dredge, n} <- Characteristics.get!(state, oid).keywords,
        n <= count do
      {:dredge, oid, n}
    end
  end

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

  # Finish the mill (including replacements and CR 404.3 ordering) before
  # the return. A concession while ordering can remove the source.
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

  @doc false
  def after_return(state, ctx, events, batch) do
    resume(state, ctx, events, ctx.mill ++ batch)
  end

  # The VM needs the whole replacement for bindings, even if the driver
  # already received the mill events when graveyard ordering paused.
  def resume(state, %{k: {mod, fun, kctx}, with_batch?: true}, events, batch),
    do: apply(mod, fun, [state, kctx, events, batch])

  def resume(state, %{k: {mod, fun, kctx}}, events, _batch),
    do: apply(mod, fun, [state, kctx, events])
end
