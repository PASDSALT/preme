defmodule Preme.Review.VM45 do
  use ExUnit.Case
  alias Preme.{Player, GameState, Zones}
  alias Preme.Effects.VM
  alias Preme.IR.Validator

  defp state do
    ids = [:a, :b]

    %GameState{
      players: Map.new(ids, &{&1, %Player{id: &1, name: to_string(&1)}}),
      turn_order: ids,
      active_player_id: :a,
      seed: 7,
      rng: GameState.init_rng(7),
      zones: Zones.init(ids)
    }
  end

  @token {:create_token, :controller,
          {:custom, %{colors: [], types: [:creature], subtypes: ["Cat"], power: 1, toughness: 1},
           []}, 1, %{}}
  @ctx %{controller_id: :a}
  defp delayed(key, body) do
    {:let, key, @token,
     {:create_delayed_trigger,
      %{
        event: {:step_begins, :end_step},
        tracked_var: key,
        tracked_zone: :battlefield,
        body: %{effect: body}
      }}}
  end

  defp run(op) do
    assert :ok == Validator.validate_ability(%{kind: :spell, effect: op})
    assert {:ok, s, _} = VM.run(state(), op, @ctx)
    s
  end

  for key <- [:tokens, :"$moved_objects", :"$illegal_vars", :"$let_stack", nil] do
    test "token lifetime for event variable #{inspect(key)}" do
      s = run(delayed(unquote(key), {:tap, {:tracked, :all}}))
      assert [id] = Zones.ids(s, :battlefield)
      assert [%{tracked_object_ids: [^id]}] = s.delayed_triggers
    end
  end

  defp opportunity(owner, payer) do
    token = put_elem(@token, 1, owner)

    inner =
      {:let_objects, :victim, {:created_tokens, {:var, :cats}},
       {:seq, [{:sacrifice_by, payer, {:var, :victim}}, {:change_life, :gain, :each_opponent, 3}]}}

    op = {:let, :cats, token, {:may, :each_opponent, inner}}
    assert :ok == Validator.validate_ability(%{kind: :spell, effect: op})

    case VM.run(state(), op, @ctx) do
      {:ok, s, _} ->
        {:declined, Zones.count(s, :battlefield), s.players.b.life}

      {:awaiting_input, :b,
       %{continuation: {Preme.Effects.EachPlayer, :handle_answer, %{question: Preme.Effects.EachPlayer.May}}} =
         prompt, s, _} ->
        assert {:ok, result, _} = Preme.Engine.handle_action(s, :b, {:respond, prompt.id, true})
        {:accepted, Zones.count(result, :battlefield), result.players.b.life}
    end
  end

  test "control: opponent sacrifices own token and gains three" do
    assert opportunity(:each_opponent, :each_opponent) == {:accepted, 0, 23}
  end

  test "control: opponent cannot sacrifice controller's token" do
    assert opportunity(:controller, :each_opponent) == {:declined, 1, 20}
  end

  test "controller can sacrifice own token when opponent chooses the action" do
    assert opportunity(:controller, :controller) == {:accepted, 0, 23}
  end

  test "controller cannot sacrifice opponent's token to give opponent life" do
    assert opportunity(:each_opponent, :controller) == {:declined, 1, 20}
  end

  for key <- [:n, :__tracked__] do
    test "a bound integer #{inspect(key)} cannot authorize a tracked subject outside a delayed trigger" do
      op = {:let_int, unquote(key), 1, {:tap, {:tracked, :all}}}
      assert {:error, _} = Validator.validate_ability(%{kind: :spell, effect: op})
    end
  end
end
