defmodule Preme.Templates.ManifestGaps do
  @moduledoc """
  Read-only diagnostic analyzer that mechanically computes compiler-surface
  gaps between the IR validator / runtime and the template compiler.

  Introspects `manifest_tables/0` and compile-time `ClauseRecorder` AST records
  (`__manifest_clauses__/0`) across `Preme.IR.Validator` and the runtime modules
  (`Preme.IR.Eval`, `Preme.Effects.VM`, `Preme.Effects.LibraryActions`,
  `Preme.Triggers`, `Preme.Replacements`, and `Preme.Layers`) and compares them
  against `Preme.Templates.Loader` and `Preme.Templates.Slots`.

  Checks closed vocabularies (trigger events, step names, keywords, durations,
  counter kinds, rule modifications, subject atoms, predicate atoms), effect
  ops, value expressions, condition expressions, predicates, continuous-effect
  modifications, ability and target-spec fields, cost elements and literal brace
  syntax, replacement modifications, and option keys. Reports gaps without
  modifying the compiler or template library.
  """

  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.Replacements
  alias Preme.Templates.Loader
  alias Preme.Templates.Slots
  alias Preme.Triggers

  @typedoc """
  A single detected gap between runtime/validator acceptance and template
  compiler acceptance.

    * `:layer` — `:loader` (rejected by `Loader`), `:slots` (unparsed by
      `Slots`), or `:validator_and_loader` (read at runtime but rejected by both
      `IR.Validator` and `Loader`)
    * `:category` — domain grouping such as `:ir_op`, `:value_expr`,
      `:modification`, `:cost_element`, or `:option_key`
    * `:item` — identifier of the missing construct or option
    * `:source` — accepting validator/runtime module(s)
    * `:detail` — human-readable description of the mismatch
  """
  @type gap :: %{
          layer: :loader | :slots | :validator_and_loader,
          category: atom(),
          item: String.t(),
          source: String.t(),
          detail: String.t()
        }

  @doc """
  Computes the complete, deterministic list of gaps mechanically from
  `manifest_tables/0` and `__manifest_clauses__/0` across `Validator`, runtime
  modules, `Loader`, and `Slots`.
  """
  @spec compute() :: [gap()]
  def compute do
    vt = Validator.manifest_tables()
    vc = Validator.__manifest_clauses__()
    lt = Loader.manifest_tables()
    lc = Loader.__manifest_clauses__()
    st = Slots.manifest_tables()
    sc = Slots.__manifest_clauses__()

    (diff_closed_tables(vt, vc, lt, lc, st) ++
       diff_effect_ops(vc, lc) ++
       diff_value_exprs(vc, lc) ++
       diff_cond_exprs(vc, lc) ++
       diff_predicates(vc, lc) ++
       diff_modifications(vc, lc) ++
       diff_abilities_and_targets(vc, lc) ++
       diff_cost_elements(vc, lc, st, sc) ++
       diff_replacements(lc, lt) ++
       diff_option_keys(vc, lc))
    |> Enum.uniq_by(&{&1.layer, &1.category, &1.item})
    |> Enum.sort_by(&{Atom.to_string(&1.category), &1.item, Atom.to_string(&1.layer)})
  end

  @doc "Converts `gap()` maps into string-keyed JSON-encodable maps."
  @spec to_json_list([gap()]) :: [map()]
  def to_json_list(gaps) do
    Enum.map(gaps, fn g ->
      %{
        "layer" => Atom.to_string(g.layer),
        "category" => Atom.to_string(g.category),
        "item" => g.item,
        "source" => g.source,
        "detail" => g.detail
      }
    end)
  end

  @doc "Formats gaps as readable text grouped by category."
  @spec format_text([gap()]) :: String.t()
  def format_text(gaps) do
    header = [
      "# Compiler Gaps: Validator / Runtime vs Loader / Slots (#{length(gaps)} found)",
      ""
    ]

    body =
      gaps
      |> Enum.group_by(& &1.category)
      |> Enum.sort_by(fn {cat, _} -> Atom.to_string(cat) end)
      |> Enum.flat_map(fn {cat, items} ->
        lines =
          Enum.map(items, fn g ->
            "  - [#{g.layer}] #{g.item} (accepted in #{g.source}): #{g.detail}"
          end)

        ["## #{cat} (#{length(items)})"] ++ lines ++ [""]
      end)

    Enum.join(header ++ body, "\n")
  end

  # --- 1. Closed Table Diffs ---

  defp diff_closed_tables(vt, vc, lt, lc, st) do
    trigger_gaps(vc, lt, lc) ++
      step_gaps(vt, lt, st) ++
      keyword_gaps(vt, lt, st) ++
      duration_gaps(vt, lt, st) ++
      counter_kind_gaps(vt, lt, st) ++
      rule_mod_gaps(vt, lt) ++
      subject_atom_gaps(vt, lt) ++
      predicate_atom_gaps(vt, lt)
  end

  defp trigger_gaps(vc, lt, lc) do
    val_events =
      vc
      |> Map.fetch!("validate_trigger_event_filter_compat/2")
      |> Enum.map(&extract_first_atom_or_tuple_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    trig_runtime_events =
      Triggers.__manifest_clauses__()
      |> Map.fetch!("extract_subjects/3")
      |> Enum.map(&extract_first_atom_or_tuple_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    all_accepted = MapSet.union(val_events, trig_runtime_events)

    loader_atoms = MapSet.new(Map.values(lt.trigger_event_atoms), &Atom.to_string/1)

    loader_compound =
      lc
      |> Map.fetch!("decode_trigger_event/1")
      |> Enum.map(&extract_yaml_list_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    loader_all = MapSet.union(loader_atoms, loader_compound)

    all_accepted
    |> MapSet.difference(loader_all)
    |> Enum.sort()
    |> Enum.map(fn ev ->
      %{
        layer: :loader,
        category: :trigger_event,
        item: ev,
        source: "Preme.IR.Validator + Preme.Triggers",
        detail:
          "Trigger event `:#{ev}` is accepted by Validator/Triggers but missing from Loader.@trigger_event_atoms"
      }
    end)
  end

  defp step_gaps(vt, lt, st) do
    val_steps = MapSet.new(vt.step_trigger_steps)
    loader_steps = MapSet.new(Map.values(lt.step_atoms))
    slots_steps = MapSet.new(Map.values(st.step_name))

    missing_loader =
      val_steps
      |> MapSet.difference(loader_steps)
      |> Enum.map(fn s ->
        %{
          layer: :loader,
          category: :step_name,
          item: Atom.to_string(s),
          source: "Preme.IR.Validator",
          detail: "Step `:#{s}` is accepted by Validator but missing from Loader.@step_atoms"
        }
      end)

    missing_slots =
      val_steps
      |> MapSet.difference(slots_steps)
      |> Enum.map(fn s ->
        %{
          layer: :slots,
          category: :step_name,
          item: Atom.to_string(s),
          source: "Preme.IR.Validator + Preme.Templates.Loader",
          detail:
            "Step `:#{s}` is accepted by Validator/Loader but missing from Slots.@step_name_map"
        }
      end)

    missing_loader ++ missing_slots
  end

  defp keyword_gaps(vt, lt, st) do
    val_kws = MapSet.new(vt.keyword_atoms)
    loader_kws = MapSet.new(Map.values(lt.keyword_atoms))
    slots_kws = MapSet.new(Map.values(st.keyword_text))

    loader_missing =
      val_kws
      |> MapSet.difference(loader_kws)
      |> Enum.map(fn kw ->
        %{
          layer: :loader,
          category: :keyword,
          item: Atom.to_string(kw),
          source: "Preme.IR.Validator",
          detail:
            "Keyword `:#{kw}` is in Validator.@keyword_atoms but absent from Loader.@keyword_atoms"
        }
      end)

    slots_missing =
      val_kws
      |> MapSet.difference(slots_kws)
      |> Enum.map(fn kw ->
        %{
          layer: :slots,
          category: :keyword,
          item: Atom.to_string(kw),
          source: "Preme.IR.Validator",
          detail:
            "Keyword `:#{kw}` is in Validator.@keyword_atoms but absent from Slots.@keyword_text_map"
        }
      end)

    loader_missing ++ slots_missing
  end

  defp duration_gaps(vt, lt, st) do
    val_durs = MapSet.new(vt.durations)
    loader_durs = MapSet.new(Map.values(lt.duration_atoms))
    slots_durs = MapSet.new(Map.values(st.duration))

    missing_loader =
      val_durs
      |> MapSet.difference(loader_durs)
      |> Enum.map(fn d ->
        %{
          layer: :loader,
          category: :duration,
          item: Atom.to_string(d),
          source: "Preme.IR.Validator",
          detail: "Duration `:#{d}` accepted by Validator but absent from Loader.@duration_atoms"
        }
      end)

    missing_slots =
      val_durs
      |> MapSet.difference(slots_durs)
      |> Enum.map(fn d ->
        %{
          layer: :slots,
          category: :duration,
          item: Atom.to_string(d),
          source: "Preme.IR.Validator + Preme.Templates.Loader",
          detail:
            "Duration `:#{d}` accepted by Validator/Loader has no phrase in Slots.@duration_map"
        }
      end)

    missing_loader ++ missing_slots
  end

  defp counter_kind_gaps(vt, lt, st) do
    val_ck = MapSet.new(vt.counter_kinds)
    loader_ck = MapSet.new(lt.counter_kind_strings)
    slots_ck = MapSet.new(st.counter_kinds)

    for {layer, have} <- [{:loader, loader_ck}, {:slots, slots_ck}],
        ck <- MapSet.difference(val_ck, have) |> Enum.sort() do
      %{
        layer: layer,
        category: :counter_kind,
        item: ck,
        source: "Preme.IR.Validator",
        detail: "Counter kind `#{inspect(ck)}` accepted by Validator but absent from #{layer}"
      }
    end
  end

  defp rule_mod_gaps(vt, lt) do
    val_rm = MapSet.new(vt.rule_modifications)
    loader_rm = MapSet.new(Map.values(lt.rule_mod_atoms))

    val_rm
    |> MapSet.difference(loader_rm)
    |> Enum.map(fn r ->
      %{
        layer: :loader,
        category: :modification,
        item: "rule:#{r}",
        source: "Preme.IR.Validator",
        detail:
          "Rule modification `:#{r}` accepted by Validator but absent from Loader.@rule_mod_atoms"
      }
    end)
  end

  defp subject_atom_gaps(vt, lt) do
    val_subs = MapSet.new(vt.player_subject_atoms ++ vt.object_subject_atoms)
    loader_subs = MapSet.new(Map.values(lt.subject_atoms))

    val_subs
    |> MapSet.difference(loader_subs)
    |> Enum.map(fn s ->
      %{
        layer: :loader,
        category: :subject,
        item: Atom.to_string(s),
        source: "Preme.IR.Validator",
        detail: "Subject atom `:#{s}` accepted by Validator but absent from Loader.@subject_atoms"
      }
    end)
  end

  defp predicate_atom_gaps(vt, lt) do
    val_preds = MapSet.new(vt.predicate_atoms)
    loader_preds = MapSet.new(Map.values(lt.predicate_atoms))

    val_preds
    |> MapSet.difference(loader_preds)
    |> Enum.map(fn p ->
      %{
        layer: :loader,
        category: :predicate,
        item: Atom.to_string(p),
        source: "Preme.IR.Validator",
        detail:
          "Predicate atom `:#{p}` accepted by Validator but absent from Loader.@predicate_atoms"
      }
    end)
  end

  # --- 2. Effect Ops Diff ---

  # Internal continuation frames pushed by the VM during effect execution; they
  # are not authored in YAML templates and are excluded from Loader op diffs.
  @vm_internal_frames [
    "__bind_let__",
    "__restore_binding__",
    "draw_cards_queue",
    "create_spell_copies",
    "may_pay_reflexive_players",
    "queue_reflexive_trigger_batch"
  ]

  defp diff_effect_ops(vc, lc) do
    val_ops =
      vc
      |> Map.fetch!("do_validate_effect/3")
      |> Enum.map(&extract_first_atom_or_tuple_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    vm_ops =
      VM.__manifest_clauses__()
      |> Map.fetch!("step/6")
      |> Enum.map(&extract_vm_step_op_tag(Enum.at(&1.head, 1)))
      |> Enum.reject(&(&1 == nil or &1 in @vm_internal_frames))
      |> MapSet.new()

    loader_ops =
      lc
      |> Map.fetch!("decode_op_ir/1")
      |> Enum.map(&extract_yaml_list_or_str_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    op_missing =
      MapSet.union(val_ops, vm_ops)
      |> MapSet.difference(loader_ops)
      |> Enum.sort()
      |> Enum.map(fn op ->
        src =
          if MapSet.member?(val_ops, op),
            do: "Preme.IR.Validator + Preme.Effects.VM",
            else: "Preme.Effects.VM"

        %{
          layer: :loader,
          category: :ir_op,
          item: op,
          source: src,
          detail:
            "Effect op `:#{op}` is accepted by #{src} but has no clause in Loader.decode_op_ir/1"
        }
      end)

    copy_exc_gaps = check_copy_of_literal_exceptions_gap(vc, lc)
    op_missing ++ copy_exc_gaps
  end

  defp check_copy_of_literal_exceptions_gap(vc, lc) do
    val_has_copy_exc_map? =
      vc
      |> Map.fetch!("do_validate_effect/3")
      |> Enum.any?(fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, ":copy_of") and Enum.any?(c.allowed_keys, &(":add_subtypes" in &1))
      end)

    loader_copy_exc_clauses =
      (lc
       |> Map.fetch!("decode_op_ir/1")
       |> Enum.filter(fn c ->
         h = List.first(c.head) || ""
         String.contains?(h, "\"copy_of\"") and String.contains?(h, "exc")
       end)) ++
        Map.get(lc, "decode_copy_exceptions_ir/1", [])

    loader_copy_exc_ref_only? =
      nonempty_all?(loader_copy_exc_clauses, fn c -> c.allowed_keys == [] end)

    if val_has_copy_exc_map? and loader_copy_exc_ref_only? do
      [
        %{
          layer: :loader,
          category: :ir_op,
          item: "create_token:copy_of (literal exceptions map)",
          source: "Preme.IR.Validator",
          detail:
            "Validator accepts {:copy_of, obj_subj, %{add_subtypes, add_keywords, add_abilities}}, while Loader only accepts a \"$ref\" slot reference for exceptions (rejects literal YAML maps)"
        }
      ]
    else
      []
    end
  end

  # --- 3. Value Expressions Diff ---

  defp diff_value_exprs(vc, lc) do
    val_clauses = Map.fetch!(vc, "validate_value_expr/4")
    eval_clauses = Map.fetch!(Eval.__manifest_clauses__(), "eval_int_checked/4")

    val_tags =
      (Enum.map(val_clauses, &extract_first_atom_or_tuple_tag(List.first(&1.head))) ++
         Enum.flat_map(
           val_clauses,
           &extract_guard_tuple_tag_atoms(List.first(&1.head), &1.guards)
         ))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    eval_tags =
      (Enum.map(eval_clauses, &extract_first_atom_or_tuple_tag(Enum.at(&1.head, 1))) ++
         Enum.flat_map(
           eval_clauses,
           &extract_guard_tuple_tag_atoms(Enum.at(&1.head, 1), &1.guards)
         ))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    loader_tags = extract_loader_value_tags(lc)

    MapSet.union(val_tags, eval_tags)
    |> MapSet.difference(loader_tags)
    |> Enum.sort()
    |> Enum.map(fn tag ->
      %{
        layer: :loader,
        category: :value_expr,
        item: tag,
        source: "Preme.IR.Validator + Preme.IR.Eval",
        detail:
          "Value expression `#{tag}` is accepted by Validator/Eval but rejected by Loader.decode_value_ir/1"
      }
    end)
  end

  defp extract_loader_value_tags(lc) do
    clauses = Map.fetch!(lc, "decode_value_ir/1")

    head_tags =
      clauses
      |> Enum.map(&extract_yaml_list_or_str_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)

    body_str_tags =
      clauses
      |> Enum.flat_map(& &1.body_patterns)
      |> Enum.flat_map(fn pat ->
        case Regex.run(~r/\A"([a-z0-9_]+)"\z/, pat) do
          [_, tag] -> [tag]
          _ -> []
        end
      end)

    MapSet.new(head_tags ++ body_str_tags)
  end

  # --- 4. Condition Expressions Diff ---

  defp diff_cond_exprs(vc, lc) do
    val_tags =
      vc
      |> Map.fetch!("validate_cond_expr/4")
      |> Enum.map(&extract_first_atom_or_tuple_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    eval_tags =
      Eval.__manifest_clauses__()
      |> Map.fetch!("eval_bool_checked/4")
      |> Enum.map(&extract_first_atom_or_tuple_tag(Enum.at(&1.head, 1)))
      |> Enum.reject(&(&1 in [nil, "nil"]))
      |> MapSet.new()

    loader_clauses = Map.fetch!(lc, "decode_cond_ir/1")

    loader_body_tags =
      loader_clauses
      |> Enum.flat_map(& &1.body_patterns)
      |> Enum.flat_map(fn pat ->
        case Regex.run(~r/\A"([a-z0-9_?!]+)"\z/, pat) do
          [_, tag] -> [tag]
          _ -> []
        end
      end)

    loader_tags =
      (Enum.map(loader_clauses, &extract_yaml_list_or_str_tag(List.first(&1.head))) ++
         Enum.flat_map(loader_clauses, &extract_guard_string_list(&1.guards)) ++
         loader_body_tags)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    MapSet.union(val_tags, eval_tags)
    |> MapSet.difference(loader_tags)
    |> Enum.sort()
    |> Enum.map(fn tag ->
      %{
        layer: :loader,
        category: :cond_expr,
        item: tag,
        source: "Preme.IR.Validator + Preme.IR.Eval",
        detail:
          "Condition expression `#{tag}` is accepted by Validator/Eval but rejected as literal YAML by Loader.decode_cond_ir/1"
      }
    end)
  end

  # --- 5. Predicates Diff ---

  defp diff_predicates(vc, lc) do
    val_tags =
      vc
      |> Map.fetch!("do_validate_predicate/3")
      |> Enum.map(&extract_first_atom_or_tuple_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    loader_clauses = Map.fetch!(lc, "decode_predicate_ir/1")

    loader_tags =
      (Enum.map(loader_clauses, &extract_yaml_list_or_str_tag(List.first(&1.head))) ++
         Enum.flat_map(loader_clauses, &extract_guard_string_list(&1.guards)) ++
         Map.keys(Loader.manifest_tables().predicate_atoms))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    val_tags
    |> MapSet.difference(loader_tags)
    |> Enum.sort()
    |> Enum.map(fn tag ->
      %{
        layer: :loader,
        category: :predicate,
        item: tag,
        source: "Preme.IR.Validator",
        detail:
          "Predicate `#{tag}` is accepted by Validator but rejected by Loader.decode_predicate_ir/1"
      }
    end)
  end

  # --- 6. Modifications Diff ---

  defp diff_modifications(vc, lc) do
    val_mods = Map.fetch!(vc, "validate_modification/3")
    loader_mods = Map.fetch!(lc, "decode_modification_ir/1")
    layer_mods = Map.fetch!(Layers.__manifest_clauses__(), "apply_single_mod/5")

    check_mod_set_controller(val_mods, loader_mods) ++
      check_mod_layer3_set_name(val_mods, loader_mods) ++
      check_mod_layer4_type_change(val_mods, loader_mods) ++
      check_mod_layer5_set_colors(val_mods, layer_mods, loader_mods) ++
      check_mod_layer6_param_keyword(vc, loader_mods) ++
      check_mod_layer6_grant_ability(val_mods, loader_mods) ++
      check_mod_layer7b_literal(loader_mods) ++
      check_mod_player_grant_keyword(val_mods, loader_mods) ++
      check_mod_play_permission_keys(val_mods, loader_mods) ++
      check_mod_cost_reduction_amount(val_mods, loader_mods)
  end

  defp check_mod_set_controller(val_mods, loader_mods) do
    val_set_ctrl_subj? =
      Enum.any?(val_mods, fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, ":set_controller") and String.contains?(h, "subj")
      end)

    loader_accepts_list? =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"set_controller\""))
      |> Enum.any?(fn c -> not Enum.any?(c.guards, &String.contains?(&1, "is_binary")) end)

    if val_set_ctrl_subj? and not loader_accepts_list? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer2:set_controller (subject expression)",
          source: "Preme.IR.Validator",
          detail:
            "Validator accepts {:layer2, {:set_controller, subj}} for {:slot, id} and any singular player subject (:owner, :active_player, :triggering_player, {:controller_of, _}, {:owner_of, _}), while Loader restricts who to binary \"source_controller\" | \"chosen_opponent\" | \"controller\" | \"$ref\""
        }
      ]
    else
      []
    end
  end

  defp check_mod_layer4_type_change(val_mods, loader_mods) do
    val_has? = Enum.any?(val_mods, &String.contains?(List.first(&1.head) || "", ":type_change"))

    loader_has? =
      Enum.any?(loader_mods, &String.contains?(List.first(&1.head) || "", "\"type_change\""))

    if val_has? and not loader_has? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer4:type_change (direct YAML spec)",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator/Layers accept general {:layer4, {:type_change, %{card_types, subtypes, all_creature_types?}}}, while Loader only exposes \"all_creature_types\", \"add_chosen_creature_type\", [\"set_subtypes\", ref], or the \"type_phrase\" slot macro"
        }
      ]
    else
      []
    end
  end

  defp check_mod_layer5_set_colors(val_mods, layer_mods, loader_mods) do
    val_has? =
      Enum.any?(
        val_mods ++ layer_mods,
        &String.contains?(List.first(&1.head) || "", ":set_colors")
      )

    loader_has? =
      Enum.any?(loader_mods, &String.contains?(List.first(&1.head) || "", "\"layer5\""))

    if val_has? and not loader_has? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer5:set_colors (direct YAML form)",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator/Layers accept {:layer5, {:set_colors, colors}}, while Loader has no direct [\"layer5\", ...] clause (only reachable via type_phrase slot)"
        }
      ]
    else
      []
    end
  end

  defp check_mod_layer7b_literal(loader_mods) do
    only_ref? =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"set_base_pt\""))
      |> nonempty_all?(fn c ->
        Enum.any?(c.head, &String.contains?(&1, "ref")) and
          not Enum.any?(c.body_patterns, &String.contains?(&1, "["))
      end)

    if only_ref? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer7b:set_base_pt (literal [p, t])",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator/Layers accept {:layer7b, {:set_base_pt, {p, t}}}, while Loader only accepts a \"$ref\" slot reference (rejects literal [p, t])"
        }
      ]
    else
      []
    end
  end

  defp check_mod_layer6_param_keyword(vc, loader_mods) do
    val_param_kws? =
      vc
      |> Map.fetch!("validate_keyword/1")
      |> Enum.any?(&String.starts_with?(List.first(&1.head) || "", "{:"))

    binary_only? =
      loader_mods
      |> Enum.filter(fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, "\"grant_keyword\"") and String.contains?(h, "\"layer6\"")
      end)
      |> nonempty_all?(fn c -> Enum.any?(c.guards, &String.contains?(&1, "is_binary")) end)

    if val_param_kws? and binary_only? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer6:grant_keyword (parameterized keyword)",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator accepts parameterized keywords ({:hexproof_from, _}, {:ward, _}, {:crew, _}, {:protection, :everything}) in grant_keyword, while Loader requires a plain keyword string or \"$ref\""
        }
      ]
    else
      []
    end
  end

  defp check_mod_cost_reduction_amount(val_mods, loader_mods) do
    val_has_amount? =
      val_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", ":cost_reduction"))
      |> Enum.any?(fn c -> Enum.any?(c.allowed_keys, &(":amount" in &1)) end)

    loader_has_amount? =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"cost_reduction\""))
      |> Enum.any?(&String.contains?(List.first(&1.head) || "", "\"amount\""))

    if val_has_amount? and not loader_has_amount? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "rule:cost_reduction (amount field)",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator accepts {:rule, {:cost_reduction, %{filter, amount}}} (dynamic reduction), while Loader only accepts %{filter, mana}"
        }
      ]
    else
      []
    end
  end

  defp check_mod_layer3_set_name(val_mods, loader_mods) do
    val_has? = Enum.any?(val_mods, &String.contains?(List.first(&1.head) || "", ":set_name"))

    loader_ref_only? =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"set_name\""))
      |> nonempty_all?(fn c ->
        String.contains?(List.first(c.head) || "", "ref") and c.body_patterns == []
      end)

    if val_has? and loader_ref_only? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer3:set_name (literal string)",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator/Layers accept {:layer3, {:set_name, name}} for any non-empty binary, while Loader only accepts a \"$ref\" slot reference"
        }
      ]
    else
      []
    end
  end

  defp check_mod_layer6_grant_ability(val_mods, loader_mods) do
    val_general_map? =
      Enum.any?(val_mods, fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, ":grant_ability") and String.contains?(h, "kind: kind")
      end)

    loader_general_map? =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"grant_ability\""))
      |> Enum.any?(fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, "%{") and not String.contains?(h, "\"flashback\"")
      end)

    if val_general_map? and not loader_general_map? do
      [
        %{
          layer: :loader,
          category: :modification,
          item: "layer6:grant_ability (literal ability map)",
          source: "Preme.IR.Validator + Preme.Layers",
          detail:
            "Validator/Layers accept {:layer6, {:grant_ability, ability_map}} for any grantable permanent ability, while Loader only accepts a \"$ref\" slot reference or literal flashback-with-card-mana-cost"
        }
      ]
    else
      []
    end
  end

  defp check_mod_player_grant_keyword(val_mods, loader_mods) do
    val_kws =
      val_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", ":player"))
      |> Enum.flat_map(fn c ->
        case Regex.run(~r/grant_keyword,\s*:([a-z0-9_]+)/, List.first(c.head) || "") do
          [_, kw] -> [kw]
          _ -> []
        end
      end)
      |> MapSet.new()

    loader_kws =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"player\""))
      |> Enum.flat_map(& &1.body_patterns)
      |> Enum.flat_map(fn pat ->
        Regex.scan(~r/"([a-z0-9_]+)"/, pat) |> Enum.map(&Enum.at(&1, 1))
      end)
      |> MapSet.new()

    val_kws
    |> MapSet.difference(loader_kws)
    |> Enum.sort()
    |> Enum.map(fn kw ->
      %{
        layer: :loader,
        category: :modification,
        item: "player:grant_keyword (#{kw})",
        source: "Preme.IR.Validator + Preme.Layers",
        detail:
          "Validator accepts {:player, {:grant_keyword, :#{kw}}}, while Loader rejects literal #{inspect(kw)}"
      }
    end)
  end

  defp check_mod_play_permission_keys(val_mods, loader_mods) do
    val_keys =
      val_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", ":play_permission"))
      |> Enum.flat_map(&List.flatten(&1.allowed_keys))
      |> Enum.map(&normalize_opt_key/1)
      |> MapSet.new()

    loader_keys =
      loader_mods
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"play_permission\""))
      |> Enum.flat_map(&List.flatten(&1.allowed_keys))
      |> Enum.map(&normalize_opt_key/1)
      |> MapSet.new()

    val_keys
    |> MapSet.difference(loader_keys)
    |> Enum.sort()
    |> Enum.map(fn key ->
      %{
        layer: :loader,
        category: :modification,
        item: "rule:play_permission.#{key}",
        source: "Preme.IR.Validator + Preme.Layers",
        detail:
          "Play permission option `#{key}` is accepted by Validator but rejected by Loader.decode_modification_ir/1"
      }
    end)
  end

  # --- 7. Abilities & TargetSpec Keys Diff ---

  defp diff_abilities_and_targets(vc, lc) do
    diff_activated_ability_keys(vc, lc) ++
      diff_triggered_ability_keys(vc, lc) ++
      diff_target_spec_keys(vc, lc) ++
      check_additional_cost_direct(vc, lc)
  end

  defp diff_triggered_ability_keys(vc, lc) do
    val_trig_reads =
      vc
      |> Enum.filter(fn {fun_key, _clauses} ->
        String.contains?(fun_key, "trigger") and
          (String.contains?(fun_key, "_opt/") or String.contains?(fun_key, "_opts/"))
      end)
      |> Enum.flat_map(fn {_k, clauses} -> Enum.flat_map(clauses, & &1.opt_reads) end)
      |> Enum.map(&normalize_opt_key/1)
      |> MapSet.new()

    loader_trig_env_keys =
      lc
      |> Map.fetch!("decode_envelope/1")
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"triggered\""))
      |> Enum.flat_map(&List.flatten(&1.allowed_keys))
      |> Enum.map(&normalize_opt_key/1)
      |> MapSet.new()

    # `unique_modes_per_object` is parsed directly by Matcher Stage 4 (not prefixes.yaml).
    val_trig_reads
    |> MapSet.difference(loader_trig_env_keys)
    |> MapSet.delete("unique_modes_per_object")
    |> Enum.sort()
    |> Enum.map(fn key ->
      %{
        layer: :loader,
        category: :ability_field,
        item: "triggered (prefixes.yaml envelope): #{key}",
        source: "Preme.IR.Validator",
        detail:
          "Triggered ability field `#{key}` is validated by Validator but rejected in Loader.decode_envelope/1"
      }
    end)
  end

  defp diff_activated_ability_keys(vc, lc) do
    val_act_reads =
      vc
      |> Map.fetch!("validate_activated_ability/2")
      |> Enum.flat_map(& &1.opt_reads)
      |> Enum.map(&String.trim_leading(&1, ":"))
      |> MapSet.new()

    loader_act_ab_keys = extract_loader_activated_keys(lc, "decode_ability_ir/1")
    loader_act_env_keys = extract_loader_activated_keys(lc, "decode_envelope/1")

    act_ab_gaps =
      val_act_reads
      |> MapSet.difference(loader_act_ab_keys)
      |> Enum.sort()
      |> Enum.map(fn key ->
        %{
          layer: :loader,
          category: :ability_field,
          item: "activated (abilities.yaml): #{key}",
          source: "Preme.IR.Validator",
          detail:
            "Activated ability field `:#{key}` is validated by Validator.validate_activated_ability/2 but rejected in Loader.decode_ability_ir/1"
        }
      end)

    act_env_gaps =
      val_act_reads
      |> MapSet.difference(loader_act_env_keys)
      |> MapSet.delete("targets")
      |> Enum.sort()
      |> Enum.map(fn key ->
        %{
          layer: :loader,
          category: :ability_field,
          item: "activated (prefixes.yaml envelope): #{key}",
          source: "Preme.IR.Validator",
          detail:
            "Activated ability field `:#{key}` is validated by Validator.validate_activated_ability/2 but rejected in Loader.decode_envelope/1"
        }
      end)

    act_ab_gaps ++ act_env_gaps
  end

  defp extract_loader_activated_keys(lc, fun_key) do
    lc
    |> Map.fetch!(fun_key)
    |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"activated\""))
    |> Enum.flat_map(&List.flatten(&1.allowed_keys))
    |> MapSet.new()
  end

  defp diff_target_spec_keys(vc, lc) do
    val_ts_fields =
      vc
      |> Map.fetch!("validate_target_spec/1")
      |> Enum.flat_map(fn c ->
        Regex.scan(~r/([a-z_]+):/, List.first(c.head) || "")
        |> Enum.map(fn [_, k] -> k end)
      end)
      |> MapSet.new()

    loader_ts_keys =
      lc
      |> Map.fetch!("decode_ability_targets/1")
      |> Enum.flat_map(&List.flatten(&1.allowed_keys))
      |> MapSet.new()

    val_ts_fields
    |> MapSet.difference(loader_ts_keys)
    |> Enum.sort()
    |> Enum.map(fn key ->
      %{
        layer: :loader,
        category: :target_spec,
        item: "ability_targets: #{key}",
        source: "Preme.IR.Validator",
        detail:
          "TargetSpec field `:#{key}` is validated by Validator.validate_target_spec/1 but rejected by Loader.decode_ability_targets/1"
      }
    end)
  end

  defp check_additional_cost_direct(vc, lc) do
    val_add_cost_direct? =
      vc
      |> Map.fetch!("do_validate_ability/2")
      |> Enum.any?(fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, ":additional_cost") and String.contains?(h, "cost:")
      end)

    loader_add_cost_direct? =
      lc
      |> Map.fetch!("decode_ability_ir/1")
      |> Enum.any?(fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, "\"additional_cost\"") and String.contains?(h, "\"cost\" =>")
      end)

    if val_add_cost_direct? and not loader_add_cost_direct? do
      [
        %{
          layer: :loader,
          category: :ability_field,
          item: "additional_cost (direct cost list)",
          source: "Preme.IR.Validator",
          detail:
            "Validator accepts %{kind: :additional_cost, cost: [...]}, while Loader only accepts \"cost_from\" (slot ref) or \"choice\""
        }
      ]
    else
      []
    end
  end

  # --- 8. Cost Elements & Literal Braces Diff ---

  defp diff_cost_elements(vc, lc, st, sc) do
    val_act_tags = extract_cost_tags(Map.fetch!(vc, "validate_cost_element/1"))
    val_spell_tags = extract_cost_tags(Map.fetch!(vc, "validate_spell_cost_element/1"))
    val_ward_tags = extract_cost_tags(Map.fetch!(vc, "validate_ward_cost_element/1"))
    val_all_tags = val_act_tags |> MapSet.union(val_spell_tags) |> MapSet.union(val_ward_tags)

    slots_cost_clauses = Map.fetch!(sc, "parse_cost_element/1")
    slots_cost_heads = Enum.map_join(slots_cost_clauses, " ", &Enum.join(&1.head, " "))
    slots_cost_all = join_clause_markers(slots_cost_clauses)

    diff_loader_cost_tags(val_all_tags, lc) ++
      check_literal_tap_brace_gap(st) ++
      check_loader_literal_mana_gap(lc) ++
      check_slots_hybrid_mana_gap(st) ++
      diff_slots_activated_cost_tags(val_act_tags, slots_cost_all) ++
      diff_slots_spell_cost_tags(val_spell_tags, sc) ++
      diff_slots_ward_cost_tags(val_ward_tags, sc) ++
      check_slots_restricted_cost_forms(val_act_tags, slots_cost_heads, slots_cost_all)
  end

  defp join_clause_markers(clauses) do
    Enum.map_join(clauses, " ", fn c ->
      Enum.join(c.head ++ c.regexes ++ c.body_patterns, " ")
    end)
  end

  defp diff_loader_cost_tags(val_all_tags, lc) do
    loader_cost_tags =
      lc
      |> Map.fetch!("decode_cost_elem_ir/1")
      |> Enum.map(&extract_yaml_list_or_str_tag(List.first(&1.head)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    val_all_tags
    |> MapSet.difference(loader_cost_tags)
    |> Enum.sort()
    |> Enum.map(fn tag ->
      %{
        layer: :loader,
        category: :cost_element,
        item: tag,
        source: "Preme.IR.Validator",
        detail:
          "Cost element `:#{tag}` accepted by Validator but absent from Loader.decode_cost_elem_ir/1"
      }
    end)
  end

  defp check_literal_tap_brace_gap(st) do
    if Regex.match?(Regex.compile!(st.literal_braces_regex), "{T}") do
      []
    else
      [
        %{
          layer: :slots,
          category: :activated_cost_element,
          item: "{T} literal brace in template patterns",
          source: "Preme.IR.Validator + Preme.Templates.Loader",
          detail:
            "Slots.@known_literal_brace_re excludes {T}, so template patterns combining literal {T} with a non-cost_list cost (e.g. \"{T}, Sacrifice ...\") fail with {:malformed_slot_placeholder, [\"{T}\"]}"
        }
      ]
    end
  end

  defp check_loader_literal_mana_gap(lc) do
    loader_mana_accepts_general_map? =
      lc
      |> Map.fetch!("decode_cost_elem_ir/1")
      |> Enum.filter(&String.contains?(List.first(&1.head) || "", "\"mana\""))
      |> Enum.any?(fn c ->
        h = List.first(c.head) || ""
        String.contains?(h, "%{}") and not String.contains?(h, "\"X\"")
      end)

    if loader_mana_accepts_general_map? do
      []
    else
      [
        %{
          layer: :loader,
          category: :cost_element,
          item: "mana (literal mana map in cost_elem_ir)",
          source: "Preme.IR.Validator",
          detail:
            "Loader.decode_cost_elem_ir([\"mana\", ...]) only accepts a \"$ref\" string or %{\"X\" => n}, rejecting literal mana maps like %{\"G\" => 1}"
        }
      ]
    end
  end

  defp check_slots_hybrid_mana_gap(st) do
    if String.contains?(st.canonical_mana_cost_regex, "/") do
      []
    else
      [
        %{
          layer: :slots,
          category: :cost_element,
          item: "hybrid mana in :mana_cost / :cost_list",
          source: "Preme.ManaCost + Preme.IR.Validator",
          detail:
            "ManaCost and Validator accept hybrid mana symbols ({W/U}, etc.), while Slots.@canonical_mana_cost_re / @canonical_mana_cost_x_re reject hybrid symbols"
        }
      ]
    end
  end

  defp diff_slots_activated_cost_tags(val_act_tags, slots_cost_all) do
    act_tag_markers = %{
      "tap" => "{T}",
      "tap_object" => "Tap {GRANTOR}",
      "tap_objects" => "Tap (",
      "tap_creatures_total_power" => "total power",
      "sacrifice" => "Sacrifice",
      "exile" => "Exile {SELF}",
      "exile_from_graveyard" => "from your graveyard",
      "return_to_hand" => "Return {SELF}",
      "remove_counters" => "Remove (",
      "add_counters" => "Put (",
      "pay_life" => "Pay (",
      "mana" => "0-9WUBRGCX"
    }

    # Loyalty costs (`[+N]`, `[-N]`, `[0]`) are parsed outside `:cost_list`.
    missing_slots_tags(
      MapSet.delete(val_act_tags, "loyalty"),
      act_tag_markers,
      slots_cost_all,
      :activated_cost_element,
      "cost_list",
      "Preme.IR.Validator (validate_cost_element/1)",
      "Slots.parse_cost_element/1 does not parse activated cost element"
    )
  end

  defp diff_slots_spell_cost_tags(val_spell_tags, sc) do
    spell_cost_all =
      sc
      |> Map.fetch!("parse_value/3")
      |> Enum.filter(&(List.first(&1.head) == ":additional_cost"))
      |> join_clause_markers()

    spell_tag_markers = %{
      "mana" => "pay",
      "sacrifice" => "sacrifice",
      "discard" => "discard",
      "remove_counters_among" => "remove_counters_among"
    }

    missing_slots_tags(
      val_spell_tags,
      spell_tag_markers,
      spell_cost_all,
      :spell_cost_element,
      "additional_cost",
      "Preme.IR.Validator (validate_spell_cost_element/1)",
      "Slots :additional_cost does not parse spell cost element"
    )
  end

  defp diff_slots_ward_cost_tags(val_ward_tags, sc) do
    ward_cost_all = sc |> Map.fetch!("parse_ward_cost_element/1") |> join_clause_markers()
    ward_tag_markers = %{"mana" => "0-9WUBRGC", "pay_life" => "Pay ("}

    missing_slots_tags(
      val_ward_tags,
      ward_tag_markers,
      ward_cost_all,
      :ward_cost_element,
      "ward_cost_list",
      "Preme.IR.Validator (validate_ward_cost_element/1)",
      "Slots.parse_ward_cost_element/1 does not parse ward cost element"
    )
  end

  defp missing_slots_tags(tags, markers, haystack, category, item_prefix, source, detail_prefix) do
    tags
    |> Enum.sort()
    |> Enum.flat_map(fn tag ->
      marker = Map.get(markers, tag)

      if is_nil(marker) or not String.contains?(haystack, marker) do
        [
          %{
            layer: :slots,
            category: category,
            item: "#{item_prefix}: #{tag}",
            source: source,
            detail: "#{detail_prefix} `:#{tag}`"
          }
        ]
      else
        []
      end
    end)
  end

  defp extract_cost_tags(clauses) do
    clauses
    |> Enum.map(&extract_first_atom_or_tuple_tag(List.first(&1.head)))
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp check_slots_restricted_cost_forms(val_cost_tags, slots_cost_heads, slots_cost_all) do
    general_sac =
      if MapSet.member?(val_cost_tags, "sacrifice") and
           not String.contains?(slots_cost_all, "\\ASacrifice ") do
        [
          %{
            layer: :slots,
            category: :activated_cost_element,
            item: "cost_list: sacrifice (general predicate/count)",
            source: "Preme.IR.Validator",
            detail:
              "Validator accepts general {:sacrifice, pred, count}, while Slots.parse_cost_element/1 only handles literal {SELF}, \"a creature\", and \"another creature\""
          }
        ]
      else
        []
      end

    general_tap_objects =
      if MapSet.member?(val_cost_tags, "tap_objects") and
           not String.contains?(slots_cost_all, "untapped creatures") and
           String.contains?(slots_cost_all, "Time Lords") do
        [
          %{
            layer: :slots,
            category: :activated_cost_element,
            item: "cost_list: tap_objects (general predicate)",
            source: "Preme.IR.Validator",
            detail:
              "Validator accepts general {:tap_objects, pred, count}, while Slots.parse_cost_element/1 only parses subtype-based \"Tap N untapped <PluralSubtype> you control\""
          }
        ]
      else
        []
      end

    plural_add_counters =
      if MapSet.member?(val_cost_tags, "add_counters") and
           not String.contains?(slots_cost_all, "counters on \\{SELF\\}") and
           not String.contains?(slots_cost_heads, "counters on") do
        [
          %{
            layer: :slots,
            category: :activated_cost_element,
            item: "cost_list: add_counters (plural count > 1)",
            source: "Preme.IR.Validator",
            detail:
              "Validator accepts {:add_counters, :self, kind, count} for count >= 1, while Slots.parse_cost_element/1 only parses singular \"Put a/an/one/1 <kind> counter on {SELF}\""
          }
        ]
      else
        []
      end

    general_sac ++ general_tap_objects ++ plural_add_counters
  end

  # --- 8b. Replacements Diff (Preme.Replacements vs Loader) ---

  # Intrinsic engine-synthesized replacement modifications (CR 303.4f Aura ETB attach,
  # CR 122.1b stun-counter untap replacement) — not authored in templates/*.yaml.
  @engine_internal_replacement_mods ["aura_attach", "remove_counter_instead"]

  defp diff_replacements(lc, lt) do
    runtime_mods =
      Replacements.__manifest_clauses__()
      |> Map.fetch!("modify/4")
      |> Enum.map(&extract_replacement_mod_tag(Enum.at(&1.head, 3)))
      |> Enum.reject(&(&1 == nil or &1 in @engine_internal_replacement_mods))
      |> MapSet.new()

    mod_clauses = Map.fetch!(lc, "decode_replacement_modification/1")
    transform_clauses = Map.fetch!(lc, "decode_replacement_transform/1")

    loader_mods =
      (Enum.map(mod_clauses, &extract_yaml_list_or_str_tag(List.first(&1.head))) ++
         Enum.flat_map(mod_clauses, &extract_guard_string_list(&1.guards)) ++
         Enum.map(transform_clauses, &extract_yaml_list_or_str_tag(List.first(&1.head))) ++
         Map.keys(lt.replacement_transform_atoms))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    runtime_mods
    |> MapSet.difference(loader_mods)
    |> Enum.sort()
    |> Enum.map(fn mod ->
      %{
        layer: :loader,
        category: :replacement_modification,
        item: mod,
        source: "Preme.Replacements",
        detail:
          "Replacement modification `:#{mod}` is handled by Replacements.modify/4 but rejected by Loader.decode_replacement_modification/1 and decode_replacement_transform/1"
      }
    end)
  end

  defp extract_replacement_mod_tag(nil), do: nil

  defp extract_replacement_mod_tag(head_str) do
    case Regex.run(~r/modification:\s*(?:\{:([a-z0-9_?!]+)|:([a-z0-9_?!]+))/, head_str) do
      [_, tag] when tag != "" -> tag
      [_, "", tag] when tag != "" -> tag
      _ -> nil
    end
  end

  # --- 9. Option Keys Diff (Validator & Runtime vs Loader) ---

  defp diff_option_keys(vc, lc) do
    val_vs_loader_checks = [
      {"search_library", extract_validator_opt_keys(vc, "validate_search_library_opts/4"),
       extract_loader_opt_keys(lc, "decode_search_opts/1", nil)},
      {"look_top_and_pick", extract_validator_opt_keys(vc, "validate_look_top_and_pick_opts/4"),
       extract_loader_opt_keys(lc, "decode_look_pick_opts/1", nil)},
      {"choose_and_move", extract_validator_opt_keys(vc, "validate_choose_and_move_opts/4"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"choose_and_move\"")},
      {"move_zone", extract_validator_opt_keys(vc, "validate_move_zone_opts/4"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"move_zone\"")},
      {"grant_play_permission", extract_validator_effect_opt_keys(vc, ":grant_play_permission"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"grant_play_permission\"")},
      {"cast_from_objects", extract_validator_effect_opt_keys(vc, ":cast_from_objects"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"cast_from_objects\"")},
      {"copy_spell", extract_validator_effect_opt_keys(vc, ":copy_spell"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"copy_spell\"")},
      {"create_delayed_trigger (cast_spell)", extract_validator_delayed_spec_keys(vc),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"cast_spell\"")},
      {"create_delayed_trigger (end_step)", extract_validator_end_step_delayed_keys(vc),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"step_begins\"")},
      {"add_mana", extract_validator_effect_opt_keys(vc, ":add_mana"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"add_mana\"")},
      {"create_token", extract_validator_create_token_opts_keys(vc),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"create_token\"")}
    ]

    val_gaps =
      Enum.flat_map(val_vs_loader_checks, fn {op, v_keys, l_keys} ->
        v_keys
        |> MapSet.difference(l_keys)
        |> Enum.sort()
        |> Enum.map(fn key ->
          %{
            layer: :loader,
            category: :option_key,
            item: "#{op}.#{key}",
            source: "Preme.IR.Validator",
            detail: "Option `#{key}` on `:#{op}` is accepted by Validator but rejected by Loader"
          }
        end)
      end)

    runtime_gaps = diff_runtime_option_reads(vc, lc)
    val_gaps ++ runtime_gaps
  end

  defp extract_validator_delayed_spec_keys(vc) do
    vc
    |> Map.fetch!("validate_delayed_spec/4")
    |> Enum.flat_map(& &1.opt_reads)
    |> Enum.map(&normalize_opt_key/1)
    |> Enum.reject(&(&1 == "targets"))
    |> MapSet.new()
  end

  defp extract_validator_end_step_delayed_keys(vc) do
    vc
    |> Map.fetch!("do_validate_effect/3")
    |> Enum.filter(fn c ->
      h = List.first(c.head) || ""
      String.contains?(h, ":create_delayed_trigger") and String.contains?(h, ":end_step")
    end)
    |> Enum.flat_map(& &1.opt_reads)
    |> Enum.map(&normalize_opt_key/1)
    |> Enum.reject(&(&1 == "targets"))
    |> MapSet.new()
  end

  defp extract_validator_create_token_opts_keys(vc) do
    vc
    |> Map.fetch!("do_validate_effect/3")
    |> Enum.filter(fn c ->
      h = List.first(c.head) || ""
      String.contains?(h, ":create_token") and String.contains?(h, "opts")
    end)
    |> Enum.flat_map(&List.flatten(&1.allowed_keys))
    |> Enum.map(&normalize_opt_key/1)
    |> MapSet.new()
  end

  # Runtime context and state keys read inside VM/LibraryActions helpers that
  # are not IR op option keys.
  @non_opt_runtime_reads MapSet.new([
                           "source_object_id",
                           "source_entity_id",
                           "controller_id",
                           "x_value",
                           "chars_map",
                           "line",
                           "text",
                           "targets",
                           "effect_non_reversible",
                           "$let_stack",
                           "$illegal_vars",
                           "from_exile_free"
                         ])

  defp diff_runtime_option_reads(vc, lc) do
    la = LibraryActions.__manifest_clauses__()
    vm = VM.__manifest_clauses__()

    la_specs = [
      {"look_top_and_pick", "Preme.Effects.LibraryActions",
       collect_fun_opt_reads(la, [
         "run_look_top_and_pick/7",
         "build_look_pick_plan/8",
         "gather_look_pick_choices/6",
         "effective_look_top_and_pick_opts/2"
       ]), extract_validator_opt_keys(vc, "validate_look_top_and_pick_opts/4"),
       extract_loader_opt_keys(lc, "decode_look_pick_opts/1", nil)},
      {"search_library", "Preme.Effects.LibraryActions",
       collect_fun_opt_reads(la, [
         "run_search_library/6",
         "gather_search_choices/7",
         "build_search_move_event/5",
         "effective_search_library_opts/2"
       ]), extract_validator_opt_keys(vc, "validate_search_library_opts/4"),
       extract_loader_opt_keys(lc, "decode_search_opts/1", nil)},
      {"reveal_until_and_move", "Preme.Effects.LibraryActions",
       collect_fun_opt_reads(la, ["run_reveal_until_and_move/6"]),
       extract_validator_effect_opt_keys(vc, ":reveal_until_and_move"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"reveal_until_and_move\"")},
      {"look_top_and_pile_split", "Preme.Effects.LibraryActions",
       collect_fun_opt_reads(la, [
         "run_look_top_and_pile_split/7",
         "run_pile_split_for_choosers/8",
         "handle_choose_pile/4",
         "effective_pile_split_opts/1"
       ]), extract_validator_effect_opt_keys(vc, ":look_top_and_pile_split"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"look_top_and_pile_split\"")}
    ]

    vm_specs = [
      {"add_mana", "Preme.Effects.VM",
       MapSet.union(
         collect_vm_step_opt_reads(vm, ":add_mana"),
         collect_fun_opt_reads(vm, ["effective_add_mana_opts/1"])
       ), extract_validator_effect_opt_keys(vc, ":add_mana"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"add_mana\"")},
      {"create_token", "Preme.Effects.VM",
       MapSet.union(
         collect_vm_step_opt_reads(vm, ":create_token"),
         collect_fun_opt_reads(vm, ["effective_create_token_opts/1"])
       ), extract_validator_create_token_opts_keys(vc),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"create_token\"")},
      {"move_zone", "Preme.Effects.VM",
       MapSet.union(
         collect_vm_step_opt_reads(vm, ":move_zone"),
         collect_fun_opt_reads(vm, [
           "non_bf_zone_dest/3",
           "move_objects_to_battlefield/8",
           "effective_move_zone_opts/2"
         ])
       ), extract_validator_opt_keys(vc, "validate_move_zone_opts/4"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"move_zone\"")},
      {"copy_spell", "Preme.Effects.VM",
       MapSet.union(
         collect_vm_step_opt_reads(vm, ":copy_spell"),
         collect_fun_opt_reads(vm, ["effective_copy_spell_opts/1"])
       ), extract_validator_effect_opt_keys(vc, ":copy_spell"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"copy_spell\"")},
      {"grant_play_permission", "Preme.Effects.VM",
       MapSet.union(
         collect_vm_step_opt_reads(vm, ":grant_play_permission"),
         collect_fun_opt_reads(vm, [
           "dispatch_play_permission/6",
           "register_granted_play_permission/6",
           "effective_grant_play_permission_opts/1"
         ])
       ), extract_validator_effect_opt_keys(vc, ":grant_play_permission"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"grant_play_permission\"")},
      {"cast_from_objects", "Preme.Effects.VM",
       collect_fun_opt_reads(vm, [
         "prompt_cast_from_exile/6",
         "effective_cast_from_exile_opts/1"
       ]), extract_validator_effect_opt_keys(vc, ":cast_from_objects"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"cast_from_objects\"")},
      {"choose_and_move", "Preme.Effects.VM",
       collect_fun_opt_reads(vm, [
         "gather_choose_and_move_choices/6",
         "excluded_entities_from_opts/3",
         "effective_choose_and_move_opts/1"
       ]), extract_validator_opt_keys(vc, "validate_choose_and_move_opts/4"),
       extract_loader_opt_keys(lc, "decode_op_ir/1", "\"choose_and_move\"")},
      {"create_delayed_trigger", "Preme.Effects.VM",
       MapSet.union(
         collect_vm_step_opt_reads(vm, ":create_delayed_trigger"),
         collect_fun_opt_reads(vm, ["effective_delayed_trigger_opts/1"])
       ),
       MapSet.union(
         extract_validator_delayed_spec_keys(vc),
         extract_validator_end_step_delayed_keys(vc)
       ), extract_loader_opt_keys(lc, "decode_op_ir/1", "\"create_delayed_trigger\""), false}
    ]

    Enum.flat_map(la_specs ++ vm_specs, &compare_runtime_opt_spec/1)
  end

  defp collect_fun_opt_reads(clauses_map, fun_keys) do
    fun_keys
    |> Enum.flat_map(&Map.fetch!(clauses_map, &1))
    |> Enum.flat_map(& &1.opt_reads)
    |> Enum.map(&normalize_opt_key/1)
    |> Enum.reject(&MapSet.member?(@non_opt_runtime_reads, &1))
    |> MapSet.new()
  end

  defp collect_vm_step_opt_reads(vm_clauses, op_marker) do
    vm_clauses
    |> Map.fetch!("step/6")
    |> Enum.filter(&String.contains?(Enum.at(&1.head, 1) || "", op_marker))
    |> Enum.flat_map(& &1.opt_reads)
    |> Enum.map(&normalize_opt_key/1)
    |> Enum.reject(&MapSet.member?(@non_opt_runtime_reads, &1))
    |> MapSet.new()
  end

  defp compare_runtime_opt_spec({op, source, runtime_reads, val_keys, loader_keys}) do
    compare_runtime_opt_spec({op, source, runtime_reads, val_keys, loader_keys, true})
  end

  defp compare_runtime_opt_spec(
         {op, source, runtime_reads, val_keys, loader_keys, strict_validator?}
       ) do
    runtime_reads
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      in_val? = MapSet.member?(val_keys, key)
      in_loader? = MapSet.member?(loader_keys, key)

      cond do
        strict_validator? and not in_val? and not in_loader? ->
          [
            %{
              layer: :validator_and_loader,
              category: :option_key,
              item: "#{op}.#{key}",
              source: source,
              detail:
                "Runtime #{source} reads option `#{key}` on :#{op}, but both IR.Validator and Loader reject it"
            }
          ]

        not in_loader? ->
          [
            %{
              layer: :loader,
              category: :option_key,
              item: "#{op}.#{key}",
              source: if(in_val?, do: "#{source} + Preme.IR.Validator", else: source),
              detail:
                "Option `#{key}` on :#{op} is accepted by runtime#{if in_val?, do: "/Validator", else: ""} but rejected by Loader"
            }
          ]

        true ->
          []
      end
    end)
  end

  # --- AST Tag Extraction Helpers ---

  defp extract_first_atom_or_tuple_tag(nil), do: nil

  defp extract_first_atom_or_tuple_tag(str) do
    cond do
      match = Regex.run(~r/\A\{:([a-z0-9_?!]+),/, str) -> Enum.at(match, 1)
      match = Regex.run(~r/\A:([a-z0-9_?!]+)\z/, str) -> Enum.at(match, 1)
      true -> nil
    end
  end

  defp extract_vm_step_op_tag(nil), do: nil

  defp extract_vm_step_op_tag(str) do
    cond do
      match = Regex.run(~r/\A\[\{:([a-z0-9_?!]+),/, str) -> Enum.at(match, 1)
      match = Regex.run(~r/\A\[:([a-z0-9_?!]+)\s*\|/, str) -> Enum.at(match, 1)
      true -> nil
    end
  end

  defp extract_yaml_list_tag(nil), do: nil

  defp extract_yaml_list_tag(str) do
    case Regex.run(~r/\A\[\s*"([a-z0-9_?!]+)"/, str) do
      [_, tag] -> tag
      _ -> nil
    end
  end

  defp extract_yaml_list_or_str_tag(nil), do: nil

  defp extract_yaml_list_or_str_tag(str) do
    cond do
      match = Regex.run(~r/\A\[\s*"([a-z0-9_?!]+)"/, str) -> Enum.at(match, 1)
      match = Regex.run(~r/\A"([a-z0-9_?!]+)"\z/, str) -> Enum.at(match, 1)
      true -> nil
    end
  end

  defp extract_guard_tuple_tag_atoms(nil, _guards), do: []

  defp extract_guard_tuple_tag_atoms(head_str, guards) do
    case Regex.run(~r/\A\{([a-z_][a-z0-9_]*),/, head_str) do
      [_, var] ->
        rx = Regex.compile!("\\b" <> Regex.escape(var) <> "\\s+in\\s+\\[([^\\]]+)\\]")
        Enum.flat_map(guards, &scan_guard_atoms(rx, &1))

      _ ->
        []
    end
  end

  defp scan_guard_atoms(rx, guard) do
    rx
    |> Regex.scan(guard)
    |> Enum.flat_map(fn [_, inner] ->
      Regex.scan(~r/:([a-z0-9_?!]+)/, inner)
      |> Enum.map(&Enum.at(&1, 1))
    end)
  end

  defp extract_guard_string_list(guards) do
    Enum.flat_map(guards, fn g ->
      Regex.scan(~r/"([a-z0-9_?!]+)"/, g)
      |> Enum.map(&Enum.at(&1, 1))
    end)
  end

  defp extract_validator_opt_keys(vc, fun_key) do
    vc
    |> Map.fetch!(fun_key)
    |> Enum.flat_map(&List.flatten(&1.allowed_keys))
    |> Enum.map(&normalize_opt_key/1)
    |> MapSet.new()
  end

  defp extract_validator_effect_opt_keys(vc, op_marker) do
    vc
    |> Map.fetch!("do_validate_effect/3")
    |> Enum.filter(&String.contains?(List.first(&1.head) || "", op_marker))
    |> Enum.flat_map(&List.flatten(&1.allowed_keys))
    |> Enum.map(&normalize_opt_key/1)
    |> MapSet.new()
  end

  defp extract_loader_opt_keys(lc, fun_key, nil) do
    lc
    |> Map.fetch!(fun_key)
    |> Enum.flat_map(&List.flatten(&1.allowed_keys))
    |> Enum.map(&normalize_opt_key/1)
    |> MapSet.new()
  end

  defp extract_loader_opt_keys(lc, fun_key, head_marker) do
    lc
    |> Map.fetch!(fun_key)
    |> Enum.filter(&String.contains?(List.first(&1.head) || "", head_marker))
    |> Enum.flat_map(&List.flatten(&1.allowed_keys))
    |> Enum.map(&normalize_opt_key/1)
    |> MapSet.new()
  end

  # Normalize Erlang/Elixir atom boolean keys (e.g. ":tapped?" -> "tapped", ":up_to?" -> "up_to")
  # so Validator's `:tapped?` matches Loader's YAML `"tapped"`.
  defp normalize_opt_key(key) do
    key
    |> String.trim_leading(":")
    |> String.trim_trailing("?")
  end

  defp nonempty_all?([], _predicate), do: false
  defp nonempty_all?(clauses, predicate), do: Enum.all?(clauses, predicate)
end
