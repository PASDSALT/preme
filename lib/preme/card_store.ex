defmodule Preme.CardStore do
  @moduledoc """
  Immutable runtime index of Scryfall card definitions, kept outside `%Preme.GameState{}`.

  All records (including tokens and emblems) are indexed by `oracle_id`, while
  `by_name` indexes only normal-layout cards so token entries never overwrite
  cards of the same name (D1, D18).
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

  @spec new([CardDefinition.t()]) :: t()
  def new(defs) when is_list(defs) do
    Enum.reduce(defs, %__MODULE__{}, fn %CardDefinition{} = defn, acc ->
      put(acc, defn)
    end)
  end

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

  @doc "Exact card names win. Ambiguous face aliases have no unique lookup."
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

  @doc "SHA-256 of the compiled store, independent of map traversal and insertion order."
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

  # CR 201.4a: `valid_oracle_ids` names the `oracle_id`s of the loaded Scryfall records that are
  # printed Magic cards under the same test as `valid_card_names` (any vintage legality, a type
  # line that is not a Conspiracy card). Unlike `valid_card_names` it identifies one record rather
  # than a name, so it cannot be satisfied by the separate halves of a multi-face record whose
  # names happen to collide with two other cards' names. It is *not* the Vintage format's
  # legality list: format scope is a list of `oracle_id`s (D1, D14), which is how
  # `Preme.Deck.Pool.from_oracle_ids/2` is built.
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
  CR 111.10: Returns the map of loaded Scryfall predefined token definitions
  (`%{treasure: %CardDefinition{}, food: %CardDefinition{}}`).
  """
  @spec predefined_tokens(t()) :: %{optional(atom()) => CardDefinition.t()}
  def predefined_tokens(%__MODULE__{predefined_tokens: predef}), do: predef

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

  @spec fetch_by_name(t(), String.t()) ::
          {:ok, CardDefinition.t()} | {:error, {:unknown_card, String.t()}}
  def fetch_by_name(%__MODULE__{by_name: by_name}, name) when is_binary(name) do
    case Map.fetch(by_name, name) do
      {:ok, defn} -> {:ok, defn}
      :error -> {:error, {:unknown_card, name}}
    end
  end

  @spec fetch_by_oracle_id(t(), String.t()) ::
          {:ok, CardDefinition.t()} | {:error, {:unknown_oracle_id, String.t()}}
  def fetch_by_oracle_id(%__MODULE__{by_oracle_id: by_id}, oracle_id)
      when is_binary(oracle_id) do
    case Map.fetch(by_id, oracle_id) do
      {:ok, defn} -> {:ok, defn}
      :error -> {:error, {:unknown_oracle_id, oracle_id}}
    end
  end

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
