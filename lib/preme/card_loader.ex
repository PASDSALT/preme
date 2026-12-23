defmodule Preme.CardLoader do
  @moduledoc """
  Loads Scryfall bulk Oracle card files (`data/scryfall/oracle-cards-*.jsonl.gz`
  or uncompressed `.jsonl`) at run time into `%Preme.CardStore{}` with no
  hardcoded card data.

  Card-record parsing is non-raising across valid Scryfall JSON records and
  never mints atoms at run time: `supertypes`, `types`, and `colors` use fixed
  compile-time lookup maps, while `subtypes` remain strings.

  ## Compilation pipeline

    * Supported single-face layouts (`"normal"`, `"token"`, `"emblem"`) and
      multi-face layouts (`"adventure"`, `"modal_dfc"`, `"split"`) are compiled
      against `Preme.Templates`. Scryfall records for Omen (CR 721) and Room
      (CR 709.5) cards share the `"adventure"` and `"split"` layouts and are
      explicitly rejected as unsupported.
    * Station cards (CR 722.1–722.4, CR 702.184a) relocate printed power and
      toughness into `station_pt` and fold each `N+` striation into a single
      charge-counter-gated `:static` ability.
    * Compiled faces are checked for dynamic `*`/`1+*` power/toughness CDA
      coverage (CR 208.2a), `:sacrificed_cost_object` spell cost coverage
      (CR 118.8, CR 608.2h), and spell target budgets (`Preme.IR.Validator`).
    * Even when compilation fails, printed types/supertypes/subtypes and
      deck-construction copy-limit rules (CR 100.2a) are recovered from the raw
      record so `Preme.Deck` can judge legality across the full card pool.
  """

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.IR.Validator
  alias Preme.ManaCost
  alias Preme.Templates
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Normalizer

  @single_layouts ["normal", "token", "emblem"]
  @multi_layouts ["adventure", "modal_dfc", "split"]

  # Shared with `Preme.Templates.PoolCoverage` to decide whether a Scryfall layout is compiled.
  @doc false
  def supported_layout?(layout), do: layout in @single_layouts or layout in @multi_layouts

  @supertypes %{
    "Basic" => :basic,
    "Legendary" => :legendary,
    "Snow" => :snow,
    "World" => :world,
    "Ongoing" => :ongoing
  }

  @card_types %{
    "Artifact" => :artifact,
    "Battle" => :battle,
    "Conspiracy" => :conspiracy,
    "Creature" => :creature,
    "Dungeon" => :dungeon,
    "Enchantment" => :enchantment,
    "Instant" => :instant,
    "Kindred" => :kindred,
    "Tribal" => :kindred,
    "Land" => :land,
    "Phenomenon" => :phenomenon,
    "Plane" => :plane,
    "Planeswalker" => :planeswalker,
    "Scheme" => :scheme,
    "Sorcery" => :sorcery,
    "Vanguard" => :vanguard
  }

  @color_map %{
    "W" => :white,
    "U" => :blue,
    "B" => :black,
    "R" => :red,
    "G" => :green
  }

  @color_order Preme.ManaTypes.colors()

  @doc """
  Finds and loads the latest Scryfall `oracle-cards-*.jsonl.gz` snapshot under
  `root` (defaults to `File.cwd!/0`), compiling card, token, and emblem
  abilities against `<root>/templates`.

  Returns `{:ok, %Preme.CardStore{}}`, `{:error, {:scryfall_file_not_found, pattern}}`,
  or any template-loading error.
  """
  @spec load_default(Path.t()) :: {:ok, CardStore.t()} | {:error, term()}
  def load_default(root \\ File.cwd!()) do
    pattern = Path.join([root, "data", "scryfall", "oracle-cards-*.jsonl.gz"])

    with {:ok, library} <- Templates.load(Templates.default_dir(root)) do
      case pattern |> Path.wildcard() |> Enum.sort() |> List.last() do
        nil -> {:error, {:scryfall_file_not_found, pattern}}
        path -> load_file(path, library)
      end
    end
  end

  @doc """
  Streams a `.jsonl` or `.jsonl.gz` Scryfall bulk file into `%Preme.CardStore{}`.

  When `library` is `nil`, loads the default template library via
  `Preme.Templates.load/0`. Returns `{:ok, store}`,
  `{:error, {:file_not_found, path}}`, or a template-loading error.
  """
  @spec load_file(Path.t(), Library.t() | nil) :: {:ok, CardStore.t()} | {:error, term()}
  def load_file(path, library \\ nil) when is_binary(path) do
    with {:ok, lib} <- resolve_library(library) do
      if File.exists?(path) do
        {:ok, stream_jsonl_file(path, lib)}
      else
        {:error, {:file_not_found, path}}
      end
    end
  end

  defp stream_jsonl_file(path, lib) do
    modes = if String.ends_with?(path, ".gz"), do: [:compressed], else: []

    path
    |> File.stream!(:line, modes)
    |> Enum.reduce(%CardStore{}, &ingest_jsonl_line(&1, &2, lib))
  end

  defp ingest_jsonl_line(line, acc, lib) do
    case parse_jsonl_line_with_priority(line, lib) do
      nil ->
        acc

      {card_def, valid_names, valid_ids, low_priority?} ->
        acc
        |> CardStore.put(card_def, low_priority?: low_priority?)
        |> CardStore.put_valid_card_names(valid_names)
        |> CardStore.put_valid_oracle_ids(valid_ids)
    end
  end

  # Decodes one JSONL line into `{card_def, valid_card_names}`, or `nil` for blank lines.
  @doc false
  @spec parse_jsonl_line(String.t(), Library.t()) :: {CardDefinition.t(), [String.t()]} | nil
  def parse_jsonl_line(line, %Library{} = lib) when is_binary(line) do
    case parse_jsonl_line_with_priority(line, lib) do
      nil -> nil
      {card_def, valid_names, _ids, _low?} -> {card_def, valid_names}
    end
  end

  # Decodes one JSONL line into `{card_def, valid_card_names, valid_oracle_ids, low_priority?}`,
  # or `nil` for blank lines. Shared by streaming ingestion and test loaders.
  @doc false
  @spec parse_jsonl_line_with_priority(String.t(), Library.t()) ::
          {CardDefinition.t(), [String.t()], [String.t()], boolean()} | nil
  def parse_jsonl_line_with_priority(line, %Library{} = lib) when is_binary(line) do
    case String.trim(line) do
      "" ->
        nil

      trimmed ->
        raw = JSON.decode!(trimmed)
        low_priority? = low_priority_scryfall_record?(raw)

        {parse_card(raw, lib), extract_valid_card_names(raw), extract_valid_oracle_ids(raw),
         low_priority?}
    end
  end

  # Non-Vintage-legal `"funny"` and `"memorabilia"` printings take lower priority in
  # `CardStore.by_name` so they never displace regular cards of the same name.
  defp low_priority_scryfall_record?(raw) when is_map(raw) do
    set_type = Map.get(raw, "set_type")
    vintage = get_in(raw, ["legalities", "vintage"])
    set_type in ["funny", "memorabilia"] and vintage not in ["legal", "restricted"]
  end

  @doc """
  Converts a decoded Scryfall JSON map into a `%Preme.CardDefinition{}`.

  Pass a preloaded `%Preme.Templates.Loader.Library{}` when parsing multiple
  cards; omitting `library` (or passing `nil`) calls `Preme.Templates.load!/0`
  on each invocation. Always recovers printed types/supertypes/subtypes and
  extracts CR 100.2a `deck_rules` even when ability compilation fails.
  """
  @spec parse_card(map(), Library.t() | nil) :: CardDefinition.t()
  def parse_card(raw, library \\ nil) when is_map(raw) do
    lib = ensure_library(library)
    base = build_base_card_definition(raw)

    defn =
      if base.layout in @multi_layouts do
        parse_multiface_card(raw, base, lib)
      else
        parse_single_face_card(raw, base, lib)
      end

    defn
    |> maybe_populate_printed_types(raw)
    |> attach_deck_information(raw, lib)
  end

  # --- Printed characteristics and deck-construction rules of uncompiled cards ---
  #
  # A card the engine cannot compile yet is still a Magic card with printed characteristics and
  # printed deck-construction text (CR 100.2a). `Preme.Deck.Pool.eligible_card?/1` reads those
  # from the definition, so both are recovered from the raw record whenever compilation failed;
  # `supported?`, `unsupported_reason`, and `abilities` are never touched here.

  defp maybe_populate_printed_types(%CardDefinition{types: [_ | _]} = defn, _raw), do: defn

  defp maybe_populate_printed_types(defn, raw) do
    case parse_printed_characteristics(raw, defn.layout) do
      {:ok, supertypes, types, subtypes} when types != [] ->
        %{defn | supertypes: supertypes, types: types, subtypes: subtypes}

      _ ->
        defn
    end
  end

  # CR 205.2a with CR 709.4c (a split card's outside-game characteristics are both halves) and
  # CR 712.6a (any other double-faced card has only its front face's characteristics outside the
  # battlefield and stack; likewise CR 710.2 flip, CR 716.4 adventurer, CR 721.4 omen, CR 723.4
  # preparation).
  defp parse_printed_characteristics(raw, layout) do
    case printed_type_lines(raw, layout) do
      [] ->
        {:ok, [], [], []}

      type_lines ->
        Enum.reduce_while(type_lines, {:ok, [], [], []}, &union_characteristics(&1, &2, layout))
    end
  end

  defp union_characteristics(type_line, {:ok, supertypes, types, subtypes}, layout) do
    case parse_type_line(type_line, layout) do
      {:ok, supertypes2, types2, subtypes2} ->
        {:cont,
         {:ok, Enum.uniq(supertypes ++ supertypes2), Enum.uniq(types ++ types2),
          Enum.uniq(subtypes ++ subtypes2)}}

      {:unsupported, _} = err ->
        {:halt, err}
    end
  end

  defp printed_type_lines(%{"card_faces" => faces}, layout) when is_list(faces) and faces != [] do
    faces
    |> Enum.filter(&is_map/1)
    |> then(&if(layout == "split", do: &1, else: Enum.take(&1, 1)))
    |> Enum.flat_map(&front_type_segment/1)
  end

  defp printed_type_lines(raw, _layout) do
    case Map.get(raw, "type_line") do
      tl when is_binary(tl) and tl != "" -> [front_segment(tl)]
      _ -> []
    end
  end

  defp front_type_segment(face) when is_map(face) do
    case Map.get(face, "type_line") do
      tl when is_binary(tl) and tl != "" -> [front_segment(tl)]
      _ -> []
    end
  end

  # A multi-face record's top-level `type_line` joins its faces with " // ".
  defp front_segment(type_line), do: type_line |> String.split(" // ", parts: 2) |> List.first()

  # CR 100.2a: A card's copy-limit text is read through the template library whether or not the
  # card's other lines compile, so a pool card whose other abilities do not compile yet (and so
  # carries `abilities: []`) still states its own deck-construction limit.
  defp attach_deck_information(defn, raw, lib) do
    {rules, unreadable} =
      Enum.reduce(deck_rule_scopes(raw, defn.layout), {[], []}, fn {name, text, offset}, acc ->
        info = %{
          name: name,
          supertypes: defn.supertypes,
          types: defn.types,
          subtypes: defn.subtypes
        }

        {scan_rules, scan_unreadable} = Templates.extract_deck_rules(text, info, lib)
        shifted = Enum.map(scan_unreadable, fn {line, t} -> {line + offset, t} end)
        merge_deck_results(acc, {scan_rules, shifted})
      end)

    unreadable = Enum.uniq_by(unreadable, &elem(&1, 0)) |> Enum.sort_by(&elem(&1, 0))

    %{defn | deck_rules: Enum.uniq(rules), unreadable_deck_rules: unreadable}
  end

  defp merge_deck_results({rules, unreadable}, {more_rules, more_unreadable}) do
    {rules ++ more_rules, unreadable ++ more_unreadable}
  end

  defp deck_rule_scopes(raw, layout) do
    case Map.get(raw, "card_faces") do
      faces when is_list(faces) and faces != [] ->
        faces
        |> Enum.filter(&is_map/1)
        |> then(&if(layout == "split", do: &1, else: Enum.take(&1, 1)))
        |> face_deck_rule_scopes(0)

      _ ->
        [{Map.get(raw, "name") || "", Map.get(raw, "oracle_text") || "", 0}]
    end
  end

  defp face_deck_rule_scopes([], _offset), do: []

  defp face_deck_rule_scopes([face | rest], offset) do
    text = Map.get(face, "oracle_text") || ""
    line_count = text |> String.split(~r/\r?\n/, trim: true) |> length()

    [
      {Map.get(face, "name") || "", text, offset}
      | face_deck_rule_scopes(rest, offset + line_count)
    ]
  end

  defp parse_single_face_card(raw, base, lib) do
    with :ok <- check_layout(base.layout),
         :ok <- check_static_stats(base),
         {:ok, mana_cost, mana_value} <-
           parse_mana_cost(Map.get(raw, "mana_cost"), Map.get(raw, "cmc")),
         {:ok, supertypes, types, subtypes} <-
           parse_type_line(Map.get(raw, "type_line") || "", base.layout) do
      populated = %{
        base
        | name: normalize_token_name(base.layout, base.name, subtypes),
          mana_cost: mana_cost,
          mana_value: mana_value,
          supertypes: supertypes,
          types: types,
          subtypes: subtypes
      }

      # Pass raw_name (Scryfall's printed name) and types/subtypes for self-reference normalization.
      compile_info = %{name: base.name, supertypes: supertypes, types: types, subtypes: subtypes}
      compile_card_abilities(populated, compile_info, lib)
    else
      {:unsupported, reason} ->
        %{base | supported?: false, unsupported_reason: reason}
    end
  end

  # Shared with `Preme.Templates.PoolCoverage` to classify a raw Scryfall record's face layout.
  @doc false
  def face_input(%{"layout" => layout} = raw) when layout in @multi_layouts do
    case Map.get(raw, "card_faces") do
      [first, second] when is_map(first) and is_map(second) -> {:multi, [first, second]}
      _ -> :invalid
    end
  end

  def face_input(%{"layout" => layout}) when layout in @single_layouts, do: :single
  def face_input(_), do: :unsupported

  defp parse_multiface_card(raw, base, lib) do
    case face_input(raw) do
      {:multi, [raw_f1, raw_f2]} ->
        with {:ok, f1} <- parse_card_face(raw_f1, base.layout, 0, lib),
             {:ok, f2} <- parse_card_face(raw_f2, base.layout, f1.raw_line_count, lib),
             :ok <- check_faces(base.layout, [f1, f2]) do
          all_oracle_text =
            [f1.oracle_text, f2.oracle_text]
            |> Enum.flat_map(&String.split(&1, ~r/\r?\n/, trim: true))
            |> Enum.join("\n")

          %{
            base
            | mana_cost: f1.mana_cost,
              mana_value: f1.mana_value,
              supertypes: f1.supertypes,
              types: f1.types,
              subtypes: f1.subtypes,
              colors: f1.colors,
              power: f1.power,
              toughness: f1.toughness,
              station_pt: f1.station_pt,
              loyalty: f1.loyalty,
              defense: Map.get(f1, :defense),
              oracle_text: all_oracle_text,
              stripped_text: strip_reminder_text(all_oracle_text),
              abilities: f1.abilities,
              faces: [f1, f2],
              supported?: true,
              unsupported_reason: nil
          }
        else
          {:unsupported, reason} ->
            %{base | abilities: [], faces: [], supported?: false, unsupported_reason: reason}
        end

      _ ->
        %{
          base
          | supported?: false,
            unsupported_reason: {:invalid_multiface_card, base.layout}
        }
    end
  end

  # CR 721 (Omen) and CR 709.5 (Room) are stored by Scryfall under "adventure" and "split"
  # respectively; explicitly reject them so none compiles as an Adventure or classic split card.
  @doc false
  def check_faces("adventure", [_, %{subtypes: sts2}]) do
    cond do
      "Omen" in sts2 -> {:unsupported, {:unsupported_layout, :omen}}
      "Adventure" in sts2 -> :ok
      true -> {:unsupported, {:unsupported_layout, :non_adventure_second_face}}
    end
  end

  def check_faces("split", [%{subtypes: sts1}, %{subtypes: sts2}]) do
    if "Room" in sts1 or "Room" in sts2,
      do: {:unsupported, {:unsupported_layout, :room}},
      else: :ok
  end

  def check_faces(layout, faces) when layout in @multi_layouts and length(faces) != 2,
    do: {:unsupported, {:invalid_multiface_card, layout}}

  def check_faces(_, _), do: :ok

  defp parse_card_face(raw_face, layout, line_offset, lib) do
    face_name = Map.get(raw_face, "name") || ""
    oracle_text = Map.get(raw_face, "oracle_text") || ""
    raw_line_count = oracle_text |> String.split(~r/\r?\n/, trim: true) |> length()
    power = parse_stat(Map.get(raw_face, "power"))
    toughness = parse_stat(Map.get(raw_face, "toughness"))
    loyalty = parse_stat(Map.get(raw_face, "loyalty"))
    defense = parse_stat(Map.get(raw_face, "defense"))

    stats = %{power: power, toughness: toughness, loyalty: loyalty, defense: defense}

    with :ok <- check_static_stats(stats),
         {:ok, mana_cost, mana_value} <- parse_face_mana_cost(Map.get(raw_face, "mana_cost")),
         {:ok, supertypes, types, subtypes} <-
           parse_type_line(Map.get(raw_face, "type_line") || "", layout) do
      # CR 202.2: Scryfall leaves `card_faces[*]["colors"]` null on split/adventure faces;
      # derive from `colors` if present, else `color_indicator` union `ManaCost.colors(mana_cost)`.
      colors = derive_face_colors(raw_face, mana_cost)

      compile_info = %{
        name: face_name,
        supertypes: supertypes,
        types: types,
        subtypes: subtypes
      }

      face_stub = %CardDefinition{
        oracle_id: "",
        name: face_name,
        layout: layout,
        mana_cost: mana_cost,
        mana_value: mana_value,
        supertypes: supertypes,
        types: types,
        subtypes: subtypes,
        colors: colors,
        power: power,
        toughness: toughness,
        loyalty: loyalty,
        defense: defense,
        oracle_text: oracle_text,
        stripped_text: strip_reminder_text(oracle_text)
      }

      case compile_card_abilities(face_stub, compile_info, lib) do
        %CardDefinition{supported?: true} = compiled ->
          shifted_abilities = offset_ability_lines(compiled.abilities, line_offset)

          {:ok,
           %{
             name: face_name,
             mana_cost: compiled.mana_cost,
             mana_value: compiled.mana_value,
             supertypes: compiled.supertypes,
             types: compiled.types,
             subtypes: compiled.subtypes,
             colors: compiled.colors,
             power: compiled.power,
             toughness: compiled.toughness,
             station_pt: compiled.station_pt,
             loyalty: compiled.loyalty,
             defense: compiled.defense,
             oracle_text: oracle_text,
             stripped_text: compiled.stripped_text,
             abilities: shifted_abilities,
             line_offset: line_offset,
             raw_line_count: raw_line_count
           }}

        %CardDefinition{unsupported_reason: reason} ->
          {:unsupported, reason}
      end
    end
  end

  # CR 202.3d / CR 712.6e / CR 716.3b: Derive each face's mana value strictly from that
  # face's own printed mana_cost (Scryfall sets `card_faces[*]["cmc"]` to null).
  defp parse_face_mana_cost(raw_cost) when raw_cost in [nil, ""], do: {:ok, nil, 0}

  defp parse_face_mana_cost(raw_cost) when is_binary(raw_cost) do
    case ManaCost.parse(raw_cost) do
      {:ok, cost} -> {:ok, cost, ManaCost.mana_value(cost)}
      {:error, reason} -> {:unsupported, reason}
    end
  end

  defp parse_face_mana_cost(other), do: {:unsupported, {:invalid_mana_cost, other}}

  defp derive_face_colors(raw_face, mana_cost) do
    case Map.get(raw_face, "colors") do
      list when is_list(list) ->
        parse_colors(list)

      _ ->
        ind = parse_colors(Map.get(raw_face, "color_indicator"))
        mc = ManaCost.colors(mana_cost)
        set = MapSet.new(ind ++ mc)
        Enum.filter(@color_order, &MapSet.member?(set, &1))
    end
  end

  # Shifts 1-based `:line` fields and `{:line, ...}` ability IDs (including nested `:statics`
  # and `:abilities`) by `offset` so second-face abilities keep unique line-based identities.
  @doc false
  @spec offset_ability_lines([map()], non_neg_integer()) :: [map()]
  def offset_ability_lines(abilities, 0), do: abilities

  def offset_ability_lines(abilities, offset) when is_list(abilities) and offset > 0 do
    Enum.map(abilities, &offset_single_ability(&1, offset))
  end

  defp offset_single_ability(ab, offset) when is_map(ab) do
    ab
    |> maybe_shift_field(:line, offset)
    |> maybe_shift_id(offset)
    |> maybe_shift_nested(:statics, offset)
    |> maybe_shift_nested(:abilities, offset)
  end

  defp maybe_shift_field(map, key, offset) do
    case Map.get(map, key) do
      n when is_integer(n) -> Map.put(map, key, n + offset)
      _ -> map
    end
  end

  defp maybe_shift_id(map, offset) do
    case Map.get(map, :id) do
      {:line, n} when is_integer(n) ->
        Map.put(map, :id, {:line, n + offset})

      {:line, n, a} when is_integer(n) ->
        Map.put(map, :id, {:line, n + offset, a})

      {:line, n, a, b} when is_integer(n) ->
        Map.put(map, :id, {:line, n + offset, a, b})

      _ ->
        map
    end
  end

  defp maybe_shift_nested(map, key, offset) do
    case Map.get(map, key) do
      list when is_list(list) -> Map.put(map, key, offset_ability_lines(list, offset))
      _ -> map
    end
  end

  defp ensure_library(%Library{} = library), do: library
  defp ensure_library(nil), do: Templates.load!()

  defp build_base_card_definition(raw) do
    oracle_text = Map.get(raw, "oracle_text") || ""

    %CardDefinition{
      oracle_id: Map.get(raw, "oracle_id") || "",
      name: Map.get(raw, "name") || "",
      layout: Map.get(raw, "layout") || "",
      meld_result?: meld_result?(raw),
      colors: parse_colors(Map.get(raw, "colors")),
      power: parse_stat(Map.get(raw, "power")),
      toughness: parse_stat(Map.get(raw, "toughness")),
      loyalty: parse_stat(Map.get(raw, "loyalty")),
      defense: parse_stat(Map.get(raw, "defense")),
      oracle_text: oracle_text,
      stripped_text: strip_reminder_text(oracle_text)
    }
  end

  # CR 713.1b / CR 713.5a: Scryfall emits the combined back face of each meld pair as its own
  # `layout: "meld"` record whose `all_parts` lists itself with `"component" => "meld_result"`.
  # Match by `id` or printed `name` because an oracle-cards snapshot may pick a different printing
  # `id` than the one referenced inside `all_parts`.
  defp meld_result?(%{"layout" => "meld", "all_parts" => parts} = raw) when is_list(parts) do
    raw_id = Map.get(raw, "id")
    raw_name = Map.get(raw, "name")

    Enum.any?(parts, fn
      %{"component" => "meld_result"} = part ->
        (is_binary(raw_id) and raw_id != "" and Map.get(part, "id") == raw_id) or
          (is_binary(raw_name) and raw_name != "" and Map.get(part, "name") == raw_name)

      _ ->
        false
    end)
  end

  defp meld_result?(_raw), do: false

  defp compile_card_abilities(populated, compile_info, lib) do
    case Templates.compile(populated.oracle_text, compile_info, lib) do
      {:ok, abilities} ->
        finalize_compiled_card(populated, abilities)

      {:unsupported, reason} ->
        %{populated | abilities: [], supported?: false, unsupported_reason: reason}
    end
  end

  defp finalize_compiled_card(populated, abilities) do
    {card, abilities, issues} = finalize_face(populated, abilities)

    case issues do
      [] -> %{card | abilities: abilities, supported?: true, unsupported_reason: nil}
      [reason | _] -> %{card | abilities: [], supported?: false, unsupported_reason: reason}
    end
  end

  # Keep the loader's first failure and coverage's complete diagnostics in
  # the same order. Station text changes both printed stats and compiled IR.
  @doc false
  def finalize_face(stats, abilities) do
    {stats, abilities} = maybe_fold_station_card(stats, abilities)

    issues = [
      unless(dynamic_pt_covered?(stats.power, stats.toughness, abilities),
        do: :dynamic_pt_without_cda
      ),
      unless(sacrificed_cost_object_covered?(abilities),
        do: :spell_sacrificed_cost_object_without_sacrifice_cost
      ),
      case Validator.validate_spell_target_budget(abilities) do
        :ok -> nil
        {:error, reason} -> reason
      end
    ]

    {stats, abilities, Enum.reject(issues, &is_nil/1)}
  end

  # Test/helper wrapper around station folding for pre-parsed ability lists.
  @doc false
  @spec maybe_fold_station_abilities([map()], term(), term()) :: [map()]
  def maybe_fold_station_abilities(abilities, power, toughness) when is_list(abilities) do
    {_, folded} =
      maybe_fold_station_card(%{power: power, toughness: toughness, station_pt: nil}, abilities)

    folded
  end

  # CR 722.1–4 / CR 702.184a: On station cards, move printed P/T to `station_pt` (leaving
  # `power: nil, toughness: nil` off-battlefield and below threshold per CR 722.2c) and fold
  # each `N+ | ...` striation together with all trailing ability lines into charge-counter-gated
  # `:static` abilities (applying Layer 4 `:creature` + Layer 7b `station_pt` on the final
  # striation when `station_pt != nil`).
  defp maybe_fold_station_card(populated, abilities) do
    if Enum.any?(abilities, &Map.get(&1, :station?, false)) do
      station_pt =
        if is_integer(populated.power) and is_integer(populated.toughness) do
          {populated.power, populated.toughness}
        else
          nil
        end

      updated_card = %{populated | station_pt: station_pt, power: nil, toughness: nil}
      {updated_card, fold_station_abilities(abilities, station_pt)}
    else
      {populated, abilities}
    end
  end

  defp fold_station_abilities(abilities, station_pt) do
    {pre, groups_rev} = group_station_striations(abilities, [], [])
    groups = Enum.reverse(groups_rev)
    last_idx = length(groups) - 1

    folded =
      groups
      |> Enum.with_index()
      |> Enum.flat_map(fn {{threshold, strat_line, inner_abs}, idx} ->
        build_station_striation_statics(
          threshold,
          strat_line,
          inner_abs,
          idx == last_idx,
          station_pt
        )
      end)

    pre ++ folded
  end

  defp group_station_striations([], pre, groups_rev), do: {Enum.reverse(pre), groups_rev}

  defp group_station_striations(
         [
           %{kind: :station_striation, threshold: n, line: strat_line, abilities: first_abs}
           | rest
         ],
         pre,
         groups_rev
       ) do
    stamped_first =
      first_abs
      |> Enum.with_index(1)
      |> Enum.map(fn {ab, sub_idx} ->
        stamp_station_inner_ability(ab, strat_line, sub_idx)
      end)

    group_station_striations(rest, pre, [{n, strat_line, stamped_first} | groups_rev])
  end

  defp group_station_striations([ab | rest], pre, []) do
    group_station_striations(rest, [ab | pre], [])
  end

  defp group_station_striations([ab | rest], pre, [{n, strat_line, inner_abs} | other_groups]) do
    group_station_striations(rest, pre, [{n, strat_line, inner_abs ++ [ab]} | other_groups])
  end

  defp stamp_station_inner_ability(%{kind: :static_group, statics: subs} = ab, line, sub_idx)
       when is_list(subs) do
    stamped_subs =
      subs
      |> Enum.with_index(1)
      |> Enum.map(fn {sub, child_idx} ->
        sub
        |> Map.put(:id, {:line, line, sub_idx, child_idx})
        |> Map.put(:line, line)
      end)

    ab
    |> Map.put(:id, {:line, line, sub_idx})
    |> Map.put(:line, line)
    |> Map.put(:statics, stamped_subs)
  end

  defp stamp_station_inner_ability(ab, line, sub_idx) do
    ab
    |> Map.put(:id, {:line, line, sub_idx})
    |> Map.put(:line, line)
  end

  # CR 722.2a–b / CR 613.6: Each `{N+}[abilities][P/T]` striation is a single static
  # ability granting `[abilities]` in Layer 6 and (on the final striation with P/T)
  # adding `:creature` in Layer 4 and setting base P/T in Layer 7b. Keeping all
  # striation abilities inside that single `{N+}` static ensures Layer 4→6 continuation
  # under CR 613.6 and avoids top-level `:id` collisions in `Layers`.
  defp build_station_striation_statics(threshold, strat_line, inner_abs, last?, station_pt) do
    cond_expr = {:cmp, :gte, {:object_stat, {:counters, "charge"}, :self}, threshold}

    granted_mods =
      Enum.flat_map(inner_abs, fn
        %{kind: :keyword, keywords: kws} when is_list(kws) ->
          Enum.map(kws, &{:layer6, {:grant_keyword, &1}})

        other ->
          [{:layer6, {:grant_ability, Map.put(other, :preserve_line?, true)}}]
      end)

    creature_mods =
      if last? and not is_nil(station_pt) do
        [
          {:layer4, {:type_change, %{card_types: {:add, [:creature]}, subtypes: :keep}}},
          {:layer7b, {:set_base_pt, station_pt}}
        ]
      else
        []
      end

    all_self_mods = creature_mods ++ granted_mods

    if all_self_mods == [] do
      []
    else
      [
        %{
          id: {:line, strat_line},
          line: strat_line,
          kind: :static,
          filter: :self,
          condition: cond_expr,
          source_zones: [:battlefield],
          modifications: all_self_mods
        }
      ]
    end
  end

  # CR 118.8 / CR 608.2h: A `:spell` ability referencing `:sacrificed_cost_object`
  # must belong to a card that declares a `:sacrifice` spell cost element.
  @doc false
  @spec sacrificed_cost_object_covered?([map()]) :: boolean()
  def sacrificed_cost_object_covered?(abilities) when is_list(abilities) do
    spell_uses_sac_obj? =
      Enum.any?(abilities, fn
        %{kind: :spell} = ab ->
          ab |> Map.values() |> Enum.any?(&term_contains_atom?(&1, :sacrificed_cost_object))

        _ ->
          false
      end)

    not spell_uses_sac_obj? or Enum.any?(abilities, &ability_has_spell_sacrifice_cost?/1)
  end

  defp term_contains_atom?(atom, target) when is_atom(atom), do: atom == target

  defp term_contains_atom?(list, target) when is_list(list),
    do: Enum.any?(list, &term_contains_atom?(&1, target))

  defp term_contains_atom?(tuple, target) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.any?(&term_contains_atom?(&1, target))

  # Stop recursion at nested ability maps (e.g., custom token abilities, copy_of
  # add_abilities, grant_ability, emblems) so a nested permanent ability's own
  # `:sacrificed_cost_object` is not attributed to the enclosing spell.
  defp term_contains_atom?(%{kind: _}, _target), do: false

  defp term_contains_atom?(map, target) when is_map(map),
    do: map |> Map.values() |> Enum.any?(&term_contains_atom?(&1, target))

  defp term_contains_atom?(_, _), do: false

  defp ability_has_spell_sacrifice_cost?(%{kind: kind, cost: costs})
       when kind in [:additional_cost, :alternative_cost, :flashback] and is_list(costs) do
    Enum.any?(costs, &match?({:sacrifice, _, _}, &1))
  end

  defp ability_has_spell_sacrifice_cost?(%{kind: :cast_permission, additional_cost: costs})
       when is_list(costs) do
    Enum.any?(costs, &match?({:sacrifice, _, _}, &1))
  end

  defp ability_has_spell_sacrifice_cost?(%{kind: :additional_cost, choice: choices})
       when is_list(choices) do
    Enum.any?(choices, fn
      %{cost: costs} when is_list(costs) -> Enum.any?(costs, &match?({:sacrifice, _, _}, &1))
      _ -> false
    end)
  end

  defp ability_has_spell_sacrifice_cost?(_), do: false

  @doc """
  Removes CR 207.2 parenthesized reminder text and normalizes whitespace.
  """
  @spec strip_reminder_text(String.t()) :: String.t()
  def strip_reminder_text(text) when is_binary(text) do
    Normalizer.strip_reminder(text)
  end

  defp resolve_library(%Library{} = lib), do: {:ok, lib}
  defp resolve_library(nil), do: Templates.load()

  defp check_layout(layout) when layout in @single_layouts, do: :ok
  defp check_layout(other), do: {:unsupported, {:unsupported_layout, other}}

  defp check_static_stats(stats) do
    case stat_issues(stats) do
      [] -> :ok
      [{_, reason, value} | _] -> {:unsupported, {reason, value}}
    end
  end

  # CR 306.5a, 310.4a: loyalty and defense must be numeric.
  @doc false
  def stat_issues(stats) do
    for {field, reason} <- [
          power: :dynamic_power,
          toughness: :dynamic_toughness,
          loyalty: :dynamic_loyalty,
          defense: :dynamic_defense
        ],
        {:dynamic, text} <- [Map.get(stats, field)],
        field not in [:power, :toughness] or text not in ["*", "1+*"],
        do: {field, reason, text}
  end

  # CR 208.2a: Each dynamic `*` / `1+*` stat (power and/or toughness) must be defined by a
  # matching Layer 7a CDA (a power-only CDA does not cover `*`/`1+*` toughness).
  @doc false
  @spec dynamic_pt_covered?(
          CardDefinition.stat_value(),
          CardDefinition.stat_value(),
          [map()]
        ) :: boolean()
  def dynamic_pt_covered?(power, toughness, abilities) do
    mods = collect_static_modifications(abilities)

    has_pt_cda? =
      Enum.any?(mods, fn
        {:layer7a, {:set_pt_cda, _}} -> true
        {:layer7a, {:set_pt_cda_pair, _, _}} -> true
        _ -> false
      end)

    has_power_cda? = has_pt_cda? or Enum.any?(mods, &match?({:layer7a, {:set_cda_power, _}}, &1))

    power_ok? = not dynamic_cda_stat?(power) or has_power_cda?
    toughness_ok? = not dynamic_cda_stat?(toughness) or has_pt_cda?
    power_ok? and toughness_ok?
  end

  defp dynamic_cda_stat?({:dynamic, s}) when s in ["*", "1+*"], do: true
  defp dynamic_cda_stat?(_), do: false

  defp collect_static_modifications(abilities) when is_list(abilities) do
    Enum.flat_map(abilities, fn
      %{kind: :static, modifications: mods} when is_list(mods) ->
        mods

      %{kind: :static_group, statics: subs} when is_list(subs) ->
        collect_static_modifications(subs)

      _ ->
        []
    end)
  end

  defp collect_static_modifications(_), do: []

  # CR 201.4a–d: Traditional Magic card names in the Oracle card reference (excluding
  # tokens, emblems, stickers, art series, silver-border, acorn, and nontraditional
  # Conspiracy cards). For multi-face cards (split, flip, DFC, adventure, meld), each
  # face name is choosable.
  defp extract_valid_card_names(raw) do
    if valid_traditional_record?(raw), do: extract_face_or_card_names(raw), else: []
  end

  # CR 100.2a: the same traditional-card test as `extract_valid_card_names/1`, keyed by
  # `oracle_id` so one record cannot be admitted by another record's name.
  defp extract_valid_oracle_ids(%{"oracle_id" => oid} = raw)
       when is_binary(oid) and oid != "" do
    if valid_traditional_record?(raw), do: [oid], else: []
  end

  defp extract_valid_oracle_ids(_), do: []

  defp valid_traditional_record?(%{"legalities" => %{"vintage" => status}} = raw)
       when status in ["legal", "restricted", "banned"] do
    type_line = Map.get(raw, "type_line") || ""
    not String.contains?(type_line, "Conspiracy")
  end

  defp valid_traditional_record?(_), do: false

  defp extract_face_or_card_names(%{"card_faces" => [_ | _] = faces}) do
    for %{"name" => face_name} <- faces,
        is_binary(face_name) and face_name != "",
        do: face_name
  end

  defp extract_face_or_card_names(%{"name" => name}) when is_binary(name) and name != "",
    do: [name]

  defp extract_face_or_card_names(_), do: []

  # CR 111.4: If a token's name is not custom (Scryfall's printed name matches its
  # joined subtypes), its game name is "<Subtypes> Token" (e.g. a Treasure or Food
  # predefined token becomes "Treasure Token" or "Food Token"). Custom-named tokens
  # keep their printed name.
  defp normalize_token_name("token", raw_name, [_ | _] = subtypes) do
    if raw_name == Enum.join(subtypes, " ") do
      raw_name <> " Token"
    else
      raw_name
    end
  end

  defp normalize_token_name(_layout, raw_name, _subtypes), do: raw_name

  defp parse_mana_cost(raw_cost, raw_cmc) when raw_cost in [nil, ""] do
    mv =
      case raw_cmc do
        n when is_integer(n) and n >= 0 -> n
        f when is_float(f) and f >= 0 -> trunc(f)
        _ -> 0
      end

    {:ok, nil, mv}
  end

  defp parse_mana_cost(raw_cost, _raw_cmc) when is_binary(raw_cost) do
    case ManaCost.parse(raw_cost) do
      {:ok, cost} -> {:ok, cost, ManaCost.mana_value(cost)}
      {:error, reason} -> {:unsupported, reason}
    end
  end

  defp parse_mana_cost(other, _), do: {:unsupported, {:invalid_mana_cost, other}}

  # Parses a Scryfall type line (`"<Supertypes> <Types> — <Subtypes>"`) into typed atoms and
  # subtype strings, clearing emblem types/subtypes (CR 114.3, 114.5) and merging multi-word
  # creature types (CR 205.3m). Shared with `PoolCoverage` and `MeaningDump.Analysis`.
  @doc false
  @spec parse_type_line(String.t(), String.t()) ::
          {:ok, [CardDefinition.supertype()], [CardDefinition.card_type()], [String.t()]}
          | {:unsupported, term()}
  def parse_type_line("", _layout) do
    {:ok, [], [], []}
  end

  def parse_type_line(type_line, layout) when is_binary(type_line) do
    {left, right} = split_type_line(type_line)
    words = String.split(left, ~r/\s+/, trim: true)

    case parse_type_words(words, layout) do
      {:ok, supers, types} ->
        raw_subtypes = String.split(right, ~r/\s+/, trim: true)

        subtypes =
          cond do
            layout == "emblem" or types == [] ->
              # CR 114.3 / CR 114.5 / CR 205.3d: Emblems have no card types or subtypes.
              []

            :creature in types or :kindred in types ->
              CreatureTypes.merge_multiword_tokens(raw_subtypes)

            true ->
              raw_subtypes
          end

        {:ok, Enum.uniq(supers), Enum.uniq(types), subtypes}

      {:unsupported, _} = err ->
        err
    end
  end

  # Splits a Scryfall type line on the spaced em-dash separator into `{types_part, subtypes_part}`.
  @doc false
  @spec split_type_line(String.t()) :: {String.t(), String.t()}
  def split_type_line(type_line) do
    case String.split(type_line, " — ", parts: 2) do
      [l, r] -> {l, r}
      [l] -> {l, ""}
    end
  end

  defp parse_type_words(words, layout) do
    Enum.reduce_while(words, {:ok, [], []}, fn word, {:ok, supers, types} ->
      classify_type_word(word, layout, supers, types)
    end)
  end

  defp classify_type_word("Token", "token", supers, types), do: {:cont, {:ok, supers, types}}
  defp classify_type_word("Emblem", "emblem", supers, types), do: {:cont, {:ok, supers, types}}

  defp classify_type_word(word, _layout, supers, types) do
    cond do
      Map.has_key?(@supertypes, word) ->
        {:cont, {:ok, supers ++ [Map.fetch!(@supertypes, word)], types}}

      Map.has_key?(@card_types, word) ->
        {:cont, {:ok, supers, types ++ [Map.fetch!(@card_types, word)]}}

      true ->
        {:halt, {:unsupported, {:unknown_type_word, word}}}
    end
  end

  defp parse_colors(list) when is_list(list) do
    present =
      list
      |> Enum.flat_map(fn code ->
        case Map.fetch(@color_map, code) do
          {:ok, color} -> [color]
          :error -> []
        end
      end)
      |> MapSet.new()

    Enum.filter(@color_order, &MapSet.member?(present, &1))
  end

  defp parse_colors(_), do: []

  # Parses a printed stat field (`power`, `toughness`, `loyalty`, `defense`) into an integer,
  # `{:dynamic, raw_string}`, or `nil`. Shared with `PoolCoverage`.
  @doc false
  @spec parse_stat(term()) :: CardDefinition.stat_value()
  def parse_stat(nil), do: nil
  def parse_stat(""), do: nil

  def parse_stat(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, ""} -> n
      _ -> {:dynamic, str}
    end
  end

  def parse_stat(n) when is_integer(n), do: n
  def parse_stat(_), do: nil
end
