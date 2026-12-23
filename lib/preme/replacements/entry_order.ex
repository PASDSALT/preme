defmodule Preme.Replacements.EntryOrder do
  @moduledoc """
  CR 614.12 and 616.1. Apply a commuting effect first, then reevaluate.
  Unknown reads or writes leave the decision with the affected player.
  """
  def independent(candidates, newly_enabled) do
    effects = Enum.map(candidates, &{&1, accesses(&1)})

    unless Enum.any?(effects, fn {_, writes} -> writes == :unknown end) do
      additions = for {_, fields} <- effects, {{:counter, kind}, :add} <- fields, do: kind
      # With identical literal additions (e.g. two Sunbursts), the
      # choice of which one to apply first cannot matter. A multiplier
      # that becomes applicable afterwards still gets its own round.
      identical =
        Enum.all?(candidates, &match?(%{modification: {:enters_with_counters, _, _}}, &1)) and
          length(Enum.uniq_by(candidates, & &1.modification)) == 1

      observer = not identical and length(additions) > 1 and newly_enabled.(additions)

      Enum.find_value(effects, fn {candidate, fields} ->
        independent =
          Enum.all?(effects, fn {other, writes} ->
            other.key == candidate.key or compatible?(fields, writes, observer)
          end)

        if independent, do: candidate
      end)
    end
  end

  # A chosen creature type can become a subtype of the entrant (including
  # a copy). Rechecking a filter such as non-Human can then disable it.
  defp accesses(c) do
    case writes(c.modification) do
      :unknown ->
        :unknown

      fields ->
        if excludes_subtype?(c.pattern), do: [{:subtypes, :read} | fields], else: fields
    end
  end

  defp excludes_subtype?({:not, filter}), do: reads_subtype?(filter)
  defp excludes_subtype?(tuple) when is_tuple(tuple), do: excludes_subtype?(Tuple.to_list(tuple))
  defp excludes_subtype?(list) when is_list(list), do: Enum.any?(list, &excludes_subtype?/1)
  defp excludes_subtype?(_), do: false

  defp reads_subtype?({:subtype, _}), do: true
  defp reads_subtype?(tuple) when is_tuple(tuple), do: reads_subtype?(Tuple.to_list(tuple))
  defp reads_subtype?(list) when is_list(list), do: Enum.any?(list, &reads_subtype?/1)
  defp reads_subtype?(_), do: false

  defp compatible?(a, b, observer) do
    Enum.all?(a, fn {field, op} ->
      Enum.all?(b, fn {other, action} ->
        cond do
          field == :counters and match?({:counter, _}, other) -> false
          other == :counters and match?({:counter, _}, field) -> false
          op == :add and action == :add -> not observer
          field != other -> true
          op == :read and action == :read -> true
          true -> op == action and match?({:set, _}, op)
        end
      end)
    end)
  end

  @tap {:tapped, {:set, true}}
  @plus {{:counter, "+1/+1"}, :add}
  defp writes(:enters_tapped), do: [@tap]
  defp writes({:choose, :creature_type}), do: [subtypes: :choose]
  defp writes({:choose, kind}), do: [{{:choice, kind}, :choose}]
  defp writes({:enters_tapped_and_choose, kind}), do: [@tap | writes({:choose, kind})]
  defp writes({:enters_with_counters, k, n}) when is_integer(n), do: [{{:counter, k}, :add}]

  defp writes({:enters_tapped_and_with_counters, k, n}) when is_integer(n),
    do: [@tap, {{:counter, k}, :add}]

  defp writes({:choose_and_enters_with_counters, kind, k, n}) when is_integer(n),
    do: [{{:counter, k}, :add} | writes({:choose, kind})]

  defp writes({:bloodthirst, _}), do: [@plus]
  defp writes(:riot_optional_counter), do: [@plus, {:haste, {:set, true}}]
  defp writes(:unleash_optional_counter), do: [@plus]
  defp writes({:optional_pay_life_or_tapped, _}), do: [@tap, {:life, :spend}]
  defp writes({:optional_reveal_from_hand_or_tapped, _, _}), do: [@tap, {:hand, :reveal}]
  defp writes({:devour, _}), do: [@plus, {:battlefield, :consume}]

  defp writes({:optional_return_permanent_for_counters, _, k, n}) when is_integer(n),
    do: [{{:counter, k}, :add}, {:battlefield, :consume}]

  defp writes({:multiply_amount, _}), do: [counters: :scale]
  defp writes(:halve_floor), do: [counters: :halve]
  defp writes(_), do: :unknown
end
