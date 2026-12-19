#!/usr/bin/env python3
"""Planted-bug checks (D19): break one rule at a time in the engine, and see which passing oracle
cases notice.

    python3 -I scripts/mutate.py --check
    python3 -I scripts/mutate.py OUT [--workers N] [--hints FILE...] [--only NAME...]

Each planted bug below replaces one text in one file. A bug SURVIVES when every oracle case that
passed still passes: the oracle does not test that rule yet (its scenarios are blocked), the bug
changes nothing observable, or the adapter is lenient. Find out which before trusting a survivor.
A bug whose text is no longer found is reported as SKIP, so the list needs refreshing as the code
changes.

How it runs: N long-lived VMs (scripts/mutate_worker.exs), each loading the cards once. A bug is
applied in memory only: the changed file's modules are recompiled and loaded (a template file is
changed in a copy), the oracle runs, and the original modules are loaded again from _build. So
the tree is never copied or written, apart from `mix compile` first. Hint files are earlier
outputs: a bug first runs only the scenario files that caught it there, and the whole oracle only
if none of their cases fails. Do not run it while something else is building in this tree.

OUT gets one line per bug, in the list's order, then a summary; OUT.live shows progress.
"""
import json, os, pathlib, queue, re, subprocess, sys, tempfile, threading, time

