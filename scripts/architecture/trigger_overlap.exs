# Report validation decisions and the subjects of accepted alternatives.
alias Preme.{CardDefinition, Engine, EventPipeline, Events, IR.Validator, Triggers.Collection}

sacrifice = fn id ->
  %Events.MoveZone{object_id: id, from: :battlefield, to: {:graveyard, :b}, reason: :sacrifice}
end

for {arms, filter, events} <- [
      {[:sacrificed, :sacrificed_batch], {:predicate, :any}, [sacrifice.(2)]},
      {[:sacrificed, :sacrificed_batch], {:predicate, :any}, [sacrifice.(2), sacrifice.(3)]},
      {[:discards_card, :cycled], :any,
       [%Events.DiscardCard{player_id: :b, object_id: :in_hand, reason: :cycling}]},
      {[:dies, :sacrificed], {:predicate, :any}, [sacrifice.(2)]},
      {[:dies, :sacrificed_batch], {:predicate, :any}, [sacrifice.(2)]},
      {[:blocks, :blocks_creature], :self,
       [%Events.DeclareBlockers{player_id: :a, blockers: %{1 => [2]}}]},
      {[:becomes_blocked, :becomes_blocked_by], :self,
       [%Events.DeclareBlockers{player_id: :b, blockers: %{2 => [1]}}]},
      {[:attacks, :attacks_alone], :self,
       [%Events.DeclareAttackers{player_id: :a, attackers: %{1 => {:player, :b}}}]},
      {[:draws_card, {:nth_card_drawn, 2}], :controller,
       [%Events.DrawCard{player_id: :a, draw_number: 2}]}
    ] do
  ab = %{
    kind: :triggered,
    id: :watch,
    line: 1,
    event: {:any_of, arms},
    filter: filter,
    effect: {:change_life, :gain, :controller, 1}
  }

  case Validator.validate_ability(ab) do
    {:error, {:ambiguous_trigger_grouping, arms}} ->
      IO.inspect({arms, :ambiguous_trigger_grouping})

    :ok ->
      observer = %CardDefinition{
        oracle_id: "watch",
        name: "Observer",
        layout: "normal",
        types: [:creature],
        power: 3,
        toughness: 3,
        abilities: [ab],
        supported?: true
      }

      other = %{observer | oracle_id: "other", name: "Other", abilities: []}

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          players: %{
            a: %{battlefield: [%{card_def: observer}]},
            b: %{battlefield: List.duplicate(%{card_def: other}, 2), hand: [%{card_def: other}]}
          }
        })

      [1, 2, 3] = state.zones.battlefield
      # Execute real zone transitions. Supply completed declarations and draws
      # directly to isolate matching from combat legality and library setup.
      {out, _} =
        case events do
          [%Events.DiscardCard{} = discard] ->
            [id] = state.zones[{:hand, :b}]
            EventPipeline.apply_event(state, %{discard | object_id: id})

          [%Events.MoveZone{} | _] ->
            EventPipeline.apply_all(state, events)

          _ ->
            Collection.collect(state, events, state)
        end

      IO.inspect({arms, length(events), Enum.map(out.pending_triggers, & &1.triggering_subject)},
        width: 120
      )
  end
end
