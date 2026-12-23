defmodule Preme.Playtest.DeckBuilder do
  @moduledoc """
  Constructs playable 60-card 2- or 3-color decks from PREME's compiled card
  store (`:foundations` or `:vintage` pool) for automated playtesting.

  Decks target 36 spells (split between creatures and non-creatures by thematic
  cluster) and 24 lands (combining coverage-weighted nonbasic lands with
  pip-proportional basic lands). Sampling weights combine mana-curve preference,
  ability density, thematic stress-test cluster affinity (`clusters/0`), and
  inverse exposure counts from `Preme.Playtest.Coverage`.
  """

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.CardPool
  alias Preme.CardStore
  alias Preme.Deck.Pool

  @colors [:white, :blue, :black, :red, :green]
  @basic_land_names %{
    white: "Plains",
    blue: "Island",
    black: "Swamp",
    red: "Mountain",
    green: "Forest"
  }
  @color_to_mana %{
    white: :W,
    blue: :U,
    black: :B,
    red: :R,
    green: :G
  }

  @typedoc """
  Loaded deck-building context produced by `load_context/1`:

    * `:store` — compiled `Preme.CardStore` instance.
    * `:pool_name` — active card pool (`:foundations` or `:vintage`).
    * `:playable_cards` — sorted list of `Preme.CardDefinition` structs passing
      `Preme.Deck.Pool.playable_card?/1` and the pool filter.
    * `:basics` — map from color atom (`:white`, `:blue`, `:black`, `:red`,
      `:green`) to its basic land `%Preme.CardDefinition{}`.
  """
  @type context :: %{
          store: CardStore.t(),
          pool_name: :foundations | :vintage,
          playable_cards: [CardDefinition.t()],
          basics: %{required(atom()) => CardDefinition.t()}
        }

  @doc """
  Loads the compiled card store (reading from or caching to
  `_build/playtest_card_store_v1.etf`), filters playable cards for the chosen
  pool, and resolves the five basic land definitions.

  ## Options

    * `:root` — project root directory used to locate compiled card data and
      `_build` cache (defaults to `File.cwd!()`).
    * `:pool` — `:foundations` (default, restricted to the Foundations baseline
      pool via `Preme.CardPool.foundations_oracle_ids/1`) or `:vintage` (all
      playable compiled cards).
  """
  @spec load_context(keyword()) :: {:ok, context()} | {:error, term()}
  def load_context(opts \\ []) do
    root = Keyword.get(opts, :root, File.cwd!())
    pool_name = Keyword.get(opts, :pool, :foundations)

    with {:ok, store} <- load_or_cache_store(root),
         {:ok, allowed_ids} <- load_pool_ids(pool_name, root),
         {:ok, basics} <- fetch_basics(store) do
      playable =
        store.by_name
        |> Map.values()
        |> Enum.filter(fn defn ->
          Pool.playable_card?(defn) and
            (is_nil(allowed_ids) or MapSet.member?(allowed_ids, defn.oracle_id))
        end)
        |> Enum.sort_by(& &1.name)

      {:ok,
       %{
         store: store,
         pool_name: pool_name,
         playable_cards: playable,
         basics: basics
       }}
    end
  end

  # Cache the loaded CardStore on disk under `_build` to avoid reparsing the full
  # catalog on every playtest campaign invocation.
  defp load_or_cache_store(root) do
    cache_path = Path.join([root, "_build", "playtest_card_store_v1.etf"])

    if File.exists?(cache_path) do
      {:ok, cache_path |> File.read!() |> :erlang.binary_to_term()}
    else
      with {:ok, store} <- CardLoader.load_default(root) do
        File.mkdir_p!(Path.dirname(cache_path))
        File.write!(cache_path, :erlang.term_to_binary(store))
        {:ok, store}
      end
    end
  end

  defp load_pool_ids(:foundations, root), do: CardPool.foundations_oracle_ids(root: root)
  defp load_pool_ids(:vintage, _root), do: {:ok, nil}

  defp fetch_basics(store) do
    Enum.reduce_while(@basic_land_names, {:ok, %{}}, fn {color, name}, {:ok, acc} ->
      case CardStore.fetch_by_name(store, name) do
        {:ok, defn} -> {:cont, {:ok, Map.put(acc, color, defn)}}
        {:error, _} -> {:halt, {:error, {:missing_basic_land, name}}}
      end
    end)
  end

  @clusters [
    :layers_copy_control,
    :replacement_prevention,
    :stack_modal_altcost,
    :triggers_sac_gy,
    :combat_pw_keywords,
    :library_mana_weird,
    :stack_wars,
    :rare_prompts,
    :wild_mechanics,
    :nonbasic_lands_layers
  ]

  @doc """
  Returns the list of thematic stress-test cluster atoms supported by the
  `:cluster` option of `build_deck/3`.

  Each cluster boosts cards whose types, layouts, or text exercise a specific
  rules subsystem (layers/copy/control, replacement/prevention, modal and
  alternative costs, triggers/sacrifice/graveyard, combat/planeswalkers,
  library/mana choices, stack interaction, rare prompts, wild mechanics, and
  nonbasic lands).
  """
  @spec clusters() :: [atom()]
  def clusters, do: @clusters

  @doc """
  Builds a 60-card deck from an explicit `[{count, card_name}]` list using
  `ctx.store`.

  Unknown card names are skipped; lists shorter than 60 cards are padded with
  `ctx.basics[:blue]`, and lists longer than 60 are truncated to 60. Returns
  `{deck, meta, rng}` without advancing `rng`.
  """
  @spec build_deck_from_list(context(), [{pos_integer(), String.t()}], atom(), :rand.state()) ::
          {[CardDefinition.t()], map(), :rand.state()}
  def build_deck_from_list(ctx, card_list, label, rng) do
    deck =
      Enum.flat_map(card_list, fn {count, name} ->
        case CardStore.fetch_by_name(ctx.store, name) do
          {:ok, defn} -> List.duplicate(defn, count)
          _ -> []
        end
      end)

    deck =
      if length(deck) < 60 do
        deck ++ List.duplicate(Map.fetch!(ctx.basics, :blue), 60 - length(deck))
      else
        Enum.take(deck, 60)
      end

    spells = Enum.reject(deck, &(:land in &1.types))
    lands = Enum.filter(deck, &(:land in &1.types))

    meta = %{
      colors: [:white, :blue, :black, :red, :green],
      cluster: label,
      unique_nonlands: spells |> Enum.map(& &1.name) |> Enum.uniq() |> length(),
      creatures: Enum.count(spells, &(:creature in &1.types)),
      non_creatures: Enum.count(spells, &(:creature not in &1.types)),
      lands: length(lands),
      nonbasic_lands: Enum.count(lands, &(:basic not in &1.supertypes)),
      avg_mv: avg_mana_value(spells)
    }

    {deck, meta, rng}
  end

  @doc """
  Builds a 60-card 2- or 3-color deck (targeting 36 spells and 24 lands,
  including coverage-weighted nonbasic lands and pip-proportional basics).

  Returns `{deck, meta, next_rng}` where `meta` summarizes chosen colors,
  cluster, unique nonland count, creature/non-creature split, land counts, and
  average spell mana value.

  ## Options

    * `:coverage_counts` — `%{card_name => exposure}` map (such as from
      `Preme.Playtest.Coverage.weights_map/1`) used for `1 / (1 + seen)`
      inverse weighting.
    * `:cluster` — `:balanced` (default) or one of `clusters/0`.
    * `:colors` — explicit list of at least two valid color atoms
      (`:white`, `:blue`, `:black`, `:red`, `:green`); when omitted or invalid,
      colors are sampled randomly (allowing 3-color decks in `:vintage`).
  """
  @spec build_deck(context(), :rand.state(), keyword()) ::
          {[CardDefinition.t()], map(), :rand.state()}
  def build_deck(ctx, rng, opts \\ []) do
    coverage = Keyword.get(opts, :coverage_counts, %{})
    cluster = Keyword.get(opts, :cluster, :balanced)
    {chosen_colors, rng} = pick_colors(Keyword.get(opts, :colors), cluster, ctx.pool_name, rng)
    allowed_set = MapSet.new(chosen_colors)
    allowed_mana = MapSet.new(chosen_colors, &Map.fetch!(@color_to_mana, &1))

    eligible_spells =
      ctx.playable_cards
      |> Enum.filter(fn defn ->
        (:land not in defn.types or defn.layout == "modal_dfc") and
          defn.mana_value <= 15 and
          spell_fits_colors?(defn, allowed_set, allowed_mana)
      end)

    creatures = Enum.filter(eligible_spells, &(:creature in &1.types))
    non_creatures = Enum.reject(eligible_spells, &(:creature in &1.types))

    {creature_target, non_creature_target} =
      case cluster do
        :stack_modal_altcost -> {16, 20}
        :stack_wars -> {12, 24}
        :rare_prompts -> {14, 22}
        :wild_mechanics -> {17, 19}
        :nonbasic_lands_layers -> {18, 18}
        :replacement_prevention -> {18, 18}
        :layers_copy_control -> {18, 18}
        _ -> {22, 14}
      end

    {chosen_creatures, rng} = pick_spell_slots(creatures, creature_target, coverage, cluster, rng)

    {chosen_non_creatures, rng} =
      pick_spell_slots(non_creatures, non_creature_target, coverage, cluster, rng)

    spells =
      (chosen_creatures ++ chosen_non_creatures)
      |> pad_spells(eligible_spells, 36, cluster, rng)
      |> elem(0)

    {lands, rng} =
      build_lands(ctx, chosen_colors, spells, 60 - length(spells), coverage, cluster, rng)

    deck = spells ++ lands
    nonbasic_count = Enum.count(lands, &(:basic not in &1.supertypes))

    meta = %{
      colors: chosen_colors,
      cluster: cluster,
      unique_nonlands: spells |> Enum.map(& &1.name) |> Enum.uniq() |> length(),
      creatures: Enum.count(spells, &(:creature in &1.types)),
      non_creatures: Enum.count(spells, &(:creature not in &1.types)),
      lands: length(lands),
      nonbasic_lands: nonbasic_count,
      avg_mv: avg_mana_value(spells)
    }

    {deck, meta, rng}
  end

  defp pick_colors(colors, _cluster, _pool, rng) when is_list(colors) and length(colors) >= 2 do
    valid = colors |> Enum.filter(&(&1 in @colors)) |> Enum.uniq()
    if length(valid) >= 2, do: {valid, rng}, else: pick_colors(nil, :balanced, :vintage, rng)
  end

  defp pick_colors(_, cluster, pool_name, rng) do
    {shuffled, rng} = shuffle(@colors, rng)
    {u, rng} = :rand.uniform_s(rng)

    three_color? =
      pool_name == :vintage and
        (cluster in [:wild_mechanics, :rare_prompts] or u < 0.28)

    count = if three_color?, do: 3, else: 2
    {Enum.take(shuffled, count), rng}
  end

  # Zero-cost / no-mana-cost spells (such as modal DFCs, split/adventure faces,
  # or suspend-only cards) remain eligible if their color identity fits the deck.
  defp spell_fits_colors?(%CardDefinition{mana_cost: nil} = defn, allowed_colors, _allowed_mana) do
    txt = String.downcase(defn.oracle_text || "")

    (defn.layout in ["modal_dfc", "split", "adventure"] or String.contains?(txt, "suspend")) and
      Enum.all?(defn.colors, &MapSet.member?(allowed_colors, &1))
  end

  defp spell_fits_colors?(
         %CardDefinition{colors: colors, mana_cost: mc},
         allowed_colors,
         allowed_mana
       ) do
    Enum.all?(colors, &MapSet.member?(allowed_colors, &1)) and
      mana_cost_playable_with?(mc, allowed_mana)
  end

  defp mana_cost_playable_with?(mc, allowed_mana) when is_map(mc) do
    Enum.all?(mc, fn
      {:generic, _} -> true
      {:x, _} -> true
      {:C, _} -> true
      {sym, _} when sym in [:W, :U, :B, :R, :G] -> MapSet.member?(allowed_mana, sym)
      {:hybrid, pair} when is_list(pair) -> Enum.any?(pair, &MapSet.member?(allowed_mana, &1))
      _ -> true
    end)
  end

  defp mana_cost_playable_with?(_, _), do: false

  defp pick_spell_slots([], _target, _coverage, _cluster, rng), do: {[], rng}

  defp pick_spell_slots(pool, target_cards, coverage, cluster, rng) do
    # Precompute static weights once per deck rather than rescanning card text on every pick.
    scored =
      Enum.map(pool, fn c ->
        seen = Map.get(coverage, c.name, 0)
        txt = String.downcase(c.oracle_text || "")

        has_alt_cost? =
          String.contains?(txt, [
            "delve",
            "convoke",
            "affinity",
            "suspend",
            "foretell",
            "madness",
            "flashback",
            "cascade",
            "morph",
            "disguise",
            "less to cast"
          ])

        curve_w =
          cond do
            c.mana_value <= 3 -> 2.2
            c.mana_value == 4 -> 1.5
            c.mana_value == 5 -> 1.0
            c.mana_value == 6 -> 0.7
            has_alt_cost? -> 1.4
            true -> 0.35
          end

        ability_w = if c.abilities != [], do: 1.5, else: 0.5
        cluster_w = cluster_weight(c, cluster)
        cov_w = 1.0 / (1.0 + seen)
        {c, curve_w * ability_w * cluster_w * cov_w}
      end)

    do_pick_slots(scored, target_cards, %{}, [], rng)
  end

  defp do_pick_slots(_scored, target, _counts, acc, rng) when length(acc) >= target do
    {Enum.take(acc, target), rng}
  end

  defp do_pick_slots([], _target, _counts, acc, rng), do: {acc, rng}

  defp do_pick_slots(scored, target, counts, acc, rng) do
    available = Enum.filter(scored, fn {c, _w} -> Map.get(counts, c.name, 0) < 4 end)

    if available == [] do
      {acc, rng}
    else
      {card, rng} = sample_preweighted(available, rng)
      remaining = target - length(acc)
      current = Map.get(counts, card.name, 0)
      max_add = min(4 - current, remaining)
      {copies, rng} = pick_copy_count(card, max_add, rng)
      next_counts = Map.put(counts, card.name, current + copies)
      next_acc = List.duplicate(card, copies) ++ acc
      do_pick_slots(available, target, next_counts, next_acc, rng)
    end
  end

  # Sample 2-3 copies per pick (capped at 2 for legendaries, 4 total per card)
  # to keep decks cohesive while staying within the 4-of constructed limit.
  defp pick_copy_count(card, max_add, rng) do
    cap = if :legendary in card.supertypes, do: min(2, max_add), else: min(3, max_add)
    low = min(2, cap)

    if cap <= low do
      {cap, rng}
    else
      {r, rng} = :rand.uniform_s(cap - low + 1, rng)
      {low + r - 1, rng}
    end
  end

  defp sample_preweighted(weighted, rng) do
    total = Enum.reduce(weighted, 0.0, fn {_, w}, acc -> acc + w end)
    {u, rng} = :rand.uniform_s(rng)
    target = u * total

    chosen =
      Enum.reduce_while(weighted, 0.0, fn {c, w}, acc ->
        next = acc + w
        if next >= target, do: {:halt, c}, else: {:cont, next}
      end)

    chosen = if is_struct(chosen, CardDefinition), do: chosen, else: elem(hd(weighted), 0)
    {chosen, rng}
  end

  defp cluster_weight(_card, :balanced), do: 1.0

  defp cluster_weight(%CardDefinition{} = c, cluster) do
    txt = String.downcase(c.oracle_text || "")

    matched? =
      case cluster do
        :layers_copy_control ->
          "Aura" in c.subtypes or "Equipment" in c.subtypes or
            String.contains?(txt, [
              "copy",
              "gain control",
              "becomes a",
              "loses all abilities",
              "in addition to its other types",
              "base power",
              "get +",
              "gets +",
              "gets -"
            ])

        :replacement_prevention ->
          String.contains?(txt, [
            "instead",
            "prevent",
            "enters with",
            "enters tapped",
            "would die",
            "would be put",
            "twice that many"
          ])

        :stack_modal_altcost ->
          c.layout in ["adventure", "split", "modal_dfc"] or
            String.contains?(txt, [
              "kicker",
              "flashback",
              "buyback",
              "foretell",
              "madness",
              "morph",
              "disguise",
              "bestow",
              "convoke",
              "delve",
              "choose one",
              "choose two",
              "counter target",
              "copy target",
              "{x}"
            ])

        :triggers_sac_gy ->
          String.contains?(txt, [
            "whenever",
            "when ",
            "at the beginning",
            "sacrifice",
            "graveyard",
            "create a",
            "mill ",
            "surveil"
          ])

        :combat_pw_keywords ->
          :planeswalker in c.types or :battle in c.types or
            String.contains?(txt, [
              "first strike",
              "double strike",
              "deathtouch",
              "trample",
              "menace",
              "lifelink",
              "indestructible",
              "protection",
              "hexproof",
              "ward",
              "combat damage"
            ])

        :library_mana_weird ->
          String.contains?(txt, [
            "search your library",
            "scry",
            "top card of",
            "look at the top",
            "choose a creature type",
            "choose a card name",
            "choose a color",
            "add one mana",
            "add two mana",
            "{x}"
          ])

        :stack_wars ->
          (:instant in c.types or String.contains?(txt, "flash")) and
            String.contains?(txt, [
              "counter target",
              "copy target",
              "new targets",
              "change the target",
              "destroy target",
              "exile target",
              "return target",
              "deals ",
              "split second",
              "sacrifice",
              "prevent"
            ])

        :rare_prompts ->
          c.layout in ["adventure", "split", "modal_dfc"] or
            String.contains?(txt, [
              "two piles",
              "pile",
              "choose a card name",
              "name a card",
              "new targets",
              "change the target",
              "divided as you choose",
              "remove a ",
              "remove two",
              "remove three",
              "remove x",
              "as an additional cost",
              "choose a player",
              "choose an opponent",
              "each player chooses",
              "prevent the next",
              "play cards exiled",
              "cast it from exile",
              "from your graveyard",
              "flashback",
              "foretell",
              "madness",
              "morph",
              "disguise",
              "suspend",
              "attach"
            ])

        :wild_mechanics ->
          c.layout in ["adventure", "split", "modal_dfc"] or
            c.mana_value >= 7 or
            String.contains?(txt, [
              "storm",
              "cascade",
              "delve",
              "convoke",
              "suspend",
              "foretell",
              "morph",
              "disguise",
              "madness",
              "flashback",
              "buyback",
              "kicker",
              "split second",
              "copy target"
            ])

        :nonbasic_lands_layers ->
          "Aura" in c.subtypes or "Equipment" in c.subtypes or
            :planeswalker in c.types or
            String.contains?(txt, [
              "attach",
              "gain control",
              "becomes a",
              "copy",
              "land you control",
              "nonbasic land",
              "new targets",
              "change the target"
            ])

        _ ->
          false
      end

    if matched?, do: 12.0, else: 0.4
  end

  defp pad_spells(spells, _eligible, target, _cluster, rng) when length(spells) >= target do
    {Enum.take(spells, target), rng}
  end

  defp pad_spells(spells, eligible, target, cluster, rng) do
    counts = Enum.frequencies_by(spells, & &1.name)
    scored = Enum.map(eligible, &{&1, cluster_weight(&1, cluster)})
    do_pick_slots(scored, target, counts, spells, rng)
  end

  defp build_lands(ctx, colors, spells, land_count, coverage, cluster, rng) do
    allowed_mana = MapSet.new(colors, &Map.fetch!(@color_to_mana, &1))
    needs_c? = Enum.any?(spells, &(is_map(&1.mana_cost) and Map.has_key?(&1.mana_cost, :C)))

    nonbasic_target =
      cond do
        cluster == :nonbasic_lands_layers ->
          min(12, land_count - length(colors) * 3)

        cluster in [:wild_mechanics, :layers_copy_control, :library_mana_weird] ->
          min(9, land_count - length(colors) * 3)

        length(colors) >= 3 ->
          min(10, land_count - length(colors) * 3)

        ctx.pool_name == :vintage ->
          min(6, land_count - length(colors) * 4)

        true ->
          min(4, land_count - length(colors) * 4)
      end
      |> max(0)

    {nonbasics, rng} =
      pick_nonbasic_lands(
        ctx.playable_cards,
        allowed_mana,
        needs_c?,
        nonbasic_target,
        coverage,
        rng
      )

    basic_count = max(land_count - length(nonbasics), 0)
    basics = build_basic_lands(ctx, colors, spells, basic_count)
    {nonbasics ++ basics, rng}
  end

  defp pick_nonbasic_lands(_cards, _allowed_mana, _needs_c?, target, _coverage, rng)
       when target <= 0,
       do: {[], rng}

  defp pick_nonbasic_lands(cards, allowed_mana, needs_c?, target, coverage, rng) do
    scored =
      cards
      |> Enum.filter(
        &(:land in &1.types and :basic not in &1.supertypes and &1.layout == "normal")
      )
      |> Enum.flat_map(fn land ->
        case nonbasic_land_fit(land, allowed_mana, needs_c?) do
          fit_w when fit_w <= 0.0 ->
            []

          fit_w ->
            seen = Map.get(coverage, land.name, 0)
            [{land, fit_w / (1.0 + seen)}]
        end
      end)

    if scored == [] do
      {[], rng}
    else
      do_pick_slots(scored, target, %{}, [], rng)
    end
  end

  defp nonbasic_land_fit(%CardDefinition{} = land, allowed_mana, needs_c?) do
    txt = land.oracle_text || ""
    down = String.downcase(txt)

    mentioned_mana =
      [
        {:W, String.contains?(txt, "{W}") or "Plains" in land.subtypes},
        {:U, String.contains?(txt, "{U}") or "Island" in land.subtypes},
        {:B, String.contains?(txt, "{B}") or "Swamp" in land.subtypes},
        {:R, String.contains?(txt, "{R}") or "Mountain" in land.subtypes},
        {:G, String.contains?(txt, "{G}") or "Forest" in land.subtypes}
      ]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    produces_any? =
      String.contains?(down, ["mana of any color", "search your library for a basic land"])

    produces_c? = String.contains?(txt, "{C}")

    interesting? =
      String.contains?(down, [
        "becomes a",
        "creature",
        "cycling",
        "search your library",
        "pay 2 life",
        "return a land",
        "sacrifice",
        "counter"
      ])

    interest_boost = if interesting?, do: 2.0, else: 1.0

    cond do
      produces_any? ->
        3.5 * interest_boost

      mentioned_mana == [] and produces_c? ->
        if(needs_c?, do: 6.0, else: 1.8) * interest_boost

      mentioned_mana != [] and Enum.all?(mentioned_mana, &MapSet.member?(allowed_mana, &1)) ->
        if(length(mentioned_mana) >= 2, do: 5.0, else: 2.5) * interest_boost

      mentioned_mana != [] and Enum.any?(mentioned_mana, &MapSet.member?(allowed_mana, &1)) and
          length(mentioned_mana) >= 2 ->
        1.2 * interest_boost

      true ->
        0.0
    end
  end

  # Allocate basic land counts proportionally to colored mana pips across the
  # spell list, guaranteeing a small floor per color and adjusting rounding drift.
  defp build_basic_lands(ctx, colors, spells, basic_count) when basic_count > 0 do
    pips =
      Enum.map(colors, fn c ->
        mana_sym = Map.fetch!(@color_to_mana, c)

        p =
          Enum.reduce(spells, 1, fn card, acc ->
            mc = card.mana_cost || %{}
            acc + Map.get(mc, mana_sym, 0)
          end)

        {c, p}
      end)

    total_pips = max(Enum.sum(Enum.map(pips, &elem(&1, 1))), 1)
    min_each = min(3, div(basic_count, length(colors)))

    counts =
      pips
      |> Enum.map(fn {c, p} ->
        {c, max(min_each, round(basic_count * p / total_pips))}
      end)
      |> adjust_land_counts(basic_count)

    Enum.flat_map(counts, fn {c, n} ->
      List.duplicate(Map.fetch!(ctx.basics, c), n)
    end)
  end

  defp build_basic_lands(_ctx, _colors, _spells, _), do: []

  defp adjust_land_counts(counts, target) do
    sum = Enum.sum(Enum.map(counts, &elem(&1, 1)))
    diff = target - sum

    cond do
      diff == 0 ->
        counts

      diff > 0 ->
        [{c, n} | rest] = Enum.sort_by(counts, &(-elem(&1, 1)))
        [{c, n + diff} | rest]

      diff < 0 ->
        counts
        |> Enum.sort_by(&(-elem(&1, 1)))
        |> decrement_counts(-diff)
    end
  end

  defp decrement_counts(counts, 0), do: counts

  defp decrement_counts([{c, n} | rest], rem_diff) when n > 1 do
    take = min(n - 1, rem_diff)
    [{c, n - take} | decrement_counts(rest, rem_diff - take)]
  end

  defp decrement_counts([head | rest], rem_diff), do: [head | decrement_counts(rest, rem_diff)]
  defp decrement_counts([], _), do: []

  defp avg_mana_value([]), do: 0.0

  defp avg_mana_value(spells) do
    Float.round(Enum.sum(Enum.map(spells, & &1.mana_value)) / length(spells), 2)
  end

  defp shuffle(list, rng) do
    {keyed, rng} =
      Enum.map_reduce(list, rng, fn item, r ->
        {k, r2} = :rand.uniform_s(r)
        {{k, item}, r2}
      end)

    {keyed |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), rng}
  end
end