ROOT = pathlib.Path(__file__).resolve().parent.parent
A = "ALL"
MUT = [
 ("sick-off", "lib/preme/characteristics.ex", "obj.controlled_since_turn_start != chars.controller_id\n", "false\n"),
 ("land-limit+1", "lib/preme/engine.ex", "if played < total_allowed, do: :ok", "if played < total_allowed + 1, do: :ok"),
 ("pay-any-cost", "lib/preme/mana_pool.ex", ":ok <- ensure_any_cost_satisfied(concrete_costs, normalized) do", ":ok <- :ok do"),
 ("lethal-off-by-one", "lib/preme/sba.ex", "obj.damage_marked >= chars.toughness", "obj.damage_marked > chars.toughness"),
 ("flying-off", "lib/preme/combat.ex", "MapSet.member?(attacker_chars.keywords, :flying) and", "false and"),
 ("reach-off", "lib/preme/combat.ex", "not MapSet.member?(blocker_chars.keywords, :reach) ->", "true ->"),
 ("menace-off", "lib/preme/combat.ex", "MapSet.member?(attacker_chars.keywords, :menace) and count == 1", "false and count == 1"),
 ("defender-off", "lib/preme/combat.ex", "not MapSet.member?(chars.keywords, :defender) and", "true and"),
 ("vigilance-off", "lib/preme/combat.ex", "MapSet.member?(Map.fetch!(chars_map, aid).keywords, :vigilance)", "MapSet.member?(Map.fetch!(chars_map, aid).keywords, :mutant_no_vigilance)"),
 ("first-strike-off", "lib/preme/combat.ex", "if MapSet.size(fs_ids) > 0 do", "if false do"),
 ("double-strike-once", "lib/preme/combat.ex", "not MapSet.member?(fs_set, oid) or MapSet.member?(chars.keywords, :double_strike)", "not MapSet.member?(fs_set, oid)"),
 ("trample-off", "lib/preme/combat.ex", "trample? = MapSet.member?(chars.keywords, :trample)", "trample? = false", A),
 ("deathtouch-lethal-off", "lib/preme/combat.ex", "MapSet.member?(attacker_chars.keywords, :deathtouch) -> 1", "false -> 1"),
 ("deathtouch-sba-off", "lib/preme/sba.ex", "obj.damaged_by_deathtouch? ->", "false ->"),
 ("lifelink-off", "lib/preme/event_pipeline.ex", "if MapSet.member?(kws, :lifelink) and not is_nil(beneficiary) and", "if false and not is_nil(beneficiary) and"),
 ("indestructible-off", "lib/preme/sba.ex", "indestructible? = MapSet.member?(chars.keywords, :indestructible)", "indestructible? = false"),
 ("haste-off", "lib/preme/characteristics.ex", "not MapSet.member?(chars.keywords, :haste) and", "true and"),
 ("flash-off", "lib/preme/stack.ex", ":instant in types or MapSet.member?(kw, :flash) ->", ":instant in types ->"),
 ("enters-tapped-off", "lib/preme/replacements.ex", "do: {:event, %{ev | enters_tapped?: true}}", "do: {:event, ev}"),
 ("sacrifice-unpaid", "lib/preme/stack.ex", "[CostEvents.move(obj, :sacrifice)]", "[]"),
 ("tpl-pair-first-only", "templates/clauses.yaml", 'ir: ["add_mana_choice", ["$a", "$b"], 1]', 'ir: ["add_mana_choice", ["$a", "$a"], 1]'),
 ("tpl-any-color-no-G", "templates/clauses.yaml", 'ir: ["add_mana_choice", ["W", "U", "B", "R", "G"], 1]', 'ir: ["add_mana_choice", ["W", "U", "B", "R"], 1]'),
 ("tpl-gain-is-lose", "templates/clauses.yaml", 'ir: ["change_life", "gain", "$who", "$amount"]', 'ir: ["change_life", "lose", "$who", "$amount"]'),
 ("tpl-reach-is-vigilance", "lib/preme/templates/decoder/tables.ex", '"reach" => :reach,', '"reach" => :vigilance,'),
 # batch 3: triggered abilities
 ("etb-trigger-off", "lib/preme/triggers/collection.ex", "when from != :battlefield and not is_nil(new_oid) do", "when false do"),
 ("dies-no-look-back", "lib/preme/triggers/collection.ex", "defp look_back_matcher?(:dies), do: true", "defp look_back_matcher?(:dies), do: false"),
 ("lifegain-trigger-off", "lib/preme/triggers/collection.ex", "when is_integer(d) and d > 0 do\n    [{{:player, pid}, event}]", "when false do\n    [{{:player, pid}, event}]"),
 ("apnap-reversed", "lib/preme/triggers.ex", "apnap = GameState.apnap_order(state, include_lost?: false)\n\n    live_triggers", "apnap = Enum.reverse(GameState.apnap_order(state, include_lost?: false))\n\n    live_triggers"),
 ("scry-bottom-stays-on-top", "lib/preme/event_pipeline.ex", "reordered = top_ids ++ remaining ++ bottom_ids", "reordered = top_ids ++ bottom_ids ++ remaining"),
 ("draw-always-one", "lib/preme/effects/vm.ex", "|> Enum.flat_map(&List.duplicate(&1, count))", "|> Enum.flat_map(&List.duplicate(&1, min(count, 1)))"),
 ("tpl-tokens-always-two", "templates/clauses.yaml", 'ir: ["create_token", "controller", ["predefined", "$token"], "$count"]\n\n  - id: "create_predefined_token_plural"', 'ir: ["create_token", "controller", ["predefined", "$token"], 2]\n\n  - id: "create_predefined_token_plural"'),
 # batch 4: targets, spells, layers, auras
 ("fizzle-off", "lib/preme/targeting.ex", "if count_targets_by_slot(valid_by_slot) == 0 do\n      :fizzled", "if false do\n      :fizzled"),
 ("cant-block-off", "lib/preme/rule_effects.ex", "def can_block?(%__MODULE__{cant_block: set}, object_id) do\n    not MapSet.member?(set, object_id)", "def can_block?(%__MODULE__{cant_block: _set}, _object_id) do\n    true"),
 ("kicker-never", "lib/preme/ir/eval.ex", "    {:ok, kicked?}\n  end", "    _ = kicked?\n    {:ok, false}\n  end"),
 ("aura-sba-off", "lib/preme/sba.ex", "if illegal_aura?(state, obj, chars, chars_map),", "if false,"),
 ("eot-never-expires", "lib/preme/turn.ex", "%Events.ExpireContinuousEffects{duration: :until_end_of_turn}\n      ])", "%Events.ClearDamage{}\n      ])"),
 ("you-control-anyone", "lib/preme/predicate/match.ex", "not is_nil(you) and not is_nil(ctrl) and ctrl == you", "not is_nil(ctrl)"),
 ("pump-power-only", "lib/preme/layers.ex", "%{acc | power: acc.power + dp, toughness: acc.toughness + dt}", "%{acc | power: acc.power + dp, toughness: acc.toughness}"),
 # batch 5: more triggers, tokens, library actions
 ("attack-trigger-off", "lib/preme/triggers/collection.ex", "when is_map(attackers) and map_size(attackers) > 0 do\n    attackers\n    |> Map.keys()", "when false do\n    attackers\n    |> Map.keys()"),
 ("raid-always-true", "lib/preme/turn_history.ex", "def attacked_this_turn?(%__MODULE__{players_attacked: set}, player_id) do\n    MapSet.member?(set, player_id)", "def attacked_this_turn?(%__MODULE__{players_attacked: _set}, _player_id) do\n    true"),
 ("enters-with-counters-off", "lib/preme/replacements.ex", "updated = Map.update(ev.enters_with_counters || %{}, kind, count, &(&1 + count))", "updated = ev.enters_with_counters || %{}"),
 ("search-lands-untapped", "lib/preme/effects/library_actions.ex", "enters_tapped?: Map.get(opts, :tapped?, false),\n      reason: :search,", "enters_tapped?: false,\n      reason: :search,"),
 ("mill-one-short", "lib/preme/effects/library_actions.ex", "|> Zones.card_ids({:library, pid})\n    |> Enum.take(n)", "|> Zones.card_ids({:library, pid})\n    |> Enum.take(n - 1)"),
 ("surveil-gy-stays", "lib/preme/event_pipeline.ex", "{after_gy, gy_events} =\n      Enum.reduce(moves, {state, []}", "{after_gy, gy_events} =\n      Enum.reduce([], {state, []}"),
 ("token-pt-swapped",  # equivalent while every supported token is square (1/1, 2/2...)
   "lib/preme/tokens.ex", "power: power,\n      toughness: toughness,\n      loyalty: nil,", "power: toughness,\n      toughness: power,\n      loyalty: nil,"),
 # batch 6: equipment, planeswalkers, modes, keywords
 ("loyalty-twice-a-turn", "lib/preme/stack.ex", "if Characteristics.loyalty_ability?(ability) and\n         TurnHistory.loyalty_activated?(state.turn_history, obj.object_id) do", "if false do"),
 ("hexproof-off", "lib/preme/targeting.ex", "if MapSet.member?(keywords, :hexproof) do\n      true", "if false do\n      true"),
 ("prowess-on-creature-spells", "lib/preme/characteristics.ex", "filter: {:predicate, {:and, [:spell, {:not, {:type, :creature}}, {:controller, :you}]}},", "filter: {:predicate, {:and, [:spell, {:controller, :you}]}},"),
 # batch 7: layers 1-5 and 7b, control, replacement and prevention, copies, delayed triggers
 ("control-change-off", "lib/preme/layers.ex", "if live_player?(state, pid), do: %{acc | controller_id: pid}, else: acc", "if live_player?(state, pid), do: acc, else: acc"),
 ("set-name-off", "lib/preme/layers.ex", "defp apply_single_mod({:layer3, {:set_name, name}}, _mod_idx, acc, _eff, _state) do\n    %{acc | name: name}", "defp apply_single_mod({:layer3, {:set_name, _name}}, _mod_idx, acc, _eff, _state) do\n    acc"),
 ("type-change-off", "lib/preme/layers.ex", "defp apply_single_mod({:layer4, {:type_change, spec}}, _mod_idx, acc, _eff, _state) do\n    apply_type_change(acc, spec)", "defp apply_single_mod({:layer4, {:type_change, _spec}}, _mod_idx, acc, _eff, _state) do\n    acc"),
 ("type-set-keeps-old-types", "lib/preme/layers.ex", "kept = Enum.filter(existing, &(&1 in [:instant, :sorcery] and &1 not in ts))", "kept = Enum.reject(existing, &(&1 in ts))"),
 ("subtype-add-replaces", "lib/preme/layers.ex", "defp apply_subtype_spec(existing, {:add, sts}), do: Enum.uniq(existing ++ sts)", "defp apply_subtype_spec(existing, {:add, sts}), do: Subtypes.replace_within_sets(existing, sts)"),
 ("set-colors-off", "lib/preme/layers.ex", "defp apply_single_mod({:layer5, {:set_colors, colors}}, _mod_idx, acc, _eff, _state) do\n    %{acc | colors: colors}", "defp apply_single_mod({:layer5, {:set_colors, _colors}}, _mod_idx, acc, _eff, _state) do\n    acc"),
 ("lose-abilities-keeps-keywords", "lib/preme/layers.ex", "%{acc | abilities: [], keywords: MapSet.new()}", "%{acc | abilities: []}"),
 ("set-base-pt-off", "lib/preme/layers.ex", "if :creature in acc.types, do: %{acc | power: p, toughness: t}, else: acc", "if :creature in acc.types, do: acc, else: %{acc | power: p, toughness: t}"),
 ("you-is-effect-controller", "lib/preme/layers.ex", "[{:layer2, {:set_controller, {:player, ctrl}}}]", "[{:layer2, {:set_controller, {:player, eff.controller_id || ctrl}}}]"),
 ("control-sick-not-reset", "lib/preme/event_pipeline.ex", "updated = %{obj | observed_controller_id: to, controlled_since_turn_start: nil}", "updated = %{obj | observed_controller_id: to}"),
 ("control-stays-in-combat", "lib/preme/event_pipeline.ex", "combat: CombatState.remove_from_combat(state.combat, oid)\n         }, [ev]}", "combat: state.combat\n         }, [ev]}"),
 ("damage-double-off", "lib/preme/replacements.ex", "defp modify(_state, :damage, ev, %{modification: {:multiply_amount, n}}),\n    do: {:event, %{ev | amount: ev.amount * n}}", "defp modify(_state, :damage, ev, %{modification: {:multiply_amount, _n}}),\n    do: {:event, ev}"),
 ("prevention-off", "lib/preme/replacements.ex", "defp modify(_state, :damage, _ev, %{modification: :prevent}), do: :prevented", "defp modify(_state, :damage, ev, %{modification: :prevent}), do: {:event, ev}"),
 ("lifegain-plus-off", "lib/preme/replacements.ex", "do: {:event, %{ev | delta: ev.delta + n}}", "do: {:event, %{ev | delta: ev.delta + 0 * n}}"),
 ("tokens-double-off", "lib/preme/replacements.ex", "defp modify(_state, :tokens, ev, %{modification: {:multiply_amount, n}}),\n    do: {:event, %{ev | amount: ev.amount * n}}", "defp modify(_state, :tokens, ev, %{modification: {:multiply_amount, _n}}),\n    do: {:event, ev}"),
 ("counters-double-off", "lib/preme/replacements.ex", "defp modify(_state, :counters, ev, %{modification: {:multiply_amount, n}}),\n    do: {:event, %{ev | amount: ev.amount * n}}", "defp modify(_state, :counters, ev, %{modification: {:multiply_amount, _n}}),\n    do: {:event, ev}"),
 ("enter-counters-double-off", "lib/preme/replacements.ex", "doubled = Map.new(ev.enters_with_counters || %{}, fn {k, v} -> {k, v * n} end)", "doubled = Map.new(ev.enters_with_counters || %{}, fn {k, v} -> {k, v * n} end) |> then(fn _ -> ev.enters_with_counters || %{} end)"),
 ("redirect-off", "lib/preme/replacements.ex", "{:event, %{ev | to: zone_key(zone, obj)}}", "{:event, %{ev | to: ev.to || zone_key(zone, obj)}}"),
 ("stun-counter-stays", "lib/preme/replacements.ex", "do: {:instead, [%Events.RemoveCounter{object_id: oid, kind: kind, amount: 1}]}", "do: {:instead, [%Events.RemoveCounter{object_id: oid, kind: kind, amount: 0}]}"),
 ("enters-under-old-controller", "lib/preme/replacements.ex", "controller_id: ctrl,\n        observed_controller_id: ctrl,\n        timestamp: state.counters.next_timestamp,", "timestamp: state.counters.next_timestamp,"),
 ("copy-from-lki-off", "lib/preme/layers.ex", "nil -> state.lki |> Map.get(oid) |> lki_base()", "nil -> nil"),
 ("spell-copy-keeps-targets", "lib/preme/effects/vm.ex", "if new_targets? and slots != [] do", "if false and slots != [] do"),
 ("spell-copy-lingers", "lib/preme/sba.ex", "when kind in [:copy, :ability],", "when kind in [:ability],"),
 ("delayed-cast-ignores-filter", "lib/preme/triggers/collection.ex", "%DelayedTrigger{event: :cast_spell, controller_id: ^caster} = dt ->\n          spell_matches?(state, spell_oid, dt)", "%DelayedTrigger{event: :cast_spell, controller_id: ^caster} ->\n          true"),
 ("mana-tag-fires-on-anything", "lib/preme/triggers/collection.ex", "if match?(%{kind: :spell}, ev.spend_context) and not is_nil(on) do\n        Enum.filter(spent, &spell_matches?(state, on, &1))", "if not is_nil(on) do\n        spent"),
 ("tpl-to-and-by-only-to", "templates/abilities.yaml", 'pattern: ["damage", {source_or_recipient: "self", combat: "$k"}]', 'pattern: ["damage", {recipient: "self", combat: "$k"}]'),
 ("tpl-counters-any-permanent", "templates/abilities.yaml", 'pattern: ["put_counters", ["and", ["permanent", ["controller", "you"]]]]', 'pattern: ["put_counters", ["and", ["permanent"]]]'),
 ("tpl-dies-exile-from-hand", "templates/clauses.yaml", 'pattern: ["zone_move", {object: "affected", from: "battlefield", to: "graveyard"}]\n        modification: ["redirect", "exile"]', 'pattern: ["zone_move", {object: "affected", from: "hand", to: "graveyard"}]\n        modification: ["redirect", "exile"]'),
 # Batch 8: costs, flashback, X, mass effects, extra combat, retargeting.
 ("cost-increase-off", "lib/preme/cost_modifiers.ex", "ManaCost.merge(acc, modifier_mana_delta(mod))", "acc"),
 ("cost-reduction-off", "lib/preme/cost_modifiers.ex", "subtract_mana(acc, delta, reduces_colored?)", "acc"),
 ("self-reduction-off", "lib/preme/cost_modifiers.ex", "apply_self_reduction(state, eval_ctx, red, acc)", "acc"),
 ("colored-reduction-no-spill", "lib/preme/mana_cost.ex", "|> put_non_zero(:generic, max(cur_gen - spill, 0))", "|> put_non_zero(:generic, cur_gen)"),
 ("cost-mod-all-players", "lib/preme/cost_modifiers.ex", "defp player_ok?(%MapSet{} = set, player_id), do: MapSet.member?(set, player_id)", "defp player_ok?(%MapSet{} = _set, _player_id), do: true"),
 ("cost-mod-ignores-filter", "lib/preme/cost_modifiers.ex", "Predicate.matches_object?(spell_chars, filter, ctx)", "true"),
 ("self-reduction-ignores-condition", "lib/preme/cost_modifiers.ex", "expr -> Eval.eval_bool(state, expr, eval_ctx)", "_expr -> true"),
 ("flashback-not-exiled", "lib/preme/replacements.ex", "match?(%{leave_stack_replacement: :exile_always}, obj.stack_data)", "match?(%{leave_stack_replacement: :mutant_never}, obj.stack_data)"),
 ("flashback-from-any-graveyard", "lib/preme/stack/cast_plans.ex", "if obj.zone == {:graveyard, player_id} and\n         (:instant in chars.types or :sorcery in chars.types) do", "if match?({:graveyard, _}, obj.zone) and\n         (:instant in chars.types or :sorcery in chars.types) do"),
 ("x-not-forced-zero", "lib/preme/stack.ex", "prompt_cast_choose_x(state, player_id, cast_ctx, 0, events)", "prompt_cast_choose_x(state, player_id, cast_ctx, nil, events)"),
 ("alt-cost-ignores-condition", "lib/preme/stack.ex", "cond_expr -> Eval.eval_bool(state, cond_expr, alt_eval_ctx)", "_cond_expr -> true"),
 ("without-paying-any-player", "lib/preme/stack/cast_plans.ex", "(perm.players == :all or MapSet.member?(perm.players, player_id))", "true"),
 ("cost-objects-may-repeat", "lib/preme/stack.ex", "if Prompt.valid_selection?(oids, ", "if (fn ids, offered, lo, hi -> not List.improper?(ids) and length(ids) >= lo and length(ids) <= hi and Enum.all?(ids, &(&1 in offered)) end).(oids, ", A),
 ("sacrifice-cost-unpayable-ok", "lib/preme/stack.ex", "if length(candidates) < count do\n        {:error, :unpayable_cost}", "if false do\n        {:error, :unpayable_cost}"),
 ("stack-mv-ignores-x", "lib/preme/layers/base.ex", "ManaCost.mana_value(base.mana_cost, x_value: x)", "base.mana_value"),
 ("count-destroyed-ignores-filter", "lib/preme/ir/eval.ex", "%Events.DestroyPermanent{object_id: oid, lki_snapshot: snap},\n         norm_pred,\n         base_ctx\n       ) do\n    case snap || Map.get(state.lki, oid) do\n      %LKI{characteristics: chars} = lki ->\n        pred_ctx = Predicate.context_for_object(lki, base_ctx)\n        Predicate.matches_object?(chars, norm_pred, pred_ctx)", "%Events.DestroyPermanent{object_id: oid, lki_snapshot: snap},\n         norm_pred,\n         base_ctx\n       ) do\n    case snap || Map.get(state.lki, oid) do\n      %LKI{characteristics: chars} = lki ->\n        pred_ctx = Predicate.context_for_object(lki, base_ctx)\n        _ = {chars, norm_pred, pred_ctx}\n        true"),
 ("double-power-also-toughness", "lib/preme/effects/vm.ex", "modifications: [{:layer7c, {:modify_pt, {p, 0}}}]", "modifications: [{:layer7c, {:modify_pt, {p, p}}}]"),
 ("extra-combat-off", "lib/preme/effects/vm.ex", "anchor_phase: state.phase}\n    apply_and_step(state, [ev],", "anchor_phase: state.phase}\n    _ = ev\n    apply_and_step(state, [],"),
 ("extra-phase-after-next", "lib/preme/turn.ex", "[next_phase | rest_queue] = extras ++ base_queue", "[next_phase | rest_queue] = base_queue ++ extras"),
 ("first-attack-every-attack", "lib/preme/triggers/collection.ex", "TurnHistory.attack_count(scan_state.turn_history, att_oid) == 1", "TurnHistory.attack_count(scan_state.turn_history, att_oid) >= 1"),
 ("retarget-may-keep", "lib/preme/targeting.ex", "if cand == old_r or Map.has_key?(used_refs, cand) do", "if Map.has_key?(used_refs, cand) do"),
 # batch 9: the graveyard, zone permissions, spell-cast triggers
 ("gy-cost-ability-from-battlefield", "lib/preme/characteristics.ex", "      :moves_self_out_of_graveyard ->\n        [:graveyard]", "      :moves_self_out_of_graveyard ->\n        [:battlefield]"),
 ("gy-return-ability-from-battlefield", "lib/preme/characteristics.ex", ":none ->\n        if ability_effect_moves_self_from_graveyard?(ab) do\n          [:graveyard]", ":none ->\n        if ability_effect_moves_self_from_graveyard?(ab) do\n          [:battlefield]"),
 ("gy-trigger-from-battlefield", "lib/preme/characteristics.ex", "ability_effect_moves_self_from_graveyard?(ab) ->\n        [:graveyard]", "ability_effect_moves_self_from_graveyard?(ab) ->\n        [:battlefield]"),
 ("cda-battlefield-only", "lib/preme/characteristics.ex", "        {:layer7a, {:set_cda_power, _}} -> true\n        _ -> false\n      end) ->\n        @all_zone_kinds", "        {:layer7a, {:set_cda_power, _}} -> true\n        _ -> false\n      end) ->\n        [:battlefield]"),
 ("you-cast-any-caster", "lib/preme/triggers/collection.ex", "defp caster_matches?(:you, caster_pid, ctrl), do: caster_pid == ctrl", "defp caster_matches?(:you, _caster_pid, _ctrl), do: true"),
 ("opponent-cast-any-caster", "lib/preme/triggers/collection.ex", "defp caster_matches?(:opponent, caster_pid, ctrl), do: caster_pid != ctrl", "defp caster_matches?(:opponent, _caster_pid, _ctrl), do: true"),
 ("opponents-turn-ignored", "lib/preme/triggers/collection.ex", "defp during_matches?(:opponents_turn, active_pid, ctrl), do: active_pid != ctrl", "defp during_matches?(:opponents_turn, _active_pid, _ctrl), do: true"),
 # tapped-again-triggers: equivalent while VM.step(:tap) filters out tapped permanents first
 ("tapped-again-triggers", "lib/preme/event_pipeline.ex", "%GameObject{tapped?: false} = obj} ->\n        {%{state | objects: Map.put(state.objects, oid, %{obj | tapped?: true})},\n         [%{ev | changed?: true}]}\n\n      _ ->\n        {state, []}", "%GameObject{tapped?: false} = obj} ->\n        {%{state | objects: Map.put(state.objects, oid, %{obj | tapped?: true})},\n         [%{ev | changed?: true}]}\n\n      _ ->\n        {state, [%{ev | changed?: true}]}"),
 ("spells-cast-counts-self", "lib/preme/ir/eval.ex", "(cast_seq == :infinity or rec.seq < cast_seq) and", "(cast_seq == :infinity or rec.seq <= cast_seq) and"),
 ("spells-cast-any-player", "lib/preme/ir/eval.ex", "MapSet.member?(pids, rec.player_id) and\n            (cast_seq", "(MapSet.member?(pids, rec.player_id) or true) and\n            (cast_seq"),
 ("moved-card-ignores-filter", "lib/preme/ir/eval.ex", ":before,\n         _chars_map,\n         norm_pred,\n         base_ctx\n       ) do\n    case snap || Map.get(state.lki, oid) do\n      %LKI{characteristics: chars} = lki ->\n        pred_ctx = Predicate.context_for_object(lki, base_ctx)\n        Predicate.matches_object?(chars, norm_pred, pred_ctx)", ":before,\n         _chars_map,\n         norm_pred,\n         base_ctx\n       ) do\n    case snap || Map.get(state.lki, oid) do\n      %LKI{characteristics: chars} = lki ->\n        pred_ctx = Predicate.context_for_object(lki, base_ctx)\n        Predicate.matches_object?(chars, norm_pred, pred_ctx) or true"),
 ("sacrificed-any-player", "lib/preme/ir/eval.ex", "%LKI{characteristics: %{controller_id: ctrl}} -> MapSet.member?(pids, ctrl)", "%LKI{characteristics: %{controller_id: ctrl}} -> MapSet.member?(pids, ctrl) or true"),
 ("type-permission-reusable", "lib/preme/stack/cast_plans.ex", "|> Enum.reject(\n      &TurnHistory.permission_type_used?(state.turn_history, perm.source_object_id, &1)\n    )", "|> Enum.reject(fn _ -> false end)"),
 ("cast-permission-ignores-condition", "lib/preme/stack/cast_plans.ex", "cond_expr -> Eval.eval_bool(state, cond_expr, ctx)", "cond_expr -> Eval.eval_bool(state, cond_expr, ctx) or true"),
 ("cast-permission-any-graveyard", "lib/preme/stack/cast_plans.ex", "defp cast_perm_zone_matches?(:your_graveyard, {:graveyard, owner}, pid), do: owner == pid", "defp cast_perm_zone_matches?(:your_graveyard, {:graveyard, _owner}, _pid), do: true"),
 ("mana-of-any-type-dropped", "lib/preme/stack.ex", "mana_any? = Map.get(perm, :mana_of_any_type?, false)", "mana_any? = Map.get(perm, :mana_of_any_type?, false) && false"),
 ("activate-from-any-zone", "lib/preme/stack.ex", "if Characteristics.functions_in_zone?(ability, Zones.zone_kind(zone)),", "if Characteristics.functions_in_zone?(ability, Zones.zone_kind(zone)) or true,"),
 ("play-permission-any-graveyard", "lib/preme/rule_effects.ex", "%GameObject{zone: {:graveyard, owner}},\n         _state,\n         pid\n       ),\n       do: owner == pid", "%GameObject{zone: {:graveyard, _owner}},\n         _state,\n         _pid\n       ),\n       do: true"),
 ("play-permission-ignores-filter", "lib/preme/rule_effects.ex", "source_object_id: perm.source_object_id\n      })\n\n    Predicate.matches_object?(chars, Predicate.normalize(filter), ctx)", "source_object_id: perm.source_object_id\n      })\n\n    Predicate.matches_object?(chars, Predicate.normalize(filter), ctx) or true"),
 ("play-permission-any-turn", "lib/preme/rule_effects.ex", "(not Map.get(perm, :only_on_your_turn?, false) or state.active_player_id == player_id) and", "true and"),
 ("land-permission-reusable", "lib/preme/engine.ex", "not TurnHistory.permission_type_used?(turn_history, perm.source_object_id, :land))", "true)"),
 ("must-attack-off", "lib/preme/combat.ex", "RuleEffects.must_attack?(rules, aid) and not Map.has_key?(answer, aid)", "false and not Map.has_key?(answer, aid)"),
 ("cant-be-blocked-by-off", "lib/preme/combat.ex", "not RuleEffects.can_block_attacker?(rules, aid, bid, blocker_chars, blocker_ctx) ->", "false and RuleEffects.can_block_attacker?(rules, aid, bid, blocker_chars, blocker_ctx) ->"),
 ("any-type-mana-off", "lib/preme/mana_pool.ex", "if Keyword.get(opts, :any_type?, false) do", "if Keyword.get(opts, :any_type?, false) && false do"),
 ("reveal-until-stops-at-first", "lib/preme/effects/library_actions.ex", "if library_card_matches?(state, pid, oid, chars_map, norm_pred, ctx) do\n          {:halt, [oid | acc]}", "if library_card_matches?(state, pid, oid, chars_map, norm_pred, ctx) or true do\n          {:halt, [oid | acc]}"),
 ("unless-cost-not-discarded", "lib/preme/effects/vm.ex", "branch_acc.payment_events ++ discard_events,", "branch_acc.payment_events ++ Enum.take(discard_events, 0),"),
 ("unless-unpayable-still-asks", "lib/preme/effects/vm.ex", "# CR 118.12a: If the player cannot pay the optional discard cost, record them as unpaid.\n    if length(candidates) < count do", "# CR 118.12a: If the player cannot pay the optional discard cost, record them as unpaid.\n    if length(candidates) < 0 do"),
 ("return-another-may-be-same", "lib/preme/effects/vm.ex", "not MapSet.member?(excluded_eids, eid) and", "(not MapSet.member?(excluded_eids, eid) or true) and"),
 ("choose-and-move-ignores-min", "lib/preme/effects/vm.ex", "      min_n = min(declared_min, eff_max)", "      min_n = min(declared_min, eff_max) * 0"),
 ("your-graveyard-any-graveyard", "lib/preme/predicate/match.ex", "not is_nil(you) and zone == {:graveyard, you}", "not is_nil(you) and Zones.zone_kind(zone) == :graveyard"),
 ("permanent-card-any-card", "lib/preme/predicate/match.ex", "matches_object?(chars, :card, ctx) and Enum.any?(types, &(&1 in @permanent_card_types))", "matches_object?(chars, :card, ctx) and (Enum.any?(types, &(&1 in @permanent_card_types)) or true)"),
 ("opponent-owned-any-owner", "lib/preme/predicate/match.ex", "not is_nil(you) and not is_nil(owner) and owner != you", "not is_nil(you) and not is_nil(owner)"),
 ("targets-self-any-spell", "lib/preme/predicate/match.ex", "is_integer(src) and is_map(chosen) and\n      Enum.any?(Map.values(chosen), fn refs -> {:object, src} in List.wrap(refs) end)", "is_integer(src) and is_map(chosen) and\n      (Enum.any?(Map.values(chosen), fn refs -> {:object, src} in List.wrap(refs) end) or true)"),
 ("mv-vs-power-off-by-one", "lib/preme/predicate/match.ex", "sp when is_integer(sp) -> compare_stat(op, mv, sp)", "sp when is_integer(sp) -> compare_stat(op, mv, sp + 1)"),
 # batch 10: the long tail, part 1
 ("crew-power-off-by-one", "lib/preme/stack.ex", "distinct_and_legal? and total_power >= min_power and", "distinct_and_legal? and total_power + 1 >= min_power and"),
 ("crew-tapped-ok", "lib/preme/stack/cost_candidates.ex", "with {%GameObject{tapped?: false},\n          %Characteristics{controller_id: ^player_id, types: types, power: power}} <-", "with {%GameObject{},\n          %Characteristics{controller_id: ^player_id, types: types, power: power}} <-"),
 ("poison-off-by-one", "lib/preme/sba.ex", "if Map.get(player.counters, \"poison\", 0) >= 10, do:", "if Map.get(player.counters, \"poison\", 0) >= 11, do:"),
 ("cant-lose-sba-ignored", "lib/preme/sba.ex", "not RuleEffects.cant_lose?(rules, pid),", "true,"),
 ("cant-lose-effect-ignored", "lib/preme/event_pipeline.ex", "if RuleEffects.cant_lose?(rules, pid) do", "if false do"),
 ("cant-win-ignored", "lib/preme/event_pipeline.ex", "if RuleEffects.cant_win?(rules, pid) do", "if false do"),
 ("extra-lands-ignored", "lib/preme/rule_effects.ex", "def extra_land_plays(%__MODULE__{extra_land_plays: map}, pid), do: Map.get(map, pid, 0)", "def extra_land_plays(%__MODULE__{extra_land_plays: _map}, _pid), do: 0"),
 ("conditional-flash-any-player", "lib/preme/rule_effects.ex", "MapSet.member?(entry.players, player_id) and\n        Predicate.matches_object?(\n          chars,\n          Predicate.normalize(Map.get(entry, :filter, :any)),", "true and\n        Predicate.matches_object?(\n          chars,\n          Predicate.normalize(Map.get(entry, :filter, :any)),"),
 ("cant-be-countered-off", "lib/preme/replacements.ex", "not is_nil(chars) and RuleEffects.cant_be_countered?(rules, obj, chars) ->", "false and RuleEffects.cant_be_countered?(rules, obj, chars) ->"),
 ("divided-damage-plus-one", "lib/preme/effects/vm.ex", "[%Events.DealDamage{source_id: src_id, target: ref, amount: amt, combat?: false}]", "[%Events.DealDamage{source_id: src_id, target: ref, amount: amt + 1, combat?: false}]"),
 ("divided-counters-one-each", "lib/preme/effects/vm.ex", "[%Events.AddCounter{object_id: oid, kind: kind, amount: amt, by_player_id: by_pid}]", "[%Events.AddCounter{object_id: oid, kind: kind, amount: 1, by_player_id: by_pid}]"),
 ("damage-from-wrong-source", "lib/preme/effects/vm.ex", "Enum.flat_map(src_ids, &noncombat_damage_events(state, &1, subj, amount, ctx, env))", "Enum.flat_map(src_ids, fn _ -> noncombat_damage_events(state, Map.get(ctx, :source_object_id), subj, amount, ctx, env) end)"),
 ("double-counters-triples", "lib/preme/effects/vm.ex", "[%Events.AddCounter{object_id: oid, kind: kind, amount: current, by_player_id: by_pid}]", "[%Events.AddCounter{object_id: oid, kind: kind, amount: current * 2, by_player_id: by_pid}]"),
 ("exile-until-source-gone-still-exiles", "lib/preme/effects/vm.ex", "if source_on_bf? do\n      move_events = exile_until_move_events(state, subj, ctx, env)", "if source_on_bf? or true do\n      move_events = exile_until_move_events(state, subj, ctx, env)"),
 ("exile-until-returns-tokens", "lib/preme/event_pipeline.ex", "%GameObject{zone: :exile, kind: kind, owner_id: owner} when kind != :token ->", "%GameObject{zone: :exile, kind: _kind, owner_id: owner} ->"),
 ("exile-until-never-returns", "lib/preme/event_pipeline.ex", "Enum.split_with(links, &MapSet.member?(left_bf, &1.source_object_id))", "Enum.split_with(links, fn _ -> MapSet.size(left_bf) < 0 end)"),
 ("copy-exception-subtypes-dropped", "lib/preme/effects/vm.ex", "Enum.uniq(base.subtypes ++ add_subtypes)", "Enum.uniq(base.subtypes ++ Enum.take(add_subtypes, 0))"),
 ("copy-exception-keywords-dropped", "lib/preme/effects/vm.ex", "abilities: existing_abilities ++ kw_abilities ++ add_abilities", "abilities: existing_abilities ++ Enum.take(kw_abilities, 0) ++ add_abilities"),
 ("copy-exception-abilities-dropped", "lib/preme/effects/vm.ex", "abilities: existing_abilities ++ kw_abilities ++ add_abilities", "abilities: existing_abilities ++ kw_abilities ++ Enum.take(add_abilities, 0)"),
 ("unchosen-modes-may-repeat", "lib/preme/triggers.ex", "Enum.reject(modes, &MapSet.member?(already_chosen, &1.id))", "Enum.reject(modes, &(MapSet.member?(already_chosen, &1.id) and false))"),
 ("once-each-turn-off", "lib/preme/triggers/collection.ex", "TurnHistory.ability_trigger_count(state.turn_history, source_object_id, ab.id) >=\n          max_per_turn", "TurnHistory.ability_trigger_count(state.turn_history, source_object_id, ab.id) >=\n          max_per_turn + 1"),
 ("keep-per-type-one-fewer-sacrificed", "lib/preme/effects/vm.ex", "to_sac = Enum.reject(all_controlled, &MapSet.member?(kept, &1))", "to_sac = Enum.reject(all_controlled, &MapSet.member?(kept, &1)) |> Enum.drop(1)"),
 ("protection-everything-targetable", "lib/preme/targeting.ex", "MapSet.member?(target_chars.keywords, {:protection, :everything}) ->\n            false", "false and MapSet.member?(target_chars.keywords, {:protection, :everything}) ->\n            false"),
 ("protection-everything-blockable", "lib/preme/combat.ex", "MapSet.member?(attacker_chars.keywords, {:protection, :everything}) ->", "false and MapSet.member?(attacker_chars.keywords, {:protection, :everything}) ->"),
 ("protection-everything-damage", "lib/preme/replacements.ex", "true <- MapSet.member?(chars.keywords, {:protection, :everything}) do", "true <- MapSet.member?(chars.keywords, {:protection, :mutant_nothing}) do"),
 ("count-distinct-not-distinct", "lib/preme/ir/eval.ex", "|> Enum.flat_map(&object_distinct_value(state, chars_map, &1, key, ctx))\n        |> Enum.uniq()", "|> Enum.flat_map(&object_distinct_value(state, chars_map, &1, key, ctx))\n        |> Enum.map(& &1)"),
 ("restricted-mana-unrestricted", "lib/preme/mana_pool.ex", "Predicate.matches_object?(chars, Predicate.normalize(pred), pred_ctx)\n  end", "Predicate.matches_object?(chars, Predicate.normalize(pred), pred_ctx) or true\n  end"),
 ("library-top-visible-to-all", "lib/preme/projection.ex", "RuleEffects.top_of_library_viewers(rules, owner_id)\n          else", "MapSet.new(state.turn_order)\n          else"),
 ("library-top-not-frozen", "lib/preme/projection/view.ex", "if top_oid == object_id and not Details.library_top_frozen?(state, owner_id, top_oid) do", "if top_oid == object_id do"),
 ("shuffle-replacement-no-shuffle", "lib/preme/replacements.ex", "shuffle_after?: Map.get(opts, :shuffle?, false)", "shuffle_after?: false"),
 ("shuffle-replacement-to-graveyard", "lib/preme/replacements.ex", "| to: {:library, obj.owner_id},\n         reveal?:", "| to: {:graveyard, obj.owner_id},\n         reveal?:"),
 # batch 11: the long tail, part 2
 ("must-be-blocked-ignored", "lib/preme/combat.ex", "if req_attackers == [] do\n      {:ok, normalized}", "if true do\n      {:ok, normalized}"),
 ("end-turn-stack-to-graveyard", "lib/preme/turn.ex", "to: :exile,\n          reason: :end_turn,", "to: :graveyard,\n          reason: :end_turn,"),
 ("end-turn-flushes-triggers", "lib/preme/turn.ex", "{__MODULE__, :after_end_turn_sba, %{}},\n      flush_triggers?: false", "{__MODULE__, :after_end_turn_sba, %{}},\n      flush_triggers?: true"),
 ("end-turn-keeps-pending-triggers", "lib/preme/turn.ex", "cleared = %{state | pending_triggers: [], mandatory_loop_tracker: nil}", "cleared = %{state | mandatory_loop_tracker: nil}"),
 ("no-max-hand-size-ignored", "lib/preme/turn.ex", "RuleEffects.no_max_hand_size?(rules, active_pid) ->", "false ->"),
 ("kept-mana-empties", "lib/preme/mana_pool.ex", "kept_units = Enum.filter(units, &Map.get(&1, :persist_until_eot?, false))", "kept_units = Enum.filter(units, fn _ -> false end)"),
 ("kept-mana-never-expires", "lib/preme/event_pipeline.ex", "{pid, %{player | mana_pool: ManaPool.expire_eot_persistence(player.mana_pool)}}", "{pid, player}"),
 ("excess-ignores-marked-damage", "lib/preme/event_pipeline.ex", "remaining = max(toughness - obj.damage_marked, 0)", "remaining = max(toughness, 0)"),
 ("excess-ignores-deathtouch", "lib/preme/event_pipeline.ex", "lethal_needed = if deathtouch? and remaining > 0, do: 1, else: remaining", "lethal_needed = remaining"),
 ("noncombat-trigger-on-combat-damage", "lib/preme/triggers/collection.ex", ":deals_noncombat_damage_to_opponent,\n         %Events.DealDamage{\n           combat?: false,", ":deals_noncombat_damage_to_opponent,\n         %Events.DealDamage{"),
 ("noncombat-trigger-on-own-damage", "lib/preme/triggers/collection.ex", "src_ctrl == ctrl and victim_pid != ctrl", "src_ctrl == ctrl"),
 ("attack-count-off-by-one", "lib/preme/triggers/collection.ex", "when is_integer(n) and is_map(attackers) and map_size(attackers) >= n do", "when is_integer(n) and is_map(attackers) and map_size(attackers) >= n - 1 do"),
 ("life-lost-trigger-on-gain", "lib/preme/triggers/collection.ex", ":life_lost,\n         %Events.LifeChange{player_id: pid, delta: d} = event,\n         _scan_state\n       )\n       when is_integer(d) and d < 0 do", ":life_lost,\n         %Events.LifeChange{player_id: pid, delta: d} = event,\n         _scan_state\n       )\n       when is_integer(d) and d != 0 do"),
 ("draw-trigger-on-failed-draw", "lib/preme/triggers/collection.ex", "%Events.DrawCard{player_id: pid, failed?: false} = event,", "%Events.DrawCard{player_id: pid} = event,"),
 ("that-much-life-plus-one", "lib/preme/ir/eval.ex", "%Events.LifeChange{delta: d} when is_integer(d) -> {:ok, abs(d)}", "%Events.LifeChange{delta: d} when is_integer(d) -> {:ok, abs(d) + 1}"),
 ("was-cast-always", "lib/preme/ir/eval.ex", "{:ok, Map.get(ctx, :cast?, false) == true}", "{:ok, true}"),
 ("lki-counters-forgotten", "lib/preme/ir/eval.ex", "%LKI{counters: c} when is_map(c) -> c\n            _ -> %{}", "%LKI{counters: _c} -> %{}\n            _ -> %{}"),
 ("linked-exile-not-recorded", "lib/preme/event_pipeline.ex", "| linked_exiled_ids: prev ++ [new_oid]", "| linked_exiled_ids: prev"),
 ("linked-exile-lki-forgotten", "lib/preme/ir/eval.ex", "%LKI{linked_exiled_ids: ids} when is_list(ids) -> ids", "%LKI{linked_exiled_ids: _ids} -> []"),
 ("dies-that-player-is-owner", "lib/preme/ir/eval.ex", "%LKI{controller_id: ctrl} when not is_nil(ctrl) -> ctrl\n      _ -> nil\n    end\n  end\n\n  # CR 508.5", "%LKI{owner_id: ctrl} when not is_nil(ctrl) -> ctrl\n      _ -> nil\n    end\n  end\n\n  # CR 508.5"),
 ("same-name-any-name", "lib/preme/predicate.ex", "target_name when is_binary(target_name) and target_name != \"\" -> name == target_name", "target_name when is_binary(target_name) and target_name != \"\" -> is_binary(name)"),
 ("attacking-filter-ignored", "lib/preme/predicate/match.ex", "def matches_object?(_chars, :attacking, ctx) do\n    Map.get(ctx, :attacking?, false) == true", "def matches_object?(_chars, :attacking, ctx) do\n    is_map(ctx)"),
 ("chosen-name-not-blocked", "lib/preme/stack.ex", "         :ok <- ensure_not_blocked_by_name(state, chars),\n", ""),
 ("card-name-unchecked", "lib/preme/replacements.ex", "if is_binary(answer) and MapSet.member?(names, answer) do", "if is_binary(answer) and (MapSet.member?(names, answer) or answer != \"\") do"),
 ("looked-hand-shown-to-all", "lib/preme/replacements.ex", "[%Events.CardsShown{entity_ids: eids, viewers: [ctrl], reason: :look}]", "[%Events.CardsShown{entity_ids: eids, viewers: state.turn_order, reason: :look}]"),
 ("revealed-hand-not-public", "lib/preme/effects/library_actions.ex", "entity_ids: all_hand_eids,\n                viewers: state.turn_order,", "entity_ids: all_hand_eids,\n                viewers: [chooser_pid],"),
 ("discard-chosen-by-victim", "lib/preme/effects/library_actions.ex", "gather_reveal_discard_choices(\n          after_shown,\n          chooser_pid,\n          victims,", "gather_reveal_discard_choices(\n          after_shown,\n          Enum.at(victims, 0, chooser_pid),\n          victims,"),
 ("flash-surcharge-unpaid", "lib/preme/stack.ex", "plans = apply_flash_surcharge_to_plans(plans, extra_flash_mana)", "plans = apply_flash_surcharge_to_plans(plans, %{})"),
 ("paid-flash-refused", "lib/preme/stack.ex", "nil -> err\n          surcharge -> {:ok, surcharge}", "nil -> err\n          _surcharge -> err"),
 ("granted-flashback-free", "lib/preme/layers.ex", "mc -> %{ability | cost: [{:mana, mc}]}", "_mc -> %{ability | cost: []}"),
 ("token-abilities-dropped", "lib/preme/tokens.ex", "abilities = kw_abilities ++ extra_abilities", "abilities = kw_abilities ++ Enum.take(extra_abilities, 0)"),
 ("mandatory-loop-never-draws", "lib/preme/stack.ex", "if new_count >= 3 and unstoppable_life_drift?(next_state, lives, deltas) do", "if false do"),
 # batch 12: the long tail, part 3
 ("cant-gain-life-ignored", "lib/preme/replacements.ex", "RuleEffects.can_gain_life?(rules, pid)", "(RuleEffects.can_gain_life?(rules, pid) or true)"),
 ("doesnt-untap-ignored", "lib/preme/turn.ex", "|> Enum.filter(&(&1.tapped? and RuleEffects.can_untap_in_untap_step?(rules, &1.object_id)))", "|> Enum.filter(&(&1.tapped? and (RuleEffects.can_untap_in_untap_step?(rules, &1.object_id) or true)))"),
 ("life-gained-counts-losses", "lib/preme/turn_history.ex", "when not is_nil(pid) and is_integer(delta) and delta > 0 do\n    %{history | life_gained:", "when not is_nil(pid) and is_integer(delta) and delta != 0 do\n    %{history | life_gained:"),
 ("life-gained-any-player", "lib/preme/turn_history.ex", "def life_gained(%__MODULE__{life_gained: gained}, pid), do: Map.get(gained, pid, 0)", "def life_gained(%__MODULE__{life_gained: gained}, pid), do: max(Map.get(gained, pid, 0), gained |> Map.values() |> Enum.sum())"),
 ("max-stat-takes-min", "lib/preme/ir/eval.ex", "|> Enum.max()\n\n          {:ok, best}", "|> Enum.min()\n\n          {:ok, best}"),
 ("cast-from-hand-any-zone", "lib/preme/stack.ex", "cast_from_own_hand?: obj.zone == {:hand, player_id},", "cast_from_own_hand?: obj.zone == {:hand, player_id} or obj.zone != nil,"),
 ("library-tokens-as-cards", "lib/preme/zones.ex", "|> Enum.filter(fn oid -> match?(%GameObject{kind: :card}, Map.get(objects, oid)) end)", "|> Enum.filter(fn oid -> match?(%GameObject{}, Map.get(objects, oid)) end)"),
 ("state-trigger-retriggers", "lib/preme/triggers/collection.ex", "if state_trigger_active?(s_cur, source.oid, ab.id) do", "if false and state_trigger_active?(s_cur, source.oid, ab.id) do"),
 ("trigger-condition-rechecked", "lib/preme/triggers/collection.ex", "condition: Map.get(ab, :condition),\n      triggering_event: meta.triggering_event,", "condition: Map.get(ab, :condition) || Map.get(ab, :trigger_condition),\n      triggering_event: meta.triggering_event,"),
 ("lki-attacking-forgotten", "lib/preme/ir/eval.ex", "attacking?: l.attacking? == true,", "attacking?: false,"),
 ("all-graveyards-yours-only", "lib/preme/ir/eval.ex", "{:objects_in, :all_graveyards, pred}, ctx, _env) do\n    gy_objs =\n      state\n      |> GameState.apnap_order()", "{:objects_in, :all_graveyards, pred}, ctx, _env) do\n    gy_objs =\n      [Map.get(ctx, :controller_id)]"),
 ("pile-choice-swapped", "lib/preme/effects/library_actions.ex", "if choice == :face_up, do: {fu_ids, fd_ids}, else: {fd_ids, fu_ids}", "if choice == :face_down, do: {fu_ids, fd_ids}, else: {fd_ids, fu_ids}"),
 ("pile-face-down-visible", "lib/preme/projection/view.ex", "|> Map.delete(:face_down)\n    |> Map.delete(:source_entity_id)", "|> Map.delete(:source_entity_id)"),
 ("pile-split-may-drop", "lib/preme/effects/library_actions.ex", "LibraryChoice.partition?(fd_ids, fu_ids, looked)", "not List.improper?(fd_ids) and not List.improper?(fu_ids) and MapSet.subset?(MapSet.new(fd_ids ++ fu_ids), MapSet.new(looked))"),
 ("reveal-until-skips-top", "lib/preme/effects/library_actions.ex", "Enum.reduce_while(lib_ids, {nil, []}, fn oid, {nil, acc} ->", "Enum.reduce_while(Enum.drop(lib_ids, 1), {nil, []}, fn oid, {nil, acc} ->"),
 ("owner-choice-always-top", "lib/preme/effects/vm.ex", "chosen ++ [{owner_id, oid, choice}],", "chosen ++ [{owner_id, oid, :top}],"),
 ("discard-hand-keeps-one", "lib/preme/effects/vm.ex", "|> Zones.ids({:hand, pid})\n        |> Enum.map(fn oid ->\n          %Events.DiscardCard{", "|> Zones.ids({:hand, pid})\n        |> Enum.drop(1)\n        |> Enum.map(fn oid ->\n          %Events.DiscardCard{"),
 ("damage-batch-first-only", "lib/preme/effects/vm.ex", "Enum.flat_map(pairs, fn {subj, amt_expr} ->", "Enum.flat_map(Enum.take(pairs, 1), fn {subj, amt_expr} ->"),
 ("name-matches-any", "lib/preme/predicate.ex", "and is_binary(expected) and expected != \"\" do\n    name == expected\n  end", "and is_binary(expected) and expected != \"\" do\n    name != \"\" or name == expected\n  end"),
 ("other-target-may-repeat", "lib/preme/predicate/match.ex", "is_integer(oid) and {:object, oid} not in prior_refs", "is_integer(oid) and is_list(prior_refs)"),
 ("attached-to-any-slot", "lib/preme/predicate/match.ex", "is_integer(attached_to) and {:object, attached_to} in refs", "is_integer(attached_to) and is_list(refs)"),
 ("triggering-player-any-controller", "lib/preme/predicate/match.ex", "not is_nil(tp) and not is_nil(ctrl) and ctrl == tp", "not is_nil(tp) and not is_nil(ctrl)"),
 ("spend-haste-not-granted", "lib/preme/event_pipeline.ex", "s3 = %{s2 | continuous_effects: s2.continuous_effects ++ [ce]}", "s3 = %{s2 | continuous_effects: s2.continuous_effects}"),
 ("spell-effects-not-migrated", "lib/preme/event_pipeline.ex", "%{ce | affected_object_ids: oids |> MapSet.delete(old_oid) |> MapSet.put(new_oid)}", "%{ce | affected_object_ids: oids |> MapSet.delete(old_oid) |> MapSet.put(old_oid)}"),
 ("opening-hand-not-moved", "lib/preme/turn.ex", "if move_events == [] do\n        process_opening_hand_players(cleared, rest_players, [])", "if true do\n        process_opening_hand_players(cleared, rest_players, [])"),
 ("opening-hand-any-card", "lib/preme/turn.ex", "Enum.all?(chosen_ids, &MapSet.member?(cand_set, &1))", "Enum.all?(chosen_ids, &(is_integer(&1) or MapSet.member?(cand_set, &1)))"),
 ("counter-cost-one-short", "lib/preme/stack.ex", "CostEvents.add_counter(obj.object_id, player_id, kind, n)", "CostEvents.add_counter(obj.object_id, player_id, kind, n - 1)"),
 ("named-token-not-legendary", "lib/preme/templates/instantiator.ex", "def maybe_put_supertypes(spec, supertypes), do: Map.put(spec, :supertypes, supertypes)", "def maybe_put_supertypes(spec, _supertypes), do: spec"),
 ("its-controller-is-you", "lib/preme/templates/matcher.ex", "{:ok, {:controller_of, {:slot, slot_id}}}", "{:ok, {:controller_of, :self}}"),
 ("tpl-search-lands-untapped", "templates/clauses.yaml", "[\"subtype\", \"$st\"]]]]]\n      - max: \"$n\"\n        up_to: true\n        destination: \"battlefield\"\n        tapped: true", "[\"subtype\", \"$st\"]]]]]\n      - max: \"$n\"\n        up_to: true\n        destination: \"battlefield\"\n        tapped: false"),
 ("tpl-attacking-branches-swapped", "templates/clauses.yaml", "- [\"lki_matches\", \"triggering_object\", \"attacking\"]\n      - [\"draw_cards\", \"controller\", \"$c\"]\n      - [\"deal_damage\", \"$who\", \"$d\"]", "- [\"lki_matches\", \"triggering_object\", \"attacking\"]\n      - [\"deal_damage\", \"$who\", \"$d\"]\n      - [\"draw_cards\", \"controller\", \"$c\"]"),
 ("tpl-exact-life-at-least", "templates/clauses.yaml", "[\"cmp\", \"eq\", [\"life_total\", \"$target\"], \"$n\"]", "[\"cmp\", \"gte\", [\"life_total\", \"$target\"], \"$n\"]"),
 ("tpl-sacrifice-above-threshold", "templates/clauses.yaml", "[\"cmp\", \"gte\", [\"object_stat\", [\"counters\", \"$k\"], \"$who\"], \"$n\"]", "[\"cmp\", \"gt\", [\"object_stat\", [\"counters\", \"$k\"], \"$who\"], \"$n\"]"),
 # batch 13: the long tail, part 4
 ("first-gain-any-gain", "lib/preme/triggers/collection.ex", "{:player, _pid},\n         _scan_state\n       ) do\n    gn == 1", "{:player, _pid},\n         _scan_state\n       ) do\n    gn >= 1"),
 ("during-your-turn-trigger-any-turn", "lib/preme/triggers/collection.ex", "defp during_matches?(:your_turn, active_pid, ctrl), do: active_pid == ctrl", "defp during_matches?(:your_turn, active_pid, ctrl), do: active_pid == ctrl or not is_nil(ctrl)"),
 ("during-your-turn-activation-any-turn", "lib/preme/ir/eval.ex", "{:ok, not is_nil(ctrl) and state.active_player_id == ctrl}", "{:ok, not is_nil(ctrl) or state.active_player_id == ctrl}"),
 ("opponent-lost-life-always", "lib/preme/ir/eval.ex", "|> Enum.any?(&(TurnHistory.life_lost(state.turn_history, &1) > 0))", "|> Enum.any?(&(TurnHistory.life_lost(state.turn_history, &1) >= 0))"),
 ("attacked-this-turn-always", "lib/preme/ir/eval.ex", "|> Enum.any?(&TurnHistory.attacked_this_turn?(state.turn_history, &1))", "|> Enum.any?(&(TurnHistory.attacked_this_turn?(state.turn_history, &1) or true))"),
 ("unless-sacrifice-ignores-filter", "lib/preme/effects/object_choices.ex", "%{kind: :sacrifice, filter: pred}, ctx) do\n    norm_pred = Predicate.normalize(pred)\n    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)\n\n    state.zones\n    |> Map.get(:battlefield, [])\n    |> Enum.filter(fn oid ->\n      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do\n        {%GameObject{} = obj, %Characteristics{controller_id: ^pid} = chars} ->\n          Predicate.matches_object?(", "%{kind: :sacrifice, filter: pred}, ctx) do\n    norm_pred = Predicate.normalize(pred)\n    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)\n\n    state.zones\n    |> Map.get(:battlefield, [])\n    |> Enum.filter(fn oid ->\n      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do\n        {%GameObject{} = obj, %Characteristics{controller_id: ^pid} = chars} ->\n          is_struct(obj) or Predicate.matches_object?("),
 ("unless-sacrifice-any-controller", "lib/preme/effects/object_choices.ex", "%{kind: :sacrifice, filter: pred}, ctx) do\n    norm_pred = Predicate.normalize(pred)\n    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)\n\n    state.zones\n    |> Map.get(:battlefield, [])\n    |> Enum.filter(fn oid ->\n      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do\n        {%GameObject{} = obj, %Characteristics{controller_id: ^pid} = chars} ->", "%{kind: :sacrifice, filter: pred}, ctx) do\n    norm_pred = Predicate.normalize(pred)\n    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)\n\n    state.zones\n    |> Map.get(:battlefield, [])\n    |> Enum.filter(fn oid ->\n      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do\n        {%GameObject{} = obj, %Characteristics{} = chars} ->"),
 ("unless-loses-one-less", "lib/preme/effects/vm.ex", "delta: -amt,\n          new_life: life - amt,\n          reason: :effect,\n          source_id: Map.get(ctx, :source_object_id)", "delta: -amt + 1,\n          new_life: life - amt,\n          reason: :effect,\n          source_id: Map.get(ctx, :source_object_id)"),
 ("unless-discard-cause-forgotten", "lib/preme/effects/vm.ex", "caused_by_controller_id: cause_ctrl", "caused_by_controller_id: nil"),
 ("activation-condition-ignored", "lib/preme/stack.ex", "else\n          {:error, :activation_condition_not_met}", "else\n          :ok"),
 ("same-zone-any-graveyards", "lib/preme/targeting.ex", "Enum.all?(zones, &(not is_nil(&1))) and length(Enum.uniq(zones)) == 1", "Enum.all?(zones, &(not is_nil(&1)))"),
 ("controller-slot-any-player", "lib/preme/predicate/match.ex", "refs = slot_map |> Map.get(slot_id, []) |> List.wrap()\n    {:player, ctrl} in refs", "refs = slot_map |> Map.get(slot_id, []) |> List.wrap()\n    {:player, ctrl} in refs or refs != []"),
 ("restricted-mana-any-spell", "lib/preme/mana_pool.ex", "    Match.matches_object?(chars, Match.normalize(spell_pred), pred_ctx)\n  end", "    Match.matches_object?(chars, Match.normalize(spell_pred), pred_ctx) or true\n  end"),
 ("sacrificed-cost-forgotten", "lib/preme/ir/eval.ex", "|> Map.get(:sacrificed_cost_objects, [])\n    |> List.wrap()", "|> Map.get(:sacrificed_cost_objects, [])\n    |> List.wrap()\n    |> Enum.take(0)"),
 ("graveyard-of-own-only", "lib/preme/ir/eval.ex", "{:objects_in, {:graveyard_of, player_subj}, pred}, ctx, env) do\n    gy_objs =\n      state\n      |> resolve_players(player_subj, ctx, env)", "{:objects_in, {:graveyard_of, _player_subj}, pred}, ctx, _env) do\n    gy_objs =\n      [Map.get(ctx, :controller_id)]"),
 ("discard-replacement-own-discard", "lib/preme/replacements.ex", "zone_kind(to_zone) == :graveyard and cause_ctrl != discarder_pid", "zone_kind(to_zone) == :graveyard and is_integer(discarder_pid)"),
 ("next-turn-expires-this-turn", "lib/preme/event_pipeline.ex", "active_pid == pid and tn > created_turn", "active_pid == pid and tn >= created_turn"),
 ("next-turn-expires-any-turn", "lib/preme/event_pipeline.ex", "active_pid == pid and tn > created_turn", "is_integer(active_pid) and tn > created_turn"),
 ("control-to-opponent-skipped", "lib/preme/effects/vm.ex", "oids == [] or opponents == [] ->\n        step(state, rest, ctx, env, events, on_complete)", "oids == [] or opponents == [] or true ->\n        step(state, rest, ctx, env, events, on_complete)"),
 ("chosen-color-mana-rotated", "lib/preme/effects/vm.ex", ":white -> :W\n      :blue -> :U\n      :black -> :B\n      :red -> :R\n      :green -> :G\n      _ -> nil\n    end\n  end\n\n  defp resolve_mana_restriction(nil", ":white -> :U\n      :blue -> :B\n      :black -> :R\n      :red -> :G\n      :green -> :W\n      _ -> nil\n    end\n  end\n\n  defp resolve_mana_restriction(nil"),
 ("tpl-other-subtype-includes-self", "templates/subjects.yaml", "pattern: \"Other {st:plural_subtype} you control\"\n    ir: [\"and\", [\"other\", \"permanent\", [\"subtype\", \"$st\"], [\"controller\", \"you\"]]]", "pattern: \"Other {st:plural_subtype} you control\"\n    ir: [\"and\", [\"permanent\", [\"subtype\", \"$st\"], [\"controller\", \"you\"]]]"),
 ("tpl-other-subtype-b-includes-self", "templates/subjects.yaml", "- [\"and\", [\"other\", \"permanent\", [\"subtype\", \"$b\"], [\"controller\", \"you\"]]]", "- [\"and\", [\"permanent\", [\"subtype\", \"$b\"], [\"controller\", \"you\"]]]"),
 ("tpl-for-each-subtype-any-controller", "templates/abilities.yaml", "[\"layer7c\", [\"modify_pt_scaled\", \"$pt\", [\"count\", [\"objects_in\", \"battlefield\", [\"and\", [\"permanent\", [\"subtype\", \"$st\"], [\"controller\", \"you\"]]]]]]]", "[\"layer7c\", [\"modify_pt_scaled\", \"$pt\", [\"count\", [\"objects_in\", \"battlefield\", [\"and\", [\"permanent\", [\"subtype\", \"$st\"]]]]]]]"),
 ("tpl-first-gain-any-turn", "templates/prefixes.yaml", "first_time_each_turn: true\n      during: \"your_turn\"", "first_time_each_turn: true"),
 # batch 14: the last 34 cards
 ("enters-tapped-and-choose-untapped", "lib/preme/replacements.ex", "tapped_ev = %{ev | enters_tapped?: true}", "tapped_ev = %{ev | enters_tapped?: false}"),
 ("draw-step-no-trigger", "lib/preme/triggers/collection.ex", "when step in [:upkeep, :draw, :beginning_of_combat, :end_step]", "when step in [:upkeep, :beginning_of_combat, :end_step]"),
 ("matches-attacking-is-blocking", "lib/preme/ir/eval.ex", "attacking?: CombatState.attacking?(state.combat, oid),", "attacking?: CombatState.blocking?(state.combat, oid),"),
 ("search-to-graveyard-to-hand", "lib/preme/effects/library_actions.ex", "to: {:graveyard, pid},\n      controller_id: pid,\n      reason: :search,", "to: {:hand, pid},\n      controller_id: pid,\n      reason: :search,"),
 ("search-for-a-card-may-fail", "lib/preme/effects/library_actions.ex", "if up_to? or filter_pred not in [:any, :card], do: 0", "if up_to? or filter_pred not in [:card], do: 0"),
 ("library-top-chosen-to-graveyard", "lib/preme/effects/library_actions.ex", "chosen_set = if dest == :library_top, do: MapSet.new(chosen_oids), else: MapSet.new()", "chosen_set = MapSet.new()"),
 ("tap-cost-taps-nothing", "lib/preme/stack.ex", "defp build_cost_object_events(_state, player_id, :tap, oids) do\n    Enum.map(oids, fn oid ->", "defp build_cost_object_events(_state, player_id, :tap, oids) do\n    Enum.map(Enum.take(oids, 0), fn oid ->"),
 ("tap-candidates-include-tapped", "lib/preme/stack/cost_candidates.ex", "select(state, :battlefield, context(player_id, source), pred, excluded, chars_map, :untapped)", "select(state, :battlefield, context(player_id, source), pred, excluded, chars_map, :any)"),
 ("tap-cost-self-not-excluded", "lib/preme/stack/cost_feasibility.ex", "base = if taps_self?(cost), do: MapSet.new([src_oid]), else: MapSet.new()", "base = MapSet.new()"),
 ("tpl-you-attack-needs-two", "templates/prefixes.yaml", "pattern: \"Whenever you attack, \"\n    envelope:\n      kind: \"triggered\"\n      event: [\"attacks_with_count\", 1]", "pattern: \"Whenever you attack, \"\n    envelope:\n      kind: \"triggered\"\n      event: [\"attacks_with_count\", 2]"),
 ("tpl-each-players-step-yours-only", "templates/prefixes.yaml", "pattern: \"At the beginning of each player's {step:step_name}, \"\n    envelope:\n      kind: \"triggered\"\n      event: [\"step_begins\", \"$step\"]\n      filter: \"any\"", "pattern: \"At the beginning of each player's {step:step_name}, \"\n    envelope:\n      kind: \"triggered\"\n      event: [\"step_begins\", \"$step\"]\n      filter: \"controller\""),
 ("tpl-attacking-subject-any", "templates/subjects.yaml", "pattern: \"Attacking creatures you control\"\n    ir: [\"and\", [\"permanent\", [\"type\", \"creature\"], \"attacking\", [\"controller\", \"you\"]]]", "pattern: \"Attacking creatures you control\"\n    ir: [\"and\", [\"permanent\", [\"type\", \"creature\"], [\"controller\", \"you\"]]]"),
 ("tpl-other-keyword-includes-self", "templates/subjects.yaml", "pattern: \"Other creatures you control with {kw:keyword}\"\n    ir: [\"and\", [\"other\", \"permanent\"", "pattern: \"Other creatures you control with {kw:keyword}\"\n    ir: [\"and\", [\"permanent\""),
 ("tpl-color-or-color-spell-first-only", "templates/subjects.yaml", "ir: [\"target_spec\", [\"and\", [\"spell\", [\"or\", [[\"color\", \"$c1\"], [\"color\", \"$c2\"]]]]]]", "ir: [\"target_spec\", [\"and\", [\"spell\", [\"color\", \"$c1\"]]]]"),
 ("tpl-power-gte-gt", "templates/subjects.yaml", "[\"stat_cmp\", \"power\", \"gte\", \"$n\"]]]]]]]", "[\"stat_cmp\", \"power\", \"gt\", \"$n\"]]]]]]]"),
 ("tpl-may-sacrifice-no-tap", "templates/clauses.yaml", "- - [\"tap\", \"self\"]\n            - [\"modify_counters\", \"add\", \"self\", \"$k\", \"$n\"]", "- - [\"modify_counters\", \"add\", \"self\", \"$k\", \"$n\"]"),
 ("tpl-plural-plus-x-power-only", "templates/clauses.yaml", "[\"modify_pt\", [[\"max\", \"$val\", 0], [\"max\", \"$val\", 0]]]]\n\n  - id: \"singular_gain_keywords_and_pt_dynamic_x\"", "[\"modify_pt\", [[\"max\", \"$val\", 0], 0]]]\n\n  - id: \"singular_gain_keywords_and_pt_dynamic_x\""),
 # batch A: game start and the deck validator
 ('start-hand-six', 'lib/preme/game_start.ex', '@starting_hand_size 7', '@starting_hand_size 6'),
 ('start-life-19', 'lib/preme/game_start.ex', 'life: 20, starting_life: 20', 'life: 19, starting_life: 20'),
 ('chooser-is-first-player', 'lib/preme/game_start.ex', 'defp resolve_chooser(state, chooser_id, _turn_order), do: {chooser_id, state}', 'defp resolve_chooser(state, _chooser_id, turn_order), do: {hd(turn_order), state}'),
 ('starting-player-is-chooser', 'lib/preme/game_start.ex', 'rotated_order = GameState.rotate_to_first(state.turn_order, starting_pid)', 'starting_pid = chooser_id\n      rotated_order = GameState.rotate_to_first(state.turn_order, starting_pid)'),
 ('first-draw-not-skipped', 'lib/preme/turn.ex', 'skip_draw? = length(state.turn_order) == 2', 'skip_draw? = false'),
 ('mulligan-keeps-a-card', 'lib/preme/game_start.ex', '|> Zones.ids({:hand, pid})\n        |> Enum.map(fn oid ->', '|> Zones.ids({:hand, pid})\n        |> Enum.drop(1)\n        |> Enum.map(fn oid ->'),
 ('mulligan-redraws-six', 'lib/preme/game_start.ex', 'List.duplicate(%Events.DrawCard{player_id: pid}, @starting_hand_size)\n      end)\n\n    {state, draw_events} = EventPipeline.apply_all(state, draw_reqs)\n    {state, next_taken', 'List.duplicate(%Events.DrawCard{player_id: pid}, @starting_hand_size - 1)\n      end)\n\n    {state, draw_events} = EventPipeline.apply_all(state, draw_reqs)\n    {state, next_taken'),
 ('two-player-first-mulligan-free', 'lib/preme/game_start.ex', '    else\n      mulligans_taken\n    end', '    else\n      max(0, mulligans_taken - 1)\n    end'),
 ('mulligan-past-zero', 'lib/preme/game_start.ex', 'Zones.count(state, {:hand, pid}) > 0', 'Zones.count(state, {:hand, pid}) >= 0'),
 ('bottom-goes-on-top', 'lib/preme/game_start.ex', 'position: :bottom,\n              controller_id: pid,\n              reason: :mulligan_bottom', 'position: :top,\n              controller_id: pid,\n              reason: :mulligan_bottom'),
 ('bottom-one-too-few', 'lib/preme/game_start.ex', 'length(chosen_ids) != required_count ->\n        {:error, {:invalid_mulligan_bottom_count, length(chosen_ids), required_count}}\n\n      length(uniq_ids) != required_count ->', 'length(chosen_ids) not in [required_count, required_count - 1] ->\n        {:error, {:invalid_mulligan_bottom_count, length(chosen_ids), required_count}}\n\n      length(uniq_ids) != length(chosen_ids) ->'),
 ('bottom-same-card-twice', 'lib/preme/game_start.ex', 'length(uniq_ids) != required_count ->', 'false ->'),
 ('bottom-card-not-in-hand', 'lib/preme/game_start.ex', 'not Enum.all?(uniq_ids, &MapSet.member?(hand_set, &1)) ->', 'false ->'),
 ('deck-minimum-59', 'lib/preme/deck.ex', '@minimum_deck_size 60', '@minimum_deck_size 59'),
 ('deck-max-copies-5', 'lib/preme/deck.ex', '@max_copies 4', '@max_copies 5'),
 ('deck-four-copies-too-many', 'lib/preme/deck.ex', 'count > @max_copies and not copy_limit_exempt?', 'count >= @max_copies and not copy_limit_exempt?'),
 ('deck-basic-not-exempt', 'lib/preme/deck.ex', '(:basic in supers and :land in types) or MapSet.member?(exempt_names, name)', 'MapSet.member?(exempt_names, name)'),
 ('deck-land-exempt', 'lib/preme/deck.ex', '(:basic in supers and :land in types) or MapSet.member?(exempt_names, name)', '(:land in types) or MapSet.member?(exempt_names, name)'),
 ('deck-rule-ignored', 'lib/preme/deck.ex', 'for %{kind: :deck_rule, rule: {:any_number_in_deck, allowed_name}} <- abilities,', 'for %{kind: :no_deck_rule, rule: {:any_number_in_deck, allowed_name}} <- abilities,'),
 ('deck-rule-exempts-every-card', 'lib/preme/deck.ex', 'or MapSet.member?(exempt_names, name)', 'or MapSet.size(exempt_names) > 0'),
 ('deck-split-entries-not-summed', 'lib/preme/deck.ex', 'next_map = Map.update(map, name, count, &(&1 + count))', 'next_map = Map.put(map, name, count)'),
 ('deck-scope-off', 'lib/preme/deck.ex', 'defp maybe_add_scope_violation(acc, missing), do: acc ++ [{:not_in_scope, missing}]', 'defp maybe_add_scope_violation(acc, _missing), do: acc'),
 # batch B: legal actions, the payment planner, events per viewer
 ('la-no-land-plays', 'lib/preme/legal_actions.ex', 'lands = Engine.candidate_land_plays(state, player_id, snapshot)', 'lands = []'),
 ('la-casts-unchecked', 'lib/preme/legal_actions.ex', 'filter_completable(candidates, state, player_id, nil, acc)\n  end\n\n  defp candidate_spell_oids', '{candidates, acc}\n  end\n\n  defp candidate_spell_oids'),
 ('la-abilities-unchecked', 'lib/preme/legal_actions.ex', '|> Enum.map(fn ab -> {:activate_ability, obj.object_id, ab.id} end)\n      end)\n\n    filter_completable(candidates, state, player_id, nil, acc)', '|> Enum.map(fn ab -> {:activate_ability, obj.object_id, ab.id} end)\n      end)\n\n    {candidates, acc}'),
 ('la-casts-from-hand-only', 'lib/preme/legal_actions.ex', 'Enum.uniq(hand ++ own_gy ++ exile ++ extra)', 'Enum.uniq(hand)'),
 ('la-no-mana-abilities', 'lib/preme/legal_actions.ex', '{mana, acc3} = legal_mana_abilities(state, player_id, :priority, snapshot, acc2)', '{mana, acc3} = {[], acc2}'),
 ('ev-draw-seen-by-all', 'lib/preme/projection/events.ex', 'pid == ctx.viewer or\n        (is_integer(old_oid)', 'true or\n        (is_integer(old_oid)'),
 ('ev-shown-to-all', 'lib/preme/projection/events.ex', 'if viewer_authorized?(ctx.viewer, viewers, ctx.turn_order) do\n        Enum.flat_map(eids', 'if true do\n        Enum.flat_map(eids'),
 ('ev-shuffle-keeps-shown', 'lib/preme/projection/events.ex', '      | shown_eids: MapSet.difference(ctx.shown_eids, eid_set),\n        authorized_eids: MapSet.difference(ctx.authorized_eids, eid_set),', '      | shown_eids: ctx.shown_eids,\n        authorized_eids: ctx.authorized_eids,'),
 ('ev-any-object-id', 'lib/preme/projection/events.ex', 'if MapSet.member?(ctx.allowed_oids, oid), do: oid, else: nil', 'oid'),
 ('ev-hidden-move-named', 'lib/preme/projection/events.ex', 'if from_vis? or to_vis? or shown? do', 'if true do'),
 ('pp-lands-only-any-source', 'lib/preme/payment_planner.ex', 'defp policy_admits?(o, :lands_only), do: o.lands_only_eligible?', 'defp policy_admits?(o, :lands_only), do: o.auto_eligible?'),
 ('pp-restrictions-ignored', 'lib/preme/payment_planner/d1_solver.ex', 'defp unit_usable?(_type, nil, _ctx), do: true', 'defp unit_usable?(_type, _restriction, _ctx), do: true'),
 # batch C: the payment planner as a flow problem
 ('pp-unsure-as-cannot', 'lib/preme/payment_planner.ex', 'do: {:error, {:unsure, :set_aside_sources}},\n          else: {:error, :cannot_pay}', 'do: {:error, :cannot_pay},\n          else: {:error, :cannot_pay}'),
 ('pp-cannot-as-unsure', 'lib/preme/payment_planner.ex', 'do: {:error, {:unsure, :set_aside_sources}},\n          else: {:error, :cannot_pay}', 'do: {:error, {:unsure, :set_aside_sources}},\n          else: {:error, {:unsure, :set_aside_sources}}'),
 ('la-unsure-hidden', 'lib/preme/legal_actions.ex', '{:unknown, _} ->\n        {true,\n', '{:unknown, _} ->\n        {false,\n'),
 ('flow-no-residual', 'lib/preme/payment_planner/flow.ex', '|> Map.put(edge.rev, %{rev_edge | flow: rev_edge.flow - delta})', '|> Map.put(edge.rev, rev_edge)'),
 ('d1-bundle-one-unit', 'lib/preme/payment_planner/d1_solver.ex', 'g1 = Flow.add_edge(g, :source, node, count, supply_cost + build_ctx.made_mana_cost)', 'g1 = Flow.add_edge(g, :source, node, min(count, 1), supply_cost + build_ctx.made_mana_cost)'),
 ('d1-bundle-choice-first-only', 'lib/preme/payment_planner/d1_solver.ex', 'if MapSet.member?(seen, sig) do', 'if kept != [] or MapSet.member?(seen, sig) do'),
 ('d1-pool-after-lands', 'lib/preme/payment_planner/d1_solver.ex', 'base = if is_nil(restriction), do: @tier_pool_unrestricted, else: @tier_pool_restricted', 'base = if is_nil(restriction), do: @tier_sacrifice * 10, else: @tier_sacrifice * 10'),
 ('pp-filters-set-aside', 'lib/preme/payment_planner.ex', 'not is_nil(o.mana_cost) and ManaCost.mana_value(o.mana_cost) == 1 and o.total_yield == 1', 'false and o.total_yield == 1'),
 ('pp-self-tap-not-excluded', 'lib/preme/prompt/payment_spec.ex', 'self_tap_excluded: self_constraints.tap_excluded,', 'self_tap_excluded: MapSet.new(),'),
 ('pp-max-x-one-less', 'lib/preme/payment_planner.ex', '{:ok, x, %{exact?: not final.set_aside? or x == ctx.opt_max}}', '{:ok, max(x - 1, 0), %{exact?: not final.set_aside? or x == ctx.opt_max}}'),
]

