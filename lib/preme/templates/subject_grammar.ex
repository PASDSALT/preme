defmodule Preme.Templates.SubjectGrammar do
  @moduledoc """
  Data-driven compositional subject-phrase grammar backed by
  `templates/subject_parts.yaml`.

  Subject vocabulary, patterns, IR fragments, and combinator enablements live
  as pure YAML data across seven sections:

    * `headers` — targeting or quantification prefixes (`target`, `each`, `all`,
      or implicit bare-plural / enchant headers).
    * `pre_modifiers` — leading qualifiers (`nonland`, `tapped`, colors,
      combat states, negated subtypes) classified by scope class and zone.
    * `heads` — core entity nouns (card types, subtypes, permanent/card/spell/
      stack/player heads, compounds, and optional typed `card`/`spell` suffixes).
    * `controllers` — trailing ownership or control phrases (`you control`, etc.).
    * `qualifiers` — trailing filter or target-constraint phrases (`with flying`,
      mana-value/power/toughness bounds, subtype lists, etc.).
    * `zones` — trailing graveyard zone phrases (`from your graveyard`, etc.).
    * `combinators` — explicit allowlist entries gating multi-branch scoping and
      coordinated subject forms.

  This module owns schema decoding (`decode/2`, `merge_proposed/4`), closed
  string-to-atom lookup tables (`manifest_tables/0`), per-domain acceptance
  contracts (`contract_for_domain/1`), and bounded precomputed regex fragments
  (`domain_regex_fragment/2`) used by `Preme.Templates.Slots` to keep template
  pattern matching fast. Structural parsing, scope resolution, contract
  verification, and canonical IR projection are delegated to
  `Preme.Templates.SubjectGrammar.Parser` via `parse_for_domain/3`.

  All closed values are decoded through compile-time tables (zero runtime atom
  minting, zero card names in code).
  """

  alias Preme.Subtypes
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Decoder.Expressions
  alias Preme.Templates.Decoder.Fields
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar.Parser

  use Preme.Templates.ClauseRecorder,
    prefixes: ["decode_", "contract_"],
    functions: [:parse_for_domain, :domain_regex_fragment, :combinator_enabled?]

  @sections [
    "headers",
    "pre_modifiers",
    "heads",
    "controllers",
    "qualifiers",
    "zones",
    "combinators"
  ]

  @header_modes %{
    "target" => :target,
    "mass_each" => :mass_each,
    "mass_all" => :mass_all,
    "bare_plural" => :bare_plural,
    "bare_enchant" => :bare_enchant
  }

  @numbers %{"singular" => :singular, "plural" => :plural}

  @premod_scope_classes %{
    "universal" => :universal,
    "universal_permanent" => :universal_permanent,
    "land_only" => :land_only,
    "nonland" => :nonland,
    "noncreature" => :noncreature,
    "nonartifact" => :nonartifact,
    "nonenchantment" => :nonenchantment,
    "creature_combat" => :creature_combat,
    "non_subtype" => :non_subtype,
    "non_spell_subtype" => :non_spell_subtype
  }

  @part_zones %{
    "battlefield" => :battlefield,
    "stack" => :stack,
    "graveyard" => :graveyard,
    "card" => :card
  }

  @head_kinds %{
    "card_type" => :card_type,
    "nonpermanent_type" => :nonpermanent_type,
    "permanent" => :permanent,
    "token" => :token,
    "card" => :card,
    "spell" => :spell,
    "player" => :player,
    "stack" => :stack,
    "subtype" => :subtype,
    "spell_subtype" => :spell_subtype,
    "compound" => :compound,
    "compound_token" => :compound_token,
    "compound_subtype_creature" => :compound_subtype_creature,
    "compound_subtype_token" => :compound_subtype_token,
    "typed_suffix" => :typed_suffix
  }

  @card_types %{
    "artifact" => :artifact,
    "battle" => :battle,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "instant" => :instant,
    "land" => :land,
    "planeswalker" => :planeswalker,
    "sorcery" => :sorcery
  }

  @controller_bases %{
    "permanent" => :permanent,
    "spell" => :spell,
    "card" => :card,
    "stack" => :stack
  }

  @qualifier_scope_rules %{
    "shared" => :shared,
    "shared_mv" => :shared_mv,
    "creature_narrow" => :creature_narrow,
    "single_only" => :single_only,
    "stack_only" => :stack_only,
    "constraint_only" => :constraint_only,
    "subtype_list" => :subtype_list
  }

  @target_constraints %{
    "different_controllers" => :different_controllers,
    "same_zone" => :same_zone
  }

  @prepositions %{"from" => :from, "in" => :in}

  @gy_target_zones %{
    "your_graveyard" => :your_graveyard,
    "graveyard" => :graveyard
  }

  @gy_mass_zones %{
    "your_graveyard" => :your_graveyard,
    "all_graveyards" => :all_graveyards,
    "opponents_graveyards" => :opponents_graveyards
  }

  @domain_contracts %{
    object: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    multi_target_object: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :plural_target,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: true,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    plural_creature_target: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :plural_target,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: true,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    spell: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:stack],
      allowed_entities: [:spell],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    stack_object: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:stack],
      allowed_entities: [:stack],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    any: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:battlefield, :player],
      allowed_entities: [:mixed_player_object],
      allow_each_of: false,
      require_damageable: true,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    damage: %{
      ir_shape: :damage,
      allowed_modes: [:target, :mass_each, :mass_all],
      count_class: :singular_or_mass,
      allowed_zones: [:battlefield, :player],
      allowed_entities: [:object, :player, :mixed_player_object],
      allow_each_of: false,
      require_damageable: true,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    damageable_creature: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: true,
      require_creature_only: true,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    plural_object: %{
      ir_shape: :objects_in,
      allowed_modes: [:bare_plural, :mass_all],
      count_class: :mass,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    mass_object: %{
      ir_shape: :objects_in,
      allowed_modes: [:mass_each, :mass_all],
      count_class: :mass,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    mass_creature: %{
      ir_shape: :objects_in,
      allowed_modes: [:mass_each, :mass_all],
      count_class: :mass,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: true,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    mass_singular: %{
      ir_shape: :objects_in,
      allowed_modes: [:mass_each],
      count_class: :mass,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    mass_plural: %{
      ir_shape: :objects_in,
      allowed_modes: [:mass_all, :bare_plural],
      count_class: :mass,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    static_singular: %{
      ir_shape: :predicate,
      allowed_modes: [:mass_each],
      count_class: :mass,
      allowed_zones: [:battlefield],
      allowed_entities: [:object],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: true,
      allow_mass_gy: false,
      preposition: nil
    },
    static_plural: %{
      ir_shape: :predicate,
      allowed_modes: [:bare_plural, :mass_all],
      count_class: :mass,
      allowed_zones: [:battlefield, :stack, :card],
      allowed_entities: [:object, :spell, :card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: true,
      allow_mass_gy: false,
      preposition: nil
    },
    enchant: %{
      ir_shape: :predicate,
      allowed_modes: [:bare_enchant],
      count_class: :mass,
      allowed_zones: [:battlefield, :player],
      allowed_entities: [:object, :player],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: true,
      allow_mass_gy: false,
      preposition: nil
    },
    player: %{
      ir_shape: :player,
      allowed_modes: [:target, :mass_each],
      count_class: :singular_or_mass,
      allowed_zones: [:player],
      allowed_entities: [:player],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    player_singular: %{
      ir_shape: :player,
      allowed_modes: [:target, :mass_each],
      count_class: :singular_or_mass,
      allowed_zones: [:player],
      allowed_entities: [:player],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    single_player_singular: %{
      ir_shape: :player,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:player],
      allowed_entities: [:player],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: nil
    },
    gy_return: %{
      ir_shape: :gy_target_or_mass,
      allowed_modes: [:target, :mass_all],
      count_class: :any_target_or_mass,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: true,
      preposition: :from
    },
    gy_exile: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :singular_target,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: :from
    },
    gy_exile_mass: %{
      ir_shape: :objects_in,
      allowed_modes: [:mass_all],
      count_class: :mass,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: true,
      preposition: :from
    },
    gy_exile_multi: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :plural_target,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: :from
    },
    gy_cast: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :exact_one_target,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: :from,
      require_your_gy: true
    },
    gy_flashback: %{
      ir_shape: :target_spec,
      allowed_modes: [:target],
      count_class: :exact_one_target,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: false,
      preposition: :in,
      require_your_gy: true,
      require_instant_or_sorcery: true
    },
    gy_mass: %{
      ir_shape: :objects_in,
      allowed_modes: [:mass_all],
      count_class: :mass,
      allowed_zones: [:graveyard],
      allowed_entities: [:card],
      allow_each_of: false,
      require_damageable: false,
      require_creature_only: false,
      allow_in_static: false,
      allow_mass_gy: true,
      preposition: :from
    }
  }

  @typedoc """
  Compiled compositional subject grammar decoded from `subject_parts.yaml`.

    * `:headers`, `:pre_modifiers`, `:heads`, `:controllers`, `:qualifiers`,
      `:zones`, `:combinators` — decoded part lists (peeled sections sorted
      longest literal first so specific phrases match before shorter prefixes
      or suffixes).
    * `:enabled_combinators` — `MapSet` of enabled combinator IDs.
    * `:by_id` — index of every decoded part and combinator by template ID.
    * `:regex_by_domain` — precomputed bounded capture regex fragment per
      compositional domain.
    * `:keywords` — keyword text map forwarded from template library loading.
  """
  @type t :: %__MODULE__{
          headers: [map()],
          pre_modifiers: [map()],
          heads: [map()],
          controllers: [map()],
          qualifiers: [map()],
          zones: [map()],
          combinators: [map()],
          enabled_combinators: MapSet.t(String.t()) | nil,
          by_id: %{optional(String.t()) => map()},
          regex_by_domain: %{optional(atom()) => String.t()},
          keywords: map()
        }

  defstruct headers: [],
            pre_modifiers: [],
            heads: [],
            controllers: [],
            qualifiers: [],
            zones: [],
            combinators: [],
            enabled_combinators: nil,
            by_id: %{},
            regex_by_domain: %{},
            keywords: %{}

  @doc """
  Returns the closed grammar lookup tables (section names, header modes,
  pre-modifier scope classes, head kinds, qualifier scope rules, and domain
  contracts) for `Preme.Templates.Manifest`.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      sections: @sections,
      header_modes: @header_modes,
      premod_scope_classes: @premod_scope_classes,
      head_kinds: @head_kinds,
      qualifier_scope_rules: @qualifier_scope_rules,
      domain_contracts: @domain_contracts
    }
  end

  @doc """
  Returns the acceptance contract map for `domain`, or `nil` if `domain` is not
  a compositional subject domain.
  """
  @spec contract_for_domain(atom()) :: map() | nil
  def contract_for_domain(domain) when is_atom(domain), do: Map.get(@domain_contracts, domain)

  @doc """
  Returns `true` if `comb_id` is enabled in `grammar`'s `combinators` table,
  and `false` otherwise (including when `grammar` is `nil`).
  """
  @spec combinator_enabled?(t() | nil, String.t()) :: boolean()
  def combinator_enabled?(%__MODULE__{enabled_combinators: %MapSet{} = set}, comb_id)
      when is_binary(comb_id) do
    MapSet.member?(set, comb_id)
  end

  def combinator_enabled?(_, _), do: false

  @doc """
  Returns all decoded part and combinator entries across every section of
  `grammar`, or `[]` when `grammar` is `nil`.
  """
  @spec all_entries(t() | nil) :: [map()]
  def all_entries(nil), do: []

  def all_entries(%__MODULE__{} = g) do
    g.headers ++
      g.pre_modifiers ++
      g.heads ++ g.controllers ++ g.qualifiers ++ g.zones ++ g.combinators
  end

  @doc """
  Returns the deduplicated list of gated subject-part and combinator IDs in
  `grammar`, excluding implicit empty-pattern headers.
  """
  @spec checked_ids(t() | nil) :: [String.t()]
  def checked_ids(nil), do: []

  def checked_ids(%__MODULE__{} = g) do
    g
    |> all_entries()
    |> Enum.reject(&(Map.get(&1, :pattern) == ""))
    |> Enum.map(& &1.id)
    |> Enum.uniq()
  end

  @doc """
  Returns the precomputed bounded capture regex fragment for `domain`, or `nil`
  when `grammar` is `nil` or `domain` has no compositional contract.
  """
  @spec domain_regex_fragment(atom(), t() | nil) :: String.t() | nil
  def domain_regex_fragment(_domain, nil), do: nil

  def domain_regex_fragment(domain, %__MODULE__{regex_by_domain: map}) when is_atom(domain) do
    Map.get(map, domain)
  end

  @doc """
  Parses `raw` as a compositional subject phrase for `domain` against `grammar`,
  enforcing scope rules, combinator enablements, and `domain`'s contract via
  `Preme.Templates.SubjectGrammar.Parser.parse_for_contract/4`.

  Returns `{:ok, ir, %{subject_ids: [...], nested_ids: [...], breakdowns: [...]}}`
  on success, or `{:error, reason}` when `grammar` is `nil`
  (`{:no_subject_grammar, raw}`), `domain` is not compositional
  (`{:non_compositional_domain, domain}`), or parsing/contract verification fails.
  """
  @spec parse_for_domain(atom(), String.t(), t() | nil) ::
          {:ok, term(),
           %{
             subject_ids: [String.t()],
             nested_ids: [String.t()],
             breakdowns: [map()]
           }}
          | {:error, term()}
  def parse_for_domain(_domain, raw, nil), do: {:error, {:no_subject_grammar, raw}}

  def parse_for_domain(domain, raw, %__MODULE__{} = grammar)
      when is_atom(domain) and is_binary(raw) do
    case Map.fetch(@domain_contracts, domain) do
      {:ok, contract} ->
        Parser.parse_for_contract(domain, contract, raw, grammar)

      :error ->
        {:error, {:non_compositional_domain, domain}}
    end
  end

  @doc """
  Decodes a full `subject_parts.yaml` map (containing any subset of the 7
  recognized sections) against `slot_ctx` (e.g. `%{keywords: kw_map}`).

  Validates section names, closed enum fields, template IDs, internal ID
  uniqueness, and part slot patterns, then precomputes per-domain capture
  regex fragments. Returns `{:ok, grammar}` or `{:error, reason}`.
  """
  @spec decode(map(), map()) :: {:ok, t()} | {:error, term()}
  def decode(raw, slot_ctx \\ %{}) when is_map(raw) and is_map(slot_ctx) do
    extra = Map.keys(raw) -- @sections

    if extra != [] do
      {:error, {:unknown_subject_parts_sections, extra}}
    else
      with {:ok, headers} <- decode_headers(Map.get(raw, "headers", []), slot_ctx),
           {:ok, pre_mods} <- decode_pre_modifiers(Map.get(raw, "pre_modifiers", []), slot_ctx),
           {:ok, heads} <- decode_heads(Map.get(raw, "heads", []), slot_ctx),
           {:ok, ctrls} <- decode_controllers(Map.get(raw, "controllers", [])),
           {:ok, quals} <- decode_qualifiers(Map.get(raw, "qualifiers", []), slot_ctx),
           {:ok, zones} <- decode_zones(Map.get(raw, "zones", [])),
           {:ok, combs} <- decode_combinators(Map.get(raw, "combinators", [])) do
        finalize_grammar(headers, pre_mods, heads, ctrls, quals, zones, combs, slot_ctx)
      end
    end
  end

  @doc """
  Validates proposed `"subject_parts"` section additions against `base` and the
  set of existing `global_ids`, merging them into a rebuilt `t:t/0` grammar.

  Returns `{:ok, merged_grammar, decoded_proposed_list, proposed_ids, next_global}`
  on success, or `{:error, [{section, label, reason}]}` collecting every
  section-level or per-entry validation error.
  """
  @spec merge_proposed(t() | nil, map(), MapSet.t(String.t()), map()) ::
          {:ok, t() | nil, [map()], [String.t()], MapSet.t(String.t())}
          | {:error, [{atom(), term(), term()}]}
  def merge_proposed(base, proposed_raw, global_ids, slot_ctx)
      when is_map(proposed_raw) and is_map(slot_ctx) do
    extra = Map.keys(proposed_raw) -- @sections

    if extra != [] do
      {:error, [{:subject_parts, :root, {:unknown_subject_parts_sections, extra}}]}
    else
      merge_validated_sections(base, proposed_raw, global_ids, slot_ctx)
    end
  end

  defp merge_validated_sections(base, proposed_raw, global_ids, slot_ctx) do
    decoders = [
      {"headers", :headers, &decode_header_entry(&1, slot_ctx)},
      {"pre_modifiers", :pre_modifiers, &decode_premod_entry(&1, slot_ctx)},
      {"heads", :heads, &decode_head_entry(&1, slot_ctx)},
      {"controllers", :controllers, &decode_controller_entry/1},
      {"qualifiers", :qualifiers, &decode_qualifier_entry(&1, slot_ctx)},
      {"zones", :zones, &decode_zone_entry/1},
      {"combinators", :combinators, &decode_combinator_entry/1}
    ]

    {by_sec, all_decoded, all_errs, next_global} =
      Enum.reduce(decoders, {%{}, [], [], global_ids}, fn {sec_str, sec_atom, fun},
                                                          {sec_acc, d_acc, e_acc, seen} ->
        raw_list = Map.get(proposed_raw, sec_str) || []

        {decoded, errs, next_seen} =
          validate_proposed_part_list(raw_list, sec_atom, fun, seen)

        {Map.put(sec_acc, sec_atom, decoded), d_acc ++ decoded, e_acc ++ errs, next_seen}
      end)

    if all_errs != [] do
      {:error, all_errs}
    else
      build_merged_grammar(base, by_sec, all_decoded, next_global, slot_ctx)
    end
  end

  defp validate_proposed_part_list(raw_list, sec_atom, _fun, seen) when not is_list(raw_list) do
    {[], [{:subject_parts, sec_atom, {:invalid_section_list, raw_list}}], seen}
  end

  defp validate_proposed_part_list(raw_list, sec_atom, fun, seen) do
    raw_list
    |> Enum.with_index(1)
    |> Enum.reduce({[], [], seen}, &validate_one_proposed_part(&1, &2, sec_atom, fun))
  end

  defp validate_one_proposed_part({entry, idx}, {d_acc, e_acc, id_seen}, sec_atom, fun) do
    label = if is_map(entry), do: Map.get(entry, "id", idx), else: idx

    case fun.(entry) do
      {:ok, item} ->
        accept_unique_proposed_part(item, label, sec_atom, {d_acc, e_acc, id_seen})

      {:error, reason} ->
        {d_acc, e_acc ++ [{:subject_parts, label, reason}], id_seen}
    end
  end

  defp accept_unique_proposed_part(item, label, sec_atom, {d_acc, e_acc, id_seen}) do
    if MapSet.member?(id_seen, item.id) do
      {d_acc, e_acc ++ [{:subject_parts, label, {:duplicate_id, sec_atom, item.id}}], id_seen}
    else
      {d_acc ++ [item], e_acc, MapSet.put(id_seen, item.id)}
    end
  end

  defp build_merged_grammar(nil, _by_sec, [], next_global, _slot_ctx) do
    {:ok, nil, [], [], next_global}
  end

  defp build_merged_grammar(base, by_sec, all_decoded, next_global, slot_ctx) do
    b = base || %__MODULE__{}

    case finalize_grammar(
           b.headers ++ Map.get(by_sec, :headers, []),
           b.pre_modifiers ++ Map.get(by_sec, :pre_modifiers, []),
           b.heads ++ Map.get(by_sec, :heads, []),
           b.controllers ++ Map.get(by_sec, :controllers, []),
           b.qualifiers ++ Map.get(by_sec, :qualifiers, []),
           b.zones ++ Map.get(by_sec, :zones, []),
           b.combinators ++ Map.get(by_sec, :combinators, []),
           slot_ctx
         ) do
      {:ok, merged} ->
        {:ok, merged, all_decoded, Enum.map(all_decoded, & &1.id), next_global}

      {:error, reason} ->
        {:error, [{:subject_parts, :merge, reason}]}
    end
  end

  defp finalize_grammar(headers, pre_mods, heads, ctrls, quals, zones, combs, slot_ctx) do
    all = headers ++ pre_mods ++ heads ++ ctrls ++ quals ++ zones ++ combs

    case check_internal_unique_ids(all) do
      :ok ->
        kw_map = Map.get(slot_ctx, :keywords, %{})

        g = %__MODULE__{
          headers: sort_headers_longest_first(headers),
          pre_modifiers: sort_by_pattern_len(pre_mods),
          heads: heads,
          controllers: sort_by_pattern_len(ctrls),
          qualifiers: sort_by_pattern_len(quals),
          zones: sort_by_pattern_len(zones),
          combinators: combs,
          enabled_combinators: MapSet.new(combs, & &1.id),
          by_id: Map.new(all, &{&1.id, &1}),
          keywords: kw_map
        }

        {:ok, %{g | regex_by_domain: build_all_domain_regexes(g)}}

      {:error, _} = err ->
        err
    end
  end

  defp check_internal_unique_ids(entries) do
    Enum.reduce_while(entries, MapSet.new(), fn e, seen ->
      if MapSet.member?(seen, e.id) do
        {:halt, {:error, {:duplicate_subject_part_id, e.id}}}
      else
        {:cont, MapSet.put(seen, e.id)}
      end
    end)
    |> case do
      {:error, _} = err -> err
      _ -> :ok
    end
  end

  # Sort peeled part tables longest-literal-first (fewest slots breaking ties)
  # so specific phrases match before shorter prefixes or suffixes.
  defp sort_headers_longest_first(headers) do
    Enum.sort_by(headers, fn h -> {-h.literal_len, length(h.slots), h.id} end)
  end

  defp sort_by_pattern_len(items) do
    Enum.sort_by(items, fn e -> {-e.literal_len, length(e.slots), e.id} end)
  end

  # --- Section Decoders ---

  defp decode_headers(list, slot_ctx) when is_list(list) do
    decode_list(list, &decode_header_entry(&1, slot_ctx))
  end

  defp decode_headers(other, _ctx), do: {:error, {:invalid_subject_parts_headers, other}}

  defp decode_header_entry(%{"id" => id, "pattern" => pat} = raw, slot_ctx)
       when is_binary(id) and is_binary(pat) do
    allowed = ["id", "pattern", "mode", "number", "count", "other", "each_of"]

    with :ok <- check_keys(raw, allowed, :unknown_header_keys),
         :ok <- check_id(:headers, id),
         {:ok, mode} <- fetch_closed(@header_modes, Map.get(raw, "mode"), :unknown_header_mode),
         {:ok, number} <- fetch_closed(@numbers, Map.get(raw, "number"), :unknown_header_number),
         {:ok, count} <- decode_optional_count(Map.get(raw, "count")),
         {:ok, other?} <- decode_bool(raw, "other", false),
         {:ok, each_of?} <- decode_bool(raw, "each_of", false),
         {:ok, compiled} <- compile_part_pattern(pat, slot_ctx, true) do
      {:ok,
       %{
         id: id,
         axis: :headers,
         pattern: pat,
         mode: mode,
         number: number,
         count: count,
         other?: other?,
         each_of?: each_of?,
         slots: compiled.slots,
         slot_refs: Fields.collect_slot_refs(count),
         compiled: compiled,
         literal_len: compiled.literal_len,
         raw_ir: %{mode: mode, number: number, count: count, other: other?, each_of: each_of?}
       }}
    end
  end

  defp decode_header_entry(other, _ctx), do: {:error, {:invalid_header_entry, other}}

  defp decode_pre_modifiers(list, slot_ctx) when is_list(list) do
    decode_list(list, &decode_premod_entry(&1, slot_ctx))
  end

  defp decode_pre_modifiers(other, _ctx), do: {:error, {:invalid_subject_parts_premods, other}}

  defp decode_premod_entry(%{"id" => id, "pattern" => pat, "ir" => raw_ir} = raw, slot_ctx)
       when is_binary(id) and is_binary(pat) and pat != "" do
    allowed = ["id", "pattern", "ir", "scope_class", "allowed_zones"]

    with :ok <- check_keys(raw, allowed, :unknown_premod_keys),
         :ok <- check_id(:pre_modifiers, id),
         {:ok, sc} <-
           fetch_closed(
             @premod_scope_classes,
             Map.get(raw, "scope_class"),
             :unknown_premod_scope_class
           ),
         {:ok, zones} <- decode_zone_list(Map.get(raw, "allowed_zones", ["battlefield"])),
         {:ok, ir} <- Expressions.decode_predicate_ir(raw_ir),
         {:ok, compiled} <- compile_part_pattern(pat, slot_ctx, true) do
      {:ok,
       %{
         id: id,
         axis: :pre_modifiers,
         pattern: pat,
         ir: ir,
         raw_ir: raw_ir,
         scope_class: sc,
         allowed_zones: zones,
         slots: compiled.slots,
         slot_refs: Fields.collect_slot_refs(ir),
         compiled: compiled,
         literal_len: compiled.literal_len
       }}
    end
  end

  defp decode_premod_entry(other, _ctx), do: {:error, {:invalid_premod_entry, other}}

  defp decode_heads(list, slot_ctx) when is_list(list) do
    decode_list(list, &decode_head_entry(&1, slot_ctx))
  end

  defp decode_heads(other, _ctx), do: {:error, {:invalid_subject_parts_heads, other}}

  defp decode_head_entry(%{"id" => id, "singular" => sing, "plural" => plur} = raw, slot_ctx)
       when is_binary(id) and is_binary(sing) and is_binary(plur) do
    allowed = [
      "id",
      "singular",
      "plural",
      "ir",
      "kind",
      "card_type",
      "damageable",
      "allow_before_card",
      "allow_before_spell"
    ]

    with :ok <- check_keys(raw, allowed, :unknown_head_keys),
         :ok <- check_id(:heads, id),
         {:ok, kind} <- fetch_closed(@head_kinds, Map.get(raw, "kind"), :unknown_head_kind),
         {:ok, card_type} <- decode_optional_card_type(Map.get(raw, "card_type")),
         {:ok, dmg?} <- decode_bool(raw, "damageable", false),
         {:ok, before_card?} <- decode_bool(raw, "allow_before_card", false),
         {:ok, before_spell?} <- decode_bool(raw, "allow_before_spell", false),
         {:ok, ir} <- decode_head_ir(Map.get(raw, "ir", [])),
         {:ok, sing_c} <- compile_head_pattern(kind, sing, slot_ctx),
         {:ok, plur_c} <- compile_head_pattern(kind, plur, slot_ctx) do
      {:ok,
       %{
         id: id,
         axis: :heads,
         pattern: "#{sing} / #{plur}",
         singular: sing,
         plural: plur,
         kind: kind,
         card_type: card_type,
         damageable?: dmg?,
         allow_before_card?: before_card?,
         allow_before_spell?: before_spell?,
         ir: ir,
         raw_ir: Map.get(raw, "ir", []),
         slots: sing_c.slots,
         slot_refs: Fields.collect_slot_refs(ir),
         sing_compiled: sing_c,
         plur_compiled: plur_c,
         literal_len: max(sing_c.literal_len, plur_c.literal_len)
       }}
    end
  end

  defp decode_head_entry(other, _ctx), do: {:error, {:invalid_head_entry, other}}

  defp compile_head_pattern(:typed_suffix, _pat, _slot_ctx) do
    {:ok, %{regex: nil, slots: [], literal_len: 0}}
  end

  defp compile_head_pattern(_kind, pat, slot_ctx) do
    compile_part_pattern(pat, slot_ctx, true)
  end

  defp decode_head_ir(list) when is_list(list) do
    decode_list(list, &Expressions.decode_predicate_ir/1)
  end

  defp decode_head_ir(str) when is_binary(str) do
    Expressions.decode_predicate_ir(str)
  end

  defp decode_head_ir(other), do: {:error, {:invalid_head_ir, other}}

  defp decode_controllers(list) when is_list(list) do
    decode_list(list, &decode_controller_entry/1)
  end

  defp decode_controllers(other), do: {:error, {:invalid_subject_parts_controllers, other}}

  defp decode_controller_entry(%{"id" => id, "pattern" => pat, "ir" => raw_ir} = raw)
       when is_binary(id) and is_binary(pat) and pat != "" do
    allowed = ["id", "pattern", "ir", "allowed_bases", "allow_mass_plural", "anaphoric"]

    with :ok <- check_keys(raw, allowed, :unknown_controller_keys),
         :ok <- check_id(:controllers, id),
         {:ok, bases} <- decode_closed_list(Map.get(raw, "allowed_bases", []), @controller_bases),
         {:ok, mass_plur?} <- decode_bool(raw, "allow_mass_plural", true),
         {:ok, anaph?} <- decode_bool(raw, "anaphoric", false),
         {:ok, preds} <- decode_controller_preds(raw_ir) do
      {:ok,
       %{
         id: id,
         axis: :controllers,
         pattern: pat,
         ir: preds,
         raw_ir: raw_ir,
         allowed_bases: bases,
         allow_mass_plural?: mass_plur?,
         anaphoric?: anaph?,
         slots: [],
         slot_refs: [],
         literal_len: String.length(pat)
       }}
    end
  end

  defp decode_controller_entry(other), do: {:error, {:invalid_controller_entry, other}}

  defp decode_controller_preds([first | _] = list) when is_list(first) do
    decode_list(list, &Expressions.decode_predicate_ir/1)
  end

  defp decode_controller_preds(single) do
    with {:ok, p} <- Expressions.decode_predicate_ir(single), do: {:ok, [p]}
  end

  defp decode_qualifiers(list, slot_ctx) when is_list(list) do
    decode_list(list, &decode_qualifier_entry(&1, slot_ctx))
  end

  defp decode_qualifiers(other, _ctx), do: {:error, {:invalid_subject_parts_qualifiers, other}}

  defp decode_qualifier_entry(%{"id" => id, "pattern" => pat} = raw, slot_ctx)
       when is_binary(id) and is_binary(pat) and pat != "" do
    allowed = [
      "id",
      "pattern",
      "alt_patterns",
      "ir",
      "scope_rule",
      "allowed_zones",
      "allow_in_static",
      "constraint"
    ]

    with :ok <- check_keys(raw, allowed, :unknown_qualifier_keys),
         :ok <- check_id(:qualifiers, id),
         {:ok, sr} <-
           fetch_closed(
             @qualifier_scope_rules,
             Map.get(raw, "scope_rule"),
             :unknown_qualifier_scope_rule
           ),
         {:ok, zones} <- decode_zone_list(Map.get(raw, "allowed_zones", ["battlefield"])),
         {:ok, in_static?} <- decode_bool(raw, "allow_in_static", true),
         {:ok, constraint} <- decode_optional_constraint(Map.get(raw, "constraint")),
         {:ok, ir} <- decode_optional_predicate(Map.get(raw, "ir")),
         alt_pats = Map.get(raw, "alt_patterns", []),
         true <- is_list(alt_pats) and Enum.all?(alt_pats, &is_binary/1),
         {:ok, compiled_list} <- compile_qualifier_patterns([pat | alt_pats], slot_ctx) do
      primary = hd(compiled_list)

      {:ok,
       %{
         id: id,
         axis: :qualifiers,
         pattern: pat,
         alt_patterns: alt_pats,
         ir: ir,
         raw_ir: Map.get(raw, "ir"),
         scope_rule: sr,
         allowed_zones: zones,
         allow_in_static?: in_static?,
         constraint: constraint,
         slots: primary.slots,
         slot_refs: Fields.collect_slot_refs(ir),
         compiled_list: compiled_list,
         literal_len: primary.literal_len
       }}
    else
      {:error, _} = err -> err
      other -> {:error, {:invalid_qualifier_entry, id, other}}
    end
  end

  defp decode_qualifier_entry(other, _ctx), do: {:error, {:invalid_qualifier_entry, other}}

  defp compile_qualifier_patterns(pats, slot_ctx) do
    decode_list(pats, &compile_part_pattern(&1, slot_ctx, false))
  end

  defp decode_zones(list) when is_list(list) do
    decode_list(list, &decode_zone_entry/1)
  end

  defp decode_zones(other), do: {:error, {:invalid_subject_parts_zones, other}}

  defp decode_zone_entry(%{"id" => id, "pattern" => pat} = raw)
       when is_binary(id) and is_binary(pat) and pat != "" do
    allowed = [
      "id",
      "pattern",
      "preposition",
      "target_in_zone",
      "mass_zone",
      "allow_mass",
      "extra_pred",
      "plural_same_zone",
      "plural_only"
    ]

    with :ok <- check_keys(raw, allowed, :unknown_zone_keys),
         :ok <- check_id(:zones, id),
         {:ok, prep} <- fetch_closed(@prepositions, Map.get(raw, "preposition"), :unknown_prep),
         {:ok, t_zone} <- decode_optional_closed(Map.get(raw, "target_in_zone"), @gy_target_zones),
         {:ok, m_zone} <- decode_optional_closed(Map.get(raw, "mass_zone"), @gy_mass_zones),
         {:ok, allow_mass?} <- decode_bool(raw, "allow_mass", false),
         {:ok, extra_pred} <- decode_optional_predicate(Map.get(raw, "extra_pred")),
         {:ok, same_zone?} <- decode_bool(raw, "plural_same_zone", false),
         {:ok, plur_only?} <- decode_bool(raw, "plural_only", false),
         :ok <- validate_zone_mass_consistency(allow_mass?, m_zone, id) do
      {:ok,
       %{
         id: id,
         axis: :zones,
         pattern: pat,
         preposition: prep,
         target_in_zone: t_zone,
         mass_zone: m_zone,
         allow_mass?: allow_mass?,
         extra_pred: extra_pred,
         plural_same_zone?: same_zone?,
         plural_only?: plur_only?,
         slots: [],
         slot_refs: [],
         literal_len: String.length(pat),
         raw_ir: %{
           preposition: prep,
           target_in_zone: t_zone,
           mass_zone: m_zone,
           allow_mass: allow_mass?,
           extra_pred: Map.get(raw, "extra_pred"),
           plural_same_zone: same_zone?
         }
       }}
    end
  end

  defp decode_zone_entry(other), do: {:error, {:invalid_zone_entry, other}}

  defp validate_zone_mass_consistency(true, nil, id),
    do: {:error, {:missing_mass_zone, id}}

  defp validate_zone_mass_consistency(false, m, id) when not is_nil(m),
    do: {:error, {:unexpected_mass_zone_when_disallowed, id, m}}

  defp validate_zone_mass_consistency(_, _, _), do: :ok

  defp decode_combinators(list) when is_list(list) do
    decode_list(list, &decode_combinator_entry/1)
  end

  defp decode_combinators(other), do: {:error, {:invalid_subject_parts_combinators, other}}

  defp decode_combinator_entry(%{"id" => id, "pattern" => pat, "description" => desc} = raw)
       when is_binary(id) and is_binary(pat) and pat != "" and is_binary(desc) and desc != "" do
    with :ok <- check_keys(raw, ["id", "pattern", "description"], :unknown_combinator_keys),
         :ok <- check_id(:combinators, id) do
      {:ok,
       %{
         id: id,
         axis: :combinators,
         pattern: pat,
         description: desc,
         slots: [],
         slot_refs: [],
         literal_len: String.length(pat),
         raw_ir: desc
       }}
    end
  end

  defp decode_combinator_entry(other), do: {:error, {:invalid_combinator_entry, other}}

  # --- Pattern Compilation for Parts ---

  defp compile_part_pattern("", _slot_ctx, _ci_initial?) do
    {:ok, %{regex: ~r/\A\z/, slots: [], literal_len: 0}}
  end

  defp compile_part_pattern(pat, slot_ctx, ci_initial?) do
    case Slots.compile_pattern(pat, slot_ctx, true, case_insensitive_initial?: ci_initial?) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, _} = err -> err
    end
  end

  # --- Bounded Capture Regex Builder (Fast, Non-Backtracking) ---

  defp build_all_domain_regexes(%__MODULE__{} = g) do
    @domain_contracts
    |> Map.keys()
    |> Map.new(fn dom -> {dom, build_domain_regex(dom, g)} end)
  end

  # Return an unsatisfiable regex (`"(?!x)x"`) when no headers are eligible for
  # a domain so slot compilation still yields a valid non-matching pattern.
  defp build_domain_regex(domain, %__MODULE__{} = g) do
    contract = Map.fetch!(@domain_contracts, domain)
    hdr_frags = build_header_regex_fragments(g.headers, contract)

    if hdr_frags == [] do
      "(?!x)x"
    else
      build_structured_domain_regex(domain, contract, hdr_frags, g)
    end
  end

  defp build_structured_domain_regex(_domain, contract, hdr_frags, g) do
    body_frag = build_body_regex(contract, g)
    ctrl_frag = build_controller_regex(contract, g)
    qual_frag = build_qualifier_regex(contract, g)
    zone_frag = build_zone_regex(contract, g)

    hdr_alt = "(?:" <> Enum.join(hdr_frags, "|") <> ")"

    base_expr =
      case hdr_frags do
        [""] ->
          body_frag <> ctrl_frag <> qual_frag <> zone_frag

        _ ->
          non_empty = Enum.reject(hdr_frags, &(&1 == ""))
          has_empty? = "" in hdr_frags

          prefix =
            cond do
              non_empty == [] -> ""
              has_empty? -> "(?:(?:" <> Enum.join(non_empty, "|") <> ") )?"
              true -> "(?:" <> Enum.join(non_empty, "|") <> ") "
            end

          _ = hdr_alt
          prefix <> body_frag <> ctrl_frag <> qual_frag <> zone_frag
      end

    extras = build_coordinated_extras(contract, g, ctrl_frag, qual_frag, zone_frag)
    all = [base_expr | extras]
    "(?:" <> Enum.join(all, "|") <> ")"
  end

  defp build_coordinated_extras(contract, g, ctrl_frag, qual_frag, zone_frag) do
    rep_each =
      if :mass_each in contract.allowed_modes and
           combinator_enabled?(g, "subj_comb_repeated_each_objects") and
           (:battlefield in contract.allowed_zones or :graveyard in contract.allowed_zones) do
        branch = build_branch_regex(contract, g, :singular)
        half = "(?:other )?" <> branch <> ctrl_frag <> qual_frag <> zone_frag
        ["[Ee]ach " <> half <> " and each " <> half]
      else
        []
      end

    player_perm =
      if :mixed_player_object in contract.allowed_entities and
           combinator_enabled?(g, "subj_comb_player_or_controlled_perm") do
        perm_ctrl = build_controller_required_regex(g)

        if perm_ctrl != nil do
          [
            "[Tt]arget (?:player|opponent), (?:creature|planeswalker) " <>
              perm_ctrl <> ", or (?:creature|planeswalker) " <> perm_ctrl
          ]
        else
          []
        end
      else
        []
      end

    rep_each ++ player_perm
  end

  defp build_header_regex_fragments(headers, contract) do
    headers
    |> Enum.filter(&header_allowed_in_contract?(&1, contract))
    |> Enum.map(&header_pattern_fragment(&1))
    |> Enum.uniq()
  end

  defp header_allowed_in_contract?(h, contract) do
    h.mode in contract.allowed_modes and
      (not h.each_of? or contract.allow_each_of) and
      count_allowed_in_class?(h.count, contract.count_class)
  end

  defp count_allowed_in_class?(nil, cls),
    do: cls in [:mass, :singular_or_mass, :any_target_or_mass]

  defp count_allowed_in_class?(1, cls),
    do: cls in [:singular_target, :exact_one_target, :singular_or_mass, :any_target_or_mass]

  defp count_allowed_in_class?({:up_to, 1}, cls),
    do: cls in [:singular_target, :singular_or_mass, :any_target_or_mass]

  defp count_allowed_in_class?(_plural, cls),
    do: cls in [:plural_target, :any_target_or_mass]

  defp header_pattern_fragment(%{pattern: ""}), do: ""

  defp header_pattern_fragment(%{pattern: pat}) do
    pat
    |> ci_initial_escape_with_slots()
  end

  defp build_body_regex(contract, g) do
    number = contract_grammatical_number(contract)
    branch = build_branch_regex(contract, g, number)
    conn = connector_regex_for_contract(contract)
    suffix = typed_suffix_regex_for_contract(contract, number)
    eff_branch = effective_branch_regex(contract, g, branch, number, suffix)

    eff_branch <>
      "(?:(?:, |,? " <> conn <> " )" <> eff_branch <> ")*" <> suffix
  end

  defp contract_grammatical_number(contract) do
    cond do
      contract.allowed_modes in [[:bare_enchant], [:mass_each]] ->
        :singular

      contract.count_class in [:singular_target, :exact_one_target] ->
        :singular

      contract.count_class == :plural_target ->
        :plural

      contract.allowed_modes in [
        [:bare_plural, :mass_all],
        [:mass_all, :bare_plural],
        [:mass_all]
      ] ->
        :plural

      true ->
        :both
    end
  end

  defp typed_suffix_regex_for_contract(contract, number) do
    if :card in contract.allowed_entities or :spell in contract.allowed_entities do
      case number do
        :singular -> "(?: (?:card|spell))?"
        :plural -> "(?: (?:cards|spells))?"
        :both -> "(?: (?:cards?|spells?))?"
      end
    else
      ""
    end
  end

  defp effective_branch_regex(contract, g, branch, :plural, suffix) when suffix != "" do
    sing_b = build_branch_regex(contract, g, :singular)
    "(?:" <> branch <> "|" <> sing_b <> ")"
  end

  defp effective_branch_regex(_contract, _g, branch, _number, _suffix), do: branch

  defp connector_regex_for_contract(contract) do
    cond do
      contract.allowed_modes == [:bare_enchant] ->
        "or"

      contract.count_class in [:singular_target, :exact_one_target] ->
        "or"

      contract.count_class == :plural_target ->
        "(?:and/or|or)"

      contract.allowed_modes in [
        [:bare_plural, :mass_all],
        [:mass_all, :bare_plural],
        [:mass_all]
      ] ->
        "(?:and/or|and)"

      true ->
        "(?:and/or|or|and)"
    end
  end

  defp build_branch_regex(contract, g, number) do
    pre_frags =
      g.pre_modifiers
      |> Enum.filter(&premod_allowed_in_contract?(&1, contract))
      |> Enum.map(&premod_pattern_fragment(&1, g.keywords))
      |> Enum.uniq()

    head_alt = build_branch_head_alt(contract, g, number)

    if pre_frags == [] do
      head_alt
    else
      pre_alt = "(?:" <> Enum.join(pre_frags, "|") <> ")"
      "(?:" <> pre_alt <> "(?:,? ))*" <> head_alt
    end
  end

  defp build_branch_head_alt(contract, g, number) do
    allowed_heads = Enum.filter(g.heads, &head_allowed_in_contract?(&1, contract))

    if contract.allowed_entities == [:stack] and number in [:singular, :both] do
      {bare_heads, spell_heads} = Enum.split_with(allowed_heads, &(&1.kind in [:stack, :spell]))
      bare_frags = bare_heads |> Enum.flat_map(&head_pattern_fragments(&1, number)) |> Enum.uniq()

      spell_frags =
        spell_heads |> Enum.flat_map(&head_pattern_fragments(&1, number)) |> Enum.uniq()

      parts =
        Enum.reject(
          [
            if(bare_frags != [], do: "(?:" <> Enum.join(bare_frags, "|") <> ")"),
            if(spell_frags != [], do: "(?:" <> Enum.join(spell_frags, "|") <> ") spell")
          ],
          &is_nil/1
        )

      case parts do
        [] -> "(?!x)x"
        [single] -> single
        many -> "(?:" <> Enum.join(many, "|") <> ")"
      end
    else
      head_frags =
        allowed_heads |> Enum.flat_map(&head_pattern_fragments(&1, number)) |> Enum.uniq()

      if head_frags == [], do: "(?!x)x", else: "(?:" <> Enum.join(head_frags, "|") <> ")"
    end
  end

  defp premod_allowed_in_contract?(pm, contract) do
    Enum.any?(
      pm.allowed_zones,
      &(&1 in contract.allowed_zones or (&1 == :battlefield and :card in contract.allowed_zones))
    )
  end

  defp head_allowed_in_contract?(%{kind: :typed_suffix}, _contract), do: false

  defp head_allowed_in_contract?(%{kind: :player}, %{allowed_entities: ents}),
    do: :player in ents or :mixed_player_object in ents

  defp head_allowed_in_contract?(%{kind: :stack}, %{allowed_entities: ents}),
    do: :stack in ents

  defp head_allowed_in_contract?(%{kind: :spell}, %{allowed_entities: ents}),
    do: :spell in ents or :stack in ents

  defp head_allowed_in_contract?(%{kind: :card}, %{allowed_entities: ents}),
    do: :card in ents

  defp head_allowed_in_contract?(%{kind: k}, %{allowed_entities: ents})
       when k in [:nonpermanent_type, :spell_subtype],
       do: :card in ents or :spell in ents or :stack in ents

  defp head_allowed_in_contract?(h, %{allowed_entities: ents}) do
    Enum.any?([:object, :mixed_player_object, :card, :spell], &(&1 in ents)) or
      (:stack in ents and h.allow_before_spell?)
  end

  defp head_pattern_fragments(h, :singular), do: [head_word_fragment(h.singular)]
  defp head_pattern_fragments(h, :plural), do: [head_word_fragment(h.plural)]

  defp head_pattern_fragments(h, :both) do
    Enum.uniq([head_word_fragment(h.singular), head_word_fragment(h.plural)])
  end

  defp head_word_fragment("{st:permanent_subtype}"), do: subtype_token_regex()
  defp head_word_fragment("{st:plural_subtype}"), do: subtype_token_regex()
  defp head_word_fragment("{st:spell_subtype}"), do: spell_subtype_token_regex()

  defp head_word_fragment("{st:permanent_subtype} " <> tail) do
    subtype_token_regex() <> " " <> Regex.escape(tail)
  end

  defp head_word_fragment(lit), do: ci_initial_escape(lit)

  defp premod_pattern_fragment(pm, kws) do
    ci_initial_escape_with_slots(pm.pattern, kws)
  end

  defp build_controller_regex(contract, g) do
    frags =
      g.controllers
      |> Enum.filter(&controller_allowed_in_contract?(&1, contract))
      |> Enum.map(&Regex.escape(&1.pattern))

    if frags == [], do: "", else: "(?: (?:" <> Enum.join(frags, "|") <> "))?"
  end

  defp build_controller_required_regex(g) do
    frags =
      g.controllers
      |> Enum.reject(& &1.anaphoric?)
      |> Enum.map(&Regex.escape(&1.pattern))

    if frags == [], do: nil, else: "(?:" <> Enum.join(frags, "|") <> ")"
  end

  defp controller_allowed_in_contract?(c, contract) do
    cond do
      c.anaphoric? and contract.allow_in_static ->
        false

      contract.allowed_entities == [:player] ->
        false

      true ->
        true
    end
  end

  defp build_qualifier_regex(contract, g) do
    frags =
      g.qualifiers
      |> Enum.filter(&qualifier_allowed_in_contract?(&1, contract))
      |> Enum.flat_map(&qualifier_pattern_fragments(&1, g.keywords))
      |> Enum.uniq()
      |> compact_qualifier_fragments()

    if frags == [], do: "", else: "(?: (?:" <> Enum.join(frags, "|") <> "))*"
  end

  # Factors exact identical-body qualifier pairs (`with X` + `without X`,
  # `X or greater` + `X or less`) so multi-slot patterns stay well below
  # PCRE2's compiled regex size limit without changing the accepted language.
  defp compact_qualifier_fragments(frags) do
    frags
    |> factor_prefix_pair("with\\ ", "without\\ ", "with(?:out)?\\ ")
    |> factor_suffix_pair("\\ or\\ greater", "\\ or\\ less", "\\ or\\ (?:greater|less)")
  end

  defp factor_prefix_pair(frags, p1, p2, merged_prefix) do
    set = MapSet.new(frags)

    {merged, consumed} =
      Enum.reduce(frags, {[], MapSet.new()}, fn frag, {acc, used} ->
        maybe_merge_prefix_frag(frag, p1, p2, merged_prefix, set, acc, used)
      end)

    Enum.reject(frags, &MapSet.member?(consumed, &1)) ++ Enum.reverse(merged)
  end

  defp maybe_merge_prefix_frag(frag, p1, p2, merged_prefix, set, acc, used) do
    if String.starts_with?(frag, p1) do
      tail = String.replace_prefix(frag, p1, "")
      partner = p2 <> tail

      if MapSet.member?(set, partner),
        do: {[merged_prefix <> tail | acc], used |> MapSet.put(frag) |> MapSet.put(partner)},
        else: {acc, used}
    else
      {acc, used}
    end
  end

  defp factor_suffix_pair(frags, s1, s2, merged_suffix) do
    set = MapSet.new(frags)

    {merged, consumed} =
      Enum.reduce(frags, {[], MapSet.new()}, fn frag, {acc, used} ->
        maybe_merge_suffix_frag(frag, s1, s2, merged_suffix, set, acc, used)
      end)

    Enum.reject(frags, &MapSet.member?(consumed, &1)) ++ Enum.reverse(merged)
  end

  defp maybe_merge_suffix_frag(frag, s1, s2, merged_suffix, set, acc, used) do
    if String.ends_with?(frag, s1) do
      head = String.replace_suffix(frag, s1, "")
      partner = head <> s2

      if MapSet.member?(set, partner),
        do: {[head <> merged_suffix | acc], used |> MapSet.put(frag) |> MapSet.put(partner)},
        else: {acc, used}
    else
      {acc, used}
    end
  end

  defp qualifier_allowed_in_contract?(q, contract) do
    not (contract.allow_in_static and not q.allow_in_static?) and
      Enum.any?(q.allowed_zones, fn z ->
        z in contract.allowed_zones or (z == :card and :card in contract.allowed_entities)
      end)
  end

  defp qualifier_pattern_fragments(%{scope_rule: :subtype_list}, _kws) do
    st = subtype_token_regex()
    ["that's an? " <> st <> "(?:, an? " <> st <> ")*,? or an? " <> st]
  end

  defp qualifier_pattern_fragments(q, kws) do
    Enum.map([q.pattern | q.alt_patterns], &qualifier_single_fragment(&1, kws))
  end

  defp qualifier_single_fragment(pat, kws) do
    ~r/(\{[a-z][a-z0-9_]*:[a-z][a-z0-9_]*\})/
    |> Regex.split(pat, include_captures: true)
    |> Enum.map_join("", fn part ->
      case Regex.run(~r/\A\{[a-z][a-z0-9_]*:([a-z][a-z0-9_]*)\}\z/, part) do
        [_, type_str] -> slot_fragment_for_part(type_str, kws)
        _ -> Regex.escape(part)
      end
    end)
  end

  defp build_zone_regex(contract, g) do
    if :graveyard in contract.allowed_zones do
      frags =
        g.zones
        |> Enum.filter(fn z ->
          (is_nil(contract.preposition) or z.preposition == contract.preposition) and
            (contract.allow_mass_gy or not is_nil(z.target_in_zone))
        end)
        |> Enum.map(&Regex.escape(&1.pattern))

      if frags == [], do: "(?!x)x", else: " (?:" <> Enum.join(frags, "|") <> ")"
    else
      ""
    end
  end

  defp ci_initial_escape_with_slots(pat, kws \\ %{}) do
    parts =
      Regex.split(~r/(\{[a-z][a-z0-9_]*:[a-z][a-z0-9_]*\})/, pat, include_captures: true)
      |> Enum.reject(&(&1 == ""))

    parts
    |> Enum.with_index()
    |> Enum.map_join("", &escape_slot_or_literal_part(&1, kws))
  end

  defp escape_slot_or_literal_part({part, idx}, kws) do
    case Regex.run(~r/\A\{[a-z][a-z0-9_]*:([a-z][a-z0-9_]*)\}\z/, part) do
      [_, "color"] when idx == 0 -> "(?:[Ww]hite|[Bb]lue|[Bb]lack|[Rr]ed|[Gg]reen)"
      [_, "plural_number"] when idx == 0 -> plural_number_ci_regex()
      [_, type_str] -> slot_fragment_for_part(type_str, kws)
      _ -> if idx == 0, do: ci_initial_escape(part), else: Regex.escape(part)
    end
  end

  defp slot_fragment_for_part("pos_number", _kws),
    do:
      "(?:[1-9][0-9]*|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty)"

  defp slot_fragment_for_part("number", _kws),
    do:
      "(?:0|[1-9][0-9]*|zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty)"

  defp slot_fragment_for_part("plural_number", _kws),
    do:
      "(?:[2-9]|[1-9][0-9]+|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty)"

  defp slot_fragment_for_part("color", _kws),
    do: "(?:[Ww]hite|[Bb]lue|[Bb]lack|[Rr]ed|[Gg]reen)"

  defp slot_fragment_for_part("permanent_subtype", _kws), do: subtype_token_regex()
  defp slot_fragment_for_part("plural_subtype", _kws), do: subtype_token_regex()
  defp slot_fragment_for_part("spell_subtype", _kws), do: spell_subtype_token_regex()

  defp slot_fragment_for_part("keyword", kws) do
    base_words =
      if map_size(kws) > 0,
        do: Map.keys(kws),
        else: Map.keys(Slots.manifest_tables().keyword_text)

    words = Enum.uniq(["toxic", "backup" | base_words])

    "(?:" <>
      (words |> Enum.sort_by(&(-String.length(&1))) |> Enum.map_join("|", &Regex.escape/1)) <> ")"
  end

  defp slot_fragment_for_part("counter_kind", _kws) do
    "(?:[+-](?:0|[1-9][0-9]*)/[+-](?:0|[1-9][0-9]*)|[a-z]+)"
  end

  defp slot_fragment_for_part("ability_source_filter", _kws) do
    Slots.manifest_tables().ability_source_filter
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
    |> then(&("(?:" <> &1 <> ")"))
  end

  defp slot_fragment_for_part(_, _kws), do: "[A-Za-z0-9'’+-]+"

  defp plural_number_ci_regex do
    "(?:[2-9]|[1-9][0-9]+|[Tt]wo|[Tt]hree|[Ff]our|[Ff]ive|[Ss]ix|[Ss]even|[Ee]ight|[Nn]ine|[Tt]en|[Ee]leven|[Tt]welve|[Tt]hirteen|[Ff]ourteen|[Ff]ifteen|[Ss]ixteen|[Ss]eventeen|[Ee]ighteen|[Nn]ineteen|[Tt]wenty)"
  end

  defp subtype_token_regex do
    "(?:Time Lords?|Urza['’]s|[A-Z][A-Za-z'’-]+)"
  end

  defp spell_subtype_token_regex do
    "(?:" <> (Subtypes.all_spell_subtypes() |> Enum.map_join("|", &Regex.escape/1)) <> ")"
  end

  defp ci_initial_escape(""), do: ""

  defp ci_initial_escape(str) do
    {first, rest} = String.next_grapheme(str)
    down = String.downcase(first)
    up = String.upcase(first)

    head =
      if down != up do
        "[" <> up <> down <> "]"
      else
        Regex.escape(first)
      end

    head <> Regex.escape(rest)
  end

  # --- Generic Decode Helpers ---

  defp decode_list(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, v} -> {:cont, {:ok, acc ++ [v]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_keys(map, allowed, tag) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> {:error, {tag, extra}}
    end
  end

  defp check_id(sec, id) do
    if Fields.valid_template_id?(id), do: :ok, else: {:error, {:invalid_template_id, sec, id}}
  end

  defp fetch_closed(table, key, tag) when is_binary(key) do
    case Map.fetch(table, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {tag, key}}
    end
  end

  defp fetch_closed(_table, other, tag), do: {:error, {tag, other}}

  defp decode_optional_closed(nil, _table), do: {:ok, nil}
  defp decode_optional_closed(str, table), do: fetch_closed(table, str, :unknown_closed_value)

  defp decode_optional_card_type(nil), do: {:ok, nil}
  defp decode_optional_card_type(str), do: fetch_closed(@card_types, str, :unknown_card_type)

  defp decode_optional_constraint(nil), do: {:ok, nil}

  defp decode_optional_constraint(str),
    do: fetch_closed(@target_constraints, str, :unknown_target_constraint)

  defp decode_optional_predicate(nil), do: {:ok, nil}
  defp decode_optional_predicate(raw), do: Expressions.decode_predicate_ir(raw)

  defp decode_optional_count(nil), do: {:ok, nil}
  defp decode_optional_count(raw), do: Expressions.decode_target_count_ir(raw)

  defp decode_bool(map, key, default) do
    case Map.get(map, key, default) do
      b when is_boolean(b) -> {:ok, b}
      other -> {:error, {:invalid_boolean_field, key, other}}
    end
  end

  defp decode_zone_list(list) when is_list(list) and list != [] do
    decode_closed_list(list, @part_zones)
  end

  defp decode_zone_list(other), do: {:error, {:invalid_allowed_zones, other}}

  defp decode_closed_list(list, table) when is_list(list) do
    decode_list(list, &fetch_closed(table, &1, :unknown_closed_value))
  end

  defp decode_closed_list(other, _table), do: {:error, {:expected_list, other}}

  # Keep CreatureTypes alias referenced for compile-time certainty.
  @doc false
  @spec valid_creature_type?(String.t()) :: boolean()
  def valid_creature_type?(st), do: CreatureTypes.member?(st)
end
