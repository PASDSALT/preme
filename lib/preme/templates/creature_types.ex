defmodule Preme.Templates.CreatureTypes do
  @moduledoc """
  Closed CR 205.3m creature-type table (2026-11-06 Comprehensive Rules).

  Used to validate creature subtypes in template slots (`if_condition`,
  `creature_token_spec`) without minting runtime atoms or hardcoding card data.
  """

  # Exact CR 205.3m list from data/rules/MagicCompRules.txt (effective 2026-11-06).
  @single_word_types MapSet.new([
                       "Advisor",
                       "Aenar",
                       "Aetherborn",
                       "Alien",
                       "Ally",
                       "Andorian",
                       "Android",
                       "Angel",
                       "Antelope",
                       "Ape",
                       "Archer",
                       "Archon",
                       "Armadillo",
                       "Army",
                       "Artificer",
                       "Assassin",
                       "Assembly-Worker",
                       "Astartes",
                       "Atog",
                       "Aurochs",
                       "Avatar",
                       "Azra",
                       "Badger",
                       "Bajoran",
                       "Balloon",
                       "Barbarian",
                       "Bard",
                       "Basilisk",
                       "Bat",
                       "Bear",
                       "Beast",
                       "Beaver",
                       "Beeble",
                       "Beholder",
                       "Berserker",
                       "Betazoid",
                       "Bird",
                       "Bison",
                       "Blinkmoth",
                       "Boar",
                       "Bolian",
                       "Borg",
                       "Brikar",
                       "Bringer",
                       "Brushwagg",
                       "Caitian",
                       "Camarid",
                       "Camel",
                       "Capybara",
                       "Cardassian",
                       "Caribou",
                       "Carrier",
                       "Cat",
                       "Centaur",
                       "Child",
                       "Chimera",
                       "Citizen",
                       "Cleric",
                       "Clown",
                       "Cockatrice",
                       "Construct",
                       "Coward",
                       "Coyote",
                       "Crab",
                       "Crocodile",
                       "C'tan",
                       "C’tan",
                       "Custodes",
                       "Cyberman",
                       "Cyclops",
                       "Dalek",
                       "Dauthi",
                       "Demigod",
                       "Demon",
                       "Denobulan",
                       "Deserter",
                       "Detective",
                       "Devil",
                       "Dinosaur",
                       "Djinn",
                       "Doctor",
                       "Dog",
                       "Dragon",
                       "Drake",
                       "Dreadnought",
                       "Drix",
                       "Drone",
                       "Druid",
                       "Dryad",
                       "Dwarf",
                       "Echidna",
                       "Edosian",
                       "Efreet",
                       "Egg",
                       "El-Aurian",
                       "Elder",
                       "Eldrazi",
                       "Elemental",
                       "Elephant",
                       "Elf",
                       "Elk",
                       "Employee",
                       "Eternal",
                       "Excalbian",
                       "Eye",
                       "Faerie",
                       "Ferengi",
                       "Ferret",
                       "Fish",
                       "Flagbearer",
                       "Fox",
                       "Fractal",
                       "Frog",
                       "Fungus",
                       "Gamer",
                       "Gamma",
                       "Gargoyle",
                       "Germ",
                       "Giant",
                       "Giraffe",
                       "Gith",
                       "Glimmer",
                       "Gnoll",
                       "Gnome",
                       "Goat",
                       "Goblin",
                       "God",
                       "Golem",
                       "Gorgon",
                       "Gorn",
                       "Graveborn",
                       "Gremlin",
                       "Griffin",
                       "Guest",
                       "Hag",
                       "Halfling",
                       "Hamster",
                       "Harpy",
                       "Hedgehog",
                       "Hellion",
                       "Hero",
                       "Hippo",
                       "Hippogriff",
                       "Hirogen",
                       "Homarid",
                       "Homunculus",
                       "Horror",
                       "Horse",
                       "Human",
                       "Hydra",
                       "Hyena",
                       "Illusion",
                       "Illyrian",
                       "Imp",
                       "Incarnation",
                       "Inhuman",
                       "Inkling",
                       "Inquisitor",
                       "Insect",
                       "Jackal",
                       "Jellyfish",
                       "Jem'Hadar",
                       "Jem’Hadar",
                       "Juggernaut",
                       "Kangaroo",
                       "Kavu",
                       "Kelpien",
                       "Kirin",
                       "Kithkin",
                       "Klingon",
                       "Knight",
                       "Kobold",
                       "Kor",
                       "Kraken",
                       "Kree",
                       "Kwejian",
                       "Llama",
                       "Lamia",
                       "Lammasu",
                       "Lanthanite",
                       "Leech",
                       "Lemur",
                       "Leviathan",
                       "Lhurgoyf",
                       "Licid",
                       "Lizard",
                       "Lobster",
                       "Manticore",
                       "Masticore",
                       "Medusan",
                       "Melkotian",
                       "Mercenary",
                       "Merfolk",
                       "Metathran",
                       "Minion",
                       "Minotaur",
                       "Mite",
                       "Mole",
                       "Monger",
                       "Mongoose",
                       "Monk",
                       "Monkey",
                       "Moogle",
                       "Moonfolk",
                       "Mount",
                       "Mouse",
                       "Mutant",
                       "Myr",
                       "Mystic",
                       "Na'kuhl",
                       "Na’kuhl",
                       "Nautilus",
                       "Necron",
                       "Nephilim",
                       "Nightmare",
                       "Nightstalker",
                       "Ninja",
                       "Noble",
                       "Noggle",
                       "Nomad",
                       "Nymph",
                       "Ocampa",
                       "Octopus",
                       "Officer",
                       "Ogre",
                       "Ooze",
                       "Orb",
                       "Orc",
                       "Orgg",
                       "Orion",
                       "Otter",
                       "Ouphe",
                       "Ox",
                       "Oyster",
                       "Pangolin",
                       "Peasant",
                       "Pegasus",
                       "Pentavite",
                       "Performer",
                       "Pest",
                       "Phelddagrif",
                       "Phoenix",
                       "Phyrexian",
                       "Pilot",
                       "Pincher",
                       "Pirate",
                       "Plant",
                       "Platypus",
                       "Porcupine",
                       "Possum",
                       "Praetor",
                       "Primarch",
                       "Prism",
                       "Processor",
                       "Q",
                       "Qu",
                       "Rabbit",
                       "Raccoon",
                       "Ranger",
                       "Rat",
                       "Rebel",
                       "Reflection",
                       "Rhino",
                       "Rigger",
                       "Robot",
                       "Rogue",
                       "Romulan",
                       "Sable",
                       "Salamander",
                       "Samurai",
                       "Sand",
                       "Saproling",
                       "Satyr",
                       "Scarecrow",
                       "Scientist",
                       "Scion",
                       "Scorpion",
                       "Scout",
                       "Sculpture",
                       "Seal",
                       "Serf",
                       "Serpent",
                       "Servo",
                       "Shade",
                       "Shaman",
                       "Shapeshifter",
                       "Shark",
                       "Sheep",
                       "Shi'ar",
                       "Shi’ar",
                       "Siren",
                       "Skeleton",
                       "Skrull",
                       "Skunk",
                       "Slith",
                       "Sliver",
                       "Sloth",
                       "Slug",
                       "Snail",
                       "Snake",
                       "Soldier",
                       "Soltari",
                       "Sorcerer",
                       "Spawn",
                       "Specter",
                       "Spellshaper",
                       "Sphinx",
                       "Spider",
                       "Spike",
                       "Spirit",
                       "Splinter",
                       "Sponge",
                       "Spy",
                       "Squid",
                       "Squirrel",
                       "Starfish",
                       "Surrakar",
                       "Survivor",
                       "Symbiote",
                       "Synth",
                       "Talaxian",
                       "Talosian",
                       "Tamarian",
                       "Tellarite",
                       "Tentacle",
                       "Tetravite",
                       "Thalakos",
                       "Tholian",
                       "Thopter",
                       "Thrull",
                       "Tiefling",
                       "Tosk",
                       "Toy",
                       "Treefolk",
                       "Tribble",
                       "Trill",
                       "Trilobite",
                       "Triskelavite",
                       "Troll",
                       "Turtle",
                       "Tyranid",
                       "Unicorn",
                       "Utrom",
                       "Vampire",
                       "Varmint",
                       "Vau-N'Akat",
                       "Vau-N’Akat",
                       "Vedalken",
                       "Villain",
                       "Volver",
                       "Vorta",
                       "Vulcan",
                       "Wall",
                       "Walrus",
                       "Warlock",
                       "Warrior",
                       "Weasel",
                       "Weird",
                       "Werewolf",
                       "Whale",
                       "Wizard",
                       "Wolf",
                       "Wolverine",
                       "Wombat",
                       "Worm",
                       "Wraith",
                       "Wurm",
                       "Xindi",
                       "Yeti",
                       "Zombie",
                       "Zubera"
                     ])

  @canonical_all ["Time Lord" | MapSet.to_list(@single_word_types)]
                 |> Enum.reject(&String.contains?(&1, "’"))
                 |> Enum.sort()

  @doc "Returns the canonical, deduplicated list of all CR 205.3m creature types (for CR 702.73a Changeling)."
  @spec all() :: [String.t()]
  def all, do: @canonical_all

  @doc "Returns `true` if `subtype` is a valid CR 205.3m creature type."
  @spec member?(String.t()) :: boolean()
  def member?("Time Lord"), do: true

  def member?(str) when is_binary(str) do
    MapSet.member?(@single_word_types, canonicalize(str))
  end

  def member?(_), do: false

  @doc "Canonicalizes curly apostrophes (`’`) to ASCII `'` for CR 205.3m matching."
  @spec canonicalize(String.t()) :: String.t()
  def canonicalize(str) when is_binary(str), do: String.replace(str, "’", "'")

  @doc """
  Merges adjacent whitespace-split tokens belonging to multi-word CR 205.3m
  creature types (e.g. `["Time", "Lord"] -> ["Time Lord"]`) while preserving
  all other subtype tokens verbatim.
  """
  @spec merge_multiword_tokens([String.t()]) :: [String.t()]
  def merge_multiword_tokens(tokens) when is_list(tokens) do
    do_merge_multiword_tokens(tokens, [])
  end

  defp do_merge_multiword_tokens([], acc), do: Enum.reverse(acc)

  defp do_merge_multiword_tokens(["Time", "Lord" | rest], acc) do
    do_merge_multiword_tokens(rest, ["Time Lord" | acc])
  end

  defp do_merge_multiword_tokens([tok | rest], acc) do
    do_merge_multiword_tokens(rest, [tok | acc])
  end

  @doc """
  Parses a space-separated sequence of 1+ distinct CR 205.3m creature types
  (handling the two-word `"Time Lord"` subtype).
  """
  @spec parse_list(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def parse_list(str) when is_binary(str) do
    tokens =
      str
      |> String.replace("’", "'")
      |> String.trim()
      |> String.split(~r/\s+/, trim: true)

    case consume_tokens(tokens, []) do
      {:ok, [_ | _] = list} ->
        if length(Enum.uniq(list)) == length(list) do
          {:ok, list}
        else
          {:error, {:duplicate_creature_types, list}}
        end

      {:ok, []} ->
        {:error, {:empty_creature_types, str}}

      {:error, _} = err ->
        err
    end
  end

  defp consume_tokens([], acc), do: {:ok, Enum.reverse(acc)}

  defp consume_tokens(["Time", "Lord" | rest], acc) do
    consume_tokens(rest, ["Time Lord" | acc])
  end

  defp consume_tokens([tok | rest], acc) do
    if MapSet.member?(@single_word_types, tok) do
      consume_tokens(rest, [tok | acc])
    else
      {:error, {:unknown_creature_type, tok}}
    end
  end
end
