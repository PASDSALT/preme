defmodule Preme.Oracle.PlainDataCheck do
  @moduledoc """
  Plain-data and projection schema verifier called by `Preme.Oracle.Checks` on
  every scenario transition and action check.

  Verifies that every term returned to a driver by `Preme.Projection.for_player/2`
  (including `pending_prompt` and all projected objects, abilities, keywords, and
  target specs), `Preme.Projection.filter_events/4`, and
  `Preme.Engine.legal_actions/2` consists solely of plain data:

  - Zero structs, `Elixir.*` module atoms, functions, PIDs, ports, references, or
    improper lists.
  - Zero forbidden internal or compiled ability, predicate, cost, or IR map keys
    or unallowlisted tuples.
  - Zero raw `{SELF}` or `{GRANTOR}` template placeholders in strings.
  - Exact plain map schemas for projected `:abilities`, `:modes`, `:keywords`,
    target `:spec`s, and mana cost maps.
  - Bijective agreement between projected object `:keywords` and
    `from_keyword?: true` entries in `:abilities`, with redundant keywords
    deduplicated.
  - Clean prompt messages free of internal slot IDs or Elixir inspect syntax.
  - Target-slot phrase-vs-bounds consistency and retarget prompt slot invariants
    (CR 115.7d, CR 115.7f, CR 601.2d).
  """

  @forbidden_keys MapSet.new([
                    :entity_id,
                    :source_entity_id,
                    :from_entity_id,
                    :aura_entity_id,
                    :entity_ids,
                    :lki_snapshot,
                    :stack_data,
                    :definition_id,
                    :continuation,
                    :effect,
                    :trigger,
                    :condition,
                    :statics,
                    :modifications,
                    :replace_with,
                    :pattern,
                    :filter,
                    :non_mana,
                    :source_zones,
                    :tracked_object_ids,
                    :unambiguous_targets?,
                    :for_entity_id,
                    :triggering_object_id,
                    :triggering_object_entity_id,
                    :refers_to_event_object?,
                    :from_object_id,
                    :from_line,
                    :granted_timestamp,
                    :presence_id,
                    :action
                  ])

  @ability_keys [:from_keyword?, :granted?, :id, :kind, :line, :modes, :text]
  @ability_kinds [:activated, :triggered, :static, :mana, :spell]
  @mode_keys [:id, :label]
  @target_spec_keys [:constraint, :description, :divide, :id, :max, :min]
  @slot_ids [:t1, :t2, :t3, :t4, :enchant]
  @constraints [nil, :different_controllers, :same_zone]
  @mana_colors [:W, :U, :B, :R, :G]
  @mana_cost_atom_keys [:W, :U, :B, :R, :G, :C, :S, :generic, :X]
  @player_zones [:hand, :library, :graveyard]

  @plain_keyword_text_to_atom %{
    "Flying" => :flying,
    "Reach" => :reach,
    "Trample" => :trample,
    "Vigilance" => :vigilance,
    "Lifelink" => :lifelink,
    "Deathtouch" => :deathtouch,
    "Haste" => :haste,
    "Menace" => :menace,
    "Defender" => :defender,
    "Indestructible" => :indestructible,
    "Umbra armor" => :umbra_armor,
    "Flash" => :flash,
    "First strike" => :first_strike,
    "Double strike" => :double_strike,
    "Hexproof" => :hexproof,
    "Prowess" => :prowess,
    "Changeling" => :changeling,
    "Devoid" => :devoid,
    "Plainswalk" => :plainswalk,
    "Islandwalk" => :islandwalk,
    "Swampwalk" => :swampwalk,
    "Mountainwalk" => :mountainwalk,
    "Forestwalk" => :forestwalk,
    "Artifact landwalk" => :artifact_landwalk,
    "Nonbasic landwalk" => :nonbasic_landwalk,
    "Legendary landwalk" => :legendary_landwalk,
    "Snow forestwalk" => :snow_forestwalk,
    "Snow swampwalk" => :snow_swampwalk,
    "Fear" => :fear,
    "Shadow" => :shadow,
    "Evolve" => :evolve,
    "Mentor" => :mentor,
    "Battle cry" => :battle_cry,
    "Enlist" => :enlist,
    "Sunburst" => :sunburst,
    "Ravenous" => :ravenous,
    "Myriad" => :myriad,
    "Living weapon" => :living_weapon,
    "For Mirrodin!" => :for_mirrodin,
    "Exalted" => :exalted,
    "Cascade" => :cascade,
    "Storm" => :storm,
    "Conspire" => :conspire,
    "Shroud" => :shroud,
    "Horsemanship" => :horsemanship,
    "Flanking" => :flanking,
    "Rebound" => :rebound,
    "Wither" => :wither,
    "Infect" => :infect,
    "Persist" => :persist,
    "Undying" => :undying,
    "Intimidate" => :intimidate,
    "Skulk" => :skulk,
    "Unleash" => :unleash,
    "Riot" => :riot,
    "Station" => :station,
    "Decayed" => :decayed,
    "Convoke" => :convoke,
    "Improvise" => :improvise,
    "Delve" => :delve,
    "Split second" => :split_second,
    "Fuse" => :fuse,
    "Retrace" => :retrace,
    "Jump-start" => :jump_start,
    "Aftermath" => :aftermath
  }

  @non_redundant_keyword_atoms MapSet.new([
                                 :prowess,
                                 :evolve,
                                 :mentor,
                                 :battle_cry,
                                 :enlist,
                                 :sunburst,
                                 :ravenous,
                                 :myriad,
                                 :living_weapon,
                                 :for_mirrodin,
                                 :exalted,
                                 :cascade,
                                 :storm,
                                 :conspire,
                                 :flanking,
                                 :persist,
                                 :undying,
                                 :unleash,
                                 :riot,
                                 :station,
                                 :cumulative_upkeep,
                                 :encore,
                                 :ninjutsu,
                                 :bloodthirst_x,
                                 :decayed,
                                 :equip,
                                 :enchant,
                                 :kicker,
                                 :flashback,
                                 :affinity,
                                 :cycling,
                                 :echo,
                                 :unearth,
                                 :bestow,
                                 :buyback,
                                 :dash,
                                 :morph,
                                 :megamorph,
                                 :disguise,
                                 :madness,
                                 :suspend,
                                 :foretell,
                                 :plot
                               ])

  @pure_mana_regex ~r/\A(?:\{(?:0|[1-9][0-9]*|[WUBRGCSX]|2\/[WUBRG]|W\/U|W\/B|U\/B|U\/R|B\/R|B\/G|R\/G|R\/W|G\/W|G\/U)\})+\z/
  @prompt_internal_patterns [
    {"target slot id", ~r/\((?:t\d+|enchant)\)/},
    {"slot identifier", ~r/\bt[1-9]\d*\b/},
    {"Elixir range syntax", ~r/\d+\.\.\d+/},
    {"raw atom syntax", ~r/(?<!\w):[a-z][a-z0-9_]*\??/},
    {"snake_case identifier", ~r/\b[a-z][a-z0-9]*_[a-z0-9_]+\b/},
    {"struct inspect syntax", ~r/%[A-Z][A-Za-z0-9.]*\{/},
    {"map inspect syntax", ~r/%\{/},
    {"MapSet inspect syntax", ~r/#MapSet</},
    {"Elixir module name", ~r/\bElixir\.[A-Z]/},
    {"arrow operator", ~r/ -> /}
  ]

  @word_to_count %{
    "zero" => 0,
    "one" => 1,
    "two" => 2,
    "three" => 3,
    "four" => 4,
    "five" => 5,
    "six" => 6,
    "seven" => 7,
    "eight" => 8,
    "nine" => 9,
    "ten" => 10
  }

  @doc """
  Validates a full `Preme.Projection.for_player/2` view for `viewer`.

  Performs a recursive plain-data and schema pass (forbidding structs, internal
  keys, unallowlisted tuples, and raw `{SELF}`/`{GRANTOR}` placeholders while
  checking `:abilities`, `:modes`, `:keywords`, target `:spec`, mana cost maps,
  and object `:keywords`/`:abilities` agreement), followed by prompt message
  hygiene, `:choose_targets` bounds agreement, and retarget slot invariants.

  Returns `:ok` or `{:fail, reason}`.
  """
  @spec check_projection(map(), atom()) :: :ok | {:fail, String.t()}
  def check_projection(proj, viewer) do
    err =
      check_term(proj, :root, check_placeholders?: true) ||
        check_projected_prompt_message(proj) ||
        check_projected_choose_targets_bounds(proj) ||
        check_projected_retarget_slots(proj)

    case err do
      nil -> :ok
      msg -> {:fail, "plain-data check (5) for #{viewer} in projection: #{msg}"}
    end
  end

  @doc """
  Validates a `Preme.Projection.filter_events/4` list for `viewer`.

  Recursively enforces plain-data constraints, forbidden-key exclusion, allowlisted
  tuple shapes, and absence of raw `{SELF}`/`{GRANTOR}` placeholders in `:events`
  context. Returns `:ok` or `{:fail, reason}`.
  """
  @spec check_filtered_events([map()], atom()) :: :ok | {:fail, String.t()}
  def check_filtered_events(filtered, viewer) do
    case check_term(filtered, :events, check_placeholders?: true) do
      nil -> :ok
      msg -> {:fail, "plain-data check (5) for #{viewer} in filtered_events: #{msg}"}
    end
  end

  @doc """
  Validates a `Preme.Engine.legal_actions/2` result list for `pid`.

  Verifies that `actions` is a proper list containing only canonical plain action
  tuples/atoms (`:pass_priority`, `:concede`, `:play_land`, `:cast_spell`,
  `:special_action`, `:activate_ability`, `:activate_mana_ability`, and
  `:respond_prompt`) with plain option maps and ability IDs. Returns `:ok` or
  `{:fail, reason}`.
  """
  @spec check_legal_actions([term()], atom()) :: :ok | {:fail, String.t()}
  def check_legal_actions(actions, pid) when is_list(actions) do
    case check_legal_action_list(actions) do
      nil -> :ok
      msg -> {:fail, "plain-data check (5) for #{pid} in legal_actions: #{msg}"}
    end
  end

  def check_legal_actions(other, pid) do
    {:fail,
     "plain-data check (5) for #{pid} in legal_actions: expected list, got #{inspect(other)}"}
  end

  # --- Core Recursive Validator ---

  defp check_term(term, _ctx, _opts) when is_struct(term) do
    "engine struct #{inspect(term.__struct__)} leaked"
  end

  defp check_term(term, _ctx, _opts) when is_function(term), do: "function leaked"
  defp check_term(term, _ctx, _opts) when is_pid(term), do: "pid leaked"
  defp check_term(term, _ctx, _opts) when is_port(term), do: "port leaked"
  defp check_term(term, _ctx, _opts) when is_reference(term), do: "reference leaked"

  defp check_term(str, _ctx, opts) when is_binary(str) do
    if Keyword.get(opts, :check_placeholders?, false) and
         (String.contains?(str, "{SELF}") or String.contains?(str, "{GRANTOR}")) do
      "raw template placeholder leaked in #{inspect(str)}"
    else
      nil
    end
  end

  defp check_term(atom, _ctx, _opts) when is_atom(atom) do
    if module_atom?(atom), do: "module atom #{inspect(atom)} leaked", else: nil
  end

  defp check_term(num, _ctx, _opts) when is_number(num), do: nil

  defp check_term(list, ctx, opts) when is_list(list) do
    check_proper_list(list, ctx, opts)
  end

  defp check_term(map, ctx, opts) when is_map(map) do
    entry_err =
      Enum.find_value(map, fn {k, v} ->
        check_map_entry(k, v, ctx, opts)
      end)

    entry_err || maybe_check_object_keyword_agreement(map, ctx)
  end

  defp check_term(tuple, ctx, opts) when is_tuple(tuple) do
    if allowed_tuple?(tuple, ctx) do
      check_tuple_elements(tuple, 0, tuple_size(tuple), opts)
    else
      "non-plain or compiled tuple #{inspect(tuple)} leaked (context=#{ctx})"
    end
  end

  defp check_proper_list([], _ctx, _opts), do: nil

  defp check_proper_list([h | t], ctx, opts) do
    check_term(h, ctx, opts) || check_proper_list(t, ctx, opts)
  end

  defp check_proper_list(improper_tail, _ctx, _opts) do
    "improper list tail #{inspect(improper_tail)} leaked"
  end

  defp check_tuple_elements(_tuple, idx, size, _opts) when idx >= size, do: nil

  defp check_tuple_elements(tuple, idx, size, opts) do
    check_tuple_elem(elem(tuple, idx), opts) ||
      check_tuple_elements(tuple, idx + 1, size, opts)
  end

  defp check_tuple_elem(elem, _opts) when is_struct(elem),
    do: "engine struct #{inspect(elem.__struct__)} leaked inside tuple"

  defp check_tuple_elem(elem, opts) when is_binary(elem) or is_atom(elem),
    do: check_term(elem, :tuple_elem, opts)

  defp check_tuple_elem(elem, opts) when is_tuple(elem),
    do: check_tuple_elements(elem, 0, tuple_size(elem), opts)

  defp check_tuple_elem(elem, _opts) when is_number(elem), do: nil

  defp check_tuple_elem(elem, _opts),
    do: "unexpected non-scalar element #{inspect(elem)} inside tuple"

  defp check_map_entry(k, v, ctx, opts) do
    if MapSet.member?(@forbidden_keys, k) do
      "forbidden internal or compiled key #{inspect(k)} leaked"
    else
      check_allowed_map_entry(k, v, ctx, opts)
    end
  end

  defp check_allowed_map_entry(:abilities, v, ctx, opts) when ctx != :events,
    do: check_abilities_list(v, opts)

  defp check_allowed_map_entry(:modes, v, ctx, opts) when ctx != :events,
    do: check_modes_list(v, opts)

  defp check_allowed_map_entry(:keywords, v, ctx, opts) when ctx != :events,
    do: check_keywords_list(v, opts)

  defp check_allowed_map_entry(:spec, v, ctx, opts) when ctx != :events,
    do: check_target_spec(v, opts)

  defp check_allowed_map_entry(:cost, v, _ctx, _opts),
    do: check_mana_cost_map(v, :cost)

  defp check_allowed_map_entry(:kicker_cost, v, _ctx, _opts),
    do: check_mana_cost_map(v, :kicker_cost)

  defp check_allowed_map_entry(:buyback_cost, v, _ctx, _opts),
    do: check_mana_cost_map(v, :buyback_cost)

  defp check_allowed_map_entry(:options, v, ctx, opts) when ctx != :events and is_list(v),
    do: check_term(v, :options, opts)

  defp check_allowed_map_entry(:candidates, v, ctx, opts) when ctx != :events and is_list(v),
    do: check_term(:candidates, :key, opts) || check_term(v, :candidates, opts)

  defp check_allowed_map_entry(k, v, ctx, opts) do
    val_ctx = value_context_for_key(k, ctx)
    check_term(k, :key, opts) || check_term(v, val_ctx, opts)
  end

  defp value_context_for_key(:id, :candidates), do: :replacement_id
  defp value_context_for_key(:ability_id, _ctx), do: :ability_id
  defp value_context_for_key(_k, :candidates), do: :root
  defp value_context_for_key(_k, ctx), do: ctx

  # --- Schema Validators ---

  defp check_abilities_list(abilities, opts) when is_list(abilities) do
    check_list_each(abilities, &check_one_ability(&1, opts))
  end

  defp check_abilities_list(other, _opts) do
    "expected abilities list, got #{inspect(other)}"
  end

  defp check_one_ability(ab, opts) when is_map(ab) and not is_struct(ab) do
    keys = ab |> Map.keys() |> Enum.sort()

    if keys != @ability_keys do
      "projected ability keys must be #{inspect(@ability_keys)}, got #{inspect(keys)}"
    else
      check_ability_fields(ab) ||
        check_term(ab.text, :ability_text, opts) ||
        check_modes_list(ab.modes, opts)
    end
  end

  defp check_one_ability(other, _opts) do
    "projected ability must be a plain map, got #{inspect(other)}"
  end

  defp check_ability_fields(ab) do
    cond do
      ab.kind not in @ability_kinds ->
        "projected ability has invalid kind #{inspect(ab.kind)}"

      not is_boolean(ab.from_keyword?) ->
        "projected ability has non-boolean from_keyword?: #{inspect(ab.from_keyword?)}"

      not is_boolean(ab.granted?) ->
        "projected ability has non-boolean granted?: #{inspect(ab.granted?)}"

      true ->
        check_ability_line_text_and_id(ab)
    end
  end

  defp check_ability_line_text_and_id(ab) do
    cond do
      ab.granted? and not is_nil(ab.line) ->
        "granted projected ability must have nil line, got #{inspect(ab.line)}"

      not optional_pos_int?(ab.line) ->
        "projected ability has invalid line #{inspect(ab.line)}"

      not optional_binary?(ab.text) ->
        "projected ability has invalid text #{inspect(ab.text)}"

      not valid_ability_id_value?(ab.id) ->
        "projected ability has invalid id #{inspect(ab.id)}"

      true ->
        nil
    end
  end

  defp optional_pos_int?(nil), do: true
  defp optional_pos_int?(n), do: is_integer(n) and n > 0

  defp optional_binary?(nil), do: true
  defp optional_binary?(s), do: is_binary(s)

  defp check_modes_list(modes, opts) when is_list(modes) do
    check_list_each(modes, &check_one_mode(&1, opts))
  end

  defp check_modes_list(other, _opts), do: "expected modes list, got #{inspect(other)}"

  defp check_one_mode(mode, opts) when is_map(mode) and not is_struct(mode) do
    keys = mode |> Map.keys() |> Enum.sort()

    cond do
      keys != @mode_keys ->
        "projected mode keys must be #{inspect(@mode_keys)}, got #{inspect(keys)}"

      not (is_integer(mode.id) and mode.id > 0) ->
        "projected mode has invalid id #{inspect(mode.id)}"

      not (is_nil(mode.label) or is_binary(mode.label)) ->
        "projected mode has invalid label #{inspect(mode.label)}"

      true ->
        check_term(mode.label, :mode_label, opts)
    end
  end

  defp check_one_mode(other, _opts), do: "projected mode must be plain map, got #{inspect(other)}"

  defp check_keywords_list(kws, opts) when is_list(kws) do
    check_list_each(kws, &check_one_keyword(&1, opts))
  end

  defp check_keywords_list(other, _opts), do: "expected keywords list, got #{inspect(other)}"

  defp check_one_keyword({tag, s}, opts)
       when tag in [:hexproof_from, :ward, :protection] and is_binary(s) and s != "" do
    check_term(s, :keyword, opts)
  end

  defp check_one_keyword(kw, _opts) do
    if valid_projected_keyword?(kw) do
      nil
    else
      "non-plain or compiled keyword #{inspect(kw)} leaked"
    end
  end

  defp valid_projected_keyword?(kw) when is_atom(kw), do: not module_atom?(kw)
  defp valid_projected_keyword?({:crew, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:bushido, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:soulshift, n}) when is_integer(n) and n >= 0, do: true
  defp valid_projected_keyword?({:bloodthirst, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:toxic, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:afterlife, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:dredge, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:mobilize, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:fabricate, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:renown, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:modular, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:graft, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:devour, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:rampage, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:casualty, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:fading, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:vanishing, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:backup, n}) when is_integer(n) and n > 0, do: true
  defp valid_projected_keyword?({:typecycling, s}) when is_binary(s) and s != "", do: true
  defp valid_projected_keyword?({:protection, :everything}), do: true
  defp valid_projected_keyword?({:protection, s}) when is_binary(s) and s != "", do: true
  defp valid_projected_keyword?({:hexproof_from, s}) when is_binary(s) and s != "", do: true
  defp valid_projected_keyword?({:ward, s}) when is_binary(s) and s != "", do: true
  defp valid_projected_keyword?({:squad, s}) when is_binary(s) and s != "", do: true
  defp valid_projected_keyword?({:offspring, s}) when is_binary(s) and s != "", do: true
  defp valid_projected_keyword?(_), do: false

  defp check_target_spec(spec, opts) when is_map(spec) and not is_struct(spec) do
    keys = spec |> Map.keys() |> Enum.sort()

    if keys != @target_spec_keys do
      "projected target spec keys must be #{inspect(@target_spec_keys)}, got #{inspect(keys)}"
    else
      check_target_spec_fields(spec) ||
        check_target_spec_phrase_bounds(spec) ||
        check_term(spec.description, :target_desc, opts)
    end
  end

  defp check_target_spec(other, _opts) do
    "projected target spec must be a plain map, got #{inspect(other)}"
  end

  defp check_target_spec_fields(spec) do
    cond do
      spec.id not in @slot_ids ->
        "projected target spec has invalid id #{inspect(spec.id)}"

      not non_empty_binary?(spec.description) ->
        "projected target spec has invalid description #{inspect(spec.description)}"

      not valid_target_bounds?(spec.min, spec.max) ->
        "projected target spec has invalid bounds {#{inspect(spec.min)}, #{inspect(spec.max)}}"

      spec.constraint not in @constraints ->
        "projected target spec has invalid constraint #{inspect(spec.constraint)}"

      not optional_pos_int?(spec.divide) ->
        "projected target spec has invalid divide #{inspect(spec.divide)}"

      true ->
        nil
    end
  end

  defp non_empty_binary?(s), do: is_binary(s) and s != ""

  defp valid_target_bounds?(min, max),
    do: is_integer(min) and is_integer(max) and min >= 0 and min <= max

  defp check_mana_cost_map(nil, _key), do: nil

  defp check_mana_cost_map(cost, key) when is_map(cost) and not is_struct(cost) do
    Enum.find_value(cost, fn {k, v} ->
      cond do
        not valid_mana_cost_key?(k) ->
          "non-mana-cost key #{inspect(k)} inside #{inspect(key)}"

        not (is_integer(v) and v >= 0) ->
          "non-integer count #{inspect(v)} inside #{inspect(key)}"

        true ->
          nil
      end
    end)
  end

  defp check_mana_cost_map(other, key) do
    "compiled or non-map #{inspect(key)} value #{inspect(other)} leaked"
  end

  defp valid_mana_cost_key?(k) when k in @mana_cost_atom_keys, do: true

  defp valid_mana_cost_key?({:hybrid, a, b}) when a in @mana_colors and b in @mana_colors,
    do: true

  defp valid_mana_cost_key?({:hybrid_2, c}) when c in @mana_colors, do: true

  defp valid_mana_cost_key?(_), do: false

  # --- Allowlisted Plain Tuple Shapes ---

  defp allowed_tuple?({z, pid}, _ctx) when z in @player_zones and is_atom(pid),
    do: not module_atom?(pid)

  defp allowed_tuple?({:object, oid}, _ctx) when is_integer(oid), do: true
  defp allowed_tuple?({:player, pid}, _ctx) when is_atom(pid), do: not module_atom?(pid)
  defp allowed_tuple?({:win, pid}, _ctx) when is_atom(pid), do: not module_atom?(pid)

  defp allowed_tuple?({:hybrid, a, b}, _ctx) when a in @mana_colors and b in @mana_colors,
    do: true

  defp allowed_tuple?({:hybrid_2, c}, _ctx) when c in @mana_colors, do: true

  defp allowed_tuple?({:dredge, oid, n}, :options)
       when is_integer(oid) and is_integer(n) and n > 0, do: true

  defp allowed_tuple?(tuple, :replacement_id), do: plain_replacement_id?(tuple)
  defp allowed_tuple?(tuple, :ability_id), do: plain_ability_id?(tuple)
  defp allowed_tuple?(_tuple, _ctx), do: false

  defp valid_ability_id_value?(nil), do: true
  defp valid_ability_id_value?(id) when is_atom(id), do: not module_atom?(id)
  defp valid_ability_id_value?(id) when is_integer(id), do: true
  defp valid_ability_id_value?(id) when is_tuple(id), do: plain_ability_id?(id)
  defp valid_ability_id_value?(_), do: false

  defp plain_ability_id?({:line, n}) when is_integer(n), do: true
  defp plain_ability_id?({:line, n, sub}) when is_integer(n) and is_integer(sub), do: true
  defp plain_ability_id?({:intrinsic_mana, st}) when is_binary(st), do: true
  defp plain_ability_id?({:delayed, id}) when is_integer(id), do: true

  defp plain_ability_id?({:reflexive, ab_id, idx}) when is_integer(idx),
    do: valid_ability_id_value?(ab_id)

  defp plain_ability_id?({:copy_exception, src_oid, idx})
       when is_integer(src_oid) and is_integer(idx),
       do: true

  defp plain_ability_id?({:copy_exception, src_oid, idx, tag})
       when is_integer(src_oid) and is_integer(idx) and is_atom(tag),
       do: not module_atom?(tag)

  defp plain_ability_id?({:keyword_trigger, ab_id, idx}) when is_integer(idx),
    do: valid_ability_id_value?(ab_id)

  defp plain_ability_id?({:keyword_entry, ab_id, idx}) when is_integer(idx),
    do: valid_ability_id_value?(ab_id)

  defp plain_ability_id?({:granted_keyword, eff_key, idx}) when is_integer(idx),
    do: plain_effect_key?(eff_key)

  defp plain_ability_id?({:granted_keyword, eff_key, {mod_idx, sub_idx}})
       when is_integer(mod_idx) and is_integer(sub_idx),
       do: plain_effect_key?(eff_key)

  defp plain_ability_id?({:granted_ability, eff_key, idx}) when is_integer(idx),
    do: plain_effect_key?(eff_key)

  defp plain_ability_id?({:granted_keyword_trigger, eff_key, idx}) when is_integer(idx),
    do: plain_effect_key?(eff_key)

  defp plain_ability_id?({:granted_ability_keyword_trigger, ab_id, idx}) when is_integer(idx),
    do: valid_ability_id_value?(ab_id)

  defp plain_ability_id?(_), do: false

  defp plain_effect_key?({:static, oid, {ab_id, sub_idx}})
       when is_integer(oid) and is_integer(sub_idx),
       do: valid_ability_id_value?(ab_id)

  defp plain_effect_key?({:static, oid, ab_id}) when is_integer(oid),
    do: valid_ability_id_value?(ab_id)

  defp plain_effect_key?({:static, oid, ab_id, idx}) when is_integer(oid) and is_integer(idx),
    do: valid_ability_id_value?(ab_id)

  defp plain_effect_key?({:floating, id}) when is_integer(id), do: true
  defp plain_effect_key?({:kw_counter, oid, ck}) when is_integer(oid) and is_binary(ck), do: true
  defp plain_effect_key?({:carryover, eff_key}), do: plain_effect_key?(eff_key)

  defp plain_effect_key?({:carryover, oid, ab_id}) when is_integer(oid),
    do: valid_ability_id_value?(ab_id)

  defp plain_effect_key?(_), do: false

  defp plain_replacement_id?({:static, oid, ab_id}) when is_integer(oid),
    do: valid_ability_id_value?(ab_id)

  defp plain_replacement_id?({:floating, id}) when is_integer(id), do: true
  defp plain_replacement_id?({:etb, ab_id}), do: valid_ability_id_value?(ab_id)

  defp plain_replacement_id?({:self_zone_move, oid, ab_id}) when is_integer(oid),
    do: valid_ability_id_value?(ab_id)

  defp plain_replacement_id?({:rule, {:protection, id}})
       when is_integer(id) or is_atom(id),
       do: is_integer(id) or not module_atom?(id)

  defp plain_replacement_id?({:rule, tag}) when is_atom(tag), do: not module_atom?(tag)
  defp plain_replacement_id?(_), do: false

  # --- Legal Actions Validator ---

  defp check_legal_action_list([]), do: nil

  defp check_legal_action_list([act | rest]) do
    check_one_legal_action(act) || check_legal_action_list(rest)
  end

  defp check_legal_action_list(improper) do
    "improper legal_actions tail #{inspect(improper)}"
  end

  defp check_one_legal_action(:pass_priority), do: nil
  defp check_one_legal_action(:concede), do: nil
  defp check_one_legal_action({:play_land, oid}) when is_integer(oid), do: nil

  defp check_one_legal_action({:play_land, oid, opts})
       when is_integer(oid) and is_map(opts) and not is_struct(opts) do
    check_term(opts, :legal_action_opts, check_placeholders?: true)
  end

  defp check_one_legal_action({:cast_spell, oid, opts})
       when is_integer(oid) and is_map(opts) and not is_struct(opts) do
    check_term(opts, :legal_action_opts, check_placeholders?: true)
  end

  defp check_one_legal_action({:special_action, oid, action, opts})
       when is_integer(oid) and action in [:turn_face_up, :suspend, :foretell, :plot] and
              is_map(opts) and not is_struct(opts) do
    check_term(opts, :legal_action_opts, check_placeholders?: true)
  end

  defp check_one_legal_action({tag, oid, ab_id})
       when tag in [:activate_ability, :activate_mana_ability] and is_integer(oid) do
    if not is_nil(ab_id) and valid_ability_id_value?(ab_id),
      do: nil,
      else: "non-plain ability_id #{inspect(ab_id)} in #{tag}"
  end

  defp check_one_legal_action({:respond_prompt, id, kind})
       when is_integer(id) and is_atom(kind) do
    if module_atom?(kind), do: "module atom #{inspect(kind)} in :respond_prompt", else: nil
  end

  defp check_one_legal_action(other) do
    "unexpected or non-plain legal action #{inspect(other)}"
  end

  defp check_list_each([], _fun), do: nil

  defp check_list_each([h | t], fun) do
    fun.(h) || check_list_each(t, fun)
  end

  defp check_list_each(improper, _fun), do: "improper list tail #{inspect(improper)}"

  # --- Object Keyword/Ability Agreement & Prompt Message Hygiene ---

  defp maybe_check_object_keyword_agreement(%{abilities: abs, keywords: kws}, ctx)
       when ctx != :events and is_list(abs) and is_list(kws) do
    check_object_keyword_agreement(kws, abs)
  end

  defp maybe_check_object_keyword_agreement(_map, _ctx), do: nil

  defp check_object_keyword_agreement(keywords, abilities) do
    kw_set = MapSet.new(keywords)
    kw_abilities = Enum.filter(abilities, &Map.get(&1, :from_keyword?, false))

    with {:ok, parsed_kws} <- parse_keyword_abilities(kw_abilities),
         :ok <- assert_abilities_in_keywords(parsed_kws, kw_set),
         :ok <- assert_keywords_in_abilities(keywords, MapSet.new(parsed_kws)),
         :ok <- assert_redundant_keywords_unique(parsed_kws) do
      nil
    else
      {:error, msg} -> msg
    end
  end

  defp parse_keyword_abilities(kw_abilities) do
    Enum.reduce_while(kw_abilities, {:ok, []}, fn ab, {:ok, acc} ->
      case parse_one_keyword_ability(ab) do
        {:ok, kw} -> {:cont, {:ok, [kw | acc]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
  end

  defp parse_one_keyword_ability(ab) do
    case parse_keyword_ability_text(ab.text) do
      {:ok, kw} ->
        expected = expected_keyword_kind(kw)

        if ab.kind == expected do
          {:ok, kw}
        else
          {:error,
           "from_keyword?: true ability #{inspect(ab.text)} has kind #{inspect(ab.kind)}, expected #{inspect(expected)}"}
        end

      :error ->
        {:error, "from_keyword?: true ability has unrecognized keyword text #{inspect(ab.text)}"}
    end
  end

  defp expected_keyword_kind(:prowess), do: :triggered
  defp expected_keyword_kind(:evolve), do: :triggered
  defp expected_keyword_kind(:mentor), do: :triggered
  defp expected_keyword_kind(:battle_cry), do: :triggered
  defp expected_keyword_kind(:enlist), do: :triggered
  defp expected_keyword_kind(:myriad), do: :triggered
  defp expected_keyword_kind(:living_weapon), do: :triggered
  defp expected_keyword_kind(:for_mirrodin), do: :triggered
  defp expected_keyword_kind(:exalted), do: :triggered
  defp expected_keyword_kind(:cascade), do: :triggered
  defp expected_keyword_kind(:storm), do: :triggered
  defp expected_keyword_kind(:conspire), do: :triggered
  defp expected_keyword_kind(:flanking), do: :triggered
  defp expected_keyword_kind(:persist), do: :triggered
  defp expected_keyword_kind(:undying), do: :triggered
  defp expected_keyword_kind({:bushido, _}), do: :triggered
  defp expected_keyword_kind({:soulshift, _}), do: :triggered
  defp expected_keyword_kind({:afterlife, _}), do: :triggered
  defp expected_keyword_kind({:mobilize, _}), do: :triggered
  defp expected_keyword_kind({:fabricate, _}), do: :triggered
  defp expected_keyword_kind({:renown, _}), do: :triggered
  defp expected_keyword_kind({:modular, _}), do: :triggered
  defp expected_keyword_kind({:graft, _}), do: :triggered
  defp expected_keyword_kind(:ravenous), do: :triggered
  defp expected_keyword_kind({:rampage, _}), do: :triggered
  defp expected_keyword_kind({:casualty, _}), do: :triggered
  defp expected_keyword_kind({:fading, _}), do: :triggered
  defp expected_keyword_kind({:vanishing, _}), do: :triggered
  defp expected_keyword_kind({:backup, _}), do: :triggered
  defp expected_keyword_kind(:echo), do: :triggered
  defp expected_keyword_kind(:cumulative_upkeep), do: :triggered
  defp expected_keyword_kind({:ward, _}), do: :triggered
  defp expected_keyword_kind({:squad, _}), do: :triggered
  defp expected_keyword_kind({:offspring, _}), do: :triggered
  defp expected_keyword_kind(:equip), do: :activated
  defp expected_keyword_kind(:cycling), do: :activated
  defp expected_keyword_kind({:typecycling, _}), do: :activated
  defp expected_keyword_kind(:unearth), do: :activated
  defp expected_keyword_kind(:encore), do: :activated
  defp expected_keyword_kind(:ninjutsu), do: :activated
  defp expected_keyword_kind(:station), do: :activated
  defp expected_keyword_kind({:crew, _}), do: :activated
  defp expected_keyword_kind(_), do: :static

  defp assert_abilities_in_keywords(parsed_kws, kw_set) do
    case Enum.find(parsed_kws, &(not MapSet.member?(kw_set, &1))) do
      nil ->
        :ok

      extra ->
        {:error,
         "from_keyword?: true ability #{inspect(extra)} is missing from object :keywords #{inspect(MapSet.to_list(kw_set))}"}
    end
  end

  defp assert_keywords_in_abilities(keywords, ab_kw_set) do
    case Enum.find(keywords, fn kw ->
           not (MapSet.member?(ab_kw_set, kw) or
                  (kw == :cycling and Enum.any?(ab_kw_set, &match?({:typecycling, _}, &1))))
         end) do
      nil ->
        :ok

      missing ->
        {:error,
         "keyword #{inspect(missing)} in object :keywords has no matching from_keyword?: true projected ability"}
    end
  end

  defp assert_redundant_keywords_unique(parsed_kws) do
    parsed_kws
    |> Enum.filter(&redundant_projected_keyword?/1)
    |> Enum.frequencies()
    |> Enum.find(fn {_kw, count} -> count > 1 end)
    |> case do
      nil ->
        :ok

      {dup_kw, count} ->
        {:error,
         "redundant keyword #{inspect(dup_kw)} projected #{count} times in object :abilities"}
    end
  end

  defp redundant_projected_keyword?({:ward, _}), do: false
  defp redundant_projected_keyword?({:squad, _}), do: false
  defp redundant_projected_keyword?({:offspring, _}), do: false
  defp redundant_projected_keyword?({:crew, _}), do: false
  defp redundant_projected_keyword?({:bushido, _}), do: false
  defp redundant_projected_keyword?({:soulshift, _}), do: false
  defp redundant_projected_keyword?({:bloodthirst, _}), do: false
  defp redundant_projected_keyword?({:toxic, _}), do: false
  defp redundant_projected_keyword?({:afterlife, _}), do: false
  defp redundant_projected_keyword?({:dredge, _}), do: false
  defp redundant_projected_keyword?({:mobilize, _}), do: false
  defp redundant_projected_keyword?({:fabricate, _}), do: false
  defp redundant_projected_keyword?({:renown, _}), do: false
  defp redundant_projected_keyword?({:modular, _}), do: false
  defp redundant_projected_keyword?({:graft, _}), do: false
  defp redundant_projected_keyword?({:devour, _}), do: false
  defp redundant_projected_keyword?({:rampage, _}), do: false
  defp redundant_projected_keyword?({:casualty, _}), do: false
  defp redundant_projected_keyword?({:fading, _}), do: false
  defp redundant_projected_keyword?({:vanishing, _}), do: false
  defp redundant_projected_keyword?({:backup, _}), do: false
  defp redundant_projected_keyword?({:typecycling, _}), do: false
  defp redundant_projected_keyword?({:hexproof_from, _}), do: true
  defp redundant_projected_keyword?({:protection, _}), do: true

  defp redundant_projected_keyword?(kw) when is_atom(kw),
    do: not MapSet.member?(@non_redundant_keyword_atoms, kw)

  defp redundant_projected_keyword?(_), do: false

  defp parse_keyword_ability_text("Protection from everything"),
    do: {:ok, {:protection, :everything}}

  defp parse_keyword_ability_text("Protection from " <> quality) when quality != "",
    do: {:ok, {:protection, quality}}

  defp parse_keyword_ability_text("Hexproof from " <> quality) when quality != "",
    do: {:ok, {:hexproof_from, quality}}

  defp parse_keyword_ability_text("Crew " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:crew, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Bushido " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:bushido, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Soulshift " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n >= 0 -> {:ok, {:soulshift, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Bloodthirst X"), do: {:ok, :bloodthirst_x}

  defp parse_keyword_ability_text("Bloodthirst " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:bloodthirst, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Toxic " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:toxic, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Afterlife " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:afterlife, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Dredge " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:dredge, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Mobilize " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:mobilize, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Fabricate " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:fabricate, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Renown " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:renown, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Modular " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:modular, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Graft " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:graft, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Devour " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:devour, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Casualty " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:casualty, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Rampage " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:rampage, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Fading " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:fading, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Vanishing " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:vanishing, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Backup " <> n_str) do
    case Integer.parse(n_str) do
      {n, ""} when n > 0 -> {:ok, {:backup, n}}
      _ -> :error
    end
  end

  defp parse_keyword_ability_text("Bestow " <> rest) when rest != "", do: {:ok, :bestow}

  defp parse_keyword_ability_text("Squad " <> cost) do
    if Regex.match?(@pure_mana_regex, cost), do: {:ok, {:squad, cost}}, else: :error
  end

  defp parse_keyword_ability_text("Offspring " <> cost) do
    if Regex.match?(@pure_mana_regex, cost), do: {:ok, {:offspring, cost}}, else: :error
  end

  defp parse_keyword_ability_text("Ward " <> cost) do
    if Regex.match?(@pure_mana_regex, cost), do: {:ok, {:ward, cost}}, else: :error
  end

  defp parse_keyword_ability_text("Ward—" <> rest) do
    trimmed = String.trim_trailing(rest, ".")

    if String.ends_with?(rest, ".") and trimmed != "" and
         not Regex.match?(@pure_mana_regex, trimmed) do
      {:ok, {:ward, trimmed}}
    else
      :error
    end
  end

  defp parse_keyword_ability_text("Enchant " <> rest) when rest != "", do: {:ok, :enchant}
  defp parse_keyword_ability_text("Equip " <> rest) when rest != "", do: {:ok, :equip}
  defp parse_keyword_ability_text("Equip—" <> rest) when rest != "", do: {:ok, :equip}
  defp parse_keyword_ability_text("Kicker " <> rest) when rest != "", do: {:ok, :kicker}
  defp parse_keyword_ability_text("Kicker—" <> rest) when rest != "", do: {:ok, :kicker}
  defp parse_keyword_ability_text("Flashback"), do: {:ok, :flashback}
  defp parse_keyword_ability_text("Flashback " <> rest) when rest != "", do: {:ok, :flashback}
  defp parse_keyword_ability_text("Flashback—" <> rest) when rest != "", do: {:ok, :flashback}
  defp parse_keyword_ability_text("Affinity for " <> rest) when rest != "", do: {:ok, :affinity}
  defp parse_keyword_ability_text("Cycling " <> rest) when rest != "", do: {:ok, :cycling}
  defp parse_keyword_ability_text("Cycling—" <> rest) when rest != "", do: {:ok, :cycling}
  defp parse_keyword_ability_text("Echo " <> rest) when rest != "", do: {:ok, :echo}
  defp parse_keyword_ability_text("Echo—" <> rest) when rest != "", do: {:ok, :echo}

  defp parse_keyword_ability_text("Cumulative upkeep " <> rest) when rest != "",
    do: {:ok, :cumulative_upkeep}

  defp parse_keyword_ability_text("Cumulative upkeep—" <> rest) when rest != "",
    do: {:ok, :cumulative_upkeep}

  defp parse_keyword_ability_text("Unearth " <> rest) when rest != "", do: {:ok, :unearth}
  defp parse_keyword_ability_text("Unearth—" <> rest) when rest != "", do: {:ok, :unearth}
  defp parse_keyword_ability_text("Encore"), do: {:ok, :encore}
  defp parse_keyword_ability_text("Encore " <> rest) when rest != "", do: {:ok, :encore}
  defp parse_keyword_ability_text("Ninjutsu " <> rest) when rest != "", do: {:ok, :ninjutsu}
  defp parse_keyword_ability_text("Buyback " <> rest) when rest != "", do: {:ok, :buyback}
  defp parse_keyword_ability_text("Buyback—" <> rest) when rest != "", do: {:ok, :buyback}
  defp parse_keyword_ability_text("Dash " <> rest) when rest != "", do: {:ok, :dash}
  defp parse_keyword_ability_text("Morph " <> rest) when rest != "", do: {:ok, :morph}
  defp parse_keyword_ability_text("Morph—" <> rest) when rest != "", do: {:ok, :morph}
  defp parse_keyword_ability_text("Megamorph " <> rest) when rest != "", do: {:ok, :megamorph}
  defp parse_keyword_ability_text("Megamorph—" <> rest) when rest != "", do: {:ok, :megamorph}
  defp parse_keyword_ability_text("Disguise " <> rest) when rest != "", do: {:ok, :disguise}
  defp parse_keyword_ability_text("Disguise—" <> rest) when rest != "", do: {:ok, :disguise}
  defp parse_keyword_ability_text("Madness"), do: {:ok, :madness}
  defp parse_keyword_ability_text("Madness " <> rest) when rest != "", do: {:ok, :madness}
  defp parse_keyword_ability_text("Madness—" <> rest) when rest != "", do: {:ok, :madness}
  defp parse_keyword_ability_text("Suspend"), do: {:ok, :suspend}
  defp parse_keyword_ability_text("Suspend " <> rest) when rest != "", do: {:ok, :suspend}
  defp parse_keyword_ability_text("Foretell " <> rest) when rest != "", do: {:ok, :foretell}
  defp parse_keyword_ability_text("Plot " <> rest) when rest != "", do: {:ok, :plot}

  defp parse_keyword_ability_text(text) when is_binary(text) do
    case Regex.run(~r/\A(Basic land|Time Lord|[A-Z][A-Za-z'’-]*)cycling /u, text) do
      [_, prefix] ->
        {:ok, {:typecycling, String.downcase(prefix)}}

      nil ->
        Map.fetch(@plain_keyword_text_to_atom, text)
    end
  end

  defp parse_keyword_ability_text(_), do: :error

  defp check_projected_prompt_message(%{pending_prompt: %{message: msg} = prompt} = proj)
       when is_binary(msg) do
    body = strip_player_prefix(msg, proj, Map.get(prompt, :player_id))
    check_prompt_slot_leak(body, Map.get(prompt, :options)) || check_prompt_regexes(body)
  end

  defp check_projected_prompt_message(_proj), do: nil

  defp strip_player_prefix(msg, proj, pid) when not is_nil(pid) do
    case get_in(proj, [:players, pid, :name]) do
      name when is_binary(name) and name != "" ->
        prefix = "#{name}: "
        if String.starts_with?(msg, prefix), do: String.replace_prefix(msg, prefix, ""), else: msg

      _ ->
        msg
    end
  end

  defp strip_player_prefix(msg, _proj, _pid), do: msg

  defp check_prompt_slot_leak(body, opts) when is_map(opts) do
    slot_id = Map.get(opts, :slot_id) || get_in(opts, [:spec, :id])

    if is_atom(slot_id) and not is_nil(slot_id) and String.contains?(body, "(#{slot_id})") do
      "prompt message leaks internal slot id (#{slot_id}): #{inspect(body)}"
    else
      nil
    end
  end

  defp check_prompt_slot_leak(_body, _opts), do: nil

  defp check_prompt_regexes(body) do
    Enum.find_value(@prompt_internal_patterns, fn {label, regex} ->
      if Regex.match?(regex, body) do
        "prompt message contains #{label}: #{inspect(body)}"
      else
        nil
      end
    end)
  end

  # --- Target Slot Phrase-vs-Bounds & Retarget Slot Invariants ---

  # Parses the leading target-count phrase of a projected target spec description
  # into implied `{min, max}` bounds; exposed for direct unit testing.
  @doc false
  @spec parse_target_phrase_bounds(String.t(), pos_integer() | nil) ::
          {:ok, {non_neg_integer(), non_neg_integer() | :infinity}} | :error
  def parse_target_phrase_bounds("any target", _divide), do: {:ok, {1, 1}}
  def parse_target_phrase_bounds("any target " <> _, _divide), do: {:ok, {1, 1}}
  def parse_target_phrase_bounds("another target", _divide), do: {:ok, {1, 1}}
  def parse_target_phrase_bounds("another target " <> _, _divide), do: {:ok, {1, 1}}
  def parse_target_phrase_bounds("target " <> rest, _divide) when rest != "", do: {:ok, {1, 1}}

  def parse_target_phrase_bounds("zero " <> rest, _divide) do
    if starts_with_target_head?(rest), do: {:ok, {0, 0}}, else: :error
  end

  def parse_target_phrase_bounds("up to " <> rest, _divide) do
    with {tok, tail} <- split_first_token(rest),
         {:ok, n} when n >= 1 <- parse_count_token(tok),
         true <- starts_with_target_head?(tail) do
      {:ok, {0, n}}
    else
      _ -> :error
    end
  end

  def parse_target_phrase_bounds("any number of " <> rest, divide) do
    if starts_with_target_head?(rest) do
      min_c = if is_integer(divide), do: 1, else: 0
      {:ok, {min_c, :infinity}}
    else
      :error
    end
  end

  def parse_target_phrase_bounds(desc, _divide) when is_binary(desc) do
    parse_counted_or_range_phrase(desc)
  end

  def parse_target_phrase_bounds(_other, _divide), do: :error

  defp parse_counted_or_range_phrase(desc) do
    case split_leading_count(desc) do
      {:ok, m, rest} -> parse_count_continuation(m, rest)
      :error -> :error
    end
  end

  defp parse_count_continuation(m, " or more " <> tail) when m >= 1 do
    if starts_with_target_head?(tail), do: {:ok, {m, :infinity}}, else: :error
  end

  defp parse_count_continuation(m, ", " <> rest) when m >= 1 do
    with {:ok, k, ", or " <> rest2} when k == m + 1 <- split_leading_count(rest),
         {:ok, n, " " <> tail} when n == m + 2 <- split_leading_count(rest2),
         true <- starts_with_target_head?(tail) do
      {:ok, {m, n}}
    else
      _ -> :error
    end
  end

  defp parse_count_continuation(m, " or " <> rest) when m >= 1 do
    with {:ok, n, " " <> tail} when n == m + 1 <- split_leading_count(rest),
         true <- starts_with_target_head?(tail) do
      {:ok, {m, n}}
    else
      _ -> :error
    end
  end

  defp parse_count_continuation(m, " to " <> rest) when m >= 1 do
    with {:ok, n, " " <> tail} when n >= m + 3 <- split_leading_count(rest),
         true <- starts_with_target_head?(tail) do
      {:ok, {m, n}}
    else
      _ -> :error
    end
  end

  defp parse_count_continuation(m, " " <> tail) when m >= 2 do
    if starts_with_target_head?(tail), do: {:ok, {m, m}}, else: :error
  end

  defp parse_count_continuation(_m, _rest), do: :error

  defp split_first_token(str) do
    case String.split(str, " ", parts: 2) do
      [tok, tail] when tok != "" and tail != "" -> {tok, tail}
      _ -> :error
    end
  end

  defp split_leading_count(str) do
    case Regex.run(~r/\A([a-z]+|[1-9][0-9]*)(.*)\z/, str) do
      [_, tok, rest] ->
        case parse_count_token(tok) do
          {:ok, n} -> {:ok, n, rest}
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp parse_count_token(tok) do
    case Map.fetch(@word_to_count, tok) do
      {:ok, n} ->
        {:ok, n}

      :error ->
        case Integer.parse(tok) do
          {n, ""} when n > 10 -> {:ok, n}
          _ -> :error
        end
    end
  end

  defp starts_with_target_head?("targets"), do: true
  defp starts_with_target_head?("targets " <> _), do: true
  defp starts_with_target_head?("target"), do: true
  defp starts_with_target_head?("target " <> _), do: true
  defp starts_with_target_head?("other targets"), do: true
  defp starts_with_target_head?("other targets " <> _), do: true
  defp starts_with_target_head?("other target"), do: true
  defp starts_with_target_head?("other target " <> _), do: true
  defp starts_with_target_head?(_), do: false

  defp check_target_spec_phrase_bounds(spec) do
    case parse_target_phrase_bounds(spec.description, spec.divide) do
      {:ok, {phrase_min, phrase_max}} ->
        validate_bounds_against_phrase(spec, phrase_min, phrase_max)

      :error ->
        "projected target spec description #{inspect(spec.description)} has unrecognized target count phrase"
    end
  end

  defp validate_bounds_against_phrase(spec, phrase_min, phrase_max) do
    validate_phrase_min_max(spec, phrase_min, phrase_max) ||
      validate_phrase_divide(spec) ||
      validate_phrase_constraint(spec, phrase_max)
  end

  defp validate_phrase_min_max(spec, phrase_min, phrase_max) do
    cond do
      spec.min != phrase_min and not any_number_zero_divided?(spec, phrase_min) ->
        "projected target spec description #{inspect(spec.description)} implies min #{phrase_min}, got min #{spec.min} (max #{spec.max})"

      phrase_max != :infinity and spec.max > phrase_max ->
        "projected target spec description #{inspect(spec.description)} implies max <= #{phrase_max}, got max #{spec.max}"

      true ->
        nil
    end
  end

  # CR 601.2d: When a divided effect says "any number of targets" and the divided
  # amount allows zero targets (e.g. a clamped or optional distribution), `min: 0`
  # is permitted even though `"any number of ..."` with a fixed positive `divide`
  # ordinarily parses with `phrase_min == 1`.
  defp any_number_zero_divided?(%{divide: d, min: 0, description: desc}, 1)
       when is_integer(d) and is_binary(desc),
       do: String.starts_with?(desc, "any number of ")

  defp any_number_zero_divided?(_spec, _phrase_min), do: false

  defp validate_phrase_divide(%{divide: divide, min: min_n, max: max_n})
       when is_integer(divide) and (min_n < 0 or max_n > divide) do
    "projected target spec bounds {#{min_n}, #{max_n}} disagree with divide #{divide}"
  end

  defp validate_phrase_divide(_spec), do: nil

  defp validate_phrase_constraint(%{constraint: c, description: desc}, phrase_max)
       when is_integer(phrase_max) and phrase_max <= 1 and not is_nil(c) do
    "projected target spec description #{inspect(desc)} holds at most #{phrase_max} target(s) and must not retain pairwise constraint #{inspect(c)}"
  end

  defp validate_phrase_constraint(_spec, _phrase_max), do: nil

  defp check_projected_choose_targets_bounds(%{
         pending_prompt: %{kind: :choose_targets, options: %{spec: %{} = spec} = opts}
       }) do
    min_t = Map.get(opts, :min_targets)
    max_t = Map.get(opts, :max_targets)

    cond do
      Map.has_key?(opts, :min_targets) and spec.min != min_t ->
        "choose_targets projected spec.min #{inspect(spec.min)} disagrees with options.min_targets #{inspect(min_t)}"

      Map.has_key?(opts, :max_targets) and spec.max != max_t ->
        "choose_targets projected spec.max #{inspect(spec.max)} disagrees with options.max_targets #{inspect(max_t)}"

      true ->
        nil
    end
  end

  defp check_projected_choose_targets_bounds(_proj), do: nil

  defp check_projected_retarget_slots(%{
         pending_prompt: %{kind: kind, options: %{} = opts}
       })
       when kind in [:choose_new_targets, :retarget_stack_object] do
    case Map.get(opts, :slots) do
      slots when is_list(slots) and slots != [] ->
        check_list_each(slots, &check_one_retarget_slot(&1, kind))

      other ->
        "#{kind} prompt must have a non-empty slots list, got #{inspect(other)}"
    end
  end

  defp check_projected_retarget_slots(_proj), do: nil

  defp check_one_retarget_slot(%{current: current, spec: spec} = slot, kind)
       when is_list(current) and current != [] and is_map(spec) do
    count = length(current)

    check_retarget_slot_spec(slot, spec, count, kind) ||
      check_retarget_kept_division(slot, count, kind)
  end

  defp check_one_retarget_slot(slot, kind) do
    "#{kind} slot must have non-empty :current list and projected :spec, got #{inspect(slot)}"
  end

  defp check_retarget_slot_spec(slot, spec, count, kind) do
    cond do
      spec.min != count or spec.max != count ->
        "#{kind} slot #{inspect(slot[:slot_id])} spec bounds {#{spec.min}, #{spec.max}} do not match current count #{count}"

      not is_nil(spec.divide) ->
        "#{kind} slot #{inspect(slot[:slot_id])} must not offer divide (got #{inspect(spec.divide)})"

      count <= 1 and not is_nil(spec.constraint) ->
        "#{kind} slot #{inspect(slot[:slot_id])} with #{count} target must not retain pairwise constraint #{inspect(spec.constraint)}"

      parse_target_phrase_bounds(spec.description, nil) != {:ok, {count, count}} ->
        "#{kind} slot #{inspect(slot[:slot_id])} description #{inspect(spec.description)} does not match exact current count #{count}"

      true ->
        nil
    end
  end

  defp check_retarget_kept_division(slot, count, kind) do
    cond do
      not Map.has_key?(slot, :kept_division) ->
        "#{kind} slot #{inspect(slot[:slot_id])} is missing :kept_division"

      not valid_kept_division?(slot.kept_division, count) ->
        "#{kind} slot #{inspect(slot[:slot_id])} has invalid kept_division #{inspect(slot.kept_division)} for count #{count}"

      true ->
        nil
    end
  end

  defp valid_kept_division?(nil, _count), do: true

  defp valid_kept_division?(shares, count) when is_list(shares) do
    not List.improper?(shares) and length(shares) == count and
      Enum.all?(shares, &(is_integer(&1) and &1 > 0))
  end

  defp valid_kept_division?(_other, _count), do: false

  defp module_atom?(atom) when is_atom(atom) do
    String.starts_with?(Atom.to_string(atom), "Elixir.")
  end
end
