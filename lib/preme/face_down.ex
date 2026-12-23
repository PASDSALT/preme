defmodule Preme.FaceDown do
  @moduledoc """
  Base characteristics for face-down spells and permanents (CR 708.2,
  CR 702.37a, CR 702.168b, CR 701.34a, CR 701.58a).

  Single source of truth shared by `Preme.Layers.Base` (building synthetic
  permanent definitions for `:permanent`) and `Preme.Stack` (overlaying
  cast-time characteristics for `:cast`). All face-down objects covered here
  (morph, megamorph, disguise, manifest, and cloak) are colorless, nameless
  2/2 creatures with no mana cost, subtypes, or printed abilities, except that
  `:disguise` grants `ward {2}` on both the stack and the battlefield while
  `:cloak` grants `ward {2}` on the battlefield only.
  """

  @typedoc "Lifecycle stage for face-down characteristics (`:cast` on the stack vs. `:permanent` on the battlefield)."
  @type stage :: :cast | :permanent

  @ward_keyword {:ward, [{:mana, %{generic: 2}}]}
  @ward_ability %{
    id: :disguise_ward,
    line: 1,
    kind: :keyword,
    keywords: [@ward_keyword]
  }

  @doc """
  Returns `true` if a face-down object of `kind` has `ward {2}` at `stage`
  (`:disguise` at `:cast` or `:permanent`, and `:cloak` at `:permanent`).
  """
  @spec ward?(atom(), stage()) :: boolean()
  def ward?(:disguise, :cast), do: true
  def ward?(kind, :permanent) when kind in [:disguise, :cloak], do: true
  def ward?(_, _), do: false

  @doc """
  Returns the synthetic card-definition cache key for a face-down object of
  `kind` at `stage`: `"face_down:disguise"` when `ward?(kind, stage)` is true
  (covering both `:disguise` and `:cloak` permanents), or `"face_down:morph"`
  otherwise.
  """
  @spec oracle_id(atom(), stage()) :: String.t()
  def oracle_id(kind, stage) do
    if ward?(kind, stage), do: "face_down:disguise", else: "face_down:morph"
  end

  @doc "Returns the base ability list for a face-down object (`ward {2}` or `[]`)."
  @spec abilities(atom(), stage()) :: [map()]
  def abilities(kind, stage) do
    if ward?(kind, stage), do: [@ward_ability], else: []
  end

  @doc "Returns the base keyword set for a face-down object (`ward {2}` or empty)."
  @spec keywords(atom(), stage()) :: MapSet.t()
  def keywords(kind, stage) do
    if ward?(kind, stage), do: MapSet.new([@ward_keyword]), else: MapSet.new()
  end

  @doc "Returns the shared base characteristic map for a 2/2 colorless nameless face-down creature."
  @spec base_fields(atom(), stage()) :: map()
  def base_fields(kind, stage) do
    %{
      name: "",
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: [:creature],
      subtypes: [],
      colors: [],
      power: 2,
      toughness: 2,
      loyalty: nil,
      defense: nil,
      abilities: abilities(kind, stage)
    }
  end

  @doc """
  Returns the field map merged onto `%Preme.Characteristics{}` when casting a
  spell face down onto the stack (`stage == :cast`), adding `names: []` and
  `keywords`.
  """
  @spec cast_characteristics(atom()) :: map()
  def cast_characteristics(kind) do
    kind
    |> base_fields(:cast)
    |> Map.merge(%{names: [], keywords: keywords(kind, :cast)})
  end
end
