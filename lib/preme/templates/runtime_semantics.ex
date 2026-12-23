defmodule Preme.Templates.RuntimeSemantics do
  @moduledoc """
  Computes effective runtime semantics for compiled ability IR by delegating
  directly to the engine's own derivation and default-option helpers
  (`Preme.Characteristics`, `Preme.Replacements`, `Preme.Layers`, `Preme.Stack`,
  `Preme.Effects.LibraryActions`, and `Preme.Effects.VM`) rather than
  reimplementing rules logic separately.

  Each analysis inspects five dimensions of an ability:

    * **Source zones** (CR 113.6, CR 614.12) — whether the engine derives,
      overrides, or bypasses `:source_zones` (including self-entering replacement
      effects and `:static_group` sub-abilities).
    * **Activated ability classification** (CR 602.5, CR 605.1a, CR 605.3a,
      CR 606.2–606.3) — mana-ability status, loyalty status and per-turn limit,
      and effective activation timing.
    * **Implicit keywords** — keywords granted by non-keyword abilities in
      `Preme.Layers`.
    * **Synthesized keyword abilities** — triggered or activated abilities
      synthesized from keyword definitions.
    * **Operation-level defaults and overrides** — omitted option defaults and
      rules-enforced overrides across nested effect and replacement operations
      (e.g. CR 400.3 owner-zone movement, CR 109.5 self graveyard resolution,
      CR 701.23b filtered search).

  Consumed by `Preme.Templates.MeaningDump` via `analyze_ability/2`,
  `intrinsic_land_abilities/2`, and `format_markdown/1`.
  """

  alias Preme.Characteristics
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.Layers
  alias Preme.Replacements
  alias Preme.Stack

  @typedoc """
  Runtime overrides and omitted-option defaults observed for a single effect or
  replacement operation tag.
  """
  @type op_note :: %{
          op: atom(),
          overrides: [String.t()],
          defaults: [String.t()]
        }

  @typedoc """
  Effective vs. raw IR `:source_zones` analysis for an ability or static group
  (CR 113.6, CR 614.12).
  """
  @type source_zones_info :: %{
          effective: [atom()] | :any_on_entering_battlefield | [{pos_integer(), [atom()]}],
          raw: [atom()] | :omitted | [{pos_integer(), [atom()] | :omitted}],
          overrides_ir?: boolean(),
          derived_from_omitted?: boolean(),
          bypass_cr614_12?: boolean()
        }

  @typedoc """
  Effective classification, timing, and loyalty-limit analysis for an activated
  ability (CR 602.5, CR 605.1a, CR 605.3a, CR 606.2–606.3).
  """
  @type activated_info :: %{
          mana_ability?: boolean(),
          loyalty_ability?: boolean(),
          loyalty_limit: :once_per_turn_per_permanent | nil,
          effective_timing: :sorcery | :instant | :mana_window,
          raw_timing: atom() | :omitted,
          timing_overrides_ir?: boolean()
        }

  @typedoc """
  Complete runtime semantics report for a compiled ability map.
  """
  @type t :: %{
          source_zones: source_zones_info(),
          activated: activated_info() | nil,
          implicit_keywords: [term()],
          synthesized_abilities: [map()],
          op_notes: [op_note()]
        }

  @doc """
  Analyzes effective runtime semantics for a single compiled ability map.

  ## Options

    * `:subtypes` — list of face subtype strings passed to
      `Preme.Characteristics.source_zones/2` (used for Aura CR 113.6m detection).
      Defaults to `[]`.

  Returns a `t:t/0` summary covering source zones, activated-ability metadata
  (`nil` for non-activated abilities), implicit keywords, synthesized keyword
  abilities, and deduplicated operation-level notes.
  """
  @spec analyze_ability(map(), keyword()) :: t()
  def analyze_ability(compiled, opts \\ []) when is_map(compiled) do
    subtypes = Keyword.get(opts, :subtypes, [])

    %{
      source_zones: analyze_source_zones(compiled, subtypes),
      activated: analyze_activated(compiled),
      implicit_keywords: analyze_implicit_keywords(compiled),
      synthesized_abilities: analyze_synthesized_abilities(compiled),
      op_notes: analyze_op_notes(compiled)
    }
  end

  @doc """
  Computes CR 305.6 intrinsic basic-land mana abilities for a face's `types` and
  `subtypes` via `Preme.Characteristics.intrinsic_land_abilities/3`, pairing
  each synthesized ability map with its `analyze_ability/2` semantics report.
  """
  @spec intrinsic_land_abilities([atom()], [String.t()]) :: [%{ability: map(), semantics: t()}]
  def intrinsic_land_abilities(types, subtypes) when is_list(types) and is_list(subtypes) do
    :battlefield
    |> Characteristics.intrinsic_land_abilities(types, subtypes)
    |> Enum.map(fn ab ->
      %{ability: ab, semantics: analyze_ability(ab, subtypes: subtypes)}
    end)
  end

  @doc """
  Renders an analyzed `t:t/0` semantics report as a list of Markdown lines
  beginning with `**Effective runtime semantics:**`.
  """
  @spec format_markdown(t()) :: [String.t()]
  def format_markdown(sem) when is_map(sem) do
    lines =
      [format_source_zones_line(sem.source_zones)] ++
        format_activated_lines(sem.activated) ++
        format_implicit_keywords_lines(sem.implicit_keywords) ++
        format_synthesized_lines(sem.synthesized_abilities) ++
        format_op_notes_lines(sem.op_notes)

    ["**Effective runtime semantics:**" | lines]
  end

  # --- Source Zones (CR 113.6, CR 614.12) ---

  defp analyze_source_zones(compiled, subtypes) do
    cond do
      Replacements.self_entering_replacement?(compiled) ->
        raw = if Map.has_key?(compiled, :source_zones), do: compiled.source_zones, else: :omitted

        %{
          effective: :any_on_entering_battlefield,
          raw: raw,
          overrides_ir?: raw != :omitted,
          derived_from_omitted?: raw == :omitted,
          bypass_cr614_12?: true
        }

      compiled[:kind] == :static_group and is_list(compiled[:statics]) ->
        analyze_static_group_source_zones(compiled.statics, subtypes)

      true ->
        eff = Characteristics.source_zones(compiled, subtypes: subtypes)
        raw = if Map.has_key?(compiled, :source_zones), do: compiled.source_zones, else: :omitted

        %{
          effective: eff,
          raw: raw,
          overrides_ir?: raw != :omitted and raw != eff,
          derived_from_omitted?: raw == :omitted,
          bypass_cr614_12?: false
        }
    end
  end

  defp analyze_static_group_source_zones(statics, subtypes) do
    per_sub =
      statics
      |> Enum.with_index(1)
      |> Enum.map(fn {sub, idx} ->
        eff = Characteristics.source_zones(sub, subtypes: subtypes)
        raw = if Map.has_key?(sub, :source_zones), do: sub.source_zones, else: :omitted
        {idx, eff, raw}
      end)

    unique_effs = per_sub |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    unique_raws = per_sub |> Enum.map(&elem(&1, 2)) |> Enum.uniq()
    any_override? = Enum.any?(per_sub, fn {_i, eff, raw} -> raw != :omitted and raw != eff end)
    any_omitted? = Enum.any?(per_sub, fn {_i, _eff, raw} -> raw == :omitted end)

    eff_val =
      case unique_effs do
        [single_eff] -> single_eff
        _ -> Enum.map(per_sub, fn {idx, eff, _raw} -> {idx, eff} end)
      end

    raw_val =
      case unique_raws do
        [single_raw] -> single_raw
        _ -> Enum.map(per_sub, fn {idx, _eff, raw} -> {idx, raw} end)
      end

    %{
      effective: eff_val,
      raw: raw_val,
      overrides_ir?: any_override?,
      derived_from_omitted?: any_omitted? and not any_override?,
      bypass_cr614_12?: false
    }
  end

  # --- Activated Abilities (CR 602.5, CR 605.1a, CR 605.3a, CR 606.2–606.3) ---

  defp analyze_activated(%{kind: :activated} = compiled) do
    mana? = Characteristics.mana_ability?(compiled)
    loyalty? = Characteristics.loyalty_ability?(compiled)
    limit = Stack.loyalty_ability_limit(compiled)
    eff_timing = Stack.effective_activation_timing(compiled)
    raw_timing = if Map.has_key?(compiled, :timing), do: compiled.timing, else: :omitted

    %{
      mana_ability?: mana?,
      loyalty_ability?: loyalty?,
      loyalty_limit: limit,
      effective_timing: eff_timing,
      raw_timing: raw_timing,
      timing_overrides_ir?: raw_timing != :omitted and raw_timing != eff_timing
    }
  end

  defp analyze_activated(_compiled), do: nil

  # --- Implicit Keywords & Synthesized Keyword Abilities ---

  # Explicit `:keyword` abilities already represent keywords directly; only
  # non-keyword abilities can implicitly grant additional keywords via `Layers`.
  defp analyze_implicit_keywords(%{kind: :keyword}), do: []

  defp analyze_implicit_keywords(compiled) do
    compiled
    |> Layers.ability_keywords()
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp analyze_synthesized_abilities(%{kind: :keyword} = compiled) do
    Characteristics.synthesize_keyword_triggers([compiled])
  end

  defp analyze_synthesized_abilities(_compiled), do: []

  # --- Op-Level Runtime Defaults & Overrides ---

  defp analyze_op_notes(compiled) do
    compiled
    |> collect_all_ops()
    |> Enum.flat_map(&inspect_op_defaults/1)
    |> Enum.uniq()
  end

  # Recursively collect effect and replacement operations across top-level
  # effects, modal choices, static groups, granted abilities, tokens, emblems,
  # and owner-library redirects so nested runtime defaults are reported too.
  defp collect_all_ops(compiled) when is_map(compiled) do
    from_effect = walk_effect_ops(Map.get(compiled, :effect))

    from_modes =
      compiled
      |> Map.get(:modes, [])
      |> Enum.flat_map(fn
        %{effect: eff} -> walk_effect_ops(eff)
        _ -> []
      end)

    from_statics =
      compiled
      |> Map.get(:statics, [])
      |> Enum.flat_map(&collect_all_ops/1)

    from_mods =
      compiled
      |> Map.get(:modifications, [])
      |> Enum.flat_map(fn
        {:layer6, {:grant_ability, inner_ab}} when is_map(inner_ab) -> collect_all_ops(inner_ab)
        _ -> []
      end)

    from_replace =
      case Map.get(compiled, :modification) do
        {:redirect, :owner_library, _opts} = mod -> [mod]
        _ -> []
      end

    from_effect ++ from_modes ++ from_statics ++ from_mods ++ from_replace
  end

  defp walk_effect_ops(nil), do: []
  defp walk_effect_ops({:seq, ops}) when is_list(ops), do: Enum.flat_map(ops, &walk_effect_ops/1)

  defp walk_effect_ops({:if, _cond, then_op, else_op}),
    do: walk_effect_ops(then_op) ++ walk_effect_ops(else_op)

  defp walk_effect_ops({:may, _subj, inner} = op), do: [op | walk_effect_ops(inner)]

  defp walk_effect_ops({:let, _var, producer, body}),
    do: walk_effect_ops(producer) ++ walk_effect_ops(body)

  defp walk_effect_ops({:let_objects, _var, _subj, body}), do: walk_effect_ops(body)
  defp walk_effect_ops({:let_int, _var, _expr, body}), do: walk_effect_ops(body)

  defp walk_effect_ops({:remove_counter_if_you_do, _subj, _kind, _n, body} = op),
    do: [op | walk_effect_ops(body)]

  defp walk_effect_ops({:may_pay_cost, _subj, _costs, {:reflexive_trigger, %{effect: eff}}} = op),
    do: [op | walk_effect_ops(eff)]

  defp walk_effect_ops({:may_pay_cost, _subj, _costs, %{} = branch_spec} = op) do
    [op] ++
      walk_effect_ops(Map.get(branch_spec, :if_paid)) ++
      walk_effect_ops(Map.get(branch_spec, :if_not_paid))
  end

  defp walk_effect_ops({:create_delayed_trigger, %{body: %{effect: eff}}} = op),
    do: [op | walk_effect_ops(eff)]

  defp walk_effect_ops({:add_mana_tracked, _mana, _mult, %{body: %{effect: eff}}} = op),
    do: [op | walk_effect_ops(eff)]

  defp walk_effect_ops({:queue_reflexive_trigger, %{effect: eff}} = op),
    do: [op | walk_effect_ops(eff)]

  defp walk_effect_ops({:register_effect, :continuous, %{modifications: mods}} = op)
       when is_list(mods) do
    granted =
      Enum.flat_map(mods, fn
        {:layer6, {:grant_ability, inner_ab}} when is_map(inner_ab) -> collect_all_ops(inner_ab)
        _ -> []
      end)

    [op | granted]
  end

  defp walk_effect_ops({:create_token, _subj, {:custom, %{abilities: abs}, _kws}, _cnt} = op)
       when is_list(abs) do
    [op | Enum.flat_map(abs, &collect_all_ops/1)]
  end

  defp walk_effect_ops(
         {:create_token, _subj, {:custom, %{abilities: abs}, _kws}, _cnt, _opts} = op
       )
       when is_list(abs) do
    [op | Enum.flat_map(abs, &collect_all_ops/1)]
  end

  defp walk_effect_ops({:create_token, _subj, {:copy_of, _obj, %{add_abilities: abs}}, _cnt} = op)
       when is_list(abs) do
    [op | Enum.flat_map(abs, &collect_all_ops/1)]
  end

  defp walk_effect_ops(
         {:create_token, _subj, {:copy_of, _obj, %{add_abilities: abs}}, _cnt, _opts} = op
       )
       when is_list(abs) do
    [op | Enum.flat_map(abs, &collect_all_ops/1)]
  end

  defp walk_effect_ops({:create_emblem, _subj, %{abilities: abs}} = op) when is_list(abs) do
    [op | Enum.flat_map(abs, &collect_all_ops/1)]
  end

  defp walk_effect_ops({:register_effect, :replacement, %{modification: mod}} = op) do
    case mod do
      {:redirect, :owner_library, _opts} -> [op, mod]
      _ -> [op]
    end
  end

  defp walk_effect_ops(op) when is_tuple(op), do: [op]
  defp walk_effect_ops(_), do: []

  defp inspect_op_defaults({:search_library, _subj, filter_pred, opts}) when is_map(opts) do
    eff = LibraryActions.effective_search_library_opts(filter_pred, opts)

    overrides =
      cond do
        Map.get(opts, :up_to?) == false and eff.allows_zero? ->
          ["effective_min: 0 (CR 701.23b filtered search, overrides IR up_to?: false)"]

        not eff.up_to? and eff.allows_zero? ->
          ["effective_min: 0 (CR 701.23b filtered search, overrides defaulted up_to?: false)"]

        true ->
          []
      end

    defaults =
      []
      |> maybe_add_omitted(opts, :up_to?, eff.up_to?)
      |> maybe_add_omitted(opts, :destination, eff.destination)
      |> maybe_add_omitted(opts, :shuffle?, eff.shuffle?)
      |> maybe_add_omitted(opts, :reveal?, eff.reveal?)
      |> maybe_add_omitted(opts, :tapped?, eff.tapped?)
      |> maybe_add_omitted(opts, :link_to_source?, eff.link_to_source?)

    emit_op_note(:search_library, overrides, defaults)
  end

  defp inspect_op_defaults({:look_top_and_pick, _subj, _count, filter_pred, opts})
       when is_map(opts) do
    eff = LibraryActions.effective_look_top_and_pick_opts(filter_pred, opts)

    overrides =
      if Map.get(opts, :up_to?) == false and eff.allows_zero? do
        [
          "effective_min: 0 (hidden filtered pick, overrides IR up_to?: false)"
        ]
      else
        []
      end

    defaults =
      []
      |> maybe_add_omitted(opts, :up_to?, eff.up_to?)
      |> maybe_add_omitted(opts, :max, eff.max)
      |> maybe_add_omitted(opts, :destination, eff.destination)
      |> maybe_add_omitted(opts, :rest_destination, eff.rest_destination)
      |> maybe_add_omitted(opts, :reveal_all?, eff.reveal_all?)
      |> maybe_add_omitted(opts, :reveal?, eff.reveal?)
      |> maybe_add_omitted(opts, :tapped?, eff.tapped?)

    emit_op_note(:look_top_and_pick, overrides, defaults)
  end

  defp inspect_op_defaults({:look_top_and_pile_split, _chooser, _opp, _count, opts})
       when is_map(opts) do
    eff = LibraryActions.effective_pile_split_opts(opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :piles, eff.piles)
      |> maybe_add_omitted(opts, :chosen_dest, eff.chosen_dest)
      |> maybe_add_omitted(opts, :other_dest, eff.other_dest)

    emit_op_note(:look_top_and_pile_split, [], defaults)
  end

  defp inspect_op_defaults({:move_zone, subj, :battlefield, opts}) when is_map(opts) do
    eff = VM.effective_move_zone_opts(:battlefield, opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :controller, eff.controller)
      |> maybe_add_omitted(opts, :tapped?, eff.tapped?)
      |> maybe_add_self_gy_from_note(subj, opts)

    emit_op_note(:move_zone_battlefield, [], defaults)
  end

  defp inspect_op_defaults({:move_zone, subj, :library, opts}) when is_map(opts) do
    eff = VM.effective_move_zone_opts(:library, opts)

    defaults =
      ["zone_owner: #{inspect(eff.zone_owner)} (CR 400.3)"]
      |> maybe_add_omitted(opts, :position, eff.position)
      |> maybe_add_self_gy_from_note(subj, opts)

    emit_op_note(:move_zone_library, [], defaults)
  end

  defp inspect_op_defaults({:move_zone, subj, dest, opts})
       when dest in [:hand, :graveyard] and is_map(opts) do
    eff = VM.effective_move_zone_opts(dest, opts)
    op_tag = if dest == :hand, do: :move_zone_hand, else: :move_zone_graveyard

    defaults =
      ["zone_owner: #{inspect(eff.zone_owner)} (CR 400.3)"]
      |> maybe_add_self_gy_from_note(subj, opts)

    emit_op_note(op_tag, [], defaults)
  end

  defp inspect_op_defaults({:create_token, _subj, _spec, _count}) do
    eff = VM.effective_create_token_opts(%{})
    emit_op_note(:create_token, [], ["tapped?: #{inspect(eff.tapped?)}"])
  end

  defp inspect_op_defaults({:create_token, _subj, _spec, _count, opts}) when is_map(opts) do
    eff = VM.effective_create_token_opts(opts)
    defaults = maybe_add_omitted([], opts, :tapped?, eff.tapped?)
    emit_op_note(:create_token, [], defaults)
  end

  defp inspect_op_defaults({:create_delayed_trigger, spec}) when is_map(spec) do
    eff = VM.effective_delayed_trigger_opts(spec)

    defaults =
      []
      |> maybe_add_omitted(spec, :once?, eff.once?)
      |> maybe_add_omitted(spec, :expires, eff.expires)
      |> maybe_add_omitted(spec, :filter, eff.filter)

    emit_op_note(:create_delayed_trigger, [], defaults)
  end

  defp inspect_op_defaults({:choose_and_move, _subj, _from, _pred, dest, opts})
       when is_map(opts) do
    eff = VM.effective_choose_and_move_opts(opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :min, eff.min)
      |> maybe_add_omitted(opts, :max, eff.max)
      |> maybe_add_omitted(opts, :prompt_reason, eff.prompt_reason)
      |> then(fn acc ->
        if dest == :battlefield do
          bf_eff = VM.effective_move_zone_opts(:battlefield, opts)

          acc
          |> maybe_add_omitted(opts, :controller, bf_eff.controller)
          |> maybe_add_omitted(opts, :tapped?, bf_eff.tapped?)
        else
          acc
        end
      end)

    emit_op_note(:choose_and_move, [], defaults)
  end

  defp inspect_op_defaults({:grant_play_permission, _subj, _obj, opts}) when is_map(opts) do
    eff = VM.effective_grant_play_permission_opts(opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :duration, eff.duration)
      |> maybe_add_omitted(opts, :allow_lands?, eff.allow_lands?)

    emit_op_note(:grant_play_permission, [], defaults)
  end

  defp inspect_op_defaults({:cast_from_objects, _subj, _obj, opts}) when is_map(opts) do
    eff = VM.effective_cast_from_exile_opts(opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :without_paying?, eff.without_paying?)
      |> maybe_add_omitted(opts, :any_number?, eff.any_number?)

    emit_op_note(:cast_from_objects, [], defaults)
  end

  defp inspect_op_defaults({:copy_spell, _subj, opts}) when is_map(opts) do
    eff = VM.effective_copy_spell_opts(opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :count, eff.count)
      |> maybe_add_omitted(opts, :new_targets?, eff.new_targets?)

    emit_op_note(:copy_spell, [], defaults)
  end

  defp inspect_op_defaults({:add_mana, _mana, _mult, opts}) when is_map(opts) do
    eff = VM.effective_add_mana_opts(opts)
    defaults = maybe_add_omitted([], opts, :persist_until_eot?, eff.persist_until_eot?)
    emit_op_note(:add_mana, [], defaults)
  end

  defp inspect_op_defaults({:add_mana_choice, _allowed, _mult, opts}) when is_map(opts) do
    eff = VM.effective_add_mana_opts(opts)
    defaults = maybe_add_omitted([], opts, :persist_until_eot?, eff.persist_until_eot?)
    emit_op_note(:add_mana_choice, [], defaults)
  end

  defp inspect_op_defaults({:may, subj, inner}) do
    case VM.effective_may_guard(subj, inner) do
      {:guarded, desc} -> emit_op_note(:may, [desc], [])
      :unguarded -> []
    end
  end

  defp inspect_op_defaults({:may_pay_cost, _payer, _costs, branch_spec})
       when is_map(branch_spec) do
    eff = VM.effective_may_pay_opts(branch_spec)
    defaults = maybe_add_omitted([], branch_spec, :bind_players?, eff.bind_players?)
    emit_op_note(:may_pay_cost, [], defaults)
  end

  defp inspect_op_defaults({:redirect, :owner_library, opts}) when is_map(opts) do
    eff = Replacements.effective_owner_library_redirect_opts(opts)

    defaults =
      []
      |> maybe_add_omitted(opts, :reveal?, eff.reveal?)
      |> maybe_add_omitted(opts, :shuffle?, eff.shuffle_after?)

    emit_op_note(:redirect_owner_library, [], defaults)
  end

  defp inspect_op_defaults(_op), do: []

  defp maybe_add_self_gy_from_note(defaults, :self, %{from: :graveyard}),
    do: defaults ++ ["from: :your_graveyard (CR 109.5)"]

  defp maybe_add_self_gy_from_note(defaults, _subj, _opts), do: defaults

  defp maybe_add_omitted(acc, map, key, eff_val) do
    if Map.has_key?(map, key) do
      acc
    else
      acc ++ ["#{key}: #{inspect(eff_val)}"]
    end
  end

  defp emit_op_note(_op, [], []), do: []

  defp emit_op_note(op, overrides, defaults) do
    [%{op: op, overrides: overrides, defaults: defaults}]
  end

  # --- Markdown Formatting ---

  defp format_source_zones_line(%{bypass_cr614_12?: true, raw: :omitted}) do
    "- **Effective source zones:** `any` (on entering battlefield, CR 614.12 — bypasses `source_zones`)"
  end

  defp format_source_zones_line(%{bypass_cr614_12?: true, raw: raw}) do
    "- **Effective source zones:** `any` (on entering battlefield, CR 614.12 — **overrides** IR `source_zones: #{inspect(raw)}`)"
  end

  defp format_source_zones_line(%{effective: eff, overrides_ir?: true, raw: raw}) do
    "- **Effective source zones:** `#{inspect(eff)}` (**overrides** IR `source_zones: #{inspect(raw)}`)"
  end

  defp format_source_zones_line(%{effective: eff, derived_from_omitted?: true}) do
    "- **Effective source zones:** `#{inspect(eff)}` (derived; `source_zones` omitted in IR)"
  end

  defp format_source_zones_line(%{effective: eff}) do
    "- **Effective source zones:** `#{inspect(eff)}`"
  end

  defp format_activated_lines(nil), do: []

  defp format_activated_lines(act) do
    timing_note = format_timing_note(act)

    limit_lines =
      case act.loyalty_limit do
        :once_per_turn_per_permanent ->
          [
            "- **Loyalty ability limit:** `once_per_turn_per_permanent` (CR 606.3; shared across all loyalty abilities of this permanent, omitted in IR)"
          ]

        nil ->
          []
      end

    [
      "- **Mana ability (CR 605.1a):** `#{act.mana_ability?}`",
      "- **Loyalty ability (CR 606.2):** `#{act.loyalty_ability?}`",
      "- **Effective timing:** #{timing_note}"
    ] ++ limit_lines
  end

  defp format_timing_note(%{timing_overrides_ir?: true, effective_timing: eff, raw_timing: raw}) do
    "`#{inspect(eff)}` (**overrides** IR `timing: #{inspect(raw)}`)"
  end

  defp format_timing_note(%{raw_timing: :omitted, loyalty_ability?: true, effective_timing: eff}) do
    "`#{inspect(eff)}` (derived from loyalty cost, CR 606.3; `timing` omitted in IR)"
  end

  defp format_timing_note(%{raw_timing: :omitted, mana_ability?: true, effective_timing: eff}) do
    "`#{inspect(eff)}` (mana ability without timing restriction works with priority or during payment windows, CR 605.3a; `timing` omitted in IR)"
  end

  defp format_timing_note(%{raw_timing: :omitted, effective_timing: eff}) do
    "`#{inspect(eff)}` (default when `timing` omitted in IR, CR 602.5)"
  end

  defp format_timing_note(%{mana_ability?: true, effective_timing: eff})
       when eff in [:sorcery, :instant] do
    "`#{inspect(eff)}` (mana ability with `#{eff}` restriction requires priority, CR 605.3a)"
  end

  defp format_timing_note(%{effective_timing: eff}) do
    "`#{inspect(eff)}`"
  end

  defp format_implicit_keywords_lines([]), do: []

  defp format_implicit_keywords_lines(kws) do
    ["- **Implicit keywords granted:** `#{inspect(kws)}`"]
  end

  defp format_synthesized_lines([]), do: []

  defp format_synthesized_lines(abilities) do
    header = "- **Synthesized keyword abilities (#{length(abilities)}):**"

    blocks =
      Enum.flat_map(abilities, fn ab ->
        pretty =
          inspect(ab, pretty: true, width: 100, limit: :infinity, printable_limit: :infinity)

        ["```elixir", pretty, "```"]
      end)

    [header | blocks]
  end

  defp format_op_notes_lines([]), do: []

  defp format_op_notes_lines(notes) do
    Enum.map(notes, fn note ->
      parts =
        Enum.map(note.overrides, &"**#{&1}**") ++
          if(note.defaults != [],
            do: ["defaults: " <> Enum.join(note.defaults, ", ")],
            else: []
          )

      "- **Op `:#{note.op}` runtime semantics:** " <> Enum.join(parts, "; ")
    end)
  end
end
