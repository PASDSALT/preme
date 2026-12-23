defmodule Preme.CardPool do
  @moduledoc """
  Snapshot card pools loaded from Scryfall bulk files (`data/scryfall/`) or the
  derived 517-card *Foundations* corpus (`data/derived/fdn.json`), independent
  of whether every ability compiles.

  Unlike `Preme.Deck.Pool` (which indexes eligible `%Preme.CardDefinition{}`
  structs by English name for constructed deck validation), `%Preme.CardPool{}`
  retains raw Scryfall card maps (including unsupported and multi-face cards)
  for pool-wide coverage analysis, baseline diffing, and proposed-template dry
  runs.
  """

  alias Preme.Templates.Checker

  @typedoc "Supported snapshot pool identifier."
  @type pool_name :: :foundations | :vintage

  @typedoc """
  Metadata for a Vintage-legal or -restricted card detected as an Un-card
  (every printing in `default-cards` belongs to a set of type `\"funny\"`).
  """
  @type excluded_entry :: %{
          oracle_id: String.t(),
          name: String.t(),
          sets: [%{set: String.t(), set_type: String.t()}]
        }

  @typedoc "Summary counts captured when constructing a `%Preme.CardPool{}`."
  @type stats :: %{
          vintage_legal_or_restricted: non_neg_integer(),
          detected_un_cards: non_neg_integer(),
          excluded_un_cards: non_neg_integer(),
          missing_from_default_cards: non_neg_integer(),
          total: non_neg_integer()
        }

  @typedoc "Snapshot pool of raw Scryfall card maps plus source paths and statistics."
  @type t :: %__MODULE__{
          name: pool_name(),
          source_files: [Path.t()],
          cards: [map()],
          excluded: [excluded_entry()],
          stats: stats()
        }

  @enforce_keys [:name, :source_files, :cards, :stats]
  defstruct [:name, :source_files, :cards, :stats, excluded: []]

  @doc """
  Loads the named card pool (`:foundations` or `:vintage`).

  Returns `{:ok, %Preme.CardPool{}}` or `{:error, reason}` (including
  `{:unknown_pool, other}` for unrecognized pool names).

  ## Options

    * `:root` — repository root (defaults to `File.cwd!/0`)
    * `:oracle_path` — override path to `oracle-cards-*.jsonl[.gz]`
    * `:default_path` — override path to `default-cards-*.jsonl[.gz]`
    * `:fdn_path` — override path to `data/derived/fdn.json`
    * `:include_un?` — for `:vintage`, keep Un-cards instead of excluding them (default `false`)
  """
  @spec load(pool_name(), keyword()) :: {:ok, t()} | {:error, term()}
  def load(pool_name, opts \\ [])
  def load(:foundations, opts), do: foundations(opts)
  def load(:vintage, opts), do: vintage(opts)
  def load(other, _opts), do: {:error, {:unknown_pool, other}}

  @doc """
  Loads the Vintage card pool from `data/scryfall/`: every card (deduplicated
  by `"oracle_id"`) whose Vintage legality is `"legal"` or `"restricted"`,
  excluding Un-cards (cards whose every printing in `default-cards` belongs to
  a set with `set_type == "funny"`, unless `:include_un?` is `true`).

  Cards are sorted deterministically by `"oracle_id"`. Accepts the `:root`,
  `:oracle_path`, `:default_path`, and `:include_un?` options from `load/2`.
  """
  @spec vintage(keyword()) :: {:ok, t()} | {:error, term()}
  def vintage(opts \\ []) do
    root = Keyword.get(opts, :root, File.cwd!())
    include_un? = Keyword.get(opts, :include_un?, false)

    with {:ok, oracle_path} <-
           resolve_bulk_path(opts, :oracle_path, root, "oracle-cards-*.jsonl.gz"),
         {:ok, default_path} <-
           resolve_bulk_path(opts, :default_path, root, "default-cards-*.jsonl.gz") do
      vintage_by_id = load_vintage_oracle_cards(oracle_path)
      printings = scan_default_cards_printings(default_path, vintage_by_id)
      {:ok, build_vintage_pool(oracle_path, default_path, vintage_by_id, printings, include_un?)}
    end
  end

  @doc """
  Loads the 517 *Foundations* cards from `data/derived/fdn.json` in uniform
  Scryfall card-map shape (`"layout" => "normal"`, `"oracle_text"` joined from
  `"lines"`), sorted deterministically by `"oracle_id"`.

  Accepts the `:root` and `:fdn_path` options from `load/2`.
  """
  @spec foundations(keyword()) :: {:ok, t()} | {:error, term()}
  def foundations(opts \\ []) do
    with {:ok, fdn_path, fdn} <- read_fdn_json(opts) do
      cards =
        fdn
        |> Map.get("cards", [])
        |> Enum.map(&fdn_card_to_scryfall_map/1)
        |> Enum.sort_by(&Map.get(&1, "oracle_id", ""))

      total = length(cards)

      {:ok,
       %__MODULE__{
         name: :foundations,
         source_files: [fdn_path],
         cards: cards,
         excluded: [],
         stats: %{
           vintage_legal_or_restricted: total,
           detected_un_cards: 0,
           excluded_un_cards: 0,
           missing_from_default_cards: 0,
           total: total
         }
       }}
    end
  end

  @doc """
  Returns the `MapSet` of the 517 *Foundations* `oracle_id`s from
  `data/derived/fdn.json`.
  """
  @spec foundations_oracle_ids(keyword()) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def foundations_oracle_ids(opts \\ []) do
    with {:ok, _path, fdn} <- read_fdn_json(opts) do
      ids =
        fdn
        |> Map.get("cards", [])
        |> Enum.map(&Map.get(&1, "oracle_id"))
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> MapSet.new()

      {:ok, ids}
    end
  end

  @doc """
  Returns `{tokens, emblems, placeholders}` from `data/derived/fdn.json` in
  Scryfall-shaped card maps (30 tokens, 2 emblems, and 1 copy placeholder).
  """
  @spec foundations_tokens_and_emblems(keyword()) ::
          {:ok, {[map()], [map()], [map()]}} | {:error, term()}
  def foundations_tokens_and_emblems(opts \\ []) do
    with {:ok, _path, fdn} <- read_fdn_json(opts) do
      {tokens, emblems, placeholders} = Checker.classify_fdn_tokens(Map.get(fdn, "tokens", []))

      {:ok,
       {
         Enum.map(tokens, &fdn_aux_to_scryfall_map(&1, "token")),
         Enum.map(emblems, &fdn_aux_to_scryfall_map(&1, "emblem")),
         Enum.map(placeholders, &fdn_aux_to_scryfall_map(&1, "token"))
       }}
    end
  end

  @doc "Returns the `MapSet` of all `oracle_id`s in `pool`."
  @spec oracle_ids(t()) :: MapSet.t(String.t())
  def oracle_ids(%__MODULE__{cards: cards}) do
    MapSet.new(cards, &Map.fetch!(&1, "oracle_id"))
  end

  # --- Internal Helpers ---

  defp read_fdn_json(opts) do
    root = Keyword.get(opts, :root, File.cwd!())
    path = Keyword.get(opts, :fdn_path, Path.join([root, "data", "derived", "fdn.json"]))

    case File.read(path) do
      {:ok, bin} -> {:ok, path, JSON.decode!(bin)}
      {:error, reason} -> {:error, {:fdn_file_not_found, path, reason}}
    end
  end

  defp resolve_bulk_path(opts, opt_key, root, glob) do
    case Keyword.get(opts, opt_key) do
      path when is_binary(path) ->
        if File.exists?(path), do: {:ok, path}, else: {:error, {:file_not_found, path}}

      nil ->
        pattern = Path.join([root, "data", "scryfall", glob])

        case pattern |> Path.wildcard() |> Enum.sort() |> List.last() do
          nil -> {:error, {:scryfall_file_not_found, pattern}}
          path -> {:ok, path}
        end
    end
  end

  defp load_vintage_oracle_cards(path) do
    path
    |> stream_jsonl()
    |> Enum.reduce(%{}, fn raw, acc ->
      oid = Map.get(raw, "oracle_id")

      if vintage_legal_or_restricted?(raw) and is_binary(oid) and oid != "" do
        Map.put_new(acc, oid, raw)
      else
        acc
      end
    end)
  end

  defp vintage_legal_or_restricted?(%{"legalities" => %{"vintage" => status}})
       when status in ["legal", "restricted"],
       do: true

  defp vintage_legal_or_restricted?(_), do: false

  defp scan_default_cards_printings(path, vintage_by_id) do
    path
    |> stream_jsonl()
    |> Enum.reduce(%{}, &accumulate_printing_row(&1, &2, vintage_by_id))
  end

  defp accumulate_printing_row(raw, acc, vintage_by_id) do
    oids = printing_oracle_ids(raw)
    set_type = Map.get(raw, "set_type") || ""
    set_code = Map.get(raw, "set") || ""

    Enum.reduce(oids, acc, fn oid, inner ->
      maybe_record_printing(inner, oid, set_code, set_type, vintage_by_id)
    end)
  end

  defp maybe_record_printing(acc, oid, set_code, set_type, vintage_by_id) do
    if Map.has_key?(vintage_by_id, oid) do
      record_printing_set_type(acc, oid, set_code, set_type)
    else
      acc
    end
  end

  defp printing_oracle_ids(%{"oracle_id" => oid}) when is_binary(oid) and oid != "", do: [oid]

  defp printing_oracle_ids(%{"card_faces" => faces}) when is_list(faces) do
    faces
    |> Enum.map(&Map.get(&1, "oracle_id"))
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp printing_oracle_ids(_), do: []

  defp record_printing_set_type(acc, oid, _set_code, set_type) when set_type != "funny" do
    Map.put(acc, oid, :has_non_funny)
  end

  defp record_printing_set_type(acc, oid, set_code, "funny") do
    entry = %{set: set_code, set_type: "funny"}

    case Map.get(acc, oid) do
      :has_non_funny -> acc
      nil -> Map.put(acc, oid, MapSet.new([entry]))
      %MapSet{} = set -> Map.put(acc, oid, MapSet.put(set, entry))
    end
  end

  defp build_vintage_pool(oracle_path, default_path, vintage_by_id, printings, include_un?) do
    {excluded, kept, missing_count} =
      Enum.reduce(vintage_by_id, {[], [], 0}, fn entry, acc ->
        partition_vintage_card(entry, acc, printings, include_un?)
      end)

    sorted_cards = Enum.sort_by(kept, &Map.get(&1, "oracle_id", ""))
    sorted_detected = Enum.sort_by(excluded, &{&1.name, &1.oracle_id})
    actually_excluded = if include_un?, do: [], else: sorted_detected

    %__MODULE__{
      name: :vintage,
      source_files: [oracle_path, default_path],
      cards: sorted_cards,
      excluded: actually_excluded,
      stats: %{
        vintage_legal_or_restricted: map_size(vintage_by_id),
        detected_un_cards: length(sorted_detected),
        excluded_un_cards: length(actually_excluded),
        missing_from_default_cards: missing_count,
        total: length(sorted_cards)
      }
    }
  end

  defp partition_vintage_card({oid, raw}, {exc, keep, missing}, printings, include_un?) do
    case Map.get(printings, oid) do
      %MapSet{} = funny_sets ->
        entry = %{
          oracle_id: oid,
          name: Map.get(raw, "name") || "",
          sets: funny_sets |> MapSet.to_list() |> Enum.sort_by(& &1.set)
        }

        next_keep = if include_un?, do: [raw | keep], else: keep
        {[entry | exc], next_keep, missing}

      :has_non_funny ->
        {exc, [raw | keep], missing}

      # Keep cards absent from `default-cards` rather than misclassifying them as Un-cards.
      nil ->
        {exc, [raw | keep], missing + 1}
    end
  end

  defp stream_jsonl(path) do
    modes = if String.ends_with?(path, ".gz"), do: [:compressed], else: []

    path
    |> File.stream!(:line, modes)
    |> Stream.map(&String.trim/1)
    |> Stream.reject(&(&1 == ""))
    |> Stream.map(&JSON.decode!/1)
  end

  defp fdn_card_to_scryfall_map(rec) do
    %{
      "oracle_id" => Map.get(rec, "oracle_id") || "",
      "name" => Map.get(rec, "name") || "",
      "layout" => "normal",
      "mana_cost" => Map.get(rec, "mana_cost") || "",
      "type_line" => Map.get(rec, "type_line") || "",
      "power" => Map.get(rec, "power"),
      "toughness" => Map.get(rec, "toughness"),
      "loyalty" => Map.get(rec, "loyalty"),
      "oracle_text" => Enum.join(Map.get(rec, "lines") || [], "\n")
    }
  end

  defp fdn_aux_to_scryfall_map(rec, layout) do
    %{
      "oracle_id" => Map.get(rec, "oracle_id") || "",
      "name" => Map.get(rec, "name") || "",
      "layout" => layout,
      "mana_cost" => "",
      "type_line" => Map.get(rec, "type_line") || "",
      "power" => Map.get(rec, "power"),
      "toughness" => Map.get(rec, "toughness"),
      "loyalty" => Map.get(rec, "loyalty"),
      "oracle_text" => Enum.join(Map.get(rec, "lines") || [], "\n")
    }
  end
end
