defmodule Preme.Subtypes do
  @moduledoc """
  Closed CR 205.3 subtype-set table (rules data, D18), used by layer-4
  type-changing effects (CR 205.1a): a set of new subtypes replaces existing
  subtypes of the same set only, and subtypes whose card type is gone are removed.

  Artifact (205.3g), enchantment (205.3h), land (205.3i), planeswalker (205.3j),
  spell (205.3k), and battle (205.3q) types are listed; creature types (205.3m)
  come from `Preme.Templates.CreatureTypes`. All lists are Comprehensive Rules
  data (D18).
  """

  alias Preme.Templates.CreatureTypes

  @artifact_types MapSet.new(~w(Attraction Blood Bobblehead Book Clue Communicator
    Contraption Equipment Food Fortification Gold Heartwood Incubator Infinity Junk
    Lander Map Mutagen Powerstone Spacecraft Stone Treasure Vehicle Vibranium))

  @enchantment_types MapSet.new(~w(Aura Background Cartouche Case Class Curse Plan Role
    Room Rune Saga Shard Shrine))

  @land_types MapSet.new(~w(Cave Desert Forest Gate Island Lair Locus Mine Mountain Plains Planet
    Power-Plant Sphere Swamp Tower Town) ++ ["Urza’s", "Urza's"])

  # Exact CR 205.3j planeswalker types from data/rules/MagicCompRules.txt (87 entries).
  @planeswalker_types MapSet.new(~w(Ajani Aminatou Angrath Arlinn Arzakon Ashiok Bahamut Basri
    Bolas Calix Chandra Comet Dack Dakkon Daretti Davriel Dellian Dihada Domri Dovin Dyfed
    Ellywick Elminster Elspeth Estrid Feroz Freyalise Garruk Gideon Greensleeves Grist Guff
    Huatli Jace Jared Jaya Jeska Kaito Karn Kasmina Kaya Kiora Koth Liliana Lolth Lukka
    Minsc Mordenkainen Nahiri Narset Niko Nissa Nixilis Oko Quintorius Ral Rowan Saheeli
    Samut Sarkhan Serra Sifa Sivitri Sorin Szat Tamiyo Tasha Teferi Teyo Tezzeret Thomil
    Tibalt Tyvar Ugin Urza Venser Vivien Vraska Vronos Will Windgrace Worzel Wrenn Xenagos
    Yanggu Yanling Zariel))

  @spell_types MapSet.new(~w(Adventure Arcane Lesson Omen Trap))

  # Exact CR 205.3q battle types from data/rules/MagicCompRules.txt.
  @battle_types MapSet.new(~w(Siege))

  @type subtype_set ::
          :creature | :artifact | :enchantment | :land | :spell | :planeswalker | :battle

  @doc """
  Closed membership check for CR 205.3j planeswalker subtypes.
  """
  @spec planeswalker_subtype?(term()) :: boolean()
  def planeswalker_subtype?(subtype) when is_binary(subtype) do
    MapSet.member?(@planeswalker_types, subtype)
  end

  def planeswalker_subtype?(_), do: false

  @doc "Returns the sorted list of all closed CR 205.3j planeswalker subtypes."
  @spec all_planeswalker_subtypes() :: [String.t()]
  def all_planeswalker_subtypes do
    @planeswalker_types |> MapSet.to_list() |> Enum.sort()
  end

  @doc "Closed membership check for CR 205.3k spell subtypes (instants and sorceries)."
  @spec spell_subtype?(term()) :: boolean()
  def spell_subtype?(subtype) when is_binary(subtype) do
    MapSet.member?(@spell_types, subtype)
  end

  def spell_subtype?(_), do: false

  @doc "Returns the sorted list of all closed CR 205.3k spell subtypes."
  @spec all_spell_subtypes() :: [String.t()]
  def all_spell_subtypes do
    @spell_types |> MapSet.to_list() |> Enum.sort()
  end

  @doc "Closed membership check for CR 205.3q battle subtypes."
  @spec battle_subtype?(term()) :: boolean()
  def battle_subtype?(subtype) when is_binary(subtype) do
    MapSet.member?(@battle_types, subtype)
  end

  def battle_subtype?(_), do: false

  @doc "Returns the sorted list of all closed CR 205.3q battle subtypes."
  @spec all_battle_subtypes() :: [String.t()]
  def all_battle_subtypes do
    @battle_types |> MapSet.to_list() |> Enum.sort()
  end

  @doc """
  Closed membership check for non-planeswalker CR 205.3 permanent subtypes
  (`CreatureTypes`, `@land_types`, `@artifact_types`, `@enchantment_types`,
  `@battle_types`).
  """
  @spec non_planeswalker_permanent_subtype?(term()) :: boolean()
  def non_planeswalker_permanent_subtype?(subtype) when is_binary(subtype) do
    CreatureTypes.member?(subtype) or
      MapSet.member?(@land_types, subtype) or
      MapSet.member?(@artifact_types, subtype) or
      MapSet.member?(@enchantment_types, subtype) or
      MapSet.member?(@battle_types, subtype)
  end

  def non_planeswalker_permanent_subtype?(_), do: false

  @doc """
  Closed membership check for CR 205.3 permanent subtypes (`CreatureTypes`,
  `@land_types`, `@artifact_types`, `@enchantment_types`, `@battle_types`,
  `@planeswalker_types`), excluding CR 205.3k `@spell_types`.
  """
  @spec permanent_subtype?(term()) :: boolean()
  def permanent_subtype?(subtype) when is_binary(subtype) do
    non_planeswalker_permanent_subtype?(subtype) or MapSet.member?(@planeswalker_types, subtype)
  end

  def permanent_subtype?(_), do: false

  @doc "Returns the sorted list of all closed CR 205.3 permanent subtypes."
  @spec all_permanent_subtypes() :: [String.t()]
  def all_permanent_subtypes do
    (CreatureTypes.all() ++
       MapSet.to_list(@land_types) ++
       MapSet.to_list(@artifact_types) ++
       MapSet.to_list(@enchantment_types) ++
       MapSet.to_list(@battle_types) ++
       MapSet.to_list(@planeswalker_types))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @invariant_plurals MapSet.new(
                       ~w(Aetherborn Astartes Aurochs Azra Bison Blood Borg Brushwagg Caribou
                          Custodes Dauthi Eldrazi Elk Equipment Ferengi Fish Gith Gold Jellyfish
                          Junk Kavu Kirin Kithkin Kor Lammasu Merfolk Moonfolk Myr Nephilim
                          Plains Samurai Sheep Soltari Spacecraft Squid Starfish Thalakos
                          Treefolk Vedalken Zubera) ++
                         ["C'tan", "C’tan"]
                     )

  @irregular_plurals %{
    "Children" => "Child",
    "Cybermen" => "Cyberman",
    "Fungi" => "Fungus",
    "Homunculi" => "Homunculus",
    "Loci" => "Locus",
    "Mice" => "Mouse",
    "Oxen" => "Ox",
    "Pegasi" => "Pegasus"
  }

  @irregular_singulars MapSet.new(Map.values(@irregular_plurals))

  @doc """
  Maps a plural permanent subtype word (e.g. `"Gates"`, `"Goblins"`, `"Elves"`,
  or invariant plurals such as `"Plains"`, `"Fish"`, `"Equipment"`, `"Brushwagg"`)
  to its singular permanent subtype validated via `permanent_subtype?/1`.

  Rejects singular non-invariant subtypes (e.g. `"Gate"`, `"Elf"`) and
  double-pluralized forms (e.g. `"Plainses"`, `"Equipments"`).
  """
  @spec singularize_permanent_subtype(term()) :: {:ok, String.t()} | :error
  def singularize_permanent_subtype(word) when is_binary(word) and byte_size(word) >= 2 do
    cond do
      MapSet.member?(@invariant_plurals, word) and permanent_subtype?(word) ->
        {:ok, word}

      Map.has_key?(@irregular_plurals, word) ->
        singular = Map.fetch!(@irregular_plurals, word)
        if permanent_subtype?(singular), do: {:ok, singular}, else: :error

      true ->
        singularize_regular_plural(word)
    end
  end

  def singularize_permanent_subtype(_), do: :error

  defp singularize_regular_plural(word) do
    case Enum.find(plural_stem_candidates(word), &regular_singular_candidate?/1) do
      nil -> :error
      singular -> {:ok, singular}
    end
  end

  defp plural_stem_candidates(word) do
    cond do
      String.ends_with?(word, "ves") ->
        base = String.slice(word, 0..-4//1)
        [base <> "f", base <> "fe", String.slice(word, 0..-2//1)]

      String.ends_with?(word, "ies") ->
        [String.slice(word, 0..-4//1) <> "y", String.slice(word, 0..-2//1)]

      String.ends_with?(word, "es") ->
        [String.slice(word, 0..-3//1), String.slice(word, 0..-2//1)]

      String.ends_with?(word, "s") ->
        [String.slice(word, 0..-2//1)]

      true ->
        []
    end
  end

  defp regular_singular_candidate?(candidate) do
    permanent_subtype?(candidate) and
      not MapSet.member?(@invariant_plurals, candidate) and
      not MapSet.member?(@irregular_singulars, candidate)
  end

  @doc "Returns the CR 205.3 subtype set `subtype` belongs to."
  @spec set_of(String.t()) :: subtype_set()
  def set_of(subtype) when is_binary(subtype) do
    cond do
      CreatureTypes.member?(subtype) -> :creature
      MapSet.member?(@land_types, subtype) -> :land
      MapSet.member?(@artifact_types, subtype) -> :artifact
      MapSet.member?(@enchantment_types, subtype) -> :enchantment
      MapSet.member?(@battle_types, subtype) -> :battle
      MapSet.member?(@spell_types, subtype) -> :spell
      true -> :planeswalker
    end
  end

  @doc """
  CR 205.1a: Returns `true` if a subtype of `set` is correlated with a card type
  in `types` (creature types with Creature or Kindred, CR 205.3m).
  """
  @spec correlated?(subtype_set(), [atom()]) :: boolean()
  def correlated?(:creature, types), do: :creature in types or :kindred in types
  def correlated?(:land, types), do: :land in types
  def correlated?(:artifact, types), do: :artifact in types
  def correlated?(:enchantment, types), do: :enchantment in types
  def correlated?(:battle, types), do: :battle in types
  def correlated?(:spell, types), do: :instant in types or :sorcery in types
  def correlated?(:planeswalker, types), do: :planeswalker in types

  @doc """
  CR 205.1a: Replaces the subtypes of each set that `new_subtypes` belong to,
  keeping subtypes of every other set.
  """
  @spec replace_within_sets([String.t()], [String.t()]) :: [String.t()]
  def replace_within_sets(existing, new_subtypes) do
    sets = MapSet.new(new_subtypes, &set_of/1)
    kept = Enum.reject(existing, &MapSet.member?(sets, set_of(&1)))
    Enum.uniq(kept ++ new_subtypes)
  end

  @doc "CR 205.1a: Drops subtypes not correlated with any card type in `types`."
  @spec prune_uncorrelated([String.t()], [atom()]) :: [String.t()]
  def prune_uncorrelated(subtypes, types) do
    Enum.filter(subtypes, &correlated?(set_of(&1), types))
  end
end
