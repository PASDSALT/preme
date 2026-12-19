defmodule Preme.Oracle.CardOrderTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Oracle.CardOrder
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.LiveLabels
  alias Preme.Oracle.Setup
  alias Preme.Projection

  defp paused(effect) do
    card = %CardDefinition{
      oracle_id: "fixture",
      name: "Fixture",
      layout: "normal",
      types: [:artifact],
      supported?: true,
      abilities: []
    }

    alice = %{"library" => [%{"a" => "Fixture"}, %{"b" => "Fixture"}], "filler" => 0}
    setup = %{"alice" => alice, "bob" => %{"filler" => 0}}
    {:ok, state, labels} = Setup.build(%{"setup" => setup}, CardStore.new([card]))

    {:awaiting_input, :alice, prompt, pending, _} =
      VM.run(state, effect, %{controller_id: :alice, source_object_id: nil})

    {%{state: pending, labels: labels, before: state}, prompt}
  end

  defp library(destination) do
    paused(
      {:look_top_and_pick, :controller, 2, :any,
       %{max: 0, reveal?: false, destination: :hand, rest_destination: destination}}
    )
  end

  test "a graveyard probe consumes only the owner's choices and leaves the live prompt resumable" do
    {ctx, prompt} = paused({:mill, :controller, 2})

    {:ok, original} =
      LiveLabels.translate_label_list(Projection.omniscient(ctx.before), ctx.labels, ["b", "a"])

    {:ok, [b, a]} =
      LiveLabels.translate_label_list(Projection.omniscient(ctx.state), ctx.labels, ["b", "a"])

    assert MapSet.disjoint?(MapSet.new(original), MapSet.new([b, a]))

    pool =
      ChoicePool.new(%{
        "alice" => %{"illegal" => %{"graveyard_order" => ["a"]}, "graveyard_order" => ["b", "a"]},
        "bob" => %{"graveyard_order" => ["unrelated"]}
      })

    assert {:ok, remaining, [^b, ^a]} = CardOrder.answer(ctx, :alice, prompt, pool)
    assert :none = ChoicePool.pop_illegal(remaining, :alice, "graveyard_order")
    assert :none = ChoicePool.pop_legal(remaining, :alice, "graveyard_order")
    assert {:ok, ["unrelated"], _} = ChoicePool.pop_legal(remaining, :bob, "graveyard_order")
    assert {:ok, settled, []} = Engine.handle_action(ctx.state, :alice, {:respond, [b, a]})
    assert [b, a] == Projection.omniscient(settled).players.alice.graveyard
  end

  test "a missing library answer retains consumption of a rejected illegal probe" do
    {ctx, prompt} = library(:top_any_order)
    pool = ChoicePool.new(%{"alice" => %{"illegal" => %{"library_order" => ["a"]}}})
    assert {:unanswered, checked} = CardOrder.answer(ctx, :alice, prompt, pool)
    assert :ok = ChoicePool.check_all_used(checked)

    assert {:ok, ^checked, cards} =
             CardOrder.answer(%{ctx | labels: %{}}, :alice, prompt, checked)

    assert cards == prompt.options.cards
  end

  test "top and bottom choices are consumed independently" do
    pool =
      ChoicePool.new(%{
        "alice" => %{"library_order" => %{"bottom" => ["a", "b"], "top" => ["b", "a"]}}
      })

    {ctx, top} = library(:top_any_order)
    [a, b] = top.options.cards
    assert {:ok, rest, [^b, ^a]} = CardOrder.answer(ctx, :alice, top, pool)
    assert {:unanswered, ^rest} = CardOrder.answer(ctx, :alice, top, rest)
    {ctx, bottom} = library(:bottom_any_order)
    assert {:ok, used, cards} = CardOrder.answer(ctx, :alice, bottom, rest)
    assert cards == bottom.options.cards
    assert :ok = ChoicePool.check_all_used(used)
  end

  test "malformed illegal graveyard order fails before a valid default can be used" do
    {ctx, prompt} = paused({:mill, :controller, 2})
    pool = ChoicePool.new(%{"alice" => %{"illegal" => %{"graveyard_order" => 7}}})

    assert {:fail, "invalid illegal graveyard_order choice for alice: 7"} =
             CardOrder.answer(ctx, :alice, prompt, pool)
  end
end
