defmodule Preme.Projection.Facts do
  @moduledoc """
  Public battlefield facts. Count distinct available sources per color,
  never units of mana. A five-color choice also counts once in :any.
  These estimates do not check spending restrictions or prove payability.
  """
  @mana_types Preme.ManaTypes.types()
  alias Preme.Characteristics
  @colors Preme.ManaTypes.colored_symbols()
  @zero %{
    total_lands: 0,
    untapped_lands: 0,
    untapped_sources: 0,
    W: 0,
    U: 0,
    B: 0,
    R: 0,
    G: 0,
    C: 0,
    any: 0
  }

  def permanent(base, %{zone: :battlefield} = obj, chars) do
    colors = chars.abilities |> Enum.flat_map(&colors/1) |> Enum.uniq() |> Enum.sort()

    Map.merge(base, %{
      summoning_sick?: Characteristics.summoning_sick_for?(obj, chars),
      repeatable_mana_colors: colors,
      keyword_spec: Enum.flat_map(chars.keywords, &keyword/1)
    })
  end

  def permanent(base, _, _), do: base

  # The public projection contains plain data, never compiled predicates.
  defp keyword({:protection, pred, _}), do: keyword({:protection, pred})
  defp keyword({:protection, pred}), do: [%{kind: :protection, predicate: term(pred)}]
  defp keyword({:ward, costs}) when is_list(costs), do: [%{kind: :ward, costs: term(costs)}]
  defp keyword(_), do: []

  defp term(t) when is_tuple(t), do: %{op: elem(t, 0), args: term(tl(Tuple.to_list(t)))}
  defp term(l) when is_list(l), do: Enum.map(l, &term/1)
  defp term(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, term(v)} end)
  defp term(t), do: t

  defp colors(%{cost: [:tap], effect: effect} = ability) do
    if Characteristics.mana_ability?(ability) and
         Characteristics.functions_in_zone?(ability, :battlefield), do: mana(effect), else: []
  end

  defp colors(_), do: []

  defp mana({op, spec, _, _}) when op in [:add_mana, :add_mana_choice, :add_mana_tracked],
    do: mana({op, spec})

  defp mana({op, spec, _}) when op in [:add_mana, :add_mana_choice], do: mana({op, spec})

  defp mana({:add_mana_choice, list}) when is_list(list) do
    if @colors -- list == [], do: [:any | list], else: list
  end

  defp mana({op, map}) when op in [:add_mana, :add_mana_tracked] and is_map(map),
    do: Map.keys(map)

  defp mana({:add_mana, c}) when c in @mana_types, do: [c]
  defp mana({:seq, ops}), do: Enum.flat_map(ops, &mana/1)
  defp mana(_), do: []

  def supply(%{players: players, battlefield: battlefield} = view) do
    groups = Enum.group_by(battlefield, & &1.controller_id)

    %{
      view
      | players:
          Map.new(players, fn {pid, p} ->
            {pid,
             Map.put(p, :mana_supply, Enum.reduce(Map.get(groups, pid, []), @zero, &count/2))}
          end)
    }
  end

  defp count(obj, acc) do
    land = :land in obj.types
    acc = if land, do: increment(:total_lands, acc), else: acc
    acc = if land and not obj.tapped?, do: increment(:untapped_lands, acc), else: acc

    if not obj.tapped? and not obj.summoning_sick? and obj.repeatable_mana_colors != [] do
      Enum.reduce([:untapped_sources | obj.repeatable_mana_colors], acc, &increment/2)
    else
      acc
    end
  end

  defp increment(key, map), do: Map.update!(map, key, &(&1 + 1))

  def reveals(%{options: opts, player_id: pid} = prompt) do
    cards =
      opts
      |> Map.take([:candidates, :cards, :library, :face_up, :revealed_hand, :looked_hand, :hand])
      |> Map.values()
      |> Enum.flat_map(&List.wrap/1)
      |> Enum.filter(fn
        %{zone: :library} -> true
        %{zone: :hand, owner_id: owner} -> owner != pid
        _ -> false
      end)
      |> Enum.uniq_by(& &1.object_id)

    Map.put(prompt, :revealed_cards, cards)
  end
end
