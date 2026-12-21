defmodule Preme.MoveExclusionTest do
  use ExUnit.Case
  alias Preme.{CardDefinition, GameObject, GameState, Player, Zones}
  alias Preme.Effects.VM

  for key <- [:sac, :"$moved_objects", :"$let_stack", :"$illegal_vars", nil],
      mode <- [:all, :controller] do
    test "a sacrifice captured under #{inspect(key)} excludes the same card for #{mode}" do
      var = unquote(key)
      exclusion = if unquote(mode) == :controller, do: {:var, var, :controller}, else: {:var, var}

      op =
        {:let, var, {:sacrifice, :self},
         {:may, :controller,
          {:seq,
           [
             {:choose_and_move, :controller, :your_graveyard, :card, :hand,
              %{min: 1, exclude_from_var: exclusion}},
             {:change_life, :gain, :controller, 3}
           ]}}}

      assert :ok = Preme.IR.Validator.validate_effect(op)

      card = %CardDefinition{
        oracle_id: "test",
        name: "Revenant",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        supported?: true
      }

      obj = %GameObject{
        object_id: 10,
        entity_id: 10,
        owner_id: :a,
        controller_id: :a,
        zone: :battlefield,
        timestamp: 1,
        base: card
      }

      ids = [:a, :b]

      s = %GameState{
        seed: 1,
        rng: GameState.init_rng(1),
        turn_order: ids,
        active_player_id: :a,
        players: Map.new(ids, &{&1, %Player{id: &1, name: to_string(&1)}}),
        objects: %{10 => obj},
        zones: %{Zones.init(ids) | battlefield: [10]}
      }

      assert {:ok, after_move, _} = VM.run(s, op, %{controller_id: :a, source_object_id: 10})
      assert after_move.players.a.life == 20
      assert [id] = after_move.zones[{:graveyard, :a}]
      assert after_move.objects[id].entity_id == 10
    end
  end
end