WORKER = ROOT / "scripts" / "mutate_worker.exs"
TIMEOUT_MS = 120_000  # a bug that makes the engine run forever is caught, not waited on


def check_targets():
    """Mirror mutate_worker.exs insertion rules without starting a BEAM."""
    baseline = ROOT / "docs/architecture/t07-mutations.txt"
    expected = {}
    for line in baseline.read_text().splitlines():
        name, hits, status = line.split()
        if name in expected or status not in {"ready", "skip"}:
            sys.exit(f"Invalid t07 mutation entry {line}")
        expected[name] = int(hits), status

    errors = []
    ready = skipped = 0
    for name, file, old, new, *flags in MUT:
        original, status = expected.pop(name, (None, None))
        if status is None:
            errors.append(f"{name} missing from t07 manifest")
            continue
        if not old or old == new or flags not in ([], [A]):
            errors.append(f"{name} invalid replacement")
            continue
        count = (ROOT / file).read_bytes().count(old.encode())
        available = count == 1 or (count > 1 and flags == [A])
        if status == "skip":
            skipped += 1
            if available:
                errors.append(f"{name} now matches, review before extending the comparison")
        else:
            # The two activation branches now share one check alongside the spell check.
            wanted = 2 if name == "cost-objects-may-repeat" else original
            if not available or count != wanted:
                errors.append(f"{name} expected {wanted} matches in {file}, found {count}")
            else:
                ready += 1
    errors.extend(f"{name} missing from MUT" for name in expected)
    if errors:
        sys.exit("\n".join(errors))
    print(f"Mutation targets checked, {ready} ready and {skipped} unavailable since t07")


