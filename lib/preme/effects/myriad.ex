defmodule Preme.Effects.Myriad do
  @moduledoc """
  Execution helpers for the myriad keyword triggered ability (CR 702.116).

  Called by `Preme.Effects.VM` to identify eligible defending opponents, build the
  simultaneous token-copy creation batch, and schedule the end-of-combat exile delayed
  trigger, and by `Preme.EventPipeline` to enumerate legal attack destinations for each
  entering token (CR 508.4, CR 508.5).
  """

  alias Preme.{Characteristics, DelayedTrigger, Events, GameState, Layers}
  alias Preme.Effects.ExecutionContext
  alias Preme.IR.Eval

  @doc """
  Returns all players in APNAP order other than the ability controller and the defending
  player of the original attack (CR 702.116a, CR 508.5).

  Reads the remembered defending player from the triggering context so the set stays accurate
  even if the attacking source or attacked planeswalker has left the battlefield.
  """
  def opponents(state, ctx) do
    defender = Eval.eval_triggering_player_id(state, ctx)
    GameState.apnap_order(state) |> Enum.reject(&(&1 in [ctx.controller_id, defender]))
  end

  @doc """
  Builds one simultaneous batch of `%Preme.Events.CreateToken{}` events copying the source
  permanent for each opponent in `opponents` (CR 608.2f, CR 702.116a).

  Falls back to last-known copiable values (CR 707.2) if the source has left the battlefield.
  Returns `[]` if copiable values are unavailable or the controller is no longer live.
  """
  def copies(state, ctx, opponents) do
    source =
      state.objects[ctx.source_object_id] || state.lki[ctx.source_object_id] || ctx[:source_lki]

    definition = Layers.copiable_values(state, source)

    for opponent <- opponents,
        definition != nil,
        ExecutionContext.live_player?(state, ctx.controller_id) do
      %Events.CreateToken{
        controller_id: ctx.controller_id,
        token_def: definition,
        enters_tapped?: true,
        enters_attacking: {:myriad, opponent}
      }
    end
  end

  @doc """
  Lists legal attack destinations for a myriad token assigned to `opponent`: the opponent
  themselves followed by every battlefield planeswalker they control (CR 508.4, CR 702.116a).

  Declaring-attacker restrictions do not apply to tokens put onto the battlefield attacking.
  Returns `[]` if `opponent` is no longer live.
  """
  def destinations(state, opponent) do
    if ExecutionContext.live_player?(state, opponent) do
      chars = Characteristics.all(state)

      walkers =
        for oid <- state.zones.battlefield,
            chars[oid].controller_id == opponent,
            :planeswalker in chars[oid].types,
            do: {:object, oid}

      [{:player, opponent} | walkers]
    else
      []
    end
  end

  @doc """
  Builds a `%Preme.Events.CreateDelayedTrigger{}` event scheduling end-of-combat exile for
  every attacking token created in `events` (CR 603.7, CR 702.116a).

  Tracks all object IDs created by replacement-modified token creation in one delayed trigger
  without following subsequent zone changes; returns `[]` if no attacking tokens were created.
  """
  def cleanup(state, ctx, name, events) do
    ids =
      for %Events.CreateToken{enters_attacking: attack, object_ids: ids} <- events,
          not is_nil(attack),
          id <- ids,
          do: id

    if ids == [] do
      []
    else
      source = ctx.source_object_id

      trigger = %DelayedTrigger{
        controller_id: ctx.controller_id,
        source_object_id: source,
        source_entity_id: ExecutionContext.resolve_source_entity_id(state, source, ctx),
        source_name: name,
        text: "Exile the tokens at end of combat.",
        event: {:step_begins, :end_of_combat},
        effect: {:move_zone, {:tracked, :all}, :exile, %{from: :battlefield}},
        tracked_object_ids: ids
      }

      [%Events.CreateDelayedTrigger{delayed_trigger: trigger}]
    end
  end
end
