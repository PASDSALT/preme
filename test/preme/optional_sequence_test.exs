defmodule Preme.OptionalSequenceTest do
  use ExUnit.Case, async: true

  alias Preme.Effects.VM
  alias Preme.Oracle.Setup
  alias Preme.Projection
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()

    setup = %{
      "alice" => %{"battlefield" => ["Manabond"], "hand" => ["Forest", "Bear Cub"]},
      "bob" => %{}
    }

    {:ok, state, _} = Setup.build(%{"setup" => setup}, store)
    [id] = state.zones.battlefield
    %{state: state, id: id}
  end

  defp describe_effect(%{state: state, id: id}, effect) do
    {:awaiting_input, :alice, pr, pending, _} =
      VM.run(state, effect, %{controller_id: :alice, source_object_id: id})

    assert pr.kind == :confirm_may
    view = Projection.for_player(pending, :alice)
    assert %{description: description} = view.pending_prompt.options
    refute Map.has_key?(view.pending_prompt.options, :action_steps)
    {pr.options.action, description}
  end

  test "the whole hand sequence includes what moves and what gets discarded", ctx do
    [ability] = ctx.state.objects[ctx.id].base.abilities
    assert {:reveal_hand, description} = describe_effect(ctx, ability.effect)

    assert description =~
             ~r/reveal your hand.*all land.*from your hand.*battlefield.*discard your hand/
  end

  test "nested sequences describe every step in order", ctx do
    effect =
      {:seq,
       [
         {:change_life, :gain, :controller, 1},
         {:seq, [{:draw_cards, :controller, 1}, {:change_life, :lose, :controller, 1}]}
       ]}

    assert {:gain_life, "gain life, then draw cards, then lose life"} =
             describe_effect(ctx, {:may, :controller, effect})
  end

  test "bindings around a sequence retain the original decision and order", ctx do
    effect =
      {:let_int, :n, 2,
       {:seq, [{:draw_cards, :controller, {:var_int, :n}}, {:discard_cards, :controller, 1}]}}

    assert {:draw_cards, "draw cards, then discard cards"} =
             describe_effect(ctx, {:may, :controller, effect})
  end

  test "single actions and singleton sequences keep the same label", ctx do
    op = {:change_life, :gain, :controller, 1}

    for effect <- [op, {:seq, [op]}] do
      assert {:gain_life, "gain life"} = describe_effect(ctx, {:may, :controller, effect})
    end
  end
end