def main(argv):
    if argv == ["--check"]:
        return check_targets()
    out_path = pathlib.Path(argv[0]); n_workers = 4; hint_files = []; only = []; mode = None
    for a in argv[1:]:
        if a in ("--workers", "--hints", "--only"): mode = a; continue
        if mode == "--workers": n_workers = int(a); mode = None
        elif mode == "--hints": hint_files.append(a)
        elif mode == "--only": only.append(a)
        else: sys.exit(f"unexpected argument {a}")
    bugs = [m for m in MUT if not only or m[0] in only]
    names = [m[0] for m in MUT]
    dups = sorted({x for x in names if names.count(x) > 1})
    if dups: sys.exit(f"duplicate names: {dups}")

    hints = {}
    for h in hint_files:
        cur = None
        for line in open(h):
            m = re.match(r"^([\w+\-]+): \d+ fail", line)
            if m: cur = m.group(1); continue
            m = re.match(r"^    (oracle/(?:scenarios|decks)/\S+?)#", line)
            if m and cur:
                lst = hints.setdefault(cur, [])
                if m.group(1) not in lst: lst.append(m.group(1))
            elif not line.startswith("    "): cur = None

    env = {**os.environ, "HEX_OFFLINE": "1"}
    c = subprocess.run(["mix", "compile"], cwd=ROOT, env=env, capture_output=True, text=True)
    if c.returncode != 0: sys.exit("mix compile failed:\n" + c.stdout[-2000:] + c.stderr[-2000:])

    t0 = time.time(); lock = threading.Lock()
    live = open(str(out_path) + ".live", "w")
    def say(t):
        with lock: print(t, flush=True); live.write(t + "\n"); live.flush()
    tmp_root = pathlib.Path(tempfile.mkdtemp(prefix="mutate-"))

    class Worker:
        def __init__(self, i):
            self.tmp = tmp_root / f"w{i}"; self.tmp.mkdir(); self.i = i; self.start()
        def start(self):
            self.p = subprocess.Popen(["mix", "run", "--no-compile", "--no-deps-check", str(WORKER), str(self.tmp), str(TIMEOUT_MS)],
                                      cwd=ROOT, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            self.ready = None
            for line in self.p.stdout:
                if line.startswith("READY "): self.ready = json.loads(line[6:]); break
            if not self.ready: sys.exit(f"worker {self.i} did not start (exit {self.p.wait()})")
        def ask(self, req):
            self.p.stdin.write(json.dumps(req) + "\n"); self.p.stdin.flush()
            for line in self.p.stdout:
                if line.startswith("RESULT "): return json.loads(line[7:])
            code = self.p.wait(); self.start()
            return {"name": req["name"], "status": "died", "detail": f"worker exited {code}", "secs": 0}

    workers = [None] * n_workers
    def boot(i): workers[i] = Worker(i)
    ts = [threading.Thread(target=boot, args=(i,)) for i in range(n_workers)]
    for t in ts: t.start()
    for t in ts: t.join()
    r0 = workers[0].ready
    for w in workers:
        r = w.ready
        if r["mismatch"] != 0 or r["baseline_other"] != 0 or r["baseline_pass"] != r0["baseline_pass"]:
            sys.exit(f"worker {w.i}'s baseline is not clean (every case must pass first): {r}")
    startup = time.time() - t0
    say(f"baseline pass {r0['baseline_pass']} fail 0 ({r0['cards']} cards; startup {startup:.0f} s; "
        f"a full oracle run {r0['baseline_secs']:.1f} s)")

    q = queue.Queue()
    for m in sorted(bugs, key=lambda m: 1 if hints.get(m[0]) else 0): q.put(m)
    results = {}

    def fmt(m, r):
        name = m[0]; st = r["status"]
        if st == "skip": return [f"{name}: SKIP {r['detail']}"]
        if st == "timeout": return [f"{name}: TIMEOUT in the {r['phase']} run, caught (the engine does not finish)"]
        if st == "error" and r.get("phase") in ("hint", "full"):
            return [f"{name}: CRASH in the {r['phase']} run, caught ({r['detail'][:120]})"]
        if st in ("error", "died"): return [f"{name}: ERROR {r.get('phase', '')} {r.get('detail', '')[:300]}"]
        if st == "survived": return [f"{name}: 0 fail, 0 blocked <-- SURVIVED"]
        return [f"{name}: {r['fails']} fail, {r['blocked']} blocked"] + [f"    {k} | {why}" for k, why in r["examples"]]

    def drain(w):
        while True:
            try: m = q.get_nowait()
            except queue.Empty: return
            name, f, old, new = m[:4]
            r = w.ask({"name": name, "file": f, "old": old, "new": new, "all": len(m) > 4, "hints": hints.get(name, [])})
            results[name] = r
            lines = fmt(m, r)
            say(lines[0] + f"   [{r.get('phase', '-')} {r['secs']:.1f} s]")
            for l in lines[1:]: say(l)

    ts = [threading.Thread(target=drain, args=(w,)) for w in workers]
    for t in ts: t.start()
    for t in ts: t.join()
    for w in workers: w.p.stdin.close(); w.p.wait()

    total = time.time() - t0; stat = {}
    for r in results.values(): stat[r["status"]] = stat.get(r["status"], 0) + 1
    summary = ", ".join(f"{v} {k}" for k, v in sorted(stat.items()))
    with open(out_path, "w") as out:
        out.write(f"baseline pass {r0['baseline_pass']} fail 0\n")
        for m in bugs:
            for l in fmt(m, results[m[0]]): out.write(l + "\n")
        out.write(f"# {len(bugs)} bugs: {summary}; {total:.0f} s with {n_workers} workers (startup {startup:.0f} s)\n")
    say(f"done: {len(bugs)} bugs, {summary}, {total:.0f} s")


if __name__ == "__main__":
    main(sys.argv[1:])
