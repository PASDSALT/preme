defmodule Preme.Projection.Facts do
  @moduledoc """
  Derived public battlefield facts and prompt-reveal summaries attached to
  viewer projections by `Preme.Projection.View`.

  Provides three enrichment steps:

  - `permanent/3` augments each projected battlefield permanent with
    `:summoning_sick?`, `:repeatable_mana_colors`, and `:keyword_spec`.
  - `supply/1` aggregates per-controller `:mana_supply` counts across the
    projected `:battlefield` and stores them on each player entry.
  - `reveals/1` extracts hidden-zone cards (library cards and opponent hand
    cards) exposed by a projected prompt's `:options` into `:revealed_cards`.

  ## Mana-supply accounting

  - Counts distinct available sources per color, never units of mana produced.
  - Considers only repeatable battlefield mana abilities whose cost is strictly
    `[:tap]`; abilities requiring extra costs (mana, life, sacrifice) are
    ignored.
  - A five-color choice source also counts once under `:any`.
  - Tapped or summoning-sick sources (CR 302.6) are excluded from
    `:untapped_sources` and per-symbol totals.
  - These estimates do not check spending restrictions or prove payability.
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

  @doc """
  Enriches a projected battlefield permanent map (`base`) with derived public
  facts computed from live object `obj` and its `Preme.Characteristics`:

  - `:summoning_sick?` — whether the permanent is currently affected by
    summoning sickness (CR 302.6).
  - `:repeatable_mana_colors` — sorted, deduplicated mana symbols (`:W`, `:U`,
    `:B`, `:R`, `:G`, `:C`, plus `:any` for five-color choices) producible by
    tap-only battlefield mana abilities.
  - `:keyword_spec` — plain-data descriptions of `:protection` and list-form
    `:ward` keywords with compiled tuples converted to `%{op, args}` maps.

  Non-battlefield objects are returned unchanged.
  """
  def permanent(base, %{zone: :battlefield} = obj, chars) do
    colors = chars.abilities |> Enum.flat_map(&colors/1) |> Enum.uniq() |> Enum.sort()

    Map.merge(base, %{
      summoning_sick?: Characteristics.summoning_sick_for?(obj, chars),
      repeatable_mana_colors: colors,
      keyword_spec: Enum.flat_map(chars.keywords, &keyword/1)
    })
  end

  def permanent(base, _, _), do: base

  # Convert compiled predicate/cost tuples into plain `%{op, args}` maps so
  # viewer projections never contain raw engine tuples.
  defp keyword({:protection, pred, _}), do: keyword({:protection, pred})
  defp keyword({:protection, pred}), do: [%{kind: :protection, predicate: term(pred)}]
  defp keyword({:ward, costs}) when is_list(costs), do: [%{kind: :ward, costs: term(costs)}]
  defp keyword(_), do: []

  defp term(t) when is_tuple(t), do: %{op: elem(t, 0), args: term(tl(Tuple.to_list(t)))}
  defp term(l) when is_list(l), do: Enum.map(l, &term/1)
  defp term(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, term(v)} end)
  defp term(t), do: t

  # Only tap-only mana abilities that function on the battlefield qualify as
  # repeatable sources without additional resource costs.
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

  @doc """
  Aggregates per-controller `:mana_supply` counts from `view.battlefield` and
  attaches them to each player entry in `view.players`.

  Each `:mana_supply` map tracks `:total_lands`, `:untapped_lands`,
  `:untapped_sources`, per-symbol source counts (`:W`, `:U`, `:B`, `:R`, `:G`,
  `:C`), and `:any`.
  """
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

    # Untapped, non-summoning-sick permanents with repeatable tap mana abilities
    # contribute once to `:untapped_sources` and once to each producible symbol.
    if not obj.tapped? and not obj.summoning_sick? and obj.repeatable_mana_colors != [] do
      Enum.reduce([:untapped_sources | obj.repeatable_mana_colors], acc, &increment/2)
    else
      acc
    end
  end

  defp increment(key, map), do: Map.update!(map, key, &(&1 + 1))

  @doc """
  Attaches `:revealed_cards` to a projected prompt map by collecting unique
  hidden-zone cards (any `:library` card or opponent `:hand` card) exposed
  across the prompt's `:options` keys (`:candidates`, `:cards`, `:library`,
  `:face_up`, `:revealed_hand`, `:looked_hand`, `:hand`), deduplicated by
  `:object_id`.
  """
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
