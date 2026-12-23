defmodule Preme.Oracle.TokenIndex do
  @moduledoc """
  Adapter-side lookup resolving scenario `token_of` (and optional `token_name`)
  references via `makes_tokens` metadata in `data/derived/pool.json` (falling
  back to `data/derived/fdn.json` when explicitly permitted) to Scryfall token
  `oracle_id`s in `Preme.CardStore`.

  Maintains three oracle-ID sets for distinct oracle-validation scopes:

    * `card_oracle_ids` — the 517 Foundations card `oracle_id`s, used by
      `Preme.Oracle.FileChecks` to reject `tier:` declarations on Foundations
      card files;
    * `pool_oracle_ids` — every card `oracle_id` in the loaded pool scope
      (`data/derived/pool.json`), used by `Preme.Oracle.Runner` to judge deck
      legality scope;
    * `own_ruling_oracle_ids` — cards carrying at least one Scryfall ruling
      shared by fewer than 3 cards (`cards_sharing < 3`), used by
      `Preme.Oracle.FileChecks` to enforce Tier 1 and Tier 2 ruling rules.
  """

  alias Preme.CardDefinition
  alias Preme.CardStore

  @typedoc """
  Indexed token-maker lookup and oracle-ID scope metadata loaded from derived
  card pool JSON.
  """
  @type t :: %{
          required(:by_maker) => %{optional(String.t()) => [String.t()]},
          required(:token_meta) => %{
            optional(String.t()) => %{name: String.t(), type_line: String.t()}
          },
          required(:card_oracle_ids) => [String.t()],
          required(:pool_oracle_ids) => [String.t()],
          optional(:own_ruling_oracle_ids) => MapSet.t(String.t())
        }

  @doc """
  Loads the default token index under `root`:
  - Reads `data/derived/fdn.json` (required) for Foundations `card_oracle_ids`.
  - Reads `data/derived/pool.json` (required; `scripts/data.sh` copies it) for
    pool-wide `by_maker` and `token_meta`. Only `require_pool?: false` falls
    back to `fdn.json` when it is absent.
  """
  @spec load_default(Path.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def load_default(root \\ File.cwd!(), opts \\ []) do
    fdn_path = Path.join([root, "data", "derived", "fdn.json"])
    pool_path = Path.join([root, "data", "derived", "pool.json"])
    require_pool? = Keyword.get(opts, :require_pool?, true)

    with {:ok, fdn} <- read_json_file(fdn_path, :fdn_file_not_found) do
      cond do
        File.exists?(pool_path) ->
          pool = pool_path |> File.read!() |> JSON.decode!()
          {:ok, from_pool(pool, fdn)}

        require_pool? ->
          {:error, {:pool_file_not_found, pool_path}}

        true ->
          {:ok, from_fdn(fdn)}
      end
    end
  end

  @doc """
  Builds a token index from a decoded `data/derived/pool.json` map, keeping
  `card_oracle_ids` strictly Foundations-only (from `fdn` when supplied, or
  from `pool["cards"]` entries with `"in_fdn" => true` otherwise) and filling
  `pool_oracle_ids` with every card `oracle_id` in the pool.
  """
  @spec from_pool(map(), map() | nil) :: t()
  def from_pool(pool, fdn \\ nil) when is_map(pool) do
    card_oracle_ids =
      case fdn do
        %{} = fdn_map ->
          fdn_map
          |> Map.get("cards", [])
          |> Enum.map(&Map.fetch!(&1, "oracle_id"))

        nil ->
          pool
          |> Map.get("cards", [])
          |> Enum.filter(&(Map.get(&1, "in_fdn") == true))
          |> Enum.map(&Map.fetch!(&1, "oracle_id"))
      end

    %{
      by_maker: index_makers(pool),
      token_meta: index_token_meta(pool),
      card_oracle_ids: card_oracle_ids,
      pool_oracle_ids: scope_oracle_ids(pool),
      own_ruling_oracle_ids: index_own_ruling_oracle_ids(pool)
    }
  end

  defp scope_oracle_ids(scope) do
    scope
    |> Map.get("cards", [])
    |> Enum.map(&Map.get(&1, "oracle_id"))
    |> Enum.filter(&is_binary/1)
  end

  @doc """
  Builds a token index from a decoded `data/derived/fdn.json` map when running
  against the Foundations dataset alone.

  Both `card_oracle_ids` and `pool_oracle_ids` are populated from the cards in
  `fdn`.
  """
  @spec from_fdn(map()) :: t()
  def from_fdn(fdn) when is_map(fdn) do
    card_oracle_ids =
      fdn
      |> Map.get("cards", [])
      |> Enum.map(&Map.fetch!(&1, "oracle_id"))

    %{
      by_maker: index_makers(fdn),
      token_meta: index_token_meta(fdn),
      card_oracle_ids: card_oracle_ids,
      pool_oracle_ids: scope_oracle_ids(fdn),
      own_ruling_oracle_ids: index_own_ruling_oracle_ids(fdn)
    }
  end

  defp read_json_file(path, error_tag) do
    if File.exists?(path) do
      {:ok, path |> File.read!() |> JSON.decode!()}
    else
      {:error, {error_tag, path}}
    end
  end

  defp index_makers(scope) do
    scope
    |> Map.get("cards", [])
    |> Enum.reduce(%{}, fn c, acc ->
      case Map.get(c, "makes_tokens") do
        [_ | _] = oids -> Map.put(acc, Map.fetch!(c, "name"), oids)
        _ -> acc
      end
    end)
  end

  defp index_token_meta(scope) do
    scope
    |> Map.get("tokens", [])
    |> Map.new(fn t ->
      {Map.fetch!(t, "oracle_id"),
       %{
         name: Map.get(t, "name") || "",
         type_line: Map.get(t, "type_line") || ""
       }}
    end)
  end

  defp index_own_ruling_oracle_ids(scope) do
    scope
    |> Map.get("cards", [])
    |> Enum.reduce(MapSet.new(), fn c, acc ->
      oid = Map.get(c, "oracle_id")
      rulings = Map.get(c, "rulings") || []

      has_own? =
        Enum.any?(rulings, fn
          %{"cards_sharing" => n} when is_integer(n) and n < 3 -> true
          _ -> false
        end)

      if has_own? and is_binary(oid), do: MapSet.put(acc, oid), else: acc
    end)
  end

  @doc """
  Resolves `{maker, token_name}` through `index` to the compiled
  `Preme.CardDefinition` in `store`.

  When `token_name` is `nil`, succeeds only if `maker` makes a single token;
  otherwise disambiguates by matching either the Scryfall token metadata name
  or the compiled definition name. Returns `{:ok, card_def}` or
  `{:error, reason}`.
  """
  @spec resolve(t(), CardStore.t(), term(), term()) ::
          {:ok, CardDefinition.t()} | {:error, term()}
  def resolve(index, store, maker, token_name \\ nil)

  def resolve(%{by_maker: _, token_meta: _}, %CardStore{}, maker, _token_name)
      when not is_binary(maker) do
    {:error, {:invalid_token_of, maker}}
  end

  def resolve(%{by_maker: _, token_meta: _}, %CardStore{}, maker, token_name)
      when not (is_nil(token_name) or is_binary(token_name)) do
    {:error, {:invalid_token_name, maker, token_name}}
  end

  def resolve(
        %{by_maker: by_maker, token_meta: token_meta},
        %CardStore{} = store,
        maker,
        token_name
      )
      when is_binary(maker) do
    case Map.fetch(by_maker, maker) do
      :error ->
        {:error, {:unknown_token_maker, maker}}

      {:ok, oids} ->
        resolve_maker_oids(oids, token_meta, store, maker, token_name)
    end
  end

  defp resolve_maker_oids([single_oid], _token_meta, store, _maker, nil) do
    CardStore.fetch_by_oracle_id(store, single_oid)
  end

  defp resolve_maker_oids(oids, _token_meta, _store, maker, nil) do
    {:error, {:ambiguous_token_of, maker, oids}}
  end

  defp resolve_maker_oids(oids, token_meta, store, maker, token_name)
       when is_binary(token_name) do
    matched = Enum.filter(oids, &token_matches_name?(&1, token_meta, store, token_name))

    case matched do
      [oid] -> CardStore.fetch_by_oracle_id(store, oid)
      [] -> {:error, {:unknown_token_name, maker, token_name}}
      many -> {:error, {:ambiguous_token_name, maker, token_name, many}}
    end
  end

  defp token_matches_name?(oid, token_meta, store, token_name) do
    printed = get_in(token_meta, [oid, :name])

    case CardStore.fetch_by_oracle_id(store, oid) do
      {:ok, %CardDefinition{name: eff_name}} ->
        printed == token_name or eff_name == token_name

      _ ->
        printed == token_name
    end
  end
end
