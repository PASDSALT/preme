defmodule Preme.Subtypes do
  @moduledoc """
  Closed Comprehensive Rules subtype taxonomy (CR 205.3) and subtype-set
  helpers for layer-4 type-changing effects and template compilation.

  Under CR 205.1a and CR 205.3d, setting subtypes replaces existing subtypes
  only within the same subtype set, and any subtype whose correlated card type
  is no longer present is removed. `Preme.Layers` and `Preme.Layers.Base` use
  `replace_within_sets/2`, `prune_uncorrelated/2`, and `correlated?/2` to
  enforce those invariants, while `Preme.Templates.*` uses the membership
  predicates and `singularize_permanent_subtype/1` to validate subtype words
  in oracle text.

  Covers all seven CR 205.3 subtype sets:

  - `:artifact` — CR 205.3g
  - `:enchantment` — CR 205.3h
  - `:land` — CR 205.3i (accepts both straight and curly apostrophe forms of `"Urza's"`)
  - `:planeswalker` — CR 205.3j (87 subtypes)
  - `:spell` — CR 205.3k (correlated with instants and sorceries)
  - `:creature` — CR 205.3m (delegated to `Preme.Templates.CreatureTypes`, correlated with creatures and kindred)
  - `:battle` — CR 205.3q
  """

  alias Preme.Templates.CreatureTypes

  # CR 205.3g artifact subtypes.
  @artifact_types MapSet.new(~w(Attraction Blood Bobblehead Book Clue Communicator
    Contraption Equipment Food Fortification Gold Heartwood Incubator Infinity Junk
    Lander Map Mutagen Powerstone Spacecraft Stone Treasure Vehicle Vibranium))

  # CR 205.3h enchantment subtypes.
  @enchantment_types MapSet.new(~w(Aura Background Cartouche Case Class Curse Plan Role
    Room Rune Saga Shard Shrine))

  # CR 205.3i land subtypes (both typographic and ASCII apostrophes for "Urza's").
  @land_types MapSet.new(~w(Cave Desert Forest Gate Island Lair Locus Mine Mountain Plains Planet
    Power-Plant Sphere Swamp Tower Town) ++ ["Urza’s", "Urza's"])

  # CR 205.3j planeswalker subtypes (87 entries).
  @planeswalker_types MapSet.new(~w(Ajani Aminatou Angrath Arlinn Arzakon Ashiok Bahamut Basri
    Bolas Calix Chandra Comet Dack Dakkon Daretti Davriel Dellian Dihada Domri Dovin Dyfed
    Ellywick Elminster Elspeth Estrid Feroz Freyalise Garruk Gideon Greensleeves Grist Guff
    Huatli Jace Jared Jaya Jeska Kaito Karn Kasmina Kaya Kiora Koth Liliana Lolth Lukka
    Minsc Mordenkainen Nahiri Narset Niko Nissa Nixilis Oko Quintorius Ral Rowan Saheeli
    Samut Sarkhan Serra Sifa Sivitri Sorin Szat Tamiyo Tasha Teferi Teyo Tezzeret Thomil
    Tibalt Tyvar Ugin Urza Venser Vivien Vraska Vronos Will Windgrace Worzel Wrenn Xenagos
    Yanggu Yanling Zariel))

  # CR 205.3k spell subtypes (shared by instants and sorceries).
  @spell_types MapSet.new(~w(Adventure Arcane Lesson Omen Trap))

  # CR 205.3q battle subtypes.
  @battle_types MapSet.new(~w(Siege))

  @typedoc """
  One of the seven disjoint CR 205.3 subtype categories used for type
  correlation and within-set replacement (CR 205.1a).
  """
  @type subtype_set ::
          :creature | :artifact | :enchantment | :land | :spell | :planeswalker | :battle

  @doc """
  Returns `true` if `subtype` is a closed CR 205.3j planeswalker subtype.

  Returns `false` for non-binary inputs.
  """
  @spec planeswalker_subtype?(term()) :: boolean()
  def planeswalker_subtype?(subtype) when is_binary(subtype) do
    MapSet.member?(@planeswalker_types, subtype)
  end

  def planeswalker_subtype?(_), do: false

  @doc """
  Returns all closed CR 205.3j planeswalker subtypes in alphabetical order.
  """
  @spec all_planeswalker_subtypes() :: [String.t()]
  def all_planeswalker_subtypes do
    @planeswalker_types |> MapSet.to_list() |> Enum.sort()
  end

  @doc """
  Returns `true` if `subtype` is a closed CR 205.3k spell subtype (instants
  and sorceries).

  Returns `false` for non-binary inputs.
  """
  @spec spell_subtype?(term()) :: boolean()
  def spell_subtype?(subtype) when is_binary(subtype) do
    MapSet.member?(@spell_types, subtype)
  end

  def spell_subtype?(_), do: false

  @doc """
  Returns all closed CR 205.3k spell subtypes in alphabetical order.
  """
  @spec all_spell_subtypes() :: [String.t()]
  def all_spell_subtypes do
    @spell_types |> MapSet.to_list() |> Enum.sort()
  end

  @doc """
  Returns `true` if `subtype` is a closed CR 205.3q battle subtype.

  Returns `false` for non-binary inputs.
  """
  @spec battle_subtype?(term()) :: boolean()
  def battle_subtype?(subtype) when is_binary(subtype) do
    MapSet.member?(@battle_types, subtype)
  end

  def battle_subtype?(_), do: false

  @doc """
  Returns all closed CR 205.3q battle subtypes in alphabetical order.
  """
  @spec all_battle_subtypes() :: [String.t()]
  def all_battle_subtypes do
    @battle_types |> MapSet.to_list() |> Enum.sort()
  end

  @doc """
  Returns `true` if `subtype` is a non-planeswalker CR 205.3 permanent subtype.

  Checks creature (CR 205.3m), land (CR 205.3i), artifact (CR 205.3g),
  enchantment (CR 205.3h), and battle (CR 205.3q) subtypes, excluding
  planeswalker and spell subtypes. Returns `false` for non-binary inputs.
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
  Returns `true` if `subtype` is any CR 205.3 permanent subtype (creature,
  land, artifact, enchantment, battle, or planeswalker), excluding CR 205.3k
  spell subtypes.

  Returns `false` for non-binary inputs.
  """
  @spec permanent_subtype?(term()) :: boolean()
  def permanent_subtype?(subtype) when is_binary(subtype) do
    non_planeswalker_permanent_subtype?(subtype) or MapSet.member?(@planeswalker_types, subtype)
  end

  def permanent_subtype?(_), do: false

  @doc """
  Returns the deduplicated, alphabetically sorted list of all CR 205.3
  permanent subtypes (excluding spell subtypes).
  """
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

  # Permanent subtypes whose plural form is identical to their singular form.
  # Listed explicitly so `singularize_permanent_subtype/1` accepts the bare form
  # and rejects invalidly suffixed forms like `"Plainses"` or `"Equipments"`.
  @invariant_plurals MapSet.new(
                       ~w(Aetherborn Astartes Aurochs Azra Bison Blood Borg Brushwagg Caribou
                          Custodes Dauthi Eldrazi Elk Equipment Ferengi Fish Gith Gold Jellyfish
                          Junk Kavu Kirin Kithkin Kor Lammasu Merfolk Moonfolk Myr Nephilim
                          Plains Samurai Sheep Soltari Spacecraft Squid Starfish Thalakos
                          Treefolk Vedalken Zubera) ++
                         ["C'tan", "C’tan"]
                     )

  # Irregular plural -> singular mappings that regular English suffix stripping
  # cannot recover cleanly.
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
  Maps a plural permanent subtype word to `{:ok, singular}`, validated against
  `permanent_subtype?/1`.

  Handles regular English plural suffixes (`-s`, `-es`, `-ies`, `-ves`, e.g.
  `"Gates"`, `"Goblins"`, `"Elves"`), irregular plurals (`"Mice"`, `"Loci"`,
  `"Pegasi"`, `"Fungi"`, `"Oxen"`, `"Children"`, `"Cybermen"`, `"Homunculi"`),
  and invariant plurals (`"Plains"`, `"Fish"`, `"Equipment"`, `"Treefolk"`).

  Returns `:error` for non-binaries, strings shorter than 2 bytes, spell
  subtypes, singular forms of non-invariant subtypes (e.g. `"Gate"`, `"Elf"`),
  and invalidly suffixed forms of invariant or irregular subtypes (e.g.
  `"Plainses"`, `"Equipments"`, `"Mouses"`).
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

  # Exclude invariant and irregular singulars so forms like `"Equipments"` or
  # `"Mouses"` are never accepted through regular suffix stripping.
  defp regular_singular_candidate?(candidate) do
    permanent_subtype?(candidate) and
      not MapSet.member?(@invariant_plurals, candidate) and
      not MapSet.member?(@irregular_singulars, candidate)
  end

  @doc """
  Returns the CR 205.3 `t:subtype_set/0` that `subtype` belongs to.

  Checks creature, land, artifact, enchantment, battle, and spell sets in order
  and returns `:planeswalker` for any remaining binary. Callers with unvalidated
  strings should check `permanent_subtype?/1`, `planeswalker_subtype?/1`, or
  `spell_subtype?/1` first.
  """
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
  Returns `true` if subtypes in `set` are correlated with at least one card
  type in `types` (CR 205.1a, CR 205.3d).

  Creature subtypes correlate with `:creature` or `:kindred` (CR 205.3m);
  spell subtypes correlate with `:instant` or `:sorcery` (CR 205.3k); all
  other sets correlate with their identically named card type.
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
  Replaces every subtype in `existing` that belongs to the same
  `t:subtype_set/0` as any subtype in `new_subtypes`, keeping subtypes from
  all other sets (CR 205.1a).

  Returns the kept existing subtypes followed by `new_subtypes`, deduplicated.
  """
  @spec replace_within_sets([String.t()], [String.t()]) :: [String.t()]
  def replace_within_sets(existing, new_subtypes) do
    sets = MapSet.new(new_subtypes, &set_of/1)
    kept = Enum.reject(existing, &MapSet.member?(sets, set_of(&1)))
    Enum.uniq(kept ++ new_subtypes)
  end

  @doc """
  Drops every subtype in `subtypes` whose `t:subtype_set/0` is not correlated
  with any card type in `types` (CR 205.1a, CR 205.3d).
  """
  @spec prune_uncorrelated([String.t()], [atom()]) :: [String.t()]
  def prune_uncorrelated(subtypes, types) do
    Enum.filter(subtypes, &correlated?(set_of(&1), types))
  end
end
