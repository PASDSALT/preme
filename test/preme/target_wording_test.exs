defmodule Preme.TargetWordingTest do
  use ExUnit.Case, async: true
  alias Preme.{RulesText, TargetSpec, TestCardStore}

  test "all supported target descriptions have wording" do
    cards = TestCardStore.default!().by_name |> Map.values() |> Enum.uniq_by(& &1.oracle_id)

    targets =
      for card <- cards, card.supported?, spec <- collect(card.abilities), do: {card.name, spec}

    count = length(targets)
    assert count > 5000

    for {name, spec} <- targets, viewer <- [:alice, :bob, :spectator] do
      ctx = %{viewer_id: viewer, controller_id: :alice, x: 1}

      assert {:ok, %{description: text}} = RulesText.format_target_spec(spec, {1, 1}, ctx),
             "add wording for #{name} #{inspect(spec)} in rules_text.ex (#{count} targets)"

      assert is_binary(text) and text != ""
    end
  end

  defp collect(%TargetSpec{} = spec), do: [spec]
  defp collect(map) when is_map(map), do: collect(Map.values(map))
  defp collect(tuple) when is_tuple(tuple), do: collect(Tuple.to_list(tuple))
  defp collect(list) when is_list(list), do: Enum.flat_map(list, &collect/1)
  defp collect(_), do: []
end
