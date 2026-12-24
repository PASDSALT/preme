defmodule Preme.OptionalPayerTest do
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
  defp opportunity(owner, payer, answer \\ true) do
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
       %{
         continuation:
           {Preme.Effects.EachPlayer, :handle_answer, %{question: Preme.Effects.EachPlayer.May}}
       } =
           prompt, s, _} ->
        assert {:ok, result, _} = Preme.Engine.handle_action(s, :b, {:respond, prompt.id, answer})

        {if(answer, do: :accepted, else: :refused), Zones.count(result, :battlefield),
         result.players.b.life}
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

  test "refusal leaves both the controller's token and opponent life intact" do
    assert opportunity(:controller, :controller, false) == {:refused, 1, 20}
  end

  test "binding the targeted chooser does not bypass a missing damage amount" do
    ctx = %{controller_id: :a, targets: %{p: [player: :b]}, illegal_targets: %{c: [object: 9]}}
    player = {:slot, :p}
    amount = {:object_stat, :power, {:slot, :c}}

    for damage <- [{:deal_damage, player, amount}, {:deal_damage_from, :self, player, amount}] do
      op = {:may, player, {:seq, [damage, {:change_life, :gain, player, 3}]}}
      assert {:ok, result, _} = VM.run(state(), op, ctx)
      assert result.players.b.life == 20
      assert is_nil(result.pending_prompt)

      assert {:awaiting_input, :b, _, _, _} =
               VM.run(state(), {:may, player, put_elem(damage, tuple_size(damage) - 1, 1)}, ctx)
    end
  end

  test "a required graveyard return inside a sequence needs an eligible card" do
    for min <- [0, 1] do
      move = {:choose_and_move, :controller, :your_graveyard, :card, :hand, %{min: min}}
      op = {:may, :controller, {:seq, [move, {:change_life, :gain, :controller, 3}]}}
      assert :ok = Validator.validate_effect(op)

      assert :unguarded = VM.effective_may_guard(:controller, move)
      guard = VM.effective_may_guard(:controller, elem(op, 2))
      assert match?({:guarded, _}, guard) == (min == 1)

      case min do
        0 ->
          assert {:awaiting_input, :a, _, _, _} = VM.run(state(), op, @ctx)

        1 ->
          assert {:ok, result, _} = VM.run(state(), op, @ctx)
          assert result.players.a.life == 20
      end
    end
  end
end
