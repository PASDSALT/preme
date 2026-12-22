defmodule Preme.FaceDown do
  @moduledoc """
  CR 708.2, 702.168b and 701.58a. Single owner for the base characteristics of
  face-down spells and permanents. Disguise grants ward {2} on both the stack
  and the battlefield; cloak applies on the battlefield only.
  """

  @type stage :: :cast | :permanent

  @ward_keyword {:ward, [{:mana, %{generic: 2}}]}
  @ward_ability %{
    id: :disguise_ward,
    line: 1,
    kind: :keyword,
    keywords: [@ward_keyword]
  }

  @spec ward?(atom(), stage()) :: boolean()
  def ward?(:disguise, :cast), do: true
  def ward?(kind, :permanent) when kind in [:disguise, :cloak], do: true
  def ward?(_, _), do: false

  @spec oracle_id(atom(), stage()) :: String.t()
  def oracle_id(kind, stage) do
    if ward?(kind, stage), do: "face_down:disguise", else: "face_down:morph"
  end

  @spec abilities(atom(), stage()) :: [map()]
  def abilities(kind, stage) do
    if ward?(kind, stage), do: [@ward_ability], else: []
  end

  @spec keywords(atom(), stage()) :: MapSet.t()
  def keywords(kind, stage) do
    if ward?(kind, stage), do: MapSet.new([@ward_keyword]), else: MapSet.new()
  end

  @doc "Shared base characteristics for a 2/2 colorless nameless face-down creature."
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

  @doc "Fields applied onto `%Characteristics{}` when casting a spell face down."
  @spec cast_characteristics(atom()) :: map()
  def cast_characteristics(kind) do
    kind
    |> base_fields(:cast)
    |> Map.merge(%{names: [], keywords: keywords(kind, :cast)})
  end
end
