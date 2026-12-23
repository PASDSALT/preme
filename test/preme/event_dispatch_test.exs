defmodule Preme.EventDispatchTest do
  use ExUnit.Case, async: true

  # Internal bookkeeping and intermediate events have no separate player notification.
  @internal ~w(
    BecomesTargeted CeaseToExist ClearDamage CreateDelayedTrigger ExpireContinuousEffects
    MoveCounter OptionalActionDeclined PutAbilityOnStack RecordAbilityResolution
    RegisterContinuousEffect RegisterReplacementEffect ReplacementsOrdered
    ScheduleExtraPhase UpdatePreventionShield
  )a

  # The fixtures enter the post-event scan only when these conditions hold.
  @post_triggers ~w(activate_ability add_counter add_player_counter became_plotted becomes_targeted card_cycled card_foretold cast_spell create_token declare_attackers declare_blockers discard_card draw_card explore_completed investigate life_change move_zone remove_counter step_changed tap_permanent turned_face_up untap_permanent)a
  test "names, per-seat notifications and post-event trigger eligibility" do
    card = %Preme.CardDefinition{
      name: "Body",
      oracle_id: "body",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      supported?: true
    }

    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{
          alice: %{battlefield: [%{card_def: card}], hand: [%{card_def: card}]},
          bob: %{}
        }
      })

    [id] = s.zones.battlefield
    [hidden] = s.zones[{:hand, :alice}]

    attrs = [
      entity_ids: [s.objects[hidden].entity_id],
      viewers: [:alice],
      object: s.objects[id],
      object_id: id,
      object_ids: [id],
      new_object_id: id,
      source_id: id,
      stack_object_id: id,
      player_id: :alice,
      controller_id: :alice,
      active_player_id: :alice,
      amount: 1,
      delta: 1,
      new_life: 21,
      turn_number: 1,
      step: :upkeep,
      phase: :beginning,
      draw_number: 1,
      target: {:player, :bob},
      target_ref: {:object, id},
      attackers: %{id => {:player, :bob}},
      blockers: %{id => [id]},
      from: {:hand, :alice},
      to: :battlefield,
      kind: "time",
      token_def: card
    ]

    for short <-
          collect("events", fn
            {:defmodule, _, [{:__aliases__, _, [name]}, _]} -> [name]
            _ -> []
          end),
        mod = Module.concat(Preme.Events, short) do
      name = mod |> Module.split() |> List.last() |> Macro.underscore() |> String.to_atom()
      event = struct(mod, attrs)

      event =
        if name == :draw_card,
          do: %{
            event
            | object_id: 99,
              new_object_id: hidden,
              entity_id: s.objects[hidden].entity_id
          },
          else: event

      assert Preme.Projection.Descriptions.normalize_event_kind(mod) == name

      assert Preme.Triggers.Collection.post_triggerable_event?(event) == name in @post_triggers,
             inspect(name)

      [own, other] =
        for viewer <- [:alice, :bob], do: Preme.Projection.filter_events([event], s, s, viewer)

      if short in @internal or name == :explore do
        assert {own, other} == {[], []}, inspect(name)
      else
        assert [_] = own
        assert [_] = other

        case name do
          :draw_card ->
            assert [%{card: %{object_id: ^hidden}}] = own
            assert [%{card: nil}] = other

          :cards_shown ->
            assert [%{cards: [_]}] = own
            assert [%{cards: nil}] = other

          _ ->
            :ok
        end
      end
    end
  end

  # No supported replacement pattern applies directly to these events.
  @unreplaceable ~w(
    ActionCancelled ActivateAbility AddMana AttachPermanent BecamePlotted BecomeRenowned
    BecomesTargeted CardCycled CardForetold CardsShown CastSpell CeaseToExist ClearDamage
    ControlChanged CounterStackObject CreateDelayedTrigger CreateEmblem CreateSpellCopy
    DeclareAttackers DeclareBlockers DiscardCard DrawCard EmptyManaPool
    ExpireContinuousEffects ExploreCompleted GameEnded Investigate LibraryBottomPut
    LibraryTopPut MoveCounter MulliganDecision OptionalActionDeclined PhaseChanged PhaseIn
    PhaseOut PlayLand PlayerConceded PlayerLost PlayerWon PutAbilityOnStack
    RecordAbilityResolution RegeneratePermanent RegisterContinuousEffect
    RegisterReplacementEffect RemoveCounter RemovePlayerCounter ReplacementsOrdered
    ResolveAbility ResolveSpell RetargetStackObject ScheduleExtraPhase ScryCompleted
    ShuffleLibrary SpendMana StartingPlayerChosen StepChanged SurveilCompleted TapPermanent
    TriggerQueued TriggerRemoved TriggerStacked TurnStarted UnattachPermanent
    UpdatePreventionShield
  )a

  test "every event has a projection and replacement decision" do
    events =
      collect("events", fn
        {:defmodule, _, [{:__aliases__, _, [name]}, _]} -> [name]
        _ -> []
      end)

    for {path, fun, exceptions} <- [
          {"projection/events", :filter_one, @internal},
          {"replacements", :classify, @unreplaceable}
        ] do
      handled =
        collect(path, fn
          {:defp, _, [head, _]} ->
            call =
              case head do
                {:when, _, [call, _]} -> call
                _ -> head
              end

            if elem(call, 0) == fun, do: event_names(head), else: []

          _ ->
            []
        end)

      excluded = MapSet.new(exceptions)

      assert MapSet.disjoint?(handled, excluded),
             "remove stale #{path}.ex exceptions from event_dispatch_test.exs"

      assert MapSet.union(handled, excluded) == events,
             "check #{path}.ex #{fun} for #{inspect(MapSet.difference(events, MapSet.union(handled, excluded)))}"
    end
  end

  defp event_names(head) do
    {_, names} =
      Macro.prewalk(head, [], fn
        {:__aliases__, _, [:Events, name]} = node, acc -> {node, [name | acc]}
        node, acc -> {node, acc}
      end)

    names
  end

  defp collect(file, names) do
    ast = File.read!("lib/preme/#{file}.ex") |> Code.string_to_quoted!()
    {_, found} = Macro.prewalk(ast, [], fn node, acc -> {node, names.(node) ++ acc} end)
    MapSet.new(found)
  end
end
