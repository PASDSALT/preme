defmodule Preme.SlotReferenceTest do
  use ExUnit.Case, async: true
  alias Preme.TargetSpec

  test "nested filters preserve reference order and membership regardless of negation" do
    leaves =
      for id <- [:t1, :t2], tag <- [:attached_to_slot, :not_in_slot, :controller_slot] do
        filter = if tag == :controller_slot, do: {:controller, {:slot, id}}, else: {tag, id}
        {filter, [{tag, id}]}
      end

    leaves = [{:creature, []}, {{:controller, :you}, []} | leaves]

    for {a, x} <- leaves,
        {b, y} <- leaves,
        {c, z} <- leaves,
        op <- [:and, :or],
        ids <- [[], [:t1], [:t2], [:t1, :t2]] do
      other = if op == :and, do: :or, else: :and
      filter = {:not, {op, [a, {other, [{:not, b}, c]}]}}
      refs = x ++ y ++ z
      selected = Enum.filter(refs, fn {_, id} -> id in ids end)
      assert TargetSpec.references_slot?(filter) == (refs != [])
      assert TargetSpec.references_slot?(filter, MapSet.new(ids)) == (selected != [])

      assert TargetSpec.find_reference(filter, fn tag, id -> if id in ids, do: {tag, id} end) ==
               List.first(selected)
    end
  end
end
