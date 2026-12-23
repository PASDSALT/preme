defmodule Preme.CardStore do
  @moduledoc """
  Immutable runtime index of loaded `%Preme.CardDefinition{}` records, kept
  outside `%Preme.GameState{}` so serialized game states remain small and
  deterministic.

  ## Indexes and invariants

    * `by_oracle_id` indexes every record (cards, tokens, and emblems) with a
      non-empty `oracle_id`.
    * `by_name` indexes only playable card layouts (`"normal"`, `"adventure"`,
      `"modal_dfc"`, `"split"`), preventing token and emblem records from
      overwriting cards of the same name. Non-low-priority entries displace
      low-priority (`"funny"` / `"memorabilia"`) entries, and a compiled
      (`supported?: true`) entry displaces an uncompiled entry of the same name.
    * `face_names` maps individual face names of multi-face cards in `by_name`
      back to their parent card names for unambiguous alias lookups.
    * `predefined_tokens` structurally indexes compiled CR 111.10 predefined
      tokens (`:treasure`, `:food`, `:clue`, `:blood`, etc.).
    * `valid_card_names` and `valid_oracle_ids` record printed traditional
      cards from the loaded snapshot (CR 201.4a–d).
  """

  alias Preme.CardDefinition

  # CR 111.10: Predefined tokens indexed structurally by subtype, card types, and colors.
  @predefined_token_specs %{
    "Treasure" => {:treasure, [:artifact], []},
    "Food" => {:food, [:artifact], []},
    "Clue" => {:clue, [:artifact], []},
    "Blood" => {:blood, [:artifact], []},
    "Gold" => {:gold, [:artifact], []},
    "Powerstone" => {:powerstone, [:artifact], []},
    "Junk" => {:junk, [:artifact], []},
    "Shard" => {:shard, [:enchantment], []},
    "Lander" => {:lander, [:artifact], []},
    "Mutagen" => {:mutagen, [:artifact], []},
    "Vibranium" => {:vibranium, [:artifact], []},
    "Heartwood" => {:heartwood, [:artifact], [:red, :green]},
    "Map" => {:map, [:artifact], []}
  }

  @typedoc """
  Immutable card-definition index struct.

    * `:by_name` — playable card definitions keyed by exact English name
    * `:face_names` — reverse index from multi-face half names to parent card names
    * `:by_oracle_id` — all loaded definitions (cards, tokens, emblems) keyed by `oracle_id`
    * `:predefined_tokens` — compiled CR 111.10 predefined tokens keyed by atom
    * `:valid_card_names` — CR 201.4a–d choosable traditional card and face names
    * `:valid_oracle_ids` — `oracle_id`s of traditional card records in the snapshot
    * `:low_priority_names` — names in `by_name` currently backed by a low-priority record
  """
  @type t :: %__MODULE__{
          face_names: map(),
          by_name: %{optional(String.t()) => CardDefinition.t()},
          by_oracle_id: %{optional(String.t()) => CardDefinition.t()},
          predefined_tokens: %{optional(atom()) => CardDefinition.t()},
          valid_card_names: MapSet.t(String.t()),
          valid_oracle_ids: MapSet.t(String.t()),
          low_priority_names: MapSet.t(String.t())
        }

  defstruct by_name: %{},
            face_names: %{},
            by_oracle_id: %{},
            predefined_tokens: %{},
            valid_card_names: MapSet.new(),
            valid_oracle_ids: MapSet.new(),
            low_priority_names: MapSet.new()

  @doc """
  Builds a `%Preme.CardStore{}` from a list of `%Preme.CardDefinition{}`
  structs, inserting each in order via `put/2`.
  """
  @spec new([CardDefinition.t()]) :: t()
  def new(defs) when is_list(defs) do
    Enum.reduce(defs, %__MODULE__{}, fn %CardDefinition{} = defn, acc ->
      put(acc, defn)
    end)
  end

  @doc """
  Inserts `defn` into `store`, updating `by_oracle_id`, `by_name`,
  `face_names`, `predefined_tokens`, and `low_priority_names`.

  ## Options

    * `:low_priority?` — marks a record (such as a non-Vintage-legal `"funny"`
      or `"memorabilia"` printing) as low priority in `by_name` (default
      `false`). A low-priority record only enters `by_name` if no entry exists
      for that name, and is displaced by any non-low-priority record of the
      same name.
  """
  @spec put(t(), CardDefinition.t(), keyword()) :: t()
  def put(
        %__MODULE__{
          by_name: by_name,
          by_oracle_id: by_id,
          predefined_tokens: predef,
          low_priority_names: low_names
        } = store,
        %CardDefinition{} = defn,
        opts \\ []
      ) do
    low_priority? = Keyword.get(opts, :low_priority?, false)

    next_by_id =
      if is_binary(defn.oracle_id) and defn.oracle_id != "" do
        Map.put(by_id, defn.oracle_id, defn)
      else
        by_id
      end

    {next_by_name, next_low_names} =
      index_by_name(by_name, low_names, defn, low_priority?)

    next_predef = maybe_index_predefined_token(predef, defn)

    %{
      store
      | by_name: next_by_name,
        face_names: index_faces(store, defn, next_by_name),
        by_oracle_id: next_by_id,
        predefined_tokens: next_predef,
        low_priority_names: next_low_names
    }
  end

  defp index_faces(store, card, next) do
    old = store.by_name[card.name]

    if next[card.name] == card and old != card do
      index =
        Enum.reduce((old && old.faces) || [], store.face_names, fn face, idx ->
          Map.update!(idx, face.name, &MapSet.delete(&1, card.name))
        end)

      Enum.reduce(card.faces, index, fn face, idx ->
        Map.update(idx, face.name, MapSet.new([card.name]), &MapSet.put(&1, card.name))
      end)
    else
      store.face_names
    end
  end

  @doc """
  Looks up compiled abilities by exact card name or unambiguous multi-face alias.

  Exact `by_name` matches take precedence (flattening all faces' abilities when
  a multi-face card's top-level `abilities` list is empty). Otherwise, if `name`
  uniquely identifies a face of a single card in `face_names`, returns that
  face's abilities. Returns `:error` for unknown names or ambiguous face
  aliases shared by multiple cards.
  """
  @spec fetch_face_abilities(t(), String.t()) :: {:ok, [map()]} | :error
  def fetch_face_abilities(store, name) do
    case store.by_name[name] do
      nil ->
        with parents when not is_nil(parents) <- store.face_names[name],
             1 <- MapSet.size(parents),
             [parent] <- MapSet.to_list(parents),
             face when not is_nil(face) <-
               Enum.find(store.by_name[parent].faces, &(&1.name == name)) do
          {:ok, Map.get(face, :abilities, [])}
        else
          _ -> :error
        end

      %{faces: [_ | _] = faces, abilities: []} ->
        {:ok, Enum.flat_map(faces, &Map.get(&1, :abilities, []))}

      card ->
        {:ok, card.abilities}
    end
  end

  @doc """
  Computes a deterministic lowercase hex SHA-256 digest of the store's compiled
  indexes (`by_oracle_id`, `by_name`, `predefined_tokens`, `valid_card_names`,
  and `valid_oracle_ids`), independent of map traversal or insertion order.
  """
  @spec snapshot_digest(t()) :: String.t()
  def snapshot_digest(store) do
    ctx = :crypto.hash_update(:crypto.hash_init(:sha256), "preme-card-store-v1")

    [
      store.by_oracle_id,
      store.by_name,
      store.predefined_tokens,
      store.valid_card_names,
      store.valid_oracle_ids
    ]
    |> Enum.reduce(ctx, fn index, acc ->
      :crypto.hash_update(acc, :erlang.term_to_binary(index, [:deterministic]))
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp index_by_name(by_name, low_names, defn, low_priority?) do
    playable_layout? = defn.layout in ["normal", "adventure", "modal_dfc", "split"]

    cond do
      not playable_layout? ->
        {by_name, low_names}

      not Map.has_key?(by_name, defn.name) ->
        next_low = if low_priority?, do: MapSet.put(low_names, defn.name), else: low_names
        {Map.put(by_name, defn.name, defn), next_low}

      not low_priority? and
          (MapSet.member?(low_names, defn.name) or
             (defn.supported? and not Map.fetch!(by_name, defn.name).supported?)) ->
        {Map.put(by_name, defn.name, defn), MapSet.delete(low_names, defn.name)}

      true ->
        {by_name, low_names}
    end
  end

  @doc """
  Adds non-empty traditional card and face names (CR 201.4a–d) to
  `store.valid_card_names`.
  """
  @spec put_valid_card_names(t(), [String.t()]) :: t()
  def put_valid_card_names(%__MODULE__{valid_card_names: names} = store, new_names)
      when is_list(new_names) do
    updated =
      Enum.reduce(new_names, names, fn
        n, acc when is_binary(n) and n != "" -> MapSet.put(acc, n)
        _, acc -> acc
      end)

    %{store | valid_card_names: updated}
  end

  @doc """
  Adds non-empty `oracle_id`s of traditional card records (CR 201.4a) to
  `store.valid_oracle_ids`.

  Records pass the same traditional-card check as `valid_card_names` (any
  Vintage legality status and a non-Conspiracy type line), keyed by `oracle_id`
  so separate halves of a multi-face record cannot satisfy a whole-record check
  by colliding with two other cards' names. This is not a format legality list;
  format deck scope is supplied separately via `Preme.Deck.Pool.from_oracle_ids/2`.
  """
  @spec put_valid_oracle_ids(t(), [String.t()]) :: t()
  def put_valid_oracle_ids(%__MODULE__{valid_oracle_ids: ids} = store, new_ids)
      when is_list(new_ids) do
    updated =
      Enum.reduce(new_ids, ids, fn
        id, acc when is_binary(id) and id != "" -> MapSet.put(acc, id)
        _, acc -> acc
      end)

    %{store | valid_oracle_ids: updated}
  end

  @doc """
  Returns the map of loaded CR 111.10 predefined token definitions keyed by
  atom (for example `%{treasure: %CardDefinition{}, food: %CardDefinition{}}`).
  """
  @spec predefined_tokens(t()) :: %{optional(atom()) => CardDefinition.t()}
  def predefined_tokens(%__MODULE__{predefined_tokens: predef}), do: predef

  @doc """
  Fetches a CR 111.10 predefined token definition by its atom key (such as
  `:treasure`, `:food`, or `:clue`).

  Returns `{:ok, defn}` or `{:error, {:unknown_predefined_token, kind}}`.
  """
  @spec fetch_predefined_token(t(), atom()) ::
          {:ok, CardDefinition.t()} | {:error, {:unknown_predefined_token, atom()}}
  def fetch_predefined_token(%__MODULE__{predefined_tokens: predef}, kind) when is_atom(kind) do
    case Map.fetch(predef, kind) do
      {:ok, defn} -> {:ok, defn}
      :error -> {:error, {:unknown_predefined_token, kind}}
    end
  end

  # CR 111.10 / CR 111.4: Structurally match non-legendary predefined tokens loaded
  # from Scryfall token records and compiled through Preme.Templates.
  defp maybe_index_predefined_token(
         predef,
         %CardDefinition{
           layout: "token",
           supported?: true,
           supertypes: [],
           types: types,
           subtypes: [subtype],
           colors: colors,
           abilities: [_ | _]
         } = defn
       ) do
    expected_name = subtype <> " Token"

    case Map.fetch(@predefined_token_specs, subtype) do
      {:ok, {kind, exp_types, exp_colors}}
      when defn.name == expected_name and not is_map_key(predef, kind) ->
        if types == exp_types and Enum.sort(colors) == Enum.sort(exp_colors) do
          Map.put(predef, kind, defn)
        else
          predef
        end

      _ ->
        predef
    end
  end

  defp maybe_index_predefined_token(predef, _defn), do: predef

  @doc """
  Fetches a playable `%Preme.CardDefinition{}` by exact English name from
  `store.by_name`.

  Returns `{:ok, defn}` or `{:error, {:unknown_card, name}}`.
  """
  @spec fetch_by_name(t(), String.t()) ::
          {:ok, CardDefinition.t()} | {:error, {:unknown_card, String.t()}}
  def fetch_by_name(%__MODULE__{by_name: by_name}, name) when is_binary(name) do
    case Map.fetch(by_name, name) do
      {:ok, defn} -> {:ok, defn}
      :error -> {:error, {:unknown_card, name}}
    end
  end

  @doc """
  Fetches any indexed `%Preme.CardDefinition{}` (card, token, or emblem) by
  `oracle_id` from `store.by_oracle_id`.

  Returns `{:ok, defn}` or `{:error, {:unknown_oracle_id, oracle_id}}`.
  """
  @spec fetch_by_oracle_id(t(), String.t()) ::
          {:ok, CardDefinition.t()} | {:error, {:unknown_oracle_id, String.t()}}
  def fetch_by_oracle_id(%__MODULE__{by_oracle_id: by_id}, oracle_id)
      when is_binary(oracle_id) do
    case Map.fetch(by_id, oracle_id) do
      {:ok, defn} -> {:ok, defn}
      :error -> {:error, {:unknown_oracle_id, oracle_id}}
    end
  end

  # Extracts `:valid_card_names` directly from an option keyword list, falling back to
  # `opts[:card_store].valid_card_names` when present.
  @doc false
  @spec valid_names_from_options(keyword()) :: MapSet.t(String.t()) | nil
  def valid_names_from_options(opts) do
    case Keyword.get(opts, :valid_card_names) do
      %MapSet{} = names ->
        names

      _ ->
        case Keyword.get(opts, :card_store) do
          %{valid_card_names: %MapSet{} = names} -> names
          _ -> nil
        end
    end
  end
end
