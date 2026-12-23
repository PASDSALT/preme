defmodule Preme.Deck do
  @moduledoc """
  Constructed deck legality validator (CR 100.2a, CR 100.5, CR 101.1,
  CR 108.2a–b, CR 113.6n, CR 114.5, CR 201.2, CR 205.4c).

  Decks are validated as ordered lists of `{name, count}` or
  `%{card: name, count: count}` entries against a parameterized
  `%Preme.Deck.Pool{}` with no hardcoded card data.

  ## Scope and copy-limit invariants

    * Deck-legality scope is membership in the supplied `%Preme.Deck.Pool{}`:
      a traditional card the engine cannot compile or play yet is still in
      scope when present in the pool.
    * The four-copy cap is a default rather than a property of a card. Basic
      land cards have no copy limit (CR 100.2a, CR 205.4c); every other in-pool
      card states any override through its `deck_rules` (read from its text by
      `Preme.Templates.extract_deck_rules/3`, plus any `:deck_rule` abilities
      on hand-built definitions).
    * A card whose deck-construction copy-limit line cannot be read
      unambiguously (or names a different card) fails loudly under
      `:unreadable_deck_rule` rather than silently defaulting to four copies
      or unlimited.
    * `Preme.Engine.new_game/1` additionally requires every card to satisfy
      `Preme.Deck.Pool.playable_card?/1`, so a deck legal under `validate/2`
      may still be unplayable until all of its cards compile.
  """

  alias Preme.CardDefinition
  alias Preme.Deck.Pool

  @minimum_deck_size 60
  @max_copies 4
  @multiface_front_only_layouts ["adventure", "flip", "modal_dfc", "prepare", "transform"]

  @typedoc "Single deck-list entry as `{card_name, count}` or `%{card: card_name, count: count}`."
  @type entry ::
          {String.t(), pos_integer()}
          | %{required(:card) => String.t(), required(:count) => pos_integer()}

  @typedoc "Ordered list of deck entries; duplicate names are summed in first-seen order."
  @type deck_list :: [entry()]

  @typedoc "Category tag for a deck-legality violation."
  @type violation_reason ::
          :not_in_scope
          | :too_few_cards
          | :unreadable_deck_rule
          | :too_many_copies
          | :invalid_deck

  @typedoc """
  Structured deck-legality error returned in `{:error, [violation()]}`:

    * `{:not_in_scope, names}` — card names absent from the supplied pool
    * `{:too_few_cards, %{actual: count, minimum: min}}` — total cards below the constructed minimum
    * `{:unreadable_deck_rule, [{name, line, text}]}` — in-pool cards with unreadable or unrecognized copy-limit rules
    * `{:too_many_copies, [{name, actual, limit}]}` — in-pool cards exceeding their copy limit
    * `{:invalid_deck, reason}` — malformed deck list or entry structure
  """
  @type violation ::
          {:not_in_scope, [String.t()]}
          | {:too_few_cards, %{actual: non_neg_integer(), minimum: pos_integer()}}
          | {:unreadable_deck_rule, [{String.t(), pos_integer(), String.t()}]}
          | {:too_many_copies, [{String.t(), pos_integer(), pos_integer()}]}
          | {:invalid_deck, term()}

  @doc """
  Returns constructed play's minimum deck size of 60 cards (CR 100.2a).
  """
  @spec minimum_deck_size() :: pos_integer()
  def minimum_deck_size, do: @minimum_deck_size

  @doc """
  Returns constructed play's default maximum of four copies per English card name
  (CR 100.2a).
  """
  @spec max_copies() :: pos_integer()
  def max_copies, do: @max_copies

  @doc """
  Validates `deck_list` against `pool` under CR 100.2a constructed rules and any
  deck-construction copy-limit rules on in-pool cards.

  Returns `:ok` if the deck is legal, or `{:error, violations}` listing every
  broken rule (or a single `{:invalid_deck, reason}` when the input list or an
  entry has an invalid shape).
  """
  @spec validate(deck_list(), Pool.t()) :: :ok | {:error, [violation()]}
  def validate(deck_list, %Pool{} = pool) do
    case parse_entries(deck_list) do
      {:ok, normalized} ->
        check_normalized_deck(normalized, pool)

      {:error, reason} ->
        {:error, [{:invalid_deck, reason}]}
    end
  end

  @doc """
  Validates `deck_list` against `pool` and expands each entry in order into a
  flat list of `%Preme.CardDefinition{}` structs (one per copy) ready to pass
  to `Preme.Engine.new_game/1`.

  Returns `{:ok, definitions}` when legal, or `{:error, violations}` otherwise.
  """
  @spec expand(deck_list(), Pool.t()) :: {:ok, [CardDefinition.t()]} | {:error, [violation()]}
  def expand(deck_list, %Pool{} = pool) do
    with {:ok, normalized} <- normalize_or_error(deck_list),
         :ok <- check_normalized_deck(normalized, pool) do
      {:ok, expand_normalized(normalized, pool)}
    end
  end

  defp normalize_or_error(deck_list) do
    case parse_entries(deck_list) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, reason} -> {:error, [{:invalid_deck, reason}]}
    end
  end

  defp expand_normalized(normalized, pool) do
    Enum.flat_map(normalized, fn {name, count} ->
      {:ok, defn} = Pool.fetch(pool, name)
      List.duplicate(defn, count)
    end)
  end

  defp parse_entries(list) when is_list(list) do
    if List.improper?(list) do
      {:error, :improper_deck_list}
    else
      parse_entry_list(list, [])
    end
  end

  defp parse_entries(other), do: {:error, {:expected_list, other}}

  defp parse_entry_list([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_entry_list([entry | rest], acc) do
    case parse_entry(entry) do
      {:ok, pair} -> parse_entry_list(rest, [pair | acc])
      {:error, _} = err -> err
    end
  end

  defp parse_entry({name, count})
       when is_binary(name) and name != "" and is_integer(count) and count >= 1 do
    {:ok, {name, count}}
  end

  defp parse_entry(%{card: name, count: count} = entry)
       when map_size(entry) == 2 and is_binary(name) and name != "" and is_integer(count) and
              count >= 1 do
    {:ok, {name, count}}
  end

  defp parse_entry(other), do: {:error, {:invalid_deck_entry, other}}

  defp check_normalized_deck(normalized, pool) do
    {ordered_names, counts_by_name, total_cards} = aggregate_entries(normalized)
    {in_pool_defs, out_of_scope} = partition_scope(ordered_names, pool)
    {copy_limits, unreadable} = evaluate_deck_rules(ordered_names, in_pool_defs)
    too_many = collect_copy_violations(ordered_names, counts_by_name, copy_limits)

    violations =
      []
      |> maybe_add_scope_violation(out_of_scope)
      |> maybe_add_size_violation(total_cards)
      |> maybe_add_unreadable_violation(unreadable)
      |> maybe_add_copy_violation(too_many)

    case violations do
      [] -> :ok
      list -> {:error, list}
    end
  end

  defp aggregate_entries(normalized) do
    {rev_order, counts, total} =
      Enum.reduce(normalized, {[], %{}, 0}, fn {name, count}, {order, map, sum} ->
        next_order = if Map.has_key?(map, name), do: order, else: [name | order]
        next_map = Map.update(map, name, count, &(&1 + count))
        {next_order, next_map, sum + count}
      end)

    {Enum.reverse(rev_order), counts, total}
  end

  defp partition_scope(ordered_names, pool) do
    {defs_map, rev_missing} =
      Enum.reduce(ordered_names, {%{}, []}, fn name, {defs, missing} ->
        case Pool.fetch(pool, name) do
          {:ok, defn} -> {Map.put(defs, name, defn), missing}
          :error -> {defs, [name | missing]}
        end
      end)

    {defs_map, Enum.reverse(rev_missing)}
  end

  # CR 100.2a: The four-copy limit is a default, not a property of a card. Each in-pool card
  # present in the deck states its own copy limit through `deck_rules` (read from its text by
  # `Preme.Templates.extract_deck_rules/3`), basic land cards are unlimited, and a card whose
  # deck-construction line cannot be read (or states a rule naming none of its own outside-game
  # names) has an unknown limit and fails loudly under `:unreadable_deck_rule`.
  defp evaluate_deck_rules(ordered_names, in_pool_defs) do
    {limits, rev_unreadable} =
      Enum.reduce(ordered_names, {%{}, []}, fn name, {limits_acc, unreadable_acc} ->
        {limit, card_unreadable} = evaluate_card_deck_rules(name, in_pool_defs)
        {Map.put(limits_acc, name, limit), Enum.reverse(card_unreadable, unreadable_acc)}
      end)

    {limits, Enum.reverse(rev_unreadable)}
  end

  defp evaluate_card_deck_rules(name, in_pool_defs) do
    case Map.fetch(in_pool_defs, name) do
      {:ok, %CardDefinition{} = defn} ->
        {self_limits, unrecognized_rules} = classify_deck_rules(defn, name)

        card_unreadable =
          Enum.map(defn.unreadable_deck_rules, fn {line, text} -> {name, line, text} end) ++
            Enum.map(unrecognized_rules, fn rule ->
              {name, 1, "unrecognized deck rule #{inspect(rule)}"}
            end)

        limit = resolve_card_copy_limit(defn, self_limits, card_unreadable)
        {limit, card_unreadable}

      # A card with no definition in the pool is already reported under `:not_in_scope`;
      # the validator never invents a copy limit for a card it has not read.
      :error ->
        {:out_of_scope, []}
    end
  end

  # CR 101.1: a card's own copy limit overrides the default four, whether it is looser or stricter,
  # so the default is only the value for a card that states no limit of its own.
  defp resolve_card_copy_limit(_defn, _self_limits, [_ | _]), do: :unreadable

  defp resolve_card_copy_limit(%CardDefinition{supertypes: supertypes, types: types}, limits, []) do
    if basic_land?(supertypes, types) do
      :unlimited
    else
      case limits do
        [] -> {:max, @max_copies}
        [first | rest] -> Enum.reduce(rest, first, &merge_copy_limit/2)
      end
    end
  end

  # CR 100.2a / CR 113.6n: Only a rule naming one of this card's own outside-game names
  # changes this card's limit. Any extracted `:deck_rule` naming another card or carrying an
  # unrecognized shape is treated as unreadable rather than silently dropped to the default four.
  # `abilities` (and outside-game face abilities) are also read so hand-built `%CardDefinition{}`
  # structs keep working.
  defp classify_deck_rules(%CardDefinition{} = defn, name) do
    own_names = own_card_names(defn, name)

    {rev_limits, rev_unrecognized} =
      defn
      |> raw_deck_rules()
      |> Enum.reduce({[], []}, fn rule, {limits_acc, bad_acc} ->
        case classify_single_deck_rule(rule, own_names) do
          {:ok, limit} -> {[limit | limits_acc], bad_acc}
          :unreadable -> {limits_acc, [rule | bad_acc]}
        end
      end)

    {Enum.reverse(rev_limits), Enum.reverse(rev_unrecognized)}
  end

  defp raw_deck_rules(%CardDefinition{
         layout: layout,
         abilities: abilities,
         faces: faces,
         deck_rules: deck_rules
       }) do
    face_abilities = face_abilities_for_deck_rules(layout, faces)

    from_abilities =
      for %{kind: :deck_rule, rule: rule} <- abilities ++ face_abilities, do: rule

    deck_rules
    |> Enum.concat(from_abilities)
    |> Enum.uniq()
  end

  defp face_abilities_for_deck_rules("split", faces), do: Enum.flat_map(faces, & &1.abilities)

  defp face_abilities_for_deck_rules(layout, [front | _])
       when layout in @multiface_front_only_layouts,
       do: front.abilities

  defp face_abilities_for_deck_rules(_layout, _faces), do: []

  defp classify_single_deck_rule({:any_number_in_deck, target}, own_names)
       when is_binary(target) do
    if MapSet.member?(own_names, target), do: {:ok, :unlimited}, else: :unreadable
  end

  defp classify_single_deck_rule({:max_in_deck, target, limit}, own_names)
       when is_binary(target) and is_integer(limit) and limit >= 1 do
    if MapSet.member?(own_names, target), do: {:ok, {:max, limit}}, else: :unreadable
  end

  defp classify_single_deck_rule(_other, _own_names), do: :unreadable

  # CR 709.4a: A split card has both halves' names outside the game.
  # CR 710.2 / CR 712.6a / CR 716.4 / CR 721.4 / CR 723.4: Every other multi-face card has only
  # its front face's characteristics (including its name) outside the battlefield and stack.
  # `Pool` indexes multi-face cards under Scryfall's combined `"Front // Back"` name, so include
  # `name` alongside the outside-game face name(s).
  defp own_card_names(%CardDefinition{layout: "split", faces: [_ | _] = faces}, name) do
    face_names =
      faces
      |> Enum.map(& &1.name)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    MapSet.new([name | face_names])
  end

  defp own_card_names(%CardDefinition{layout: "split", name: defn_name}, name) do
    halves =
      defn_name
      |> String.split(" // ")
      |> Enum.reject(&(&1 == ""))

    MapSet.new([name | halves])
  end

  defp own_card_names(%CardDefinition{layout: layout, faces: [%{name: front} | _]}, name)
       when layout in @multiface_front_only_layouts and is_binary(front) and front != "" do
    MapSet.new([name, front])
  end

  defp own_card_names(%CardDefinition{layout: layout, name: defn_name}, name)
       when layout in @multiface_front_only_layouts do
    case String.split(defn_name, " // ", parts: 2) do
      [front | _] when front != "" -> MapSet.new([name, front])
      _ -> MapSet.new([name])
    end
  end

  defp own_card_names(%CardDefinition{}, name), do: MapSet.new([name])

  # A card may state several limits for itself: `:unlimited` dominates, and two finite
  # permissive limits combine to the more permissive one.
  defp merge_copy_limit(:unlimited, _current), do: :unlimited
  defp merge_copy_limit({:max, _limit}, :unlimited), do: :unlimited
  defp merge_copy_limit({:max, a}, {:max, b}), do: {:max, max(a, b)}

  defp basic_land?(supertypes, types), do: :basic in supertypes and :land in types

  defp collect_copy_violations(ordered_names, counts_by_name, copy_limits) do
    Enum.flat_map(ordered_names, fn name ->
      copy_violation_for_card(
        name,
        Map.fetch!(counts_by_name, name),
        Map.fetch!(copy_limits, name)
      )
    end)
  end

  defp copy_violation_for_card(_name, _count, :unreadable), do: []
  defp copy_violation_for_card(_name, _count, :out_of_scope), do: []
  defp copy_violation_for_card(_name, _count, :unlimited), do: []

  defp copy_violation_for_card(name, count, {:max, limit}) do
    if count > limit, do: [{name, count, limit}], else: []
  end

  defp maybe_add_scope_violation(acc, []), do: acc
  defp maybe_add_scope_violation(acc, missing), do: acc ++ [{:not_in_scope, missing}]

  defp maybe_add_size_violation(acc, total) when total >= @minimum_deck_size, do: acc

  defp maybe_add_size_violation(acc, total),
    do: acc ++ [{:too_few_cards, %{actual: total, minimum: @minimum_deck_size}}]

  defp maybe_add_unreadable_violation(acc, []), do: acc

  defp maybe_add_unreadable_violation(acc, unreadable),
    do: acc ++ [{:unreadable_deck_rule, unreadable}]

  defp maybe_add_copy_violation(acc, []), do: acc
  defp maybe_add_copy_violation(acc, too_many), do: acc ++ [{:too_many_copies, too_many}]
end
