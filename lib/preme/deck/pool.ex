defmodule Preme.Deck.Pool do
  @moduledoc """
  Immutable pool of traditional Magic cards indexed by exact English Oracle name for
  constructed deck validation (`Preme.Deck`, CR 100.2, 100.2d, 108.2a–b, 114.5, 205.2a,
  713.1b, 713.5a, 718.1, D14).

  Two distinct predicates live here:

    * `eligible_card?/1` — deck-legality scope: the definition is a traditional Magic card
      that may appear in a constructed deck list. Under D14 (2026-12-10) the scope is
      membership in the Vintage card pool (`data/derived/pool.json`), so a card the engine
      cannot compile or play yet is still in scope.
    * `playable_card?/1` — gameplay playability: eligible, compiled (`supported?: true`),
      and on a layout `Preme.CardLoader` compiles. `Preme.Engine.new_game/1` and
      `from_supported/1` require this.

  Both filter out tokens, emblems, nontraditional cards, combined meld back faces
  (CR 713.1b, 713.5a), and malformed definitions (D18).
  """

  alias Preme.CardDefinition
  alias Preme.CardStore

  # Every traditional Magic card layout present in `data/derived/pool.json`. Excludes
  # "token", "emblem", "double_faced_token", "art_series", "planar", "scheme", "vanguard",
  # "augment", and "host", none of which is a card you may put in a deck (CR 108.2b, 114.5).
  @traditional_layouts [
    "adventure",
    "case",
    "class",
    "flip",
    "leveler",
    "meld",
    "modal_dfc",
    "mutate",
    "normal",
    "prepare",
    "prototype",
    "saga",
    "split",
    "transform"
  ]

  # The layouts `Preme.CardLoader` compiles for gameplay.
  @playable_layouts ["normal", "adventure", "modal_dfc", "split"]

  @traditional_types [
    :artifact,
    :battle,
    :creature,
    :enchantment,
    :instant,
    :kindred,
    :land,
    :planeswalker,
    :sorcery
  ]
  @nontraditional_subtypes ["Attraction", "Contraption"]

  @type t :: %__MODULE__{
          cards: %{optional(String.t()) => CardDefinition.t()}
        }

  defstruct cards: %{}

  @doc """
  Returns `true` iff `defn` is a traditional Magic card that may appear in a player's main
  deck (CR 100.2, 100.2d, 108.2a–b, 114.5, 205.2a, 713.1b, 713.5a, 718.1, D14), whether or not
  the engine can compile it yet.
  """
  @spec eligible_card?(term()) :: boolean()
  def eligible_card?(%CardDefinition{
        layout: layout,
        name: name,
        meld_result?: false,
        supertypes: supertypes,
        types: types,
        subtypes: subtypes,
        abilities: abilities,
        deck_rules: deck_rules,
        unreadable_deck_rules: unreadable_deck_rules
      })
      when layout in @traditional_layouts and is_binary(name) and name != "" do
    proper_list?(supertypes) and
      proper_list?(abilities) and
      proper_list?(deck_rules) and
      proper_list?(unreadable_deck_rules) and
      traditional_types?(types) and
      eligible_subtypes?(subtypes)
  end

  def eligible_card?(_), do: false

  @doc """
  Returns `true` iff `defn` is in scope *and* the engine can actually play it: eligible,
  compiled (`supported?: true`), and on a layout `Preme.CardLoader` compiles.
  """
  @spec playable_card?(term()) :: boolean()
  def playable_card?(%CardDefinition{layout: layout, supported?: supported?} = defn)
      when supported? == true and layout in @playable_layouts do
    eligible_card?(defn)
  end

  def playable_card?(_), do: false

  defp proper_list?(list), do: is_list(list) and not List.improper?(list)

  # CR 108.2a / CR 205.1 / CR 205.2a: A card with no card type is not a traditional card you may
  # deck-build.
  defp traditional_types?(types) when is_list(types) do
    types != [] and not List.improper?(types) and Enum.all?(types, &(&1 in @traditional_types))
  end

  defp traditional_types?(_), do: false

  defp eligible_subtypes?(subtypes) do
    proper_list?(subtypes) and not Enum.any?(subtypes, &(&1 in @nontraditional_subtypes))
  end

  @doc """
  Builds a pool containing every gameplay-ready traditional Magic card in `store`
  (`playable_card?/1`).

  When the store was loaded from Scryfall bulk data, a card must be a printed Magic card
  (CR 201.4a): `store.valid_oracle_ids` — the `oracle_id`s of the loaded records that pass the
  same test `Preme.CardLoader` applies to `valid_card_names` (any vintage legality, a type line
  that is not a Conspiracy card) — decides it, so the separate halves of a multi-face record
  cannot admit a record that is not itself a card. `store.valid_card_names` is the fallback when
  only names were supplied; it is face-aware, because `CardStore` indexes a multi-face card under
  its combined `"Face1 // Face2"` name while `Preme.CardLoader` records each face's own name and
  CR 201.4a–d makes every face name choosable. Neither set is the Vintage format's legality list:
  deck scope is a list of `oracle_id`s from the format's own pool (`from_oracle_ids/2`, D1, D14),
  and this store-side test only excludes records that are not cards at all.
  """
  @spec from_supported(CardStore.t()) :: t()
  def from_supported(%CardStore{
        by_name: by_name,
        valid_card_names: valid_names,
        valid_oracle_ids: valid_ids
      }) do
    cards =
      Enum.reduce(by_name, %{}, fn {name, defn}, acc ->
        if playable_card?(defn) and traditional_record?(defn, name, valid_ids, valid_names) do
          Map.put(acc, name, defn)
        else
          acc
        end
      end)

    %__MODULE__{cards: cards}
  end

  # Whole-record test when the loader supplied `oracle_id`s; otherwise the name test, which is
  # face-aware because a multi-face card is indexed under its combined name.
  defp traditional_record?(defn, name, valid_ids, valid_names) do
    cond do
      MapSet.size(valid_ids) > 0 -> ids_name_traditional?(defn, valid_ids)
      MapSet.size(valid_names) > 0 -> names_name_traditional?(defn, name, valid_names)
      true -> true
    end
  end

  defp ids_name_traditional?(%CardDefinition{oracle_id: oid}, valid_ids)
       when is_binary(oid) and oid != "",
       do: MapSet.member?(valid_ids, oid)

  defp ids_name_traditional?(_defn, _valid_ids), do: false

  defp names_name_traditional?(%CardDefinition{faces: []}, name, valid_names) do
    MapSet.member?(valid_names, name)
  end

  defp names_name_traditional?(%CardDefinition{faces: faces}, _name, valid_names) do
    Enum.all?(faces, &MapSet.member?(valid_names, &1.name))
  end

  @doc """
  Builds a pool from `store` restricted to the given `oracle_ids`, keeping only traditional
  Magic cards (`eligible_card?/1`) whether or not they compile.
  """
  @spec from_oracle_ids(CardStore.t(), Enumerable.t(String.t())) :: t()
  def from_oracle_ids(%CardStore{} = store, oracle_ids) do
    cards =
      Enum.reduce(oracle_ids, %{}, fn oid, acc ->
        case fetch_eligible_by_oracle_id(store, oid) do
          {:ok, defn} -> Map.put_new(acc, defn.name, defn)
          :skip -> acc
        end
      end)

    %__MODULE__{cards: cards}
  end

  @doc """
  Builds a pool directly from a list of `%Preme.CardDefinition{}` records, keeping only
  traditional Magic cards (`eligible_card?/1`).
  """
  @spec from_definitions([CardDefinition.t()]) :: t()
  def from_definitions(defs) when is_list(defs) do
    cards =
      Enum.reduce(defs, %{}, fn defn, acc ->
        if eligible_card?(defn) do
          Map.put_new(acc, defn.name, defn)
        else
          acc
        end
      end)

    %__MODULE__{cards: cards}
  end

  @doc """
  Returns `true` if `name` is in `pool`.
  """
  @spec member?(t(), String.t()) :: boolean()
  def member?(%__MODULE__{cards: cards}, name) when is_binary(name) do
    Map.has_key?(cards, name)
  end

  @doc """
  Fetches the `%Preme.CardDefinition{}` for `name` from `pool`.
  """
  @spec fetch(t(), String.t()) :: {:ok, CardDefinition.t()} | :error
  def fetch(%__MODULE__{cards: cards}, name) when is_binary(name) do
    Map.fetch(cards, name)
  end

  @doc """
  Returns the number of distinct cards in `pool`.
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{cards: cards}), do: map_size(cards)

  defp fetch_eligible_by_oracle_id(store, oid) when is_binary(oid) do
    case CardStore.fetch_by_oracle_id(store, oid) do
      {:ok, defn} ->
        if eligible_card?(defn), do: {:ok, defn}, else: :skip

      {:error, _} ->
        :skip
    end
  end

  defp fetch_eligible_by_oracle_id(_store, _oid), do: :skip
end
