defmodule CostCandidateReplay do
  alias Preme.{Characteristics, Events, GameObject}

  def run(objects_module, counters_module) do
    objects =
      Map.new(1..8, fn id ->
        {id,
         struct(GameObject,
           object_id: id,
           entity_id: id + 10,
           tapped?: id == 2,
           counters: %{"a" => id, "b" => 1}
         )}
      end)

    chars =
      Map.new(1..8, fn id ->
        {id,
         struct(Characteristics,
           controller_id: if(id == 3, do: 2, else: 1),
           types: if(id == 4, do: [], else: [:creature]),
           power: id
         )}
      end)

    state = %{
      turn_history: %Preme.TurnHistory{},
      turn_number: 1,
      objects: objects,
      zones: %{:battlefield => [4, 2, 3, 1, 9], {:hand, 1} => [6, 5], {:graveyard, 1} => [8, 7]},
      combat: %Preme.CombatState{
        blockers_declared?: true,
        unblocked_attackers: MapSet.new([1, 2, 3, 4])
      }
    }

    cases =
      for excluded <- [MapSet.new(), MapSet.new([1, 5, 7]), MapSet.new(1..8)],
          pred <- [:any, :self, :other, :player],
          view <- [chars, Map.drop(chars, [2, 6, 7])] do
        ctx = %{
          spell_id: 1,
          selected_cost_oids: excluded,
          selected_cost_events: [
            %Events.RemoveCounter{object_id: 2, kind: "a", amount: 1},
            %Events.RemoveCounter{object_id: 2, kind: "a", amount: 1},
            :other
          ]
        }

        spell =
          for kind <- [
                :sacrifice,
                :return,
                :return_to_hand,
                :exile_permanent,
                :add_counters_other,
                :discard,
                :reveal_from_hand,
                :exile_from_graveyard
              ] do
            objects_module.spell(state, 1, kind, pred, ctx, view)
          end

        activation =
          for kind <- [
                :sacrifice,
                :return_to_hand,
                :exile_permanent,
                :exile_from_graveyard,
                :reveal_from_hand
              ] do
            objects_module.activation(
              state,
              1,
              objects[1],
              kind,
              pred,
              excluded,
              view
            )
          end

        counters =
          for kind <- [:any, "a", "b", "missing"] do
            counters_module.candidates(state, 1, pred, kind, ctx, view)
          end

        spell ++
          activation ++
          counters ++
          [
            objects_module.tap(state, 1, objects[1], pred, excluded, view),
            objects_module.discard(
              state,
              1,
              objects[1],
              pred,
              excluded,
              view
            ),
            objects_module.unblocked_attackers(state, 1, excluded, view),
            objects_module.crew(state, 1, 4, excluded, view)
          ]
      end

    record("selection", Enum.concat(cases))

    candidates = [
      %{object_id: 1, counters: %{"a" => 2, "b" => 1}},
      %{object_id: 2, counters: %{"b" => 2}}
    ]

    allocations =
      for kind <- [:any, "a", "b"],
          id <- [1, 2, 3],
          spec <- [
            nil,
            -1,
            0,
            1,
            2,
            3,
            1.0,
            %{},
            %{"a" => 0},
            %{"a" => 1, "b" => 1},
            %{"b" => 3},
            %{a: 1},
            %{"c" => 0},
            %{"b" => -1}
          ],
          extra <- [%{}, %{2 => 1}] do
        counters_module.validate(
          Map.put(extra, id, spec),
          candidates,
          kind
        )
      end

    record("allocation", allocations)
  end

  defp record(name, results) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(results, [:deterministic]))
    IO.puts("#{name} #{length(results)} #{Base.encode16(digest, case: :lower)}")
  end
end

CostCandidateReplay.run(Preme.Stack.CostCandidates, Preme.Stack.CounterRemoval)
