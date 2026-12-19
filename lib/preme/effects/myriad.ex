defmodule Preme.Effects.Myriad do
  @moduledoc false

  alias Preme.{Characteristics, DelayedTrigger, Events, GameState, Layers}
  alias Preme.Effects.ExecutionContext
  alias Preme.IR.Eval

  # CR 702.116a, 508.5. The attack trigger remembers the defender, even
  # if the source or the planeswalker it attacked has left the battlefield.
  def opponents(state, ctx) do
    defender = Eval.eval_triggering_player_id(state, ctx)
    GameState.apnap_order(state) |> Enum.reject(&(&1 in [ctx.controller_id, defender]))
  end

  # Copy the old object using its last known copiable values when necessary.
  # All accepted opponents share one simultaneous creation batch (CR 608.2f).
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

  # CR 508.4. Each copy chooses independently, including extra tokens
  # from replacements. Declaring-attacker restrictions do not apply.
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

  # CR 603.7, 702.116a. One delayed trigger per resolution, including
  # the tokens actually created by replacements. Never follow a new object.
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
