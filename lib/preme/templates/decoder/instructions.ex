defmodule Preme.Templates.Decoder.Instructions do
  @moduledoc """
  Decodes YAML effect instructions, ability definitions, target-spec lists,
  continuous-effect modifications (CR 613), and self-replacement transforms
  (CR 614.1c-d) into canonical `Preme.IR` terms.

  Imported by `Preme.Templates.Loader` when decoding `clauses.yaml`
  (`decode_op_ir/1`) and `abilities.yaml` (`decode_ability_ir/1`,
  `decode_ability_targets/1`). Delegates sub-expressions, costs, option maps,
  replacement patterns, trigger events, and field validation to the sibling
  `Preme.Templates.Decoder.*` modules. Clauses are recorded at compile time via
  `Preme.Templates.ClauseRecorder` for
  `Preme.Templates.Loader.__manifest_clauses__/0`.
  """
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  alias Preme.TargetSpec
  alias Preme.Templates.Decoder.Tables

  import Preme.Templates.Decoder.Costs,
    only: [
      decode_additional_cost_choice_entry: 1,
      decode_cost_list_ir: 1,
      decode_cost_reduction_base: 3,
      decode_cost_ref: 1,
      decode_keyword_entry_ir: 1,
      decode_mana_list: 1,
      decode_mana_restriction_ir: 1,
      decode_mana_spec: 1,
      decode_optional_timing: 1,
      decode_unless_alts_ir: 1,
      decode_zone_list: 1
    ]

  import Preme.Templates.Decoder.Expressions,
    only: [
      decode_cond_ir: 1,
      decode_counter_kind_ir: 1,
      decode_optional_cond_ir: 1,
      decode_optional_pos_int_or_ref: 1,
      decode_optional_predicate_ref_any: 1,
      decode_pos_int_or_ref: 1,
      decode_predefined_token_ir: 1,
      decode_predicate_ir: 1,
      decode_predicate_ref_any: 1,
      decode_slot_ref_only: 2,
      decode_subject_ir: 1,
      decode_target_count_ir: 1,
      decode_value_ir: 1
    ]

  import Preme.Templates.Decoder.Fields,
    only: [
      check_allowed_keys: 3,
      decode_optional_map_field: 3,
      decode_slot_ref: 1,
      fetch_closed: 3,
      fetch_required_key: 3,
      maybe_put_non_nil: 3,
      maybe_put_true: 3
    ]

  import Preme.Templates.Decoder.Options,
    only: [
      decode_card_type_ref: 1,
      decode_cast_from_objects_opts: 1,
      decode_choose_and_move_opts: 1,
      decode_colors_list_or_ref: 1,
      decode_combat_flag_or_ref: 1,
      decode_counter_pairs: 1,
      decode_custom_token_spec_ir: 1,
      decode_delayed_step_filter: 1,
      decode_duration_ir: 1,
      decode_expiry: 1,
      decode_keywords_ir: 1,
      decode_look_pick_opts: 1,
      decode_manifest_opts_ir: 1,
      decode_manifest_source_ir: 1,
      decode_once_flag: 1,
      decode_optional_min_turn_offset: 1,
      decode_optional_subject_ir: 1,
      decode_permanent_subtypes_or_ref: 1,
      decode_prevention_party: 1,
      decode_search_opts: 1,
      decode_supertypes_ir: 1,
      decode_token_name_ir: 1,
      decode_type_change_spec_ir: 1
    ]

  import Preme.Templates.Decoder.Replacements,
    only: [
      decode_entry_parts: 1,
      decode_replacement_modification: 1,
      decode_replacement_pattern: 1
    ]

  import Preme.Templates.Decoder.Triggers,
    only: [decode_trigger_event: 1, decode_trigger_filter: 1, decode_triggered_envelope_extras: 1]

  # --- Effect instruction decoding ---

  @doc """
  Decodes a YAML effect instruction (from `clauses.yaml`, `abilities.yaml`, or
  nested control-flow / delayed-trigger bodies) into a canonical `Preme.IR`
  instruction tuple.

  Covers mana production, life and damage, card/library manipulation, token and
  emblem creation, counter actions, destruction/sacrifice/zone moves, tapping
  and combat actions, face-down actions (manifest, manifest dread, cloak,
  plot), spell/stack operations, continuous/replacement/prevention/delayed
  effect registration, optional-cost branches, `let` bindings, and `seq`.
  """
  def decode_op_ir(["add_mana", mana_spec, mult]) do
    with {:ok, dm} <- decode_mana_spec(mana_spec),
         {:ok, dv} <- decode_value_ir(mult) do
      {:ok, {:add_mana, dm, dv}}
    end
  end

  def decode_op_ir(["add_mana", mana_spec, mult, %{} = opts_raw]) do
    with :ok <-
           check_add_mana_opts_keys(opts_raw, ["only_for", "persist_until_eot", "on_spend_effect"]),
         {:ok, dm} <- decode_mana_spec(mana_spec),
         {:ok, dv} <- decode_value_ir(mult),
         {:ok, opts} <- decode_add_mana_opts(opts_raw) do
      {:ok, {:add_mana, dm, dv, opts}}
    end
  end

  def decode_op_ir(["add_mana_choice", allowed, mult]) when is_list(allowed) do
    with {:ok, da} <- decode_mana_list(allowed),
         {:ok, dv} <- decode_value_ir(mult) do
      {:ok, {:add_mana_choice, da, dv}}
    end
  end

  def decode_op_ir(["add_mana_choice", allowed, mult, %{} = opts_raw]) when is_list(allowed) do
    with :ok <-
           check_add_mana_opts_keys(opts_raw, ["only_for", "persist_until_eot", "any_combination"]),
         {:ok, da} <- decode_mana_list(allowed),
         {:ok, dv} <- decode_value_ir(mult),
         {:ok, opts} <- decode_add_mana_opts(opts_raw) do
      {:ok, {:add_mana_choice, da, dv, opts}}
    end
  end

  def decode_op_ir(["change_life", dir_str, subj, amt]) do
    with {:ok, dir} <- fetch_closed(Tables.life_dir_atoms(), dir_str, :unknown_life_dir),
         {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:change_life, dir, ds, da}}
    end
  end

  def decode_op_ir(["deal_damage", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:deal_damage, ds, da}}
    end
  end

  def decode_op_ir(["deal_damage_from", src_subj, subj, amt]) do
    with {:ok, dsrc} <- decode_subject_ir(src_subj),
         {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:deal_damage_from, dsrc, ds, da}}
    end
  end

  def decode_op_ir(["deal_damage_batch", pairs_raw])
      when is_list(pairs_raw) and pairs_raw != [] do
    Enum.reduce_while(pairs_raw, {:ok, []}, fn
      [subj_raw, amt_raw], {:ok, acc} ->
        with {:ok, ds} <- decode_subject_ir(subj_raw),
             {:ok, da} <- decode_value_ir(amt_raw) do
          {:cont, {:ok, acc ++ [{ds, da}]}}
        else
          {:error, _} = err -> {:halt, err}
        end

      other, _ ->
        {:halt, {:error, {:invalid_deal_damage_batch_entry, other}}}
    end)
    |> case do
      {:ok, pairs} -> {:ok, {:deal_damage_batch, pairs}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["draw_cards", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:draw_cards, ds, da}}
    end
  end

  def decode_op_ir(["discard_cards", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:discard_cards, ds, da}}
    end
  end

  def decode_op_ir(["discard_cards_random", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:discard_cards_random, ds, da}}
    end
  end

  def decode_op_ir(["move_random_card", "your_graveyard", pred_raw, "hand", count_raw]) do
    with {:ok, dpred} <- decode_predicate_ir(pred_raw),
         {:ok, dcnt} <- decode_value_ir(count_raw) do
      {:ok, {:move_random_card, :your_graveyard, dpred, :hand, dcnt}}
    end
  end

  def decode_op_ir(["explore", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:explore, ds, da}}
    end
  end

  def decode_op_ir(["cumulative_upkeep", "self", cost_raw]) do
    with {:ok, dcost} <- decode_cost_list_ir(cost_raw) do
      {:ok, {:cumulative_upkeep, :self, dcost}}
    end
  end

  def decode_op_ir(["encore_create_tokens"]), do: {:ok, {:encore_create_tokens}}

  def decode_op_ir(["put_self_onto_bf_tapped_and_attacking"]),
    do: {:ok, {:put_self_onto_bf_tapped_and_attacking}}

  def decode_op_ir(["discard_hand", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:discard_hand, ds}}
    end
  end

  def decode_op_ir(["mill", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:mill, ds, da}}
    end
  end

  def decode_op_ir(["scry", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:scry, ds, da}}
    end
  end

  def decode_op_ir(["surveil", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:surveil, ds, da}}
    end
  end

  def decode_op_ir(["search_library", subj, filter_raw, opts_raw]) when is_map(opts_raw) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, df} <- decode_predicate_ref_any(filter_raw),
         {:ok, dopts} <- decode_search_opts(opts_raw) do
      {:ok, {:search_library, ds, df, dopts}}
    end
  end

  def decode_op_ir(["create_token", subj, spec_raw, amt, opts_raw]) when is_map(opts_raw) do
    with {:ok, {:create_token, ds, dspec, da}} <-
           decode_op_ir(["create_token", subj, spec_raw, amt]),
         [] <- Map.keys(opts_raw) -- ["tapped"],
         tapped? = Map.get(opts_raw, "tapped", false),
         true <- is_boolean(tapped?) || {:error, {:invalid_create_token_opts, opts_raw}} do
      {:ok, {:create_token, ds, dspec, da, %{tapped?: tapped?}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_create_token_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["create_token", subj, ["predefined", token_str], amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dt} <- decode_predefined_token_ir(token_str),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:create_token, ds, {:predefined, dt}, da}}
    end
  end

  def decode_op_ir(["investigate", subj, amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:investigate, ds, da}}
    end
  end

  def decode_op_ir(["unearth_return", "self"]), do: {:ok, {:unearth_return, :self}}
  def decode_op_ir(["proliferate"]), do: {:ok, {:proliferate}}
  def decode_op_ir(["station_add_charge_counters"]), do: {:ok, {:station_add_charge_counters}}

  def decode_op_ir(["create_token", subj, ["custom", spec_raw, kws_raw], amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dspec} <- decode_custom_token_spec_ir(spec_raw),
         {:ok, dkws} <- decode_keywords_ir(kws_raw),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:create_token, ds, {:custom, dspec, dkws}, da}}
    end
  end

  def decode_op_ir([
        "create_token",
        subj,
        ["custom_with_abilities", spec_raw, kws_raw, abs_raw],
        amt
      ]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dspec} <- decode_custom_token_spec_ir(spec_raw),
         {:ok, dkws} <- decode_keywords_ir(kws_raw),
         {:ok, dabs} <- decode_token_abilities_ir(abs_raw),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:create_token, ds, {:custom_with_abilities, dspec, dkws, dabs}, da}}
    end
  end

  def decode_op_ir([
        "create_token",
        subj,
        ["custom_named", name_raw, supertypes_raw, spec_raw, kws_raw],
        amt
      ])
      when is_list(supertypes_raw) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dname} <- decode_token_name_ir(name_raw),
         {:ok, dsts} <- decode_supertypes_ir(supertypes_raw),
         {:ok, dspec} <- decode_custom_token_spec_ir(spec_raw),
         {:ok, dkws} <- decode_keywords_ir(kws_raw),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:create_token, ds, {:custom_named, dname, dsts, dspec, dkws}, da}}
    end
  end

  def decode_op_ir([
        "create_token",
        subj,
        ["custom_named_with_abilities", name_raw, supertypes_raw, spec_raw, kws_raw, abs_raw],
        amt
      ])
      when is_list(supertypes_raw) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dname} <- decode_token_name_ir(name_raw),
         {:ok, dsts} <- decode_supertypes_ir(supertypes_raw),
         {:ok, dspec} <- decode_custom_token_spec_ir(spec_raw),
         {:ok, dkws} <- decode_keywords_ir(kws_raw),
         {:ok, dabs} <- decode_token_abilities_ir(abs_raw),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok,
       {:create_token, ds, {:custom_named_with_abilities, dname, dsts, dspec, dkws, dabs}, da}}
    end
  end

  def decode_op_ir(["create_token", subj, ["copy_of", obj_subj], amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dobj} <- decode_subject_ir(obj_subj),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:create_token, ds, {:copy_of, dobj}, da}}
    end
  end

  def decode_op_ir(["create_token", subj, ["copy_of", obj_subj, exc_raw], amt]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dobj} <- decode_subject_ir(obj_subj),
         {:ok, dexc} <- decode_copy_exceptions_ir(exc_raw),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:create_token, ds, {:copy_of, dobj, dexc}, da}}
    end
  end

  def decode_op_ir(["modify_counters", dir_str, subj, kind_str, amt]) do
    with {:ok, dir} <- fetch_closed(Tables.counter_dir_atoms(), dir_str, :unknown_counter_dir),
         {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dk} <- decode_counter_kind_ir(kind_str),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:modify_counters, dir, ds, dk, da}}
    end
  end

  def decode_op_ir(["modify_player_counters", dir_str, subj, kind_str, amt]) do
    with {:ok, dir} <- fetch_closed(Tables.counter_dir_atoms(), dir_str, :unknown_counter_dir),
         {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dk} <- decode_counter_kind_ir(kind_str),
         {:ok, da} <- decode_value_ir(amt) do
      {:ok, {:modify_player_counters, dir, ds, dk, da}}
    end
  end

  def decode_op_ir(["remove_counter_if_you_do", subj, kind_str, n_raw, body_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dk} <- decode_counter_kind_ir(kind_str),
         {:ok, dn} <- decode_value_ir(n_raw),
         {:ok, dbody} <- decode_op_ir(body_raw) do
      {:ok, {:remove_counter_if_you_do, ds, dk, dn, dbody}}
    end
  end

  def decode_op_ir(["double_counters", subj, "each"]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:double_counters, ds, :each}}
  end

  def decode_op_ir(["double_counters", subj, kind_str]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dk} <- decode_counter_kind_ir(kind_str) do
      {:ok, {:double_counters, ds, dk}}
    end
  end

  def decode_op_ir(["destroy", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:destroy, ds}}
    end
  end

  def decode_op_ir(["destroy", subj, opts_raw]) when is_map(opts_raw) do
    with {:ok, ds} <- decode_subject_ir(subj),
         [] <- Map.keys(opts_raw) -- ["cant_be_regenerated"],
         cbr? = Map.get(opts_raw, "cant_be_regenerated", false),
         true <- is_boolean(cbr?) || {:error, {:invalid_destroy_opts, opts_raw}} do
      {:ok, {:destroy, ds, %{cant_be_regenerated?: cbr?}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_destroy_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["regenerate", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:regenerate, ds}}
    end
  end

  def decode_op_ir(["choose_color_and_grant_protection", subj, dur]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dd} <- decode_duration_ir(dur) do
      {:ok, {:choose_color_and_grant_protection, ds, dd}}
    end
  end

  def decode_op_ir(["sacrifice", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:sacrifice, ds}}
    end
  end

  def decode_op_ir(["sacrifice_by", payer_subj, obj_subj]) do
    with {:ok, dp} <- decode_subject_ir(payer_subj),
         {:ok, dobj} <- decode_subject_ir(obj_subj) do
      {:ok, {:sacrifice_by, dp, dobj}}
    end
  end

  def decode_op_ir(["sacrifice_by_controller", obj_subj]) do
    with {:ok, dobj} <- decode_subject_ir(obj_subj) do
      {:ok, {:sacrifice_by_controller, dobj}}
    end
  end

  def decode_op_ir(["move_zone", subj, dest_str, %{} = opts]) when is_binary(dest_str) do
    allowed = ["from", "tapped", "controller", "counters", "effects", "position"]

    with [] <- Map.keys(opts) -- allowed,
         {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dest} <- decode_zone_dest_or_ref(dest_str),
         {:ok, decoded_opts} <- decode_move_zone_opts(opts) do
      {:ok, {:move_zone, ds, dest, decoded_opts}}
    else
      extra when is_list(extra) -> {:error, {:unknown_move_zone_opts, extra}}
      {:error, _} = err -> err
    end
  end

  # CR 707.10 / CR 707.10c: copy the spell that triggered the ability (optionally `count` times).
  def decode_op_ir(["copy_spell", "triggering_object", %{} = opts]) do
    with [] <- Map.keys(opts) -- ["new_targets", "count"],
         nt = Map.get(opts, "new_targets", false),
         true <- is_boolean(nt) || {:error, {:invalid_new_targets_flag, nt}},
         {:ok, count_opt} <-
           (case Map.fetch(opts, "count") do
              :error -> {:ok, nil}
              {:ok, c_raw} -> decode_value_ir(c_raw)
            end) do
      base = %{new_targets?: nt}

      {:ok,
       {:copy_spell, :triggering_object,
        if(count_opt, do: Map.put(base, :count, count_opt), else: base)}}
    else
      extra when is_list(extra) -> {:error, {:unknown_copy_spell_opts, extra}}
      {:error, _} = err -> err
    end
  end

  # CR 603.7a: Create a delayed triggered ability for cast_spell, dies, or
  # step_begins (with tracked_source, tracked_var, or a general step filter).
  def decode_op_ir(["create_delayed_trigger", %{"event" => "cast_spell"} = spec]) do
    with [] <- Map.keys(spec) -- ["event", "filter", "expires", "once", "body"],
         {:ok, raw_filter} <- fetch_required_key(spec, "filter", :missing_delayed_trigger_key),
         {:ok, raw_body} <- fetch_required_key(spec, "body", :missing_delayed_trigger_key),
         {:ok, filter} <- decode_predicate_ref_any(raw_filter),
         {:ok, expires} <- decode_expiry(Map.get(spec, "expires", "never")),
         {:ok, once?} <- decode_once_flag(Map.get(spec, "once", true)),
         {:ok, body} <- decode_slot_ref_only(raw_body, :invalid_delayed_body_ref) do
      {:ok,
       {:create_delayed_trigger,
        %{event: :cast_spell, filter: filter, expires: expires, once?: once?, body: body}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_delayed_trigger_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir([
        "create_delayed_trigger",
        %{"event" => ["step_begins", "end_step"], "tracked_source" => "triggering_move"} = spec
      ]) do
    with [] <-
           Map.keys(spec) --
             ["event", "tracked_source", "tracked_zone", "expires", "once", "body"],
         {:ok, raw_body} <- fetch_required_key(spec, "body", :missing_delayed_trigger_key),
         {:ok, tracked_zone} <-
           (case Map.get(spec, "tracked_zone") do
              nil -> {:ok, nil}
              z_str -> fetch_closed(Tables.zone_atoms(), z_str, :unknown_zone)
            end),
         {:ok, expires} <- decode_expiry(Map.get(spec, "expires", "never")),
         {:ok, once?} <- decode_once_flag(Map.get(spec, "once", true)),
         {:ok, body_eff} <- decode_op_ir(raw_body) do
      base = %{
        event: {:step_begins, :end_step},
        tracked_source: :triggering_move,
        expires: expires,
        once?: once?,
        body: %{targets: [], effect: body_eff}
      }

      {:ok,
       {:create_delayed_trigger,
        if(tracked_zone, do: Map.put(base, :tracked_zone, tracked_zone), else: base)}}
    else
      extra when is_list(extra) -> {:error, {:unknown_delayed_trigger_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["create_delayed_trigger", %{"event" => "dies"} = spec]) do
    allowed = ["event", "tracked_subject", "filter", "expires", "once", "body"]

    with [] <- Map.keys(spec) -- allowed,
         {:ok, raw_body} <- fetch_required_key(spec, "body", :missing_delayed_trigger_key),
         {:ok, tracked_subj} <-
           (case Map.get(spec, "tracked_subject") do
              nil -> {:ok, nil}
              raw -> decode_subject_ir(raw)
            end),
         {:ok, filter} <-
           (case Map.get(spec, "filter") do
              nil -> {:ok, :any}
              raw -> decode_predicate_ref_any(raw)
            end),
         {:ok, expires} <- decode_expiry(Map.get(spec, "expires", "never")),
         {:ok, once?} <- decode_once_flag(Map.get(spec, "once", true)),
         {:ok, body} <- decode_delayed_body_or_op(raw_body) do
      base =
        %{event: :dies, filter: filter, expires: expires, once?: once?, body: body}
        |> maybe_put_non_nil(:tracked_subject, tracked_subj)

      {:ok, {:create_delayed_trigger, base}}
    else
      extra when is_list(extra) -> {:error, {:unknown_delayed_trigger_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir([
        "create_delayed_trigger",
        %{"event" => ["step_begins", step_str]} = spec
      ])
      when step_str in ["upkeep", "end_of_combat", "end_step", "cleanup"] and
             not is_map_key(spec, "tracked_source") and not is_map_key(spec, "tracked_var") do
    allowed = [
      "event",
      "filter",
      "tracked_subject",
      "min_turn_offset",
      "expires",
      "once",
      "body"
    ]

    with [] <- Map.keys(spec) -- allowed,
         {:ok, step} <- fetch_closed(Tables.step_atoms(), step_str, :unknown_step),
         {:ok, raw_body} <- fetch_required_key(spec, "body", :missing_delayed_trigger_key),
         {:ok, step_filter} <- decode_delayed_step_filter(Map.get(spec, "filter", "any")),
         {:ok, tracked_subj} <- decode_optional_subject_ir(Map.get(spec, "tracked_subject")),
         {:ok, min_turn_offset} <-
           decode_optional_min_turn_offset(Map.get(spec, "min_turn_offset")),
         {:ok, expires} <- decode_expiry(Map.get(spec, "expires", "never")),
         {:ok, once?} <- decode_once_flag(Map.get(spec, "once", true)),
         {:ok, body} <- decode_delayed_body_or_op(raw_body) do
      base =
        %{
          event: {:step_begins, step},
          filter: step_filter,
          expires: expires,
          once?: once?,
          body: body
        }
        |> maybe_put_non_nil(:tracked_subject, tracked_subj)
        |> maybe_put_non_nil(:min_turn_offset, min_turn_offset)

      {:ok, {:create_delayed_trigger, base}}
    else
      extra when is_list(extra) -> {:error, {:unknown_delayed_trigger_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["create_delayed_trigger", %{"event" => ["step_begins", "end_step"]} = spec]) do
    with [] <-
           Map.keys(spec) -- ["event", "tracked_var", "tracked_zone", "expires", "once", "body"],
         {:ok, raw_var} <- fetch_required_key(spec, "tracked_var", :missing_delayed_trigger_key),
         {:ok, raw_body} <- fetch_required_key(spec, "body", :missing_delayed_trigger_key),
         {:ok, var} <- fetch_closed(Tables.let_var_atoms(), raw_var, :unknown_let_var),
         {:ok, tracked_zone} <-
           (case Map.get(spec, "tracked_zone") do
              nil -> {:ok, nil}
              z_str -> fetch_closed(Tables.zone_atoms(), z_str, :unknown_zone)
            end),
         {:ok, expires} <- decode_expiry(Map.get(spec, "expires", "never")),
         {:ok, once?} <- decode_once_flag(Map.get(spec, "once", true)),
         {:ok, body_eff} <- decode_op_ir(raw_body) do
      base = %{
        event: {:step_begins, :end_step},
        tracked_var: var,
        expires: expires,
        once?: once?,
        body: %{targets: [], effect: body_eff}
      }

      {:ok,
       {:create_delayed_trigger,
        if(tracked_zone, do: Map.put(base, :tracked_zone, tracked_zone), else: base)}}
    else
      extra when is_list(extra) -> {:error, {:unknown_delayed_trigger_keys, extra}}
      {:error, _} = err -> err
    end
  end

  # CR 106.6a: mana whose spending triggers a delayed ability.
  def decode_op_ir(["add_mana_tracked", mana_spec, mult, %{} = spec]) do
    with [] <- Map.keys(spec) -- ["filter", "body"],
         {:ok, raw_filter} <- fetch_required_key(spec, "filter", :missing_tracked_mana_key),
         {:ok, raw_body} <- fetch_required_key(spec, "body", :missing_tracked_mana_key),
         {:ok, dm} <- decode_mana_spec(mana_spec),
         {:ok, dv} <- decode_value_ir(mult),
         {:ok, filter} <- decode_predicate_ref_any(raw_filter),
         {:ok, body} <- decode_slot_ref_only(raw_body, :invalid_delayed_body_ref) do
      {:ok, {:add_mana_tracked, dm, dv, %{filter: filter, body: body}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_tracked_mana_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["phase_out", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:phase_out, ds}}
  end

  def decode_op_ir(["tap_mana_lands", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:tap_mana_lands, ds}}
  end

  def decode_op_ir(["lose_unspent_mana", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:lose_unspent_mana, ds}}
  end

  def decode_op_ir(["tap", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:tap, ds}}
  end

  def decode_op_ir(["untap", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:untap, ds}}
  end

  def decode_op_ir(["skip_next_untap", subj, mode_str])
      when mode_str in ["controllers_next", "your_next"] do
    mode = if mode_str == "controllers_next", do: :controllers_next, else: :your_next
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:skip_next_untap, ds, mode}}
  end

  def decode_op_ir(["skip_next_untap_mass", subj, "your_next"]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:skip_next_untap_mass, ds, :your_next}}
  end

  def decode_op_ir(["skip_next_untap_mass_player", subj]) when is_binary(subj) do
    with {:ok, ds} <- decode_slot_ref(subj), do: {:ok, {:skip_next_untap_mass_player, ds}}
  end

  def decode_op_ir([
        "choose_and_move",
        player_subj,
        from_zone_str,
        pred_raw,
        dest_str,
        %{} = opts_raw
      ])
      when from_zone_str in ["your_graveyard", "your_hand", "battlefield"] and
             is_binary(dest_str) do
    allowed = ["min", "max", "up_to", "prompt_reason", "exclude_from_var", "tapped"]

    from_zone =
      case from_zone_str do
        "your_graveyard" -> :your_graveyard
        "your_hand" -> :your_hand
        "battlefield" -> :battlefield
      end

    with [] <- Map.keys(opts_raw) -- allowed,
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dpred} <- decode_predicate_ref_any(pred_raw),
         {:ok, dest} <- decode_zone_dest_or_ref(dest_str),
         {:ok, dopts} <- decode_choose_and_move_opts(opts_raw) do
      {:ok, {:choose_and_move, dp, from_zone, dpred, dest, dopts}}
    else
      extra when is_list(extra) -> {:error, {:unknown_choose_and_move_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["look_top_and_pile_split", chooser_raw, opp_raw, count_raw, %{} = opts_raw]) do
    allowed = ["piles", "chosen_dest", "other_dest"]

    with [] <- Map.keys(opts_raw) -- allowed,
         {:ok, dc} <- decode_subject_ir(chooser_raw),
         {:ok, dopp} <- decode_subject_ir(opp_raw),
         {:ok, dcnt} <- decode_value_ir(count_raw),
         true <-
           Map.get(opts_raw, "piles") == ["face_down", "face_up"] ||
             {:error, {:invalid_pile_split_piles, opts_raw}},
         {:ok, cd} <-
           fetch_closed(
             Tables.zone_dest_atoms(),
             Map.get(opts_raw, "chosen_dest"),
             :unknown_zone_dest
           ),
         {:ok, od} <-
           fetch_closed(
             Tables.zone_dest_atoms(),
             Map.get(opts_raw, "other_dest"),
             :unknown_zone_dest
           ) do
      {:ok,
       {:look_top_and_pile_split, dc, dopp, dcnt,
        %{piles: [:face_down, :face_up], chosen_dest: cd, other_dest: od}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_pile_split_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["reveal_until_and_move", player_subj, pred_raw, "graveyard"]) do
    with {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dpred} <- decode_predicate_ir(pred_raw) do
      {:ok, {:reveal_until_and_move, dp, dpred, :graveyard}}
    end
  end

  def decode_op_ir(["reveal_until_and_move", player_subj, pred_raw, %{} = opts_raw]) do
    allowed = ["match_dest", "rest_dest"]

    with [] <- Map.keys(opts_raw) -- allowed,
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dpred} <- decode_predicate_ir(pred_raw),
         {:ok, md} <-
           fetch_closed(
             Tables.zone_dest_atoms(),
             Map.get(opts_raw, "match_dest"),
             :unknown_zone_dest
           ),
         {:ok, rd} <-
           (case Map.get(opts_raw, "rest_dest") do
              "bottom_random" -> {:ok, :bottom_random}
              "graveyard" -> {:ok, :graveyard}
              other -> {:error, {:unknown_rest_destination, other}}
            end) do
      {:ok, {:reveal_until_and_move, dp, dpred, %{match_dest: md, rest_dest: rd}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_reveal_until_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["choose_and_sacrifice", player_subj, pred_raw, count_raw]) do
    with {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dpred} <- decode_predicate_ir(pred_raw),
         {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, {:choose_and_sacrifice, dp, dpred, dc}}
    end
  end

  def decode_op_ir(["choose_keep_per_type_and_sacrifice", subj, types]) when is_list(types) do
    with {:ok, player} <- decode_subject_ir(subj) do
      Enum.reduce_while(
        types,
        {:ok, {:choose_keep_per_type_and_sacrifice, player, []}},
        &append_keep_type/2
      )
    end
  end

  def decode_op_ir(["choose_keep_per_type_and_sacrifice", player_subj]) do
    with {:ok, dp} <- decode_subject_ir(player_subj) do
      {:ok, {:choose_keep_per_type_and_sacrifice, dp}}
    end
  end

  def decode_op_ir(["exile_until", obj_subj, ["leaves_battlefield", "self"]]) do
    with {:ok, dobj} <- decode_subject_ir(obj_subj) do
      {:ok, {:exile_until, dobj, {:leaves_battlefield, :self}}}
    end
  end

  def decode_op_ir(["win_game", player_subj]) do
    with {:ok, dp} <- decode_subject_ir(player_subj), do: {:ok, {:win_game, dp}}
  end

  def decode_op_ir(["lose_game", player_subj]) do
    with {:ok, dp} <- decode_subject_ir(player_subj), do: {:ok, {:lose_game, dp}}
  end

  def decode_op_ir(["grant_play_permission", player_subj, target_subj, %{} = opts_raw]) do
    allowed = ["from", "allow_lands", "as_adventure", "duration", "choose"]

    with [] <- Map.keys(opts_raw) -- allowed,
         {:ok, raw_from} <-
           fetch_required_key(opts_raw, "from", :missing_grant_play_permission_key),
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dt} <- decode_subject_ir(target_subj),
         {:ok, from} <- fetch_closed(Tables.zone_atoms(), raw_from, :unknown_zone),
         {:ok, dur} <- decode_duration_ir(Map.get(opts_raw, "duration", "until_end_of_turn")),
         allow_lands? = Map.get(opts_raw, "allow_lands", false),
         as_adventure? = Map.get(opts_raw, "as_adventure", false),
         choose = Map.get(opts_raw, "choose"),
         true <-
           (is_boolean(allow_lands?) and is_boolean(as_adventure?)) ||
             {:error, {:invalid_grant_play_permission_opts, opts_raw}},
         true <-
           (is_nil(choose) or (is_integer(choose) and choose > 0)) ||
             {:error, {:invalid_grant_play_permission_choose, choose}} do
      base = %{from: from, allow_lands?: allow_lands?, duration: dur}
      base = if as_adventure?, do: Map.put(base, :as_adventure?, true), else: base
      base = if is_nil(choose), do: base, else: Map.put(base, :choose, choose)
      {:ok, {:grant_play_permission, dp, dt, base}}
    else
      extra when is_list(extra) -> {:error, {:unknown_grant_play_permission_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["exile_top", player_subj, "all"]) do
    with {:ok, dp} <- decode_subject_ir(player_subj), do: {:ok, {:exile_top, dp, :all}}
  end

  def decode_op_ir(["exile_top", player_subj, count_raw]) do
    with {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, {:exile_top, dp, dc}}
    end
  end

  def decode_op_ir(["exile_and_suspend", subj, count_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, {:exile_and_suspend, ds, dc}}
    end
  end

  def decode_op_ir(["counter_and_suspend", subj, count_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, {:counter_and_suspend, ds, dc}}
    end
  end

  def decode_op_ir(["living_swap", type_raw]) do
    with {:ok, dt} <- decode_card_type_ref(type_raw) do
      {:ok, {:living_swap, dt}}
    end
  end

  def decode_op_ir(["manifest", player_subj, source_raw]) do
    decode_op_ir(["manifest", player_subj, source_raw, %{}])
  end

  def decode_op_ir(["manifest", player_subj, source_raw, %{} = opts_raw]) do
    with [] <- Map.keys(opts_raw) -- ["then_put_counters"],
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dsrc} <- decode_manifest_source_ir(source_raw),
         {:ok, dopts} <- decode_manifest_opts_ir(opts_raw) do
      {:ok, {:manifest, dp, dsrc, dopts}}
    else
      extra when is_list(extra) -> {:error, {:unknown_manifest_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["manifest_dread", player_subj]) do
    decode_op_ir(["manifest_dread", player_subj, %{}])
  end

  def decode_op_ir(["manifest_dread", player_subj, %{} = opts_raw]) do
    with [] <- Map.keys(opts_raw) -- ["attach_self"],
         {:ok, dp} <- decode_subject_ir(player_subj),
         attach? = Map.get(opts_raw, "attach_self", false),
         true <- is_boolean(attach?) || {:error, {:invalid_manifest_dread_opts, opts_raw}} do
      dopts = if attach?, do: %{attach_self?: true}, else: %{}
      {:ok, {:manifest_dread, dp, dopts}}
    else
      extra when is_list(extra) -> {:error, {:unknown_manifest_dread_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["cloak", player_subj, source_raw]) do
    with {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dsrc} <- decode_manifest_source_ir(source_raw) do
      {:ok, {:cloak, dp, dsrc}}
    end
  end

  def decode_op_ir(["cast_from_objects", player_subj, obj_subj, opts_raw])
      when is_map(opts_raw) do
    allowed = [
      "without_paying",
      "any_number",
      "from_zone",
      "max_casts",
      "spell_filter",
      "max_mana_value"
    ]

    with [] <- Map.keys(opts_raw) -- allowed,
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dobj} <- decode_subject_ir(obj_subj),
         {:ok, opts} <- decode_cast_from_objects_opts(opts_raw) do
      {:ok, {:cast_from_objects, dp, dobj, opts}}
    else
      extra when is_list(extra) -> {:error, {:unknown_cast_from_objects_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["reveal_hand", player_subj]) do
    with {:ok, dp} <- decode_subject_ir(player_subj) do
      {:ok, {:reveal_hand, dp}}
    end
  end

  def decode_op_ir(["choose_exile_from_hand_and_plot", player_subj, filter_raw, opts_raw])
      when is_map(opts_raw) do
    with [] <- Map.keys(opts_raw) -- ["up_to"],
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dpred} <- decode_predicate_ref_any(filter_raw),
         {:ok, up_to} <- decode_pos_int_or_ref(Map.get(opts_raw, "up_to", 1)) do
      {:ok, {:choose_exile_from_hand_and_plot, dp, dpred, %{up_to: up_to}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_choose_exile_and_plot_opts, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["counter_unless_pays", player_subj, cost_raw, stack_subj]) do
    with {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dcost} <- decode_cost_list_ir(cost_raw),
         {:ok, dstack} <- decode_subject_ir(stack_subj) do
      {:ok, {:counter_unless_pays, dp, dcost, dstack}}
    end
  end

  def decode_op_ir(["may_pay_cost", player_subj, cost_raw, ["reflexive_trigger", body_ref]]) do
    with {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dcost} <- decode_cost_list_ir(cost_raw),
         {:ok, dbody} <- decode_slot_ref_only(body_ref, :invalid_reflexive_body_ref) do
      {:ok, {:may_pay_cost, dp, dcost, {:reflexive_trigger, dbody}}}
    end
  end

  def decode_op_ir([
        "may_pay_cost",
        player_subj,
        cost_raw,
        %{"if_paid" => paid_raw, "if_not_paid" => np_raw} = branch_raw
      ]) do
    allowed = ["if_paid", "if_not_paid", "bind_players", "bind_x"]

    with [] <- Map.keys(branch_raw) -- allowed,
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, dcost} <- decode_cost_list_ir(cost_raw),
         {:ok, dpaid} <- if(is_nil(paid_raw), do: {:ok, nil}, else: decode_op_ir(paid_raw)),
         {:ok, dnp} <- if(is_nil(np_raw), do: {:ok, nil}, else: decode_op_ir(np_raw)),
         bp = Map.get(branch_raw, "bind_players"),
         true <- (is_nil(bp) or is_boolean(bp)) || {:error, {:invalid_bind_players_flag, bp}} do
      branch = %{if_paid: dpaid, if_not_paid: dnp}
      branch = if is_nil(bp), do: branch, else: Map.put(branch, :bind_players?, bp)
      {:ok, {:may_pay_cost, dp, dcost, maybe_put_non_nil(branch, :bind_x?, branch_raw["bind_x"])}}
    else
      extra when is_list(extra) -> {:error, {:unknown_may_pay_cost_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir([
        "unless_player_acts",
        player_subj,
        %{"option" => "lose_life", "kind" => "lose_life", "amount" => amt_raw} = def_raw,
        alts_raw
      ])
      when is_list(alts_raw) and alts_raw != [] do
    with [] <- Map.keys(def_raw) -- ["option", "kind", "amount"],
         {:ok, dp} <- decode_subject_ir(player_subj),
         {:ok, damt} <- decode_value_ir(amt_raw),
         {:ok, dalts} <- decode_unless_alts_ir(alts_raw) do
      {:ok,
       {:unless_player_acts, dp, %{option: :lose_life, kind: :lose_life, amount: damt}, dalts}}
    else
      extra when is_list(extra) -> {:error, {:invalid_unless_default_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(["queue_reflexive_trigger", body_ref]) do
    with {:ok, dbody} <- decode_slot_ref_only(body_ref, :invalid_reflexive_body_ref) do
      {:ok, {:queue_reflexive_trigger, dbody}}
    end
  end

  def decode_op_ir(["retarget", obj_subj, "change_all"]) do
    with {:ok, dobj} <- decode_subject_ir(obj_subj), do: {:ok, {:retarget, dobj, :change_all}}
  end

  def decode_op_ir(["double_power", obj_subj, dur_raw]) do
    with {:ok, dobj} <- decode_subject_ir(obj_subj),
         {:ok, dur} <- decode_duration_ir(dur_raw) do
      {:ok, {:double_power, dobj, dur}}
    end
  end

  def decode_op_ir(["add_extra_phase", "combat", "after_current"]) do
    {:ok, {:add_extra_phase, :combat, :after_current}}
  end

  def decode_op_ir(["let", var_str, prod_raw, body_raw]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, dprod} <- decode_op_ir(prod_raw),
         {:ok, dbody} <- decode_op_ir(body_raw) do
      {:ok, {:let, var, dprod, dbody}}
    end
  end

  def decode_op_ir(["let_objects", var_str, subj_raw, body_raw]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, dsubj} <- decode_subject_ir(subj_raw),
         {:ok, dbody} <- decode_op_ir(body_raw) do
      {:ok, {:let_objects, var, dsubj, dbody}}
    end
  end

  def decode_op_ir(["let_int", var_str, val_raw, body_raw]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, dval} <- decode_value_ir(val_raw),
         {:ok, dbody} <- decode_op_ir(body_raw) do
      {:ok, {:let_int, var, dval, dbody}}
    end
  end

  def decode_op_ir("end_turn"), do: {:ok, :end_turn}

  def decode_op_ir([op, chooser_raw, victim_raw, pred_raw])
      when op in ["reveal_hand_and_choose_discard", "reveal_hand_and_choose_exile"] do
    with {:ok, dchooser} <- decode_subject_ir(chooser_raw),
         {:ok, dvictim} <- decode_subject_ir(victim_raw),
         {:ok, dpred} <- decode_predicate_ref_any(pred_raw) do
      tag =
        if op == "reveal_hand_and_choose_exile",
          do: :reveal_hand_and_choose_exile,
          else: :reveal_hand_and_choose_discard

      {:ok, {tag, dchooser, dvictim, dpred}}
    end
  end

  def decode_op_ir(["shuffle_zone_into_library", subj_raw, "your_hand"]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         do: {:ok, {:shuffle_zone_into_library, ds, :your_hand}}
  end

  def decode_op_ir(["shuffle_zone_into_library", subj_raw, "your_graveyard"]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw) do
      {:ok, {:shuffle_zone_into_library, ds, :your_graveyard}}
    end
  end

  def decode_op_ir(["choose_and_untap", subj_raw, pred_raw, ["up_to", n_raw]]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, dpred} <- decode_predicate_ref_any(pred_raw),
         {:ok, dn} <- decode_value_ir(n_raw) do
      {:ok, {:choose_and_untap, ds, dpred, {:up_to, dn}}}
    end
  end

  def decode_op_ir(["counter_stack_object", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:counter_stack_object, ds}}
    end
  end

  def decode_op_ir(["attach_self", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:attach_self, ds}}
    end
  end

  def decode_op_ir(["attach", src_subj, target_subj]) do
    with {:ok, ds} <- decode_subject_ir(src_subj),
         {:ok, dt} <- decode_subject_ir(target_subj) do
      {:ok, {:attach, ds, dt}}
    end
  end

  def decode_op_ir(["fight", subj_a, subj_b]) do
    with {:ok, da} <- decode_subject_ir(subj_a),
         {:ok, db} <- decode_subject_ir(subj_b) do
      {:ok, {:fight, da, db}}
    end
  end

  def decode_op_ir(["create_emblem", subj, inner_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, di} <- decode_slot_ref_only(inner_raw, :invalid_emblem_ability_ref) do
      {:ok, {:create_emblem, ds, di}}
    end
  end

  def decode_op_ir(["look_top_and_pick", subj, count_raw, filter_raw, opts_raw])
      when is_map(opts_raw) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, dc} <- decode_value_ir(count_raw),
         {:ok, df} <- decode_predicate_ref_any(filter_raw),
         {:ok, dopts} <- decode_look_pick_opts(opts_raw) do
      {:ok, {:look_top_and_pick, ds, dc, df, dopts}}
    end
  end

  def decode_op_ir([
        "register_effect",
        "continuous",
        %{"duration" => dur_raw, "filter" => ["player", who_str], "modifications" => mods_raw} =
          raw
      ])
      when who_str in ["you", "opponents", "all"] and map_size(raw) == 3 do
    with {:ok, dur} <- decode_duration_ir(dur_raw),
         {:ok, dmods} <- decode_modifications_ir(mods_raw) do
      who =
        case who_str do
          "you" -> :you
          "opponents" -> :opponents
          "all" -> :all
        end

      {:ok,
       {:register_effect, :continuous,
        %{duration: dur, filter: {:player, who}, modifications: dmods}}}
    end
  end

  def decode_op_ir([
        "register_effect",
        "continuous",
        %{"duration" => dur_raw, "target" => subj_raw, "modifications" => mods_raw} = raw
      ])
      when map_size(raw) == 3 do
    with {:ok, dur} <- decode_duration_ir(dur_raw),
         {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, dmods} <- decode_modifications_ir(mods_raw) do
      {:ok, {:register_effect, :continuous, %{duration: dur, target: ds, modifications: dmods}}}
    end
  end

  def decode_op_ir([
        "register_effect",
        "continuous",
        %{
          "duration" => dur_raw,
          "unclaimed_next_spell_filter" => pred_raw,
          "modifications" => mods_raw
        } = raw
      ])
      when map_size(raw) == 3 do
    with {:ok, dur} <- decode_duration_ir(dur_raw),
         {:ok, pred} <- decode_predicate_ref_any(pred_raw),
         {:ok, dmods} <- decode_modifications_ir(mods_raw) do
      {:ok,
       {:register_effect, :continuous,
        %{duration: dur, unclaimed_next_spell_filter: pred, modifications: dmods}}}
    end
  end

  def decode_op_ir(["cascade", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw) do
      {:ok, {:cascade, ds}}
    end
  end

  # CR 614.1 / CR 615.1: Floating replacement or prevention effect scoped to
  # affected objects or globally.
  def decode_op_ir([
        "register_effect",
        "replacement",
        %{
          "duration" => dur_raw,
          "affected" => subj_raw,
          "pattern" => pat_raw,
          "modification" => mod_raw
        } =
          raw
      ]) do
    kind_str = Map.get(raw, "kind", "replacement")

    with :ok <-
           check_allowed_keys(
             raw,
             ["duration", "affected", "pattern", "modification", "kind"],
             :unknown_replacement_effect_keys
           ),
         true <- kind_str in ["replacement", "prevention"] || {:error, {:invalid_kind, kind_str}},
         {:ok, dur} <- decode_duration_ir(dur_raw),
         {:ok, ds} <- decode_replacement_scope(subj_raw),
         {:ok, pattern} <- decode_replacement_pattern(pat_raw),
         {:ok, modification} <- decode_replacement_modification(mod_raw) do
      kind = if kind_str == "prevention", do: :prevention, else: :replacement

      {:ok,
       {:register_effect, :replacement,
        %{duration: dur, affected: ds, kind: kind, pattern: pattern, modification: modification}}}
    end
  end

  # CR 615.7 / CR 615.11: finite prevention shield(s) for recipients (`to`) or sources (`from`).
  def decode_op_ir(["register_effect", "prevention", %{} = raw]) do
    allowed = ["duration", "combat", "amount", "to", "from"]

    with :ok <- check_allowed_keys(raw, allowed, :unknown_prevention_effect_keys),
         {:ok, dur_raw} <- fetch_required_key(raw, "duration", :missing_prevention_effect_key),
         {:ok, amt_raw} <- fetch_required_key(raw, "amount", :missing_prevention_effect_key),
         {:ok, dur} <- decode_duration_ir(dur_raw),
         {:ok, combat} <- decode_combat_flag_or_ref(Map.get(raw, "combat", "any")),
         {:ok, amt} <- decode_value_ir(amt_raw),
         {:ok, party_key, party_subj} <- decode_prevention_party(raw) do
      {:ok,
       {:register_effect, :prevention,
        %{duration: dur, combat: combat, amount: amt} |> Map.put(party_key, party_subj)}}
    end
  end

  def decode_op_ir(["if", cond_raw, then_raw, else_raw]) do
    with {:ok, dc} <- decode_cond_ir(cond_raw),
         {:ok, dt} <- decode_op_ir(then_raw),
         {:ok, de} <- if(is_nil(else_raw), do: {:ok, nil}, else: decode_op_ir(else_raw)) do
      {:ok, {:if, dc, dt, de}}
    end
  end

  def decode_op_ir(["may", subj, inner]) do
    with {:ok, ds} <- decode_subject_ir(subj),
         {:ok, di} <- decode_op_ir(inner) do
      {:ok, {:may, ds, di}}
    end
  end

  def decode_op_ir(["seq", ops]) when is_list(ops) do
    Enum.reduce_while(ops, {:ok, []}, fn op, {:ok, acc} ->
      case decode_op_ir(op) do
        {:ok, dop} -> {:cont, {:ok, acc ++ [dop]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, dops} -> {:ok, {:seq, dops}}
      {:error, _} = err -> err
    end
  end

  def decode_op_ir(other), do: {:error, {:invalid_op_ir, other}}

  # --- Ability definition decoding ---

  @doc """
  Decodes a YAML ability map (from `abilities.yaml` or inline granted, token,
  or station-striation abilities) into canonical ability IR.

  Supports self-replacement and static replacement/prevention abilities,
  cost-modifying and alternative-cast keyword abilities (kicker, flashback,
  bestow, buyback, dash, morph/megamorph, disguise, madness, suspend, foretell,
  plot, conditional flash, cost reduction, additional/alternative cost, cast
  permission/restriction), parameterized keyword abilities, static abilities
  and static groups, enchant, activated abilities, triggered abilities,
  opening-hand actions, deck rules, and station striations.
  """
  def decode_ability_ir(
        %{
          "kind" => "replacement",
          "event" => ev_str,
          "applies_to" => app_str,
          "replace_with" => rw_raw
        } = raw
      ) do
    raw_cond = Map.get(raw, "condition")

    with :ok <-
           check_allowed_keys(
             raw,
             ["kind", "event", "applies_to", "replace_with", "condition"],
             :unknown_ability_ir_keys
           ),
         {:ok, ev} <-
           fetch_closed(Tables.replacement_event_atoms(), ev_str, :unknown_replacement_event),
         {:ok, app} <-
           fetch_closed(
             Tables.replacement_applies_atoms(),
             app_str,
             :unknown_replacement_applies_to
           ),
         {:ok, rw} <- decode_replacement_transform(rw_raw),
         {:ok, condition} <- decode_optional_cond_ir(raw_cond) do
      base = %{kind: :replacement, event: ev, applies_to: app, replace_with: rw}
      {:ok, if(is_nil(condition), do: base, else: Map.put(base, :condition, condition))}
    end
  end

  # CR 614.1 / CR 615.1: Static replacement or prevention ability pairing an
  # event pattern with a modification.
  def decode_ability_ir(
        %{"kind" => kind_str, "pattern" => raw_pattern, "modification" => raw_mod} = raw
      )
      when kind_str in ["replacement", "prevention"] do
    raw_zones = Map.get(raw, "source_zones", ["battlefield"])

    with :ok <-
           check_allowed_keys(
             raw,
             ["kind", "pattern", "modification", "source_zones"],
             :unknown_ability_ir_keys
           ),
         {:ok, pattern} <- decode_replacement_pattern(raw_pattern),
         {:ok, modification} <- decode_replacement_modification(raw_mod),
         {:ok, zones} <- decode_zone_list(raw_zones) do
      kind = if kind_str == "prevention", do: :prevention, else: :replacement
      {:ok, %{kind: kind, pattern: pattern, modification: modification, source_zones: zones}}
    end
  end

  def decode_ability_ir(%{"kind" => "kicker", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost_ref} <- decode_cost_ref(raw_cost) do
      {:ok, %{kind: :kicker, cost: cost_ref}}
    end
  end

  def decode_ability_ir(%{"kind" => "flashback", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      {:ok, %{kind: :flashback, cost: cost}}
    end
  end

  def decode_ability_ir(%{"kind" => "bestow", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      {:ok, %{kind: :bestow, cost: cost}}
    end
  end

  def decode_ability_ir(%{"kind" => "buyback", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      {:ok, %{kind: :buyback, cost: cost}}
    end
  end

  def decode_ability_ir(%{"kind" => "dash", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost_ref} <- decode_cost_ref(raw_cost) do
      {:ok, %{kind: :dash, cost: cost_ref}}
    end
  end

  def decode_ability_ir(%{"kind" => "morph", "cost" => raw_cost} = raw) do
    megamorph? = Map.get(raw, "megamorph", false)

    with :ok <- check_allowed_keys(raw, ["kind", "cost", "megamorph"], :unknown_ability_ir_keys),
         true <- is_boolean(megamorph?) || {:error, {:invalid_megamorph_flag, megamorph?}},
         {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      base = %{kind: :morph, cost: cost}
      {:ok, if(megamorph?, do: Map.put(base, :megamorph?, true), else: base)}
    end
  end

  def decode_ability_ir(%{"kind" => "disguise", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      {:ok, %{kind: :disguise, cost: cost}}
    end
  end

  def decode_ability_ir(%{"kind" => "madness", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      {:ok, %{kind: :madness, cost: cost}}
    end
  end

  def decode_ability_ir(%{"kind" => "suspend", "count" => raw_count, "cost" => raw_cost} = raw)
      when map_size(raw) == 3 do
    with {:ok, count} <-
           if(raw_count == "x_nonzero",
             do: {:ok, :x_nonzero},
             else: decode_pos_int_or_ref(raw_count)
           ),
         {:ok, cost_ref} <- decode_cost_ref(raw_cost) do
      {:ok, %{kind: :suspend, count: count, cost: cost_ref}}
    end
  end

  def decode_ability_ir(%{"kind" => "foretell", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost_ref} <- decode_cost_ref(raw_cost) do
      {:ok, %{kind: :foretell, cost: cost_ref}}
    end
  end

  def decode_ability_ir(%{"kind" => "plot", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost_ref} <- decode_cost_ref(raw_cost) do
      {:ok, %{kind: :plot, cost: cost_ref}}
    end
  end

  def decode_ability_ir(%{"kind" => "conditional_flash_cost", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost_ref} <- decode_cost_ref(raw_cost) do
      {:ok, %{kind: :conditional_flash_cost, cost: cost_ref}}
    end
  end

  def decode_ability_ir(
        %{"kind" => "cast_restriction", "condition" => "attacked_this_step"} = raw
      )
      when map_size(raw) == 2 do
    {:ok, %{kind: :cast_restriction, condition: :attacked_this_step}}
  end

  def decode_ability_ir(%{"kind" => "conditional_flash_sacrifice"} = raw)
      when map_size(raw) == 1 do
    {:ok, %{kind: :conditional_flash_sacrifice}}
  end

  def decode_ability_ir(%{"kind" => "cost_reduction"} = raw) do
    raw_mana = Map.get(raw, "mana")
    raw_amount = Map.get(raw, "amount")
    raw_cond = Map.get(raw, "condition")
    affinity? = Map.get(raw, "affinity", false)

    with :ok <-
           check_allowed_keys(
             raw,
             ["kind", "mana", "amount", "condition", "affinity"],
             :unknown_ability_ir_keys
           ),
         true <- is_boolean(affinity?) || {:error, {:invalid_affinity_flag, affinity?}},
         {:ok, condition} <- decode_optional_cond_ir(raw_cond),
         {:ok, base} <- decode_cost_reduction_base(raw_mana, raw_amount, raw) do
      {:ok,
       base
       |> maybe_put_true(:affinity?, affinity?)
       |> maybe_put_non_nil(:condition, condition)}
    end
  end

  def decode_ability_ir(%{"kind" => "additional_cost", "cost_from" => raw_ref} = raw)
      when map_size(raw) == 2 do
    with {:ok, ref} <- decode_slot_ref_only(raw_ref, :invalid_additional_cost_ref) do
      {:ok, %{kind: :additional_cost, cost: {:extract_additional_cost, ref}}}
    end
  end

  def decode_ability_ir(%{"kind" => "additional_cost", "cost" => raw_cost} = raw)
      when map_size(raw) == 2 do
    with {:ok, cost} <- decode_cost_list_ir(raw_cost) do
      {:ok, %{kind: :additional_cost, cost: cost}}
    end
  end

  def decode_ability_ir(%{"kind" => "additional_cost", "choice" => raw_choices} = raw)
      when is_list(raw_choices) and length(raw_choices) >= 2 and map_size(raw) == 2 do
    Enum.reduce_while(raw_choices, {:ok, []}, fn entry, {:ok, acc} ->
      case decode_additional_cost_choice_entry(entry) do
        {:ok, dec} -> {:cont, {:ok, acc ++ [dec]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, %{kind: :additional_cost, choice: entries}}
      {:error, _} = err -> err
    end
  end

  def decode_ability_ir(%{"kind" => "alternative_cost", "cost" => raw_cost} = raw) do
    raw_cond = Map.get(raw, "condition")

    with :ok <-
           check_allowed_keys(raw, ["kind", "cost", "condition"], :unknown_ability_ir_keys),
         {:ok, cost} <- decode_cost_list_ir(raw_cost),
         {:ok, condition} <- decode_optional_cond_ir(raw_cond) do
      base = %{kind: :alternative_cost, cost: cost}
      {:ok, if(is_nil(condition), do: base, else: Map.put(base, :condition, condition))}
    end
  end

  def decode_ability_ir(%{"kind" => "cast_permission", "from" => from_str} = raw)
      when is_binary(from_str) do
    raw_cost = Map.get(raw, "additional_cost", [])
    raw_cond = Map.get(raw, "condition")

    with :ok <-
           check_allowed_keys(
             raw,
             ["kind", "from", "additional_cost", "condition"],
             :unknown_ability_ir_keys
           ),
         {:ok, from} <- fetch_closed(Tables.zone_atoms(), from_str, :unknown_zone),
         {:ok, add_cost} <- if(raw_cost == [], do: {:ok, []}, else: decode_cost_list_ir(raw_cost)),
         {:ok, condition} <- decode_optional_cond_ir(raw_cond) do
      base = %{kind: :cast_permission, from: from, additional_cost: add_cost}
      {:ok, if(is_nil(condition), do: base, else: Map.put(base, :condition, condition))}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["afterlife", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:afterlife, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["dredge", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:dredge, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["mobilize", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:mobilize, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["fabricate", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:fabricate, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["renown", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:renown, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["modular", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:modular, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["graft", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:graft, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["devour", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:devour, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [[name, raw_cost]]} = raw)
      when map_size(raw) == 2 and name in ["squad", "offspring"] do
    with {:ok, cost} <- decode_cost_ref(raw_cost) do
      keyword = if name == "squad", do: :squad, else: :offspring
      {:ok, %{kind: :keyword, keywords: [{keyword, cost}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["casualty", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:casualty, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["rampage", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:rampage, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["fading", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:fading, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["vanishing", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:vanishing, n}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "keyword", "keywords" => [["crew", n_raw]]} = raw)
      when map_size(raw) == 2 do
    with {:ok, dn} <- decode_value_ir(n_raw) do
      {:ok, %{kind: :keyword, keywords: [{:crew, dn}]}}
    end
  end

  def decode_ability_ir(%{"kind" => "static_group", "statics" => raw_statics} = raw)
      when is_list(raw_statics) and raw_statics != [] and map_size(raw) == 2 do
    Enum.reduce_while(raw_statics, {:ok, []}, fn raw_s, {:ok, acc} ->
      case decode_ability_ir(raw_s) do
        {:ok, %{kind: :static} = s} -> {:cont, {:ok, acc ++ [s]}}
        {:error, _} = err -> {:halt, err}
        other -> {:halt, {:error, {:invalid_static_group_member, other}}}
      end
    end)
    |> case do
      {:ok, statics} -> {:ok, %{kind: :static_group, statics: statics}}
      {:error, _} = err -> err
    end
  end

  def decode_ability_ir(%{"kind" => "enchant", "filter" => raw_filter} = raw)
      when map_size(raw) == 2 do
    with {:ok, filter} <- decode_predicate_ir(raw_filter) do
      {:ok, %{kind: :enchant, filter: filter}}
    end
  end

  def decode_ability_ir(
        %{"kind" => "static", "filter" => ["player", who_str], "modifications" => raw_mods} = raw
      )
      when who_str in ["you", "opponents", "all"] do
    raw_zones = Map.get(raw, "source_zones", ["battlefield"])
    raw_cond = Map.get(raw, "condition")

    with :ok <-
           check_allowed_keys(
             raw,
             ["kind", "filter", "modifications", "source_zones", "condition"],
             :unknown_ability_ir_keys
           ),
         {:ok, mods} <- decode_modifications_ir(raw_mods),
         {:ok, zones} <- decode_zone_list(raw_zones),
         {:ok, condition} <- decode_optional_cond_ir(raw_cond) do
      who =
        case who_str do
          "you" -> :you
          "opponents" -> :opponents
          "all" -> :all
        end

      base = %{
        kind: :static,
        filter: {:player, who},
        modifications: mods,
        source_zones: zones
      }

      {:ok, if(is_nil(condition), do: base, else: Map.put(base, :condition, condition))}
    end
  end

  def decode_ability_ir(
        %{"kind" => "static", "filter" => raw_filter, "modifications" => raw_mods} = raw
      ) do
    raw_zones = Map.get(raw, "source_zones", ["battlefield"])
    raw_cond = Map.get(raw, "condition")

    with :ok <-
           check_allowed_keys(
             raw,
             ["kind", "filter", "modifications", "source_zones", "condition"],
             :unknown_ability_ir_keys
           ),
         {:ok, filter} <- decode_predicate_ir(raw_filter),
         {:ok, mods} <- decode_modifications_ir(raw_mods),
         {:ok, zones} <- decode_zone_list(raw_zones),
         {:ok, condition} <- decode_optional_cond_ir(raw_cond) do
      base = %{kind: :static, filter: filter, modifications: mods, source_zones: zones}
      {:ok, if(is_nil(condition), do: base, else: Map.put(base, :condition, condition))}
    end
  end

  def decode_ability_ir(
        %{"kind" => "activated", "cost" => raw_cost, "effect" => raw_effect} = raw
      ) do
    raw_zones = Map.get(raw, "source_zones", ["battlefield"])
    raw_targets = Map.get(raw, "targets", [])
    raw_timing = Map.get(raw, "timing")
    equip? = Map.get(raw, "equip", false)
    cycling? = Map.get(raw, "cycling", false)
    unearth? = Map.get(raw, "unearth", false)
    encore? = Map.get(raw, "encore", false)
    ninjutsu? = Map.get(raw, "ninjutsu", false)
    station? = Map.get(raw, "station", false)

    with :ok <-
           check_allowed_keys(
             raw,
             [
               "kind",
               "cost",
               "effect",
               "source_zones",
               "targets",
               "timing",
               "equip",
               "cycling",
               "unearth",
               "encore",
               "ninjutsu",
               "station",
               "activation_condition",
               "max_per_turn"
             ],
             :unknown_ability_ir_keys
           ),
         {:ok, cost} <- decode_cost_list_ir(raw_cost),
         {:ok, targets} <- decode_ability_targets(raw_targets),
         {:ok, effect} <- decode_op_ir(raw_effect),
         {:ok, zones} <- decode_zone_list(raw_zones),
         {:ok, timing} <- decode_optional_timing(raw_timing),
         {:ok, act_cond} <- decode_optional_cond_ir(Map.get(raw, "activation_condition")),
         {:ok, max_pt} <- decode_optional_pos_int_or_ref(Map.get(raw, "max_per_turn")),
         true <- is_boolean(equip?) || {:error, {:invalid_equip_flag, equip?}},
         true <- is_boolean(cycling?) || {:error, {:invalid_cycling_flag, cycling?}},
         true <- is_boolean(unearth?) || {:error, {:invalid_unearth_flag, unearth?}},
         true <- is_boolean(encore?) || {:error, {:invalid_encore_flag, encore?}},
         true <- is_boolean(ninjutsu?) || {:error, {:invalid_ninjutsu_flag, ninjutsu?}},
         true <- is_boolean(station?) || {:error, {:invalid_station_flag, station?}} do
      base =
        %{
          kind: :activated,
          cost: cost,
          targets: targets,
          effect: effect,
          source_zones: zones
        }
        |> maybe_put_non_nil(:timing, timing)
        |> maybe_put_true(:equip?, equip?)
        |> maybe_put_true(:cycling?, cycling?)
        |> maybe_put_true(:unearth?, unearth?)
        |> maybe_put_true(:encore?, encore?)
        |> maybe_put_true(:ninjutsu?, ninjutsu?)
        |> maybe_put_true(:station?, station?)
        |> maybe_put_non_nil(:activation_condition, act_cond)
        |> maybe_put_non_nil(:max_per_turn, max_pt)

      {:ok, base}
    end
  end

  def decode_ability_ir(
        %{
          "kind" => "triggered",
          "event" => raw_ev,
          "filter" => raw_filter,
          "effect" => raw_effect
        } = raw
      ) do
    with :ok <-
           check_allowed_keys(
             raw,
             [
               "kind",
               "event",
               "filter",
               "effect",
               "targets",
               "source_zones",
               "condition",
               "trigger_condition",
               "source_controller",
               "max_triggers_per_turn",
               "caster",
               "during",
               "counter_kind",
               "by_you",
               "first_time_each_turn",
               "other_card",
               "echo",
               "cumulative_upkeep"
             ],
             :unknown_ability_ir_keys
           ),
         {:ok, ev} <- decode_trigger_event(raw_ev),
         {:ok, filter} <- decode_trigger_filter(raw_filter),
         {:ok, targets} <- decode_ability_targets(Map.get(raw, "targets", [])),
         {:ok, effect} <- decode_op_ir(raw_effect),
         {:ok, condition} <- decode_optional_cond_ir(Map.get(raw, "condition")),
         {:ok, zones} <- decode_zone_list(Map.get(raw, "source_zones", ["battlefield"])),
         {:ok, max_tpt} <- decode_optional_pos_int_or_ref(Map.get(raw, "max_triggers_per_turn")),
         {:ok, extras} <- decode_triggered_envelope_extras(raw) do
      base =
        %{
          kind: :triggered,
          event: ev,
          filter: filter,
          condition: condition,
          targets: targets,
          effect: effect,
          source_zones: zones
        }
        |> maybe_put_non_nil(:max_triggers_per_turn, max_tpt)

      {:ok, Map.merge(base, extras)}
    end
  end

  def decode_ability_ir(%{"kind" => "opening_hand", "action" => "begin_on_battlefield"} = raw)
      when map_size(raw) == 2 do
    {:ok, %{kind: :opening_hand, action: :begin_on_battlefield}}
  end

  # CR 100.2a: Templates must remain card-name-free, so a :deck_rule card name
  # is always bound via a $slot reference (`decode_slot_ref_only/2`) rather than
  # hard-coded as a literal string.
  def decode_ability_ir(
        %{"kind" => "deck_rule", "rule" => ["any_number_in_deck", name_raw]} = raw
      )
      when is_binary(name_raw) and map_size(raw) == 2 do
    with {:ok, ref} <- decode_slot_ref_only(name_raw, :invalid_deck_rule_name_ref) do
      {:ok, %{kind: :deck_rule, rule: {:any_number_in_deck, ref}}}
    end
  end

  def decode_ability_ir(
        %{"kind" => "deck_rule", "rule" => ["max_in_deck", name_raw, limit_raw]} = raw
      )
      when is_binary(name_raw) and map_size(raw) == 2 do
    with {:ok, name_ref} <- decode_slot_ref_only(name_raw, :invalid_deck_rule_name_ref),
         {:ok, limit} <- decode_pos_int_or_ref(limit_raw) do
      {:ok, %{kind: :deck_rule, rule: {:max_in_deck, name_ref, limit}}}
    end
  end

  def decode_ability_ir(
        %{"kind" => "station_striation", "threshold" => raw_n, "abilities" => raw_abs} = raw
      )
      when map_size(raw) == 3 do
    with {:ok, threshold} <- decode_pos_int_or_ref(raw_n),
         {:ok, abilities} <- decode_token_abilities_ir(raw_abs) do
      {:ok, %{kind: :station_striation, threshold: threshold, abilities: abilities}}
    end
  end

  def decode_ability_ir(other), do: {:error, {:invalid_ability_ir, other}}

  @doc """
  Decodes an ability's YAML `"targets"` list into `%Preme.TargetSpec{}` structs
  (CR 115.1).

  Each entry requires `"id"` (from `Preme.Templates.Decoder.Tables.slot_id_atoms/0`)
  and `"filter"` (predicate IR), with optional `"count"` defaulting to `1`.
  """
  def decode_ability_targets(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn entry, {:ok, acc} ->
      with %{"id" => id_str, "filter" => raw_filter} <- entry,
           :ok <- check_allowed_keys(entry, ["id", "filter", "count"], :unknown_target_spec_keys),
           {:ok, slot_id} <- fetch_closed(Tables.slot_id_atoms(), id_str, :unknown_target_slot_id),
           {:ok, filter} <- decode_predicate_ir(raw_filter),
           {:ok, count} <- decode_target_count_ir(Map.get(entry, "count", 1)) do
        spec = %TargetSpec{id: slot_id, filter: filter, count: count}
        {:cont, {:ok, acc ++ [spec]}}
      else
        {:error, _} = err -> {:halt, err}
        other -> {:halt, {:error, {:invalid_ability_target_spec, other}}}
      end
    end)
  end

  def decode_ability_targets(other), do: {:error, {:invalid_ability_targets, other}}

  # --- Continuous-effect modifications (CR 613) and rule modifications ---

  defp decode_replacement_scope("global"), do: {:ok, :global}
  defp decode_replacement_scope(raw), do: decode_subject_ir(raw)

  defp decode_modifications_ir(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, []}, fn mod, {:ok, acc} ->
      case decode_modification_ir(mod) do
        {:ok, dm} -> {:cont, {:ok, acc ++ [dm]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp decode_modifications_ir(other), do: {:error, {:invalid_modifications_ir, other}}

  defp decode_modification_ir(["layer6", ["grant_keyword", kw_raw]]) do
    with {:ok, kw} <- decode_keyword_entry_ir(kw_raw) do
      {:ok, {:layer6, {:grant_keyword, kw}}}
    end
  end

  defp decode_modification_ir(["layer6", ["grant_protection", qual_raw, "exempt_self"]])
       when is_binary(qual_raw) do
    case decode_slot_ref(qual_raw) do
      {:ok, ref} -> {:ok, {:layer6, {:grant_protection, ref, :exempt_self}}}
      :not_ref -> {:error, {:invalid_grant_protection_ref, qual_raw}}
    end
  end

  defp decode_modification_ir(["layer6", ["grant_protection_chosen_color", "normal"]]) do
    {:ok, {:layer6, {:grant_protection_chosen_color, :normal}}}
  end

  defp decode_modification_ir(["layer6", ["grant_protection_chosen_color", "exempt_self"]]) do
    {:ok, {:layer6, {:grant_protection_chosen_color, :exempt_self}}}
  end

  defp decode_modification_ir(["layer6_keywords", kws_raw]) when is_binary(kws_raw) do
    case decode_slot_ref(kws_raw) do
      {:ok, ref} -> {:ok, {:expand_layer6_keywords, ref}}
      :not_ref -> {:error, {:invalid_layer6_keywords_ref, kws_raw}}
    end
  end

  defp decode_modification_ir(["layer7c", ["modify_pt", pt_raw]]) do
    case pt_raw do
      str when is_binary(str) ->
        case decode_slot_ref(str) do
          {:ok, ref} -> {:ok, {:layer7c, {:modify_pt, ref}}}
          :not_ref -> {:error, {:invalid_pt_mod_ir, pt_raw}}
        end

      [dp_raw, dt_raw] ->
        with {:ok, dp} <- decode_value_ir(dp_raw),
             {:ok, dt} <- decode_value_ir(dt_raw) do
          {:ok, {:layer7c, {:modify_pt, {dp, dt}}}}
        end

      _ ->
        {:error, {:invalid_pt_mod_ir, pt_raw}}
    end
  end

  defp decode_modification_ir(["layer7c", ["modify_pt_scaled", pt_raw, count_raw]]) do
    with {:ok, {:layer7c, {:modify_pt, dpt}}} <-
           decode_modification_ir(["layer7c", ["modify_pt", pt_raw]]),
         {:ok, dcnt} <- decode_value_ir(count_raw) do
      {:ok, {:layer7c, {:modify_pt_scaled, dpt, dcnt}}}
    end
  end

  defp decode_modification_ir(["layer7c", ["modify_pt_where_x", pt_raw, val_raw]]) do
    with {:ok, pt_ref} <- decode_slot_ref_only(pt_raw, :invalid_pt_mod_ir),
         {:ok, dval} <- decode_value_ir(val_raw) do
      {:ok, {:expand_signed_x_pt, pt_ref, dval}}
    end
  end

  defp decode_modification_ir(["type_phrase", mode_str, ref])
       when mode_str in ["set", "replace", "add"] do
    mode =
      case mode_str do
        "set" -> :set
        "replace" -> :replace
        "add" -> :add
      end

    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_type_phrase_ref),
         do: {:ok, {:expand_type_phrase, mode, r}}
  end

  defp decode_modification_ir(["layer2", ["set_controller", "source_controller"]]),
    do: {:ok, {:layer2, {:set_controller, :source_controller}}}

  defp decode_modification_ir(["layer2", ["set_controller", "chosen_opponent"]]),
    do: {:ok, {:layer2, {:set_controller, :chosen_opponent}}}

  defp decode_modification_ir(["layer2", ["set_controller", who]]) do
    case decode_subject_ir(who) do
      {:ok, ds} -> {:ok, {:layer2, {:set_controller, ds}}}
      {:error, _} -> {:error, {:invalid_set_controller, who}}
    end
  end

  defp decode_modification_ir(["layer3", ["set_name", ref]]) do
    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_name_ref),
         do: {:ok, {:layer3, {:set_name, r}}}
  end

  defp decode_modification_ir(["layer4", "all_creature_types"]),
    do: {:ok, {:layer4, {:type_change, %{all_creature_types?: true}}}}

  defp decode_modification_ir(["layer4", "add_chosen_creature_type"]),
    do: {:ok, {:layer4, {:type_change, %{subtypes: {:add, [{:chosen, :creature_type}]}}}}}

  defp decode_modification_ir(["layer4", ["set_subtypes", ref]]) do
    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_subtypes_ref),
         do: {:ok, {:layer4, {:type_change, %{card_types: :keep, subtypes: {:set, r}}}}}
  end

  defp decode_modification_ir(["layer4", ["type_change", %{} = raw_spec]]) do
    with {:ok, spec} <- decode_type_change_spec_ir(raw_spec) do
      {:ok, {:layer4, {:type_change, spec}}}
    end
  end

  defp decode_modification_ir(["layer5", ["set_colors", colors_raw]]) do
    with {:ok, colors} <- decode_colors_list_or_ref(colors_raw) do
      {:ok, {:layer5, {:set_colors, colors}}}
    end
  end

  defp decode_modification_ir(["layer6", "lose_all_abilities"]),
    do: {:ok, {:layer6, :lose_all_abilities}}

  defp decode_modification_ir(["layer6", "grant_madness_equal_mana_cost"]),
    do: {:ok, {:layer6, :grant_madness_equal_mana_cost}}

  defp decode_modification_ir([
         "layer6",
         ["grant_ability", %{"kind" => "flashback", "cost" => "card_mana_cost"} = spec]
       ])
       when map_size(spec) == 2 do
    {:ok, {:layer6, {:grant_ability, %{kind: :flashback, cost: :card_mana_cost}}}}
  end

  defp decode_modification_ir([
         "layer6",
         [
           "grant_ability",
           %{"kind" => "foretell", "cost" => ["card_mana_cost_reduced", cost_raw]} = spec
         ]
       ]) do
    skip? = Map.get(spec, "skip_if_has_foretell", false)

    with :ok <-
           check_allowed_keys(
             spec,
             ["kind", "cost", "skip_if_has_foretell"],
             :unknown_ability_ir_keys
           ),
         true <- is_boolean(skip?) || {:error, {:invalid_skip_if_has_foretell_flag, skip?}},
         {:ok, cost} <- decode_cost_ref(cost_raw) do
      base = %{kind: :foretell, cost: {:card_mana_cost_reduced, cost}}
      ab = if skip?, do: Map.put(base, :skip_if_has_foretell?, true), else: base
      {:ok, {:layer6, {:grant_ability, ab}}}
    end
  end

  defp decode_modification_ir(["layer6", ["grant_ability", %{} = ab_raw]]) do
    with {:ok, ab} <- decode_ability_ir(ab_raw) do
      {:ok, {:layer6, {:grant_ability, ab}}}
    end
  end

  defp decode_modification_ir(["layer6", ["grant_ability", ref]]) do
    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_granted_ability_ref),
         do: {:ok, {:layer6, {:grant_ability, r}}}
  end

  defp decode_modification_ir(["layer7a", ["set_pt_cda", val_raw]]) do
    with {:ok, dv} <- decode_value_ir(val_raw), do: {:ok, {:layer7a, {:set_pt_cda, dv}}}
  end

  defp decode_modification_ir(["layer7a", ["set_pt_cda_pair", p_raw, t_raw]]) do
    with {:ok, dp} <- decode_value_ir(p_raw),
         {:ok, dt} <- decode_value_ir(t_raw) do
      {:ok, {:layer7a, {:set_pt_cda_pair, dp, dt}}}
    end
  end

  defp decode_modification_ir(["layer7a", ["set_cda_power", val_raw]]) do
    with {:ok, dv} <- decode_value_ir(val_raw), do: {:ok, {:layer7a, {:set_cda_power, dv}}}
  end

  defp decode_modification_ir(["layer7b", ["set_base_pt", raw]]) do
    case raw do
      str when is_binary(str) ->
        with {:ok, r} <- decode_slot_ref_only(str, :invalid_base_pt_ref),
             do: {:ok, {:layer7b, {:set_base_pt, r}}}

      [p, t] when is_integer(p) and is_integer(t) and p >= 0 and t >= 0 ->
        {:ok, {:layer7b, {:set_base_pt, {p, t}}}}

      _ ->
        {:error, {:invalid_base_pt_ref, raw}}
    end
  end

  defp decode_modification_ir(["player", ["grant_keyword", ref]]) do
    case decode_slot_ref(ref) do
      {:ok, r} ->
        {:ok, {:player, {:grant_keyword, r}}}

      :not_ref ->
        case ref do
          "hexproof" -> {:ok, {:player, {:grant_keyword, :hexproof}}}
          "shroud" -> {:ok, {:player, {:grant_keyword, :shroud}}}
          _ -> {:error, {:invalid_player_keyword, ref}}
        end
    end
  end

  defp decode_modification_ir(["rule", rule_str]) when is_binary(rule_str) do
    with {:ok, rule} <-
           fetch_closed(Tables.rule_mod_atoms(), rule_str, :unknown_rule_modification) do
      {:ok, {:rule, rule}}
    end
  end

  defp decode_modification_ir([
         "rule",
         ["cost_reduction", %{"filter" => f_raw, "mana" => m_raw} = spec]
       ])
       when map_size(spec) == 2 do
    with {:ok, df} <- decode_predicate_ref_any(f_raw),
         {:ok, dm} <- decode_cost_ref(m_raw) do
      {:ok, {:rule, {:cost_reduction, %{filter: df, mana: dm}}}}
    end
  end

  defp decode_modification_ir([
         "rule",
         ["cost_increase", %{"filter" => f_raw, "mana" => m_raw} = spec]
       ])
       when map_size(spec) == 2 do
    with {:ok, df} <- decode_predicate_ref_any(f_raw),
         {:ok, dm} <- decode_cost_ref(m_raw) do
      {:ok, {:rule, {:cost_increase, %{filter: df, mana: dm}}}}
    end
  end

  defp decode_modification_ir([
         "rule",
         ["alt_cost_permission", %{"kind" => "without_paying", "from" => "hand"} = spec]
       ])
       when map_size(spec) == 2 do
    {:ok, {:rule, {:alt_cost_permission, %{kind: :without_paying, from: :hand}}}}
  end

  defp decode_modification_ir(["rule", ["cant_be_blocked_by", pred_raw]]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw) do
      {:ok, {:rule, {:cant_be_blocked_by, pred}}}
    end
  end

  defp decode_modification_ir(["rule", ["can_block_only", pred_raw]]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw) do
      {:ok, {:rule, {:can_block_only, pred}}}
    end
  end

  defp decode_modification_ir(["rule", ["cant_block_attackers", pred_raw]]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw) do
      {:ok, {:rule, {:cant_block_attackers, pred}}}
    end
  end

  defp decode_modification_ir(["rule", ["cant_block_object", subj_raw]]) do
    with {:ok, subj} <- decode_subject_ir(subj_raw) do
      {:ok, {:rule, {:cant_block_object, subj}}}
    end
  end

  defp decode_modification_ir(["rule", ["cant_be_countered_filter", pred_raw]]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw) do
      {:ok, {:rule, {:cant_be_countered_filter, pred}}}
    end
  end

  defp decode_modification_ir(["rule", ["conditional_flash", pred_raw]]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw) do
      {:ok, {:rule, {:conditional_flash, pred}}}
    end
  end

  defp decode_modification_ir(["rule", ["extra_land_plays", n]]) when is_integer(n) and n > 0 do
    {:ok, {:rule, {:extra_land_plays, n}}}
  end

  defp decode_modification_ir(["rule", ["set_max_hand_size", "infinity"]]) do
    {:ok, {:rule, {:set_max_hand_size, :infinity}}}
  end

  defp decode_modification_ir([
         "rule",
         ["block_non_mana_activated_abilities", ["chosen", "card_name"]]
       ]) do
    {:ok, {:rule, {:block_non_mana_activated_abilities, {:chosen, :card_name}}}}
  end

  defp decode_modification_ir(["rule", ["look_top_of_library", "you"]]) do
    {:ok, {:rule, {:look_top_of_library, :you}}}
  end

  defp decode_modification_ir(["rule", ["spend_any_mana", pred_raw]]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw) do
      {:ok, {:rule, {:spend_any_mana, pred}}}
    end
  end

  defp decode_modification_ir(["rule", ["ignore_landwalk", kw_raw]]) do
    with {:ok, kw} <- decode_keyword_entry_ir(kw_raw) do
      {:ok, {:rule, {:ignore_landwalk, kw}}}
    end
  end

  defp decode_modification_ir(["rule", ["cycling_cost_reduction", cost_raw]]) do
    with {:ok, cost} <- decode_cost_ref(cost_raw) do
      {:ok, {:rule, {:cycling_cost_reduction, cost}}}
    end
  end

  defp decode_modification_ir(["rule", ["ninjutsu_cost_reduction", cost_raw]]) do
    with {:ok, cost} <- decode_cost_ref(cost_raw) do
      {:ok, {:rule, {:ninjutsu_cost_reduction, cost}}}
    end
  end

  defp decode_modification_ir(["rule", ["block_additional", n_raw]]) do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw) do
      {:ok, {:rule, {:block_additional, n}}}
    end
  end

  defp decode_modification_ir(["rule", ["buyback_cost_reduction", cost_raw]]) do
    with {:ok, cost} <- decode_cost_ref(cost_raw) do
      {:ok, {:rule, {:buyback_cost_reduction, cost}}}
    end
  end

  defp decode_modification_ir(["rule", ["dash_cost_reduction", cost_raw]]) do
    with {:ok, cost} <- decode_cost_ref(cost_raw) do
      {:ok, {:rule, {:dash_cost_reduction, cost}}}
    end
  end

  defp decode_modification_ir(["rule", ["morph_cost_increase", cost_raw]]) do
    with {:ok, cost} <- decode_cost_ref(cost_raw) do
      {:ok, {:rule, {:morph_cost_increase, cost}}}
    end
  end

  defp decode_modification_ir(["rule", ["foretell_cost_reduction", cost_raw]]) do
    with {:ok, cost} <- decode_cost_ref(cost_raw) do
      {:ok, {:rule, {:foretell_cost_reduction, cost}}}
    end
  end

  defp decode_modification_ir(["rule", ["cant_attack_player", "controller"]]) do
    {:ok, {:rule, {:cant_attack_player, :controller}}}
  end

  defp decode_modification_ir(["rule", ["cant_attack_player_or_planeswalkers", "controller"]]) do
    {:ok, {:rule, {:cant_attack_player_or_planeswalkers, :controller}}}
  end

  defp decode_modification_ir(["rule", ["play_permission", %{} = spec]]) do
    allowed = [
      "from",
      "allow_lands",
      "filter",
      "per_permanent_type_per_turn",
      "mana_of_any_type"
    ]

    with [] <- Map.keys(spec) -- allowed,
         {:ok, raw_from} <- fetch_required_key(spec, "from", :missing_play_permission_key),
         {:ok, from} <- fetch_closed(Tables.zone_atoms(), raw_from, :unknown_zone),
         {:ok, filter} <- decode_predicate_ref_any(Map.get(spec, "filter", "any")),
         allow_lands? = Map.get(spec, "allow_lands", false),
         per_type? = Map.get(spec, "per_permanent_type_per_turn", false),
         mana_any? = Map.get(spec, "mana_of_any_type", false),
         true <-
           (is_boolean(allow_lands?) and is_boolean(per_type?) and is_boolean(mana_any?)) ||
             {:error, {:invalid_play_permission_spec, spec}} do
      {:ok,
       {:rule,
        {:play_permission,
         %{
           from: from,
           allow_lands?: allow_lands?,
           filter: filter,
           per_permanent_type_per_turn?: per_type?,
           mana_of_any_type?: mana_any?
         }}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_play_permission_keys, extra}}
      {:error, _} = err -> err
    end
  end

  defp decode_modification_ir(other), do: {:error, {:invalid_modification_ir, other}}

  # --- Zone-move options, delayed bodies, and self-replacement transforms ---

  defp decode_zone_dest_or_ref(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.zone_dest_atoms(), str, :unknown_zone_dest)
    end
  end

  defp decode_move_zone_opts(opts) when map_size(opts) == 0, do: {:ok, %{}}

  defp decode_move_zone_opts(opts) do
    Enum.reduce_while(opts, {:ok, %{}}, fn opt, {:ok, acc} ->
      case decode_move_zone_opt(opt) do
        {:ok, key, val} -> {:cont, {:ok, Map.put(acc, key, val)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp decode_move_zone_opt({"from", "your_graveyard"}), do: {:ok, :from, :your_graveyard}

  defp decode_move_zone_opt({"from", z_str})
       when z_str in ["graveyard", "exile", "hand", "battlefield"] do
    with {:ok, z} <- fetch_closed(Tables.zone_atoms(), z_str, :unknown_zone), do: {:ok, :from, z}
  end

  defp decode_move_zone_opt({"tapped", b}) when is_boolean(b), do: {:ok, :tapped?, b}
  defp decode_move_zone_opt({"controller", "owner"}), do: {:ok, :controller, :owner}
  defp decode_move_zone_opt({"controller", "controller"}), do: {:ok, :controller, :controller}
  defp decode_move_zone_opt({"position", "top"}), do: {:ok, :position, :top}
  defp decode_move_zone_opt({"position", "bottom"}), do: {:ok, :position, :bottom}
  defp decode_move_zone_opt({"position", "owner_choice"}), do: {:ok, :position, :owner_choice}

  defp decode_move_zone_opt({"counters", pairs}) do
    with {:ok, c} <- decode_counter_pairs(pairs), do: {:ok, :counters, c}
  end

  defp decode_move_zone_opt({"effects", mods}) do
    with {:ok, m} <- decode_optional_modifications(mods), do: {:ok, :effects, m}
  end

  defp decode_move_zone_opt(other), do: {:error, {:invalid_move_zone_opt, other}}

  defp decode_delayed_body_or_op(str) when is_binary(str) do
    decode_slot_ref_only(str, :invalid_delayed_body_ref)
  end

  defp decode_delayed_body_or_op(raw) do
    with {:ok, eff} <- decode_op_ir(raw) do
      {:ok, %{targets: [], effect: eff}}
    end
  end

  defp decode_optional_modifications([]), do: {:ok, []}
  defp decode_optional_modifications(list), do: decode_modifications_ir(list)

  defp decode_replacement_transform(["optional", cost, yes, no]) do
    with {:ok, c} <- decode_entry_cost(cost),
         {:ok, y} <- decode_entry_parts(yes),
         {:ok, n} <- decode_entry_parts(no),
         do: {:ok, {:optional, c, y, n}}
  end

  # CR 614.1c-d / CR 708.8: Counter-placement transform used by :turned_face_up
  # self-replacement abilities (a separate event from entering the battlefield).
  defp decode_replacement_transform(["enters_with_counters", kind, count]) do
    with {:ok, k} <- decode_counter_kind_ir(kind),
         {:ok, n} <- decode_value_ir(count),
         do: {:ok, {:enters_with_counters, k, n}}
  end

  defp decode_replacement_transform(["look_hand_and_choose_name", pred_raw]) do
    with {:ok, dp} <- decode_predicate_ir(pred_raw),
         do: {:ok, {:look_hand_and_choose_name, dp}}
  end

  defp decode_replacement_transform([
         "enter_as_copy",
         filter_raw,
         exc_raw,
         cond_raw
       ]) do
    with {:ok, filter} <- decode_predicate_ref_any(filter_raw),
         {:ok, exc} <-
           if(is_nil(exc_raw), do: {:ok, %{}}, else: decode_copy_exceptions_ir(exc_raw)),
         {:ok, cond_ir} <- decode_optional_cond_ir(cond_raw) do
      {:ok, {:enter_as_copy, filter, exc, cond_ir}}
    end
  end

  defp decode_replacement_transform([_ | _] = parts), do: decode_entry_parts(parts)

  defp decode_replacement_transform(other),
    do: {:error, {:unknown_replacement_transform, other}}

  defp decode_entry_cost(["pay_life", raw]) do
    with {:ok, n} <- decode_pos_int_or_ref(raw), do: {:ok, {:pay_life, n}}
  end

  defp decode_entry_cost(["return", raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(raw), do: {:ok, {:return, pred}}
  end

  defp decode_entry_cost(["reveal", raw, control]) do
    with {:ok, pred} <- decode_predicate_ref_any(raw),
         {:ok, ctrl} <- decode_optional_predicate_ref_any(control),
         do: {:ok, {:reveal, pred, ctrl}}
  end

  defp decode_entry_cost(other), do: {:error, {:invalid_entry_cost, other}}

  # --- Mana-option, token-ability, and copy-exception helpers ---

  defp decode_on_spend_effect_ir(
         %{"filter" => f_raw, "duration" => dur_raw, "modifications" => mods_raw} = raw
       ) do
    with [] <- Map.keys(raw) -- ["filter", "duration", "modifications"],
         {:ok, df} <- decode_predicate_ref_any(f_raw),
         {:ok, dur} <- decode_duration_ir(dur_raw),
         {:ok, dmods} <- decode_modifications_ir(mods_raw) do
      {:ok, %{filter: df, duration: dur, modifications: dmods}}
    else
      extra when is_list(extra) -> {:error, {:unknown_on_spend_effect_keys, extra}}
      {:error, _} = err -> err
    end
  end

  defp decode_on_spend_effect_ir(other), do: {:error, {:invalid_on_spend_effect_ir, other}}

  defp check_add_mana_opts_keys(opts_raw, allowed) do
    case Map.keys(opts_raw) -- allowed do
      [] ->
        if map_size(opts_raw) > 0, do: :ok, else: {:error, {:empty_add_mana_opts, opts_raw}}

      extra ->
        {:error, {:unknown_add_mana_opts, extra}}
    end
  end

  defp decode_add_mana_opts(opts_raw) do
    with {:ok, only_for} <-
           decode_optional_map_field(opts_raw, "only_for", &decode_mana_restriction_ir/1),
         {:ok, on_spend} <-
           decode_optional_map_field(opts_raw, "on_spend_effect", &decode_on_spend_effect_ir/1),
         persist? = Map.get(opts_raw, "persist_until_eot", false),
         any_combo? = Map.get(opts_raw, "any_combination", false),
         true <-
           (is_boolean(persist?) and is_boolean(any_combo?)) ||
             {:error, {:invalid_add_mana_opts, opts_raw}} do
      opts =
        %{}
        |> maybe_put_non_nil(:only_for, only_for)
        |> maybe_put_true(:persist_until_eot?, persist?)
        |> maybe_put_true(:any_combination?, any_combo?)
        |> maybe_put_non_nil(:on_spend_effect, on_spend)

      if map_size(opts) > 0, do: {:ok, opts}, else: {:error, {:empty_add_mana_opts, opts_raw}}
    end
  end

  defp decode_token_abilities_ir(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_token_abilities_ref)

  defp decode_token_abilities_ir(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      elem, {:ok, acc} when is_binary(elem) ->
        case decode_slot_ref_only(elem, :invalid_token_ability_entry) do
          {:ok, ref} -> {:cont, {:ok, acc ++ [ref]}}
          {:error, _} = err -> {:halt, err}
        end

      %{} = elem, {:ok, acc} when not is_struct(elem) ->
        case decode_ability_ir(elem) do
          {:ok, ab} -> {:cont, {:ok, acc ++ [ab]}}
          {:error, _} = err -> {:halt, err}
        end

      other, _ ->
        {:halt, {:error, {:invalid_token_ability_entry, other}}}
    end)
  end

  defp decode_token_abilities_ir(other), do: {:error, {:invalid_token_abilities_ref, other}}

  defp decode_copy_exceptions_ir(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_copy_exceptions_ref)

  defp decode_copy_exceptions_ir(%{} = raw) when not is_struct(raw) do
    allowed = ["add_subtypes", "add_keywords", "add_abilities"]

    with :ok <- check_allowed_keys(raw, allowed, :unknown_copy_exception_keys),
         true <- map_size(raw) > 0 || {:error, {:empty_copy_exceptions, raw}},
         {:ok, subs} <-
           decode_optional_map_field(raw, "add_subtypes", &decode_permanent_subtypes_or_ref/1),
         {:ok, kws} <- decode_optional_map_field(raw, "add_keywords", &decode_keywords_ir/1),
         {:ok, abs} <-
           decode_optional_map_field(raw, "add_abilities", &decode_token_abilities_ir/1) do
      exc =
        %{}
        |> maybe_put_non_nil(:add_subtypes, subs)
        |> maybe_put_non_nil(:add_keywords, kws)
        |> maybe_put_non_nil(:add_abilities, abs)

      {:ok, {:copy_of_exceptions, exc}}
    end
  end

  defp decode_copy_exceptions_ir(other), do: {:error, {:invalid_copy_exceptions_ref, other}}

  defp append_keep_type(type, {:ok, {tag, player, types}}) do
    case decode_card_type_ref(type) do
      {:ok, t} -> {:cont, {:ok, {tag, player, types ++ [t]}}}
      {:error, _} = err -> {:halt, err}
    end
  end
end
