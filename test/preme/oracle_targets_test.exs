defmodule Preme.OracleTargetsTest do
  use ExUnit.Case, async: true

  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.NewTargets
  alias Preme.Oracle.TargetDivision
  alias Preme.Oracle.TargetRefs
  alias Preme.Oracle.TargetSlots
  alias Preme.Oracle.TriggerModes

  test "absent stack objects are distinguishable only when requested" do
    labels = %{"source" => 3}
    ref = %{"trigger" => "source"}
    view = %{stack: [], objects: %{}}
    assert {:fail, message} = TargetRefs.one(view, labels, ref)
    assert {:fail, ^message} = TargetRefs.list(view, labels, [ref])

    assert {:not_on_stack, ^message} =
             TargetRefs.list(view, labels, [ref], allow_missing_stack?: true)

    assert {:ok, [{:player, :bob}, {:player, :alice}]} =
             TargetRefs.list(view, labels, ["bob", "alice"])
  end

  test "division search keeps composition order and its 256 branch ceiling" do
    assert {:ok, [%{a: 1, b: 2}, %{a: 2, b: 1}]} = TargetDivision.enumerate([:a, :b], 3)
    assert {:ok, rows} = TargetDivision.enumerate([:a, :b], 257)
    assert length(rows) == 256
    assert :unsupported = TargetDivision.enumerate([:a, :b], 258)
    assert {:ok, []} = TargetDivision.enumerate([:a, :a], 2)
    assert :ambiguous = TargetDivision.single([:a, :b], 3)
  end

  test "queues retain repeated modes in printed order and skip targetless modes" do
    modes = [%{id: 1, targets: [:spec]}, %{id: 2, targets: []}, %{id: 3, targets: [:spec]}]
    assert {:ok, queues} = TargetSlots.mode_queues(modes, [3, 2, 1, 3], [["a"], [], ["b"], ["c"]])
    assert Enum.map(queues, & &1.targets) == [["b"], ["a"], ["c"]]

    assert {:error, {:targets_for_targetless_mode, _}} =
             TargetSlots.mode_queues(modes, [2], [["a"]])

    pool = ChoicePool.new(%{"alice" => %{"mode" => 1}})
    assert {:fail, _} = TriggerModes.pop(pool, :alice, %{modes: modes}, %{}, [])
  end

  test "a spell cast with a list of modes requires nested new targets" do
    ctx = %{cast_mode_orders: %{17 => [1, 2]}}
    prompt = %{options: %{copied_from_object_id: 17}}
    assert {:ok, :keep} = NewTargets.translate(ctx, %{}, prompt, "keep")
    assert {:fail, "flat new_targets " <> _} = NewTargets.translate(ctx, %{}, prompt, ["bob"])
  end
end
