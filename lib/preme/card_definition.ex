defmodule Preme.CardDefinition do
  @moduledoc """
  Static printed characteristics and compiled abilities loaded at run time from
  Scryfall bulk card data.

  A `%Preme.CardDefinition{}` is immutable once constructed by `Preme.CardLoader`
  and serves as the blueprint for in-game objects and deck-legality checks:

    * `oracle_id`, `name`, and `layout` identify the Scryfall record.
    * `meld_result?` tags the combined back face of a meld pair (CR 713.1b,
      CR 713.5a), which Scryfall emits as its own `"meld"` layout record but is
      not a standalone card that may be included in a deck (CR 108.2a).
    * `faces` holds per-face printed characteristics and line-offset compiled
      abilities for multi-face layouts (`"adventure"`, `"modal_dfc"`,
      `"split"`). Top-level fields mirror face 1; use `effective_base/3` to
      resolve zone- and face-dependent printed characteristics.
    * `station_pt` stores a station card's printed power and toughness while
      leaving `power` and `toughness` `nil` off-battlefield and below threshold
      (CR 722.2c).
    * `deck_rules` and `unreadable_deck_rules` carry the card's
      deck-construction copy limits (CR 100.2a), extracted through
      `Preme.Templates.extract_deck_rules/3` independently of whether the
      card's other lines compile, so `Preme.Deck` can validate legality for
      cards the engine cannot play yet.
    * `supported?` and `unsupported_reason` record whether every ability line
      compiled cleanly for gameplay.
  """

  alias Preme.IR
  alias Preme.ManaCost

  @typedoc "CR 205.4 supertype atom."
  @type supertype :: :basic | :legendary | :snow | :world | :ongoing

  @typedoc "CR 205.2 card type atom (`\"Tribal\"` normalizes to `:kindred`)."
  @type card_type ::
          :artifact
          | :battle
          | :conspiracy
          | :creature
          | :dungeon
          | :enchantment
          | :instant
          | :kindred
          | :land
          | :phenomenon
          | :plane
          | :planeswalker
          | :scheme
          | :sorcery
          | :vanguard

  @typedoc "Printed numeric stat, dynamic expression string (such as `\"*\"` or `\"1+*\"`), or `nil`."
  @type stat_value :: integer() | {:dynamic, String.t()} | nil

  @typedoc "1-based `{line, normalized_text}` pair for a deck-construction line that could not be read unambiguously."
  @type unreadable_deck_rule :: {pos_integer(), String.t()}

  @typedoc """
  Printed characteristics and compiled abilities of a single card face,
  including its `line_offset` and `raw_line_count` within multi-face text.
  """
  @type face_def :: %{
          required(:name) => String.t(),
          required(:mana_cost) => ManaCost.normalized() | nil,
          required(:mana_value) => non_neg_integer(),
          required(:supertypes) => [supertype()],
          required(:types) => [card_type()],
          required(:subtypes) => [String.t()],
          required(:colors) => [ManaCost.card_color()],
          required(:power) => stat_value(),
          required(:toughness) => stat_value(),
          required(:station_pt) => {integer(), integer()} | nil,
          required(:loyalty) => stat_value(),
          optional(:defense) => stat_value(),
          required(:oracle_text) => String.t(),
          required(:stripped_text) => String.t(),
          required(:abilities) => [term()],
          required(:line_offset) => non_neg_integer(),
          required(:raw_line_count) => non_neg_integer()
        }

  @typedoc "Immutable card, token, or emblem definition struct."
  @type t :: %__MODULE__{
          oracle_id: String.t(),
          name: String.t(),
          layout: String.t(),
          meld_result?: boolean(),
          mana_cost: ManaCost.normalized() | nil,
          mana_value: non_neg_integer(),
          supertypes: [supertype()],
          types: [card_type()],
          subtypes: [String.t()],
          colors: [ManaCost.card_color()],
          power: stat_value(),
          toughness: stat_value(),
          station_pt: {integer(), integer()} | nil,
          loyalty: stat_value(),
          defense: stat_value(),
          oracle_text: String.t(),
          stripped_text: String.t(),
          abilities: [term()],
          faces: [face_def()],
          deck_rules: [IR.Op.deck_rule()],
          unreadable_deck_rules: [unreadable_deck_rule()],
          supported?: boolean(),
          unsupported_reason: term()
        }

  @enforce_keys [:oracle_id, :name, :layout]
  defstruct [
    :oracle_id,
    :name,
    :layout,
    meld_result?: false,
    mana_cost: nil,
    mana_value: 0,
    supertypes: [],
    types: [],
    subtypes: [],
    colors: [],
    power: nil,
    toughness: nil,
    station_pt: nil,
    loyalty: nil,
    defense: nil,
    oracle_text: "",
    stripped_text: "",
    abilities: [],
    faces: [],
    deck_rules: [],
    unreadable_deck_rules: [],
    supported?: false,
    unsupported_reason: nil
  ]

  @color_order Preme.ManaTypes.colors()

  @doc """
  Returns `{:ok, face_def}` for a 1-based face index (`1` or `2` on multi-face
  cards), synthesizing a face view from top-level fields when `faces` is empty
  and `face == 1`. Returns `:error` if the face index is out of range.
  """
  @spec face_at(t(), pos_integer()) :: {:ok, face_def()} | :error
  def face_at(%__MODULE__{faces: [_ | _] = faces}, face) when is_integer(face) and face >= 1 do
    case Enum.at(faces, face - 1) do
      nil -> :error
      f -> {:ok, f}
    end
  end

  def face_at(%__MODULE__{faces: []} = card, 1) do
    {:ok,
     %{
       name: card.name,
       mana_cost: card.mana_cost,
       mana_value: card.mana_value,
       supertypes: card.supertypes,
       types: card.types,
       subtypes: card.subtypes,
       colors: card.colors,
       power: card.power,
       toughness: card.toughness,
       station_pt: card.station_pt,
       loyalty: card.loyalty,
       defense: card.defense,
       oracle_text: card.oracle_text,
       stripped_text: card.stripped_text,
       abilities: card.abilities,
       line_offset: 0,
       raw_line_count: length(oracle_lines(card.oracle_text))
     }}
  end

  def face_at(%__MODULE__{}, _face), do: :error

  @doc """
  Returns `{effective_card, split_names}` representing the printed
  characteristics of `card` in `zone` with `active_face` (CR 709.3–709.4,
  CR 712.6, CR 716.3–716.4).

    * Single-face cards (`faces: []`) and other layouts return `{card, nil}`.
    * `"adventure"` cards use face 2 on `:stack` when `active_face == 2` and
      face 1 everywhere else.
    * `"modal_dfc"` cards use face 1 or face 2 on `:stack` and `:battlefield`
      according to `active_face`, and face 1 in all other zones.
    * `"split"` cards use the cast half on `:stack` when `active_face` is `1`
      or `2`; off the stack (or on `:stack` with `active_face == :both`, e.g.
      fused spells under CR 702.102d) they return a merged `%CardDefinition{}`
      combining mana costs, mana values, types, colors, and abilities, paired
      with `split_names = [f1.name, f2.name]`.
  """
  @spec effective_base(t(), term(), pos_integer() | :both) :: {t(), [String.t()] | nil}
  def effective_base(%__MODULE__{faces: []} = card, _zone, _active_face), do: {card, nil}

  def effective_base(%__MODULE__{layout: "adventure", faces: [_f1, f2]} = card, :stack, 2) do
    {apply_face(card, f2), nil}
  end

  def effective_base(
        %__MODULE__{layout: "adventure", faces: [f1 | _]} = card,
        _zone,
        _active_face
      ) do
    {apply_face(card, f1), nil}
  end

  def effective_base(
        %__MODULE__{layout: "modal_dfc", faces: [f1, f2]} = card,
        zone,
        active_face
      )
      when zone in [:stack, :battlefield] do
    face = if active_face == 2, do: f2, else: f1
    {apply_face(card, face), nil}
  end

  def effective_base(
        %__MODULE__{layout: "modal_dfc", faces: [f1 | _]} = card,
        _zone,
        _active_face
      ) do
    {apply_face(card, f1), nil}
  end

  def effective_base(%__MODULE__{layout: "split", faces: [f1, f2]} = card, :stack, active_face)
      when active_face in [1, 2] do
    face = if active_face == 2, do: f2, else: f1
    {apply_face(card, face), nil}
  end

  def effective_base(%__MODULE__{layout: "split", faces: [f1, f2]} = card, _zone, _active_face) do
    combined_cost = merge_optional_mana_costs(f1.mana_cost, f2.mana_cost)
    combined_colors = union_colors(f1.colors, f2.colors)

    combined = %{
      card
      | name: card.name,
        mana_cost: combined_cost,
        mana_value: f1.mana_value + f2.mana_value,
        supertypes: Enum.uniq(f1.supertypes ++ f2.supertypes),
        types: Enum.uniq(f1.types ++ f2.types),
        subtypes: Enum.uniq(f1.subtypes ++ f2.subtypes),
        colors: combined_colors,
        power: nil,
        toughness: nil,
        loyalty: nil,
        defense: nil,
        abilities: f1.abilities ++ f2.abilities
    }

    {combined, [f1.name, f2.name]}
  end

  def effective_base(%__MODULE__{} = card, _zone, _active_face), do: {card, nil}

  @doc """
  Returns `true` iff `card` is an adventurer card with alternative adventure
  characteristics on its second face (CR 716.2a). Returns `false` for `nil` and
  all other layouts.
  """
  @spec has_adventure?(t() | nil) :: boolean()
  def has_adventure?(%__MODULE__{layout: "adventure", faces: [_f1, %{subtypes: sts}]}),
    do: "Adventure" in sts

  def has_adventure?(_), do: false

  @doc """
  Returns the non-empty `oracle_text` lines of `card` across all faces in face
  order, splitting on `\\r?\\n`.
  """
  @spec all_oracle_lines(t()) :: [String.t()]
  def all_oracle_lines(%__MODULE__{faces: [_ | _] = faces}) do
    Enum.flat_map(faces, &oracle_lines(&1.oracle_text))
  end

  def all_oracle_lines(%__MODULE__{oracle_text: text}), do: oracle_lines(text)

  @doc """
  Copies a single `face_def`'s printed characteristics and compiled abilities
  onto `card` while retaining `oracle_id`, `layout`, `faces`, `meld_result?`,
  deck-construction rules, and support status.
  """
  @spec apply_face(t(), face_def()) :: t()
  def apply_face(%__MODULE__{} = card, %{} = face) do
    %{
      card
      | name: face.name,
        mana_cost: face.mana_cost,
        mana_value: face.mana_value,
        supertypes: face.supertypes,
        types: face.types,
        subtypes: face.subtypes,
        colors: face.colors,
        power: face.power,
        toughness: face.toughness,
        station_pt: Map.get(face, :station_pt),
        loyalty: face.loyalty,
        defense: Map.get(face, :defense),
        oracle_text: face.oracle_text,
        stripped_text: face.stripped_text,
        abilities: face.abilities
    }
  end

  defp oracle_lines(text) when is_binary(text), do: String.split(text, ~r/\r?\n/, trim: true)
  defp oracle_lines(_), do: []

  defp merge_optional_mana_costs(nil, nil), do: nil
  defp merge_optional_mana_costs(c1, nil), do: c1
  defp merge_optional_mana_costs(nil, c2), do: c2
  defp merge_optional_mana_costs(c1, c2), do: ManaCost.merge(c1, c2)

  defp union_colors(c1, c2) do
    set = MapSet.new(c1 ++ c2)
    Enum.filter(@color_order, &MapSet.member?(set, &1))
  end
end
