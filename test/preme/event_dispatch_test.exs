defmodule Preme.EventDispatchTest do
  use ExUnit.Case, async: true

  # Internal bookkeeping and intermediate events have no separate player notification.
  @internal ~w(
    BecomesTargeted CeaseToExist ClearDamage CreateDelayedTrigger ExpireContinuousEffects
    MoveCounter OptionalActionDeclined PutAbilityOnStack RecordAbilityResolution
    RegisterContinuousEffect RegisterReplacementEffect ReplacementsOrdered
    ScheduleExtraPhase UpdatePreventionShield
  )a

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

    assert MapSet.size(events) == 74,
           "review the new event in event_dispatch_test.exs, projection/events.ex and replacements.ex"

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
