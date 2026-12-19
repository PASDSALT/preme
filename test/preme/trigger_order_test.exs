defmodule Preme.Oracle.TriggerOrderTest do
  use ExUnit.Case, async: true

  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.TriggerOrder

  @labels %{"source" => 1, "a" => 2, "b" => 3}
  @first %{id: 11, source_entity_id: 1, line: 1, for_entity_id: 2}
  @second %{@first | id: 22, for_entity_id: 3}
  @a %{"trigger" => "source", "for" => "a"}
  @b %{"trigger" => "source", "for" => "b"}

  test "the full batch still makes an omitted event object ambiguous after the first match" do
    batch = [@first, @second]
    assert {:ok, [22, 11]} = TriggerOrder.translate_trigger_order(@labels, batch, [@a, @b])

    for missing <- ["source", %{"trigger" => "source", "line" => 1}] do
      assert {:fail, reason} = TriggerOrder.translate_trigger_order(@labels, batch, [@a, missing])
      assert reason =~ "specify `for`"
    end
  end

  test "a self-grant uses its grantor line while a bare label prefers the printed ability" do
    granted = Map.merge(@first, %{id: 33, from_entity_id: 1, from_line: 4})
    batch = [granted, @first]
    entry = %{"trigger" => "source", "from" => "source", "line" => 4}

    assert {:ok, [33, 11]} =
             TriggerOrder.translate_trigger_order(@labels, batch, ["source", entry])

    assert {:fail, _} =
             TriggerOrder.translate_trigger_order(@labels, batch, [%{entry | "line" => 1}])
  end

  test "an own delayed trigger wins the unqualified tie with a numbered ability" do
    delayed = %{@first | id: 44, line: nil}

    assert {:ok, [11, 44]} =
             TriggerOrder.translate_trigger_order(@labels, [@first, delayed], ["source", "source"])
  end

  test "inferred order respects event labels without consuming target entries" do
    pool = ChoicePool.new(%{"alice" => %{"trigger_targets" => [@b, @a]}})

    assert {:ok, [11, 22]} =
             TriggerOrder.order_from_trigger_targets([@first, @second], pool, :alice, @labels)

    assert {:ok, [@b, @a]} = ChoicePool.peek_legal(pool, :alice, "trigger_targets")

    assert false ==
             TriggerOrder.order_from_trigger_targets([@first, @second], pool, :bob, @labels)
  end

  test "inference cannot reuse the same trigger instance" do
    pool = ChoicePool.new(%{"alice" => %{"trigger_targets" => [@a, @a]}})

    assert {:fail, reason} =
             TriggerOrder.order_from_trigger_targets([@first, @second], pool, :alice, @labels)

    assert reason =~ "no pending trigger instance"
  end
end
