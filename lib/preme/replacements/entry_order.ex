defmodule Preme.Replacements.EntryOrder do
  @moduledoc """
  Commutativity analysis for simultaneous enters-the-battlefield replacement
  candidates (CR 614.12, CR 616.1), used by `Preme.Replacements`.

  When multiple `:enter` replacement effects apply to the same entering
  permanent, `independent/2` checks whether some candidate's abstract
  read/write footprint commutes with every other candidate in the current
  round. If so, `Preme.Replacements` applies that candidate first and
  reevaluates the remaining effects without prompting the affected player.
  Any unrecognized read or write leaves the ordering decision with the
  affected player.
  """

  @doc """
  Returns the first candidate in `candidates` that commutes with every other
  candidate in the round, or `nil` when ordering must be left to the affected
  player (or fallback equivalence checks).

  `newly_enabled` is a 1-arity predicate receiving the list of counter kinds
  added by `candidates` and returning `true` if adding those counters causes a
  replacement effect not already in `candidates` (such as a counter multiplier)
  to become applicable. When multiple non-identical counter additions could
  wake up such an observer between them, those additions do not commute.
  """
  def independent(candidates, newly_enabled) do
    effects = Enum.map(candidates, &{&1, accesses(&1)})

    unless Enum.any?(effects, fn {_, writes} -> writes == :unknown end) do
      additions = for {_, fields} <- effects, {{:counter, kind}, :add} <- fields, do: kind
      # With identical literal additions (e.g., two sunburst abilities), the
      # choice of which one to apply first cannot change any reachable state.
      # A multiplier that becomes applicable afterward still gets its own round.
      identical =
        Enum.all?(
          candidates,
          &match?(%{modification: [{:counters, _, n}]} when is_integer(n), &1)
        ) and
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

  # A chosen creature type can become a subtype of the entrant (including a
  # copy). Rechecking a negated subtype filter such as non-Human can then
  # disable a replacement, so negated subtype patterns record a `:subtypes` read.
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

  # Two access sets conflict when one scales/halves counters and the other adds
  # counters, when both add counters while a third observer can wake up between
  # them, or when both touch the same field with non-idempotent writes.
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

  # `:riot` and `:unleash` contribute no direct write of their own; their
  # effects come from the `yes` and `no` branches inside `{:optional, ...}`.
  # Any unrecognized modification yields `:unknown` so the player decides.
  defp writes({:optional, cost, yes, no}), do: writes([cost | yes ++ no])

  defp writes(parts) when is_list(parts) do
    Enum.reduce_while(parts, [], fn part, fields ->
      case writes(part) do
        :unknown -> {:halt, :unknown}
        more -> {:cont, more ++ fields}
      end
    end)
  end

  defp writes(:tapped), do: [tapped: {:set, true}]
  defp writes({:choose, :creature_type}), do: [subtypes: :choose]
  defp writes({:choose, :color}), do: [{{:choice, :color}, :choose}]
  defp writes({:counters, k, {:bloodthirst, n}}) when is_integer(n), do: [{{:counter, k}, :add}]
  defp writes({:counters, k, n}) when is_integer(n), do: [{{:counter, k}, :add}]
  defp writes({:grant, :haste}), do: [haste: {:set, true}]
  defp writes(choice) when choice in [:riot, :unleash], do: []
  defp writes({:pay_life, _}), do: [life: :spend]
  defp writes({:reveal, _, _}), do: [hand: :reveal]
  defp writes({:return, _}), do: [battlefield: :consume]
  defp writes({:devour, _}), do: [{{:counter, "+1/+1"}, :add}, {:battlefield, :consume}]

  defp writes({:multiply_amount, _}), do: [counters: :scale]
  defp writes(:halve_floor), do: [counters: :halve]
  defp writes(_), do: :unknown
end
