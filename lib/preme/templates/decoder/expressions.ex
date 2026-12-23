defmodule Preme.Templates.Decoder.Expressions do
  @moduledoc """
  Decodes YAML expression IR for subjects, target counts, object and player
  predicates, boolean conditions, numeric value expressions, predefined tokens,
  counter kinds, and scalar option helpers.

  Called by `Preme.Templates.Loader` (for `subjects.yaml`, `clauses.yaml`, and
  `abilities.yaml`), `Preme.Templates.SubjectGrammar` (for `subject_parts.yaml`
  predicates and counts), and all sibling `Preme.Templates.Decoder.*` modules.
  Clauses are recorded at compile time via `Preme.Templates.ClauseRecorder` for
  `Preme.Templates.Loader.__manifest_clauses__/0`.
  """
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  alias Preme.Characteristics
  alias Preme.Templates.Decoder.Tables
  import Preme.Templates.Decoder.Fields, only: [decode_slot_ref: 1, fetch_closed: 3]

  @predicate_domains Tables.predicate_domains()

  @doc """
  Decodes a `subjects.yaml` entry's IR according to its `domain`.

  Predicate domains (`:static_singular`, `:static_plural`, `:enchant`,
  `:attached_creature`) decode directly as predicate IR; `:object` and `:player`
  additionally permit anaphoric pronouns; other domains accept `["target_spec", ...]`
  forms or delegate to `decode_subject_ir/1`.
  """
  def decode_subject_entry_ir(domain, raw_ir) when domain in @predicate_domains do
    decode_predicate_ir(raw_ir)
  end

  def decode_subject_entry_ir(:object, ["anaphoric", "it"]), do: {:ok, {:anaphoric, :it}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_creature"]),
    do: {:ok, {:anaphoric, :that_creature}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_permanent"]),
    do: {:ok, {:anaphoric, :that_permanent}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_creature_or_planeswalker"]),
    do: {:ok, {:anaphoric, :that_creature_or_planeswalker}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_card"]),
    do: {:ok, {:anaphoric, :that_card}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_artifact"]),
    do: {:ok, {:anaphoric, :that_artifact}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_enchantment"]),
    do: {:ok, {:anaphoric, :that_enchantment}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_land"]),
    do: {:ok, {:anaphoric, :that_land}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_planeswalker"]),
    do: {:ok, {:anaphoric, :that_planeswalker}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_spell"]),
    do: {:ok, {:anaphoric, :that_spell}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_equipment"]),
    do: {:ok, {:anaphoric, :that_equipment}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_aura"]),
    do: {:ok, {:anaphoric, :that_aura}}

  def decode_subject_entry_ir(:object, ["anaphoric", "that_token"]),
    do: {:ok, {:anaphoric, :that_token}}

  def decode_subject_entry_ir(:player, ["anaphoric", "its_controller"]),
    do: {:ok, {:anaphoric, :its_controller}}

  def decode_subject_entry_ir(:player, ["anaphoric", "that_player"]),
    do: {:ok, {:anaphoric, :that_player}}

  def decode_subject_entry_ir(:player, ["anaphoric", "defending_player"]),
    do: {:ok, {:anaphoric, :defending_player}}

  def decode_subject_entry_ir(:player, ["anaphoric", "that_creatures_controller"]),
    do: {:ok, {:anaphoric, :that_creatures_controller}}

  def decode_subject_entry_ir(:player, ["anaphoric", "that_spells_controller"]),
    do: {:ok, {:anaphoric, :that_spells_controller}}

  def decode_subject_entry_ir(_domain, ["target_spec", raw_pred]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred) do
      {:ok, {:target_spec, pred}}
    end
  end

  def decode_subject_entry_ir(_domain, ["target_spec", raw_pred, raw_count]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred),
         {:ok, count} <- decode_target_count_ir(raw_count) do
      {:ok, {:target_spec, pred, count}}
    end
  end

  def decode_subject_entry_ir(_domain, ["target_spec", raw_pred, raw_count, raw_constraint]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred),
         {:ok, count} <- decode_target_count_ir(raw_count),
         {:ok, constraint} <-
           fetch_closed(
             Tables.target_constraint_atoms(),
             raw_constraint,
             :unknown_target_constraint
           ) do
      {:ok, {:target_spec, pred, count, constraint}}
    end
  end

  def decode_subject_entry_ir(_domain, raw_ir) do
    decode_subject_ir(raw_ir)
  end

  @doc """
  Decodes a target-count specification for `Preme.TargetSpec` (CR 115.1).

  Accepts a positive integer, a `$slot` reference, `["up_to", n_or_ref]`,
  `["range", min, max_or_infinity]`, or `["if_kicked", kicked_count, base_count]`
  (where at least one branch must be non-zero).
  """
  def decode_target_count_ir(n) when is_integer(n) and n > 0, do: {:ok, n}

  def decode_target_count_ir(str) when is_binary(str) do
    decode_slot_ref_only(str, :invalid_target_count_ref)
  end

  def decode_target_count_ir(["up_to", n]) when is_integer(n) and n > 0,
    do: {:ok, {:up_to, n}}

  def decode_target_count_ir(["up_to", str]) when is_binary(str) do
    with {:ok, ref} <- decode_slot_ref_only(str, :invalid_target_count_ref) do
      {:ok, {:up_to, ref}}
    end
  end

  def decode_target_count_ir(["range", min_n, "infinity"])
      when is_integer(min_n) and min_n >= 0,
      do: {:ok, {:range, min_n, :infinity}}

  def decode_target_count_ir(["range", min_n, max_n])
      when is_integer(min_n) and is_integer(max_n) and min_n >= 0 and max_n >= min_n and
             max_n > 0,
      do: {:ok, {:range, min_n, max_n}}

  def decode_target_count_ir(["if_kicked", 0, 0] = other),
    do: {:error, {:invalid_target_count_ir, other}}

  def decode_target_count_ir(["if_kicked", kicked_raw, base_raw]) do
    with {:ok, kc} <- decode_kicker_target_count_ir(kicked_raw),
         {:ok, bc} <- decode_kicker_target_count_ir(base_raw) do
      {:ok, {:if_kicked, kc, bc}}
    end
  end

  def decode_target_count_ir(other), do: {:error, {:invalid_target_count_ir, other}}

  defp decode_kicker_target_count_ir(0), do: {:ok, 0}
  defp decode_kicker_target_count_ir(raw), do: decode_target_count_ir(raw)

  @doc """
  Decodes a subject expression identifying objects or players at execution time.

  Supports `$slot` references, closed atoms from
  `Preme.Templates.Decoder.Tables.subject_atoms/0`, target slots (`["slot", id]`),
  zone queries (`objects_in`), controller/owner projections, `let`-bound
  variables (`var`, `exclude_var`, `created_tokens`), delayed-trigger tracked
  references (`tracked`), and linked exiled cards (`linked_exiled`).
  """
  def decode_subject_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.subject_atoms(), str, :unknown_subject_ir)
    end
  end

  def decode_subject_ir(["slot", slot_str]) when is_binary(slot_str) do
    with {:ok, atom} <- fetch_closed(Tables.slot_id_atoms(), slot_str, :unknown_target_slot_id),
         do: {:ok, {:slot, atom}}
  end

  def decode_subject_ir(["objects_in", ["graveyard_of", subj_raw], raw_pred]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, pred} <- decode_predicate_ir(raw_pred) do
      {:ok, {:objects_in, {:graveyard_of, ds}, pred}}
    end
  end

  def decode_subject_ir(["objects_in", ["hand_of", subj_raw], raw_pred]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, pred} <- decode_predicate_ir(raw_pred) do
      {:ok, {:objects_in, {:hand_of, ds}, pred}}
    end
  end

  def decode_subject_ir(["objects_in", zone_str, raw_pred]) when is_binary(zone_str) do
    with {:ok, zone} <- fetch_closed(Tables.zone_atoms(), zone_str, :unknown_zone),
         {:ok, pred} <- decode_predicate_ir(raw_pred) do
      {:ok, {:objects_in, zone, pred}}
    end
  end

  def decode_subject_ir(["controller_of", inner]) do
    with {:ok, dec} <- decode_subject_ir(inner), do: {:ok, {:controller_of, dec}}
  end

  def decode_subject_ir(["owner_of", inner]) do
    with {:ok, dec} <- decode_subject_ir(inner), do: {:ok, {:owner_of, dec}}
  end

  def decode_subject_ir(["anaphoric", "triggering_creatures_controller"]),
    do: {:ok, {:anaphoric, :triggering_creatures_controller}}

  def decode_subject_ir(["exclude_var", inner_raw, ["var", var_str]]) when is_binary(var_str) do
    with {:ok, inner} <- decode_subject_ir(inner_raw),
         {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var) do
      {:ok, {:exclude_var, inner, {:var, var}}}
    end
  end

  def decode_subject_ir(["var", var_str]) when is_binary(var_str) do
    with {:ok, atom} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         do: {:ok, {:var, atom}}
  end

  def decode_subject_ir(["created_tokens", ["var", var_str]]) when is_binary(var_str) do
    with {:ok, atom} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         do: {:ok, {:created_tokens, {:var, atom}}}
  end

  def decode_subject_ir(["tracked", "all"]), do: {:ok, {:tracked, :all}}

  def decode_subject_ir(["tracked", idx]) when is_integer(idx) and idx >= 0 do
    {:ok, {:tracked, idx}}
  end

  def decode_subject_ir(["linked_exiled", "self"]) do
    {:ok, {:linked_exiled, :self}}
  end

  def decode_subject_ir(other), do: {:error, {:invalid_subject_ir, other}}

  @doc """
  Decodes a predicate IR expression matching game objects or players.

  Supports `$slot` references, closed atoms from
  `Preme.Templates.Decoder.Tables.predicate_atoms/0`, characteristic checks
  (`type`, `subtype`, `supertype`, `color`, `keyword`, `has_counter`, `name`),
  numeric comparisons (`stat_cmp`, `mana_value_cmp`, `mana_value_eq`),
  zone/ownership/controller/attachment relations, spell-casting checks, and
  boolean combinators (`and`, `or`, `not`, `source_matches`).
  """
  def decode_predicate_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.predicate_atoms(), str, :unknown_predicate_atom)
    end
  end

  def decode_predicate_ir(["type", t]) when is_binary(t) do
    with {:ok, atom} <- fetch_closed(Tables.card_type_atoms(), t, :unknown_card_type),
         do: {:ok, {:type, atom}}
  end

  def decode_predicate_ir(["subtype_chosen", "creature_type"]),
    do: {:ok, {:subtype, {:chosen, :creature_type}}}

  def decode_predicate_ir(["subtype", s]) when is_binary(s) and s != "" do
    case decode_slot_ref(s) do
      {:ok, ref} -> {:ok, {:subtype, ref}}
      :not_ref -> {:ok, {:subtype, s}}
    end
  end

  def decode_predicate_ir(["stat_cmp", "power", "lt", ["source_stat", "power"]]),
    do: {:ok, {:stat_cmp, :power, :lt, {:source_stat, :power}}}

  def decode_predicate_ir(["stat_cmp", stat_str, op_str, val_raw])
      when is_binary(stat_str) and is_binary(op_str) do
    with {:ok, stat} <- fetch_closed(Tables.object_stat_atoms(), stat_str, :unknown_object_stat),
         {:ok, op} <- fetch_closed(Tables.cmp_op_atoms(), op_str, :unknown_cmp_op),
         {:ok, val} <- decode_value_ir(val_raw) do
      {:ok, {:stat_cmp, stat, op, val}}
    end
  end

  def decode_predicate_ir(["supertype", st]) when is_binary(st) do
    with {:ok, atom} <- fetch_closed(Tables.supertype_atoms(), st, :unknown_supertype),
         do: {:ok, {:supertype, atom}}
  end

  def decode_predicate_ir(["color_chosen", "color"]),
    do: {:ok, {:color, {:chosen, :color}}}

  def decode_predicate_ir(["color", c]) when is_binary(c) do
    case decode_slot_ref(c) do
      {:ok, ref} ->
        {:ok, {:color, ref}}

      :not_ref ->
        with {:ok, atom} <- fetch_closed(Tables.card_color_atoms(), c, :unknown_card_color),
             do: {:ok, {:color, atom}}
    end
  end

  def decode_predicate_ir(["in_zone", z])
      when is_binary(z) and
             z in ["graveyard", "your_graveyard", "your_hand", "exile", "battlefield"] do
    with {:ok, atom} <- fetch_closed(Tables.zone_atoms(), z, :unknown_zone),
         do: {:ok, {:in_zone, atom}}
  end

  def decode_predicate_ir(["owner", rel]) when is_binary(rel) do
    with {:ok, atom} <- fetch_closed(Tables.owner_rel_atoms(), rel, :unknown_owner_rel),
         do: {:ok, {:owner, atom}}
  end

  def decode_predicate_ir(["name", name_raw]) when is_binary(name_raw) and name_raw != "" do
    case decode_slot_ref(name_raw) do
      {:ok, ref} -> {:ok, {:name, ref}}
      :not_ref -> {:ok, {:name, name_raw}}
    end
  end

  def decode_predicate_ir(["not_in_slot", slot_str]) when is_binary(slot_str) do
    with {:ok, atom} <- fetch_closed(Tables.slot_id_atoms(), slot_str, :unknown_target_slot_id),
         do: {:ok, {:not_in_slot, atom}}
  end

  def decode_predicate_ir(["attached_to_slot", slot_str]) when is_binary(slot_str) do
    with {:ok, atom} <- fetch_closed(Tables.slot_id_atoms(), slot_str, :unknown_target_slot_id),
         do: {:ok, {:attached_to_slot, atom}}
  end

  def decode_predicate_ir(["attached_to_anaphoric", pron])
      when pron in ["that_creature", "it", "that_permanent"] do
    atom =
      case pron do
        "that_creature" -> :that_creature
        "it" -> :it
        "that_permanent" -> :that_permanent
      end

    {:ok, {:attached_to_anaphoric, atom}}
  end

  def decode_predicate_ir(["controller_anaphoric", "that_player"]),
    do: {:ok, {:controller_anaphoric, :that_player}}

  def decode_predicate_ir(["controller_anaphoric", "defending_player"]),
    do: {:ok, {:controller_anaphoric, :defending_player}}

  def decode_predicate_ir(["targets_object", "self"]),
    do: {:ok, {:targets_object, :self}}

  def decode_predicate_ir(["first_spell_cast_this_turn", "any"]),
    do: {:ok, {:first_spell_cast_this_turn, :any}}

  def decode_predicate_ir(["first_spell_cast_this_turn", "exile"]),
    do: {:ok, {:first_spell_cast_this_turn, :exile}}

  def decode_predicate_ir(["mana_value_cmp", op_str, ["source_stat", "power"]])
      when is_binary(op_str) do
    with {:ok, op} <- fetch_closed(Tables.cmp_op_atoms(), op_str, :unknown_cmp_op),
         do: {:ok, {:mana_value_cmp, op, {:source_stat, :power}}}
  end

  def decode_predicate_ir(["mana_value_cmp", op_str, "x"]) when is_binary(op_str) do
    with {:ok, op} <- fetch_closed(Tables.cmp_op_atoms(), op_str, :unknown_cmp_op) do
      {:ok, {:mana_value_cmp, op, :x}}
    end
  end

  def decode_predicate_ir(["mana_value_cmp", op_str, val_raw]) when is_binary(op_str) do
    with {:ok, op} <- fetch_closed(Tables.cmp_op_atoms(), op_str, :unknown_cmp_op),
         {:ok, val} <- decode_value_ir(val_raw) do
      {:ok, {:mana_value_cmp, op, val}}
    end
  end

  def decode_predicate_ir(["keyword", k]) when is_binary(k) do
    case decode_slot_ref(k) do
      {:ok, ref} ->
        {:ok, {:keyword, ref}}

      :not_ref ->
        decode_keyword_atom_ir(k)
    end
  end

  def decode_predicate_ir(["has_counter", kind_raw]) when is_binary(kind_raw) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw), do: {:ok, {:has_counter, dk}}
  end

  def decode_predicate_ir(["mana_value_eq", "x"]), do: {:ok, {:mana_value_eq, :x}}

  def decode_predicate_ir(["mana_value_eq", n]) when is_integer(n) and n >= 0,
    do: {:ok, {:mana_value_eq, n}}

  def decode_predicate_ir(["mana_value_eq", str]) when is_binary(str) do
    with {:ok, ref} <- decode_slot_ref_only(str, :invalid_mana_value_eq_ref),
         do: {:ok, {:mana_value_eq, ref}}
  end

  def decode_predicate_ir(["controller", ["slot", slot_str]]) when is_binary(slot_str) do
    with {:ok, sid} <- fetch_closed(Tables.slot_id_atoms(), slot_str, :unknown_slot_id),
         do: {:ok, {:controller, {:slot, sid}}}
  end

  def decode_predicate_ir(["controller", rel]) when is_binary(rel) do
    case decode_slot_ref(rel) do
      {:ok, ref} ->
        {:ok, {:controller, ref}}

      :not_ref ->
        with {:ok, atom} <-
               fetch_closed(Tables.controller_rel_atoms(), rel, :unknown_controller_rel),
             do: {:ok, {:controller, atom}}
    end
  end

  def decode_predicate_ir([comb, list]) when comb in ["and", "or"] and is_list(list) do
    tag = if comb == "and", do: :and, else: :or

    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_predicate_ir(elem) do
        {:ok, dec} -> {:cont, {:ok, acc ++ [dec]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, decs} -> {:ok, {tag, decs}}
      {:error, _} = err -> err
    end
  end

  def decode_predicate_ir(["same_object", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw), do: {:ok, {:same_object, ds}}
  end

  def decode_predicate_ir(["same_name_as", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw), do: {:ok, {:same_name_as, ds}}
  end

  def decode_predicate_ir(["unwrap_bf_predicate", ref_raw]) when is_binary(ref_raw) do
    with {:ok, ref} <- decode_slot_ref_only(ref_raw, :invalid_unwrap_bf_predicate_ref) do
      {:ok, {:unwrap_bf_predicate, ref}}
    end
  end

  def decode_predicate_ir(["not", inner]) do
    with {:ok, dec} <- decode_predicate_ir(inner), do: {:ok, {:not, dec}}
  end

  def decode_predicate_ir(["source_matches", inner]) do
    with {:ok, dec} <- decode_predicate_ref_any(inner), do: {:ok, {:source_matches, dec}}
  end

  def decode_predicate_ir(other), do: {:error, {:invalid_predicate_ir, other}}

  # Check bare keywords first, then parameterized/queryable keywords so
  # `["keyword", k]` predicates can test keywords like cycling or madness.
  defp decode_keyword_atom_ir(k) do
    case Map.fetch(Tables.keyword_atoms(), k) do
      {:ok, atom} ->
        {:ok, {:keyword, atom}}

      :error ->
        with {:ok, atom} <-
               fetch_closed(Tables.queryable_keyword_atoms(), k, :unknown_keyword_atom),
             do: {:ok, {:keyword, atom}}
    end
  end

  @doc """
  Decodes a boolean condition IR expression used in `if` instructions,
  intervening-if trigger clauses (CR 603.4), activation conditions, and
  conditional static/replacement/cost abilities.
  """
  def decode_cond_ir(b) when is_boolean(b), do: {:ok, b}
  def decode_cond_ir(["paid_cost?", "kicker"]), do: {:ok, {:paid_cost?, :kicker}}

  def decode_cond_ir(["paid_cost?", "kicker", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw), do: {:ok, {:paid_cost?, :kicker, ds}}
  end

  def decode_cond_ir("was_cast"), do: {:ok, :was_cast}
  def decode_cond_ir("was_cast_from_hand"), do: {:ok, :was_cast_from_hand}
  def decode_cond_ir("was_foretold?"), do: {:ok, :was_foretold?}

  def decode_cond_ir(["mana_spent_to_cast", symbol]) do
    with {:ok, type} <- fetch_closed(Tables.mana_atoms(), symbol, :unknown_mana_type) do
      {:ok, {:mana_spent_to_cast, type}}
    end
  end

  def decode_cond_ir(["cast_from_zone", "exile"]), do: {:ok, {:cast_from_zone, :exile}}
  def decode_cond_ir("is_suspended"), do: {:ok, :is_suspended}

  def decode_cond_ir(["exists", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw), do: {:ok, {:exists, ds}}
  end

  def decode_cond_ir(["matches", subj_raw, pred_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, dp} <- decode_predicate_ir(pred_raw) do
      {:ok, {:matches, ds, dp}}
    end
  end

  def decode_cond_ir(["lki_matches", subj_raw, pred_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, dp} <- decode_predicate_ir(pred_raw) do
      {:ok, {:lki_matches, ds, dp}}
    end
  end

  def decode_cond_ir(["cmp", op_str, a_raw, b_raw]) when is_binary(op_str) do
    with {:ok, op} <- fetch_closed(Tables.cmp_op_atoms(), op_str, :unknown_cmp_op),
         {:ok, da} <- decode_value_ir(a_raw),
         {:ok, db} <- decode_value_ir(b_raw) do
      {:ok, {:cmp, op, da, db}}
    end
  end

  def decode_cond_ir(["targets_match", pred_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw), do: {:ok, {:targets_match, pred}}
  end

  def decode_cond_ir(["moved_matches?", ["var", var_str], pred_raw, when_str])
      when is_binary(var_str) and when_str in ["before", "after"] do
    when_atom = if when_str == "before", do: :before, else: :after

    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, pred} <- decode_predicate_ir(pred_raw) do
      {:ok, {:moved_matches?, {:var, var}, pred, when_atom}}
    end
  end

  def decode_cond_ir(["player_sacrificed?", ["var", var_str], subj_raw])
      when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, subj} <- decode_subject_ir(subj_raw) do
      {:ok, {:player_sacrificed?, {:var, var}, subj}}
    end
  end

  def decode_cond_ir(["lost_life_this_turn", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw), do: {:ok, {:lost_life_this_turn, ds}}
  end

  def decode_cond_ir(["not", inner]) do
    with {:ok, dc} <- decode_cond_ir(inner), do: {:ok, {:not, dc}}
  end

  def decode_cond_ir([comb, list]) when comb in ["and", "or"] and is_list(list) do
    tag = if comb == "and", do: :and, else: :or

    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_cond_ir(elem) do
        {:ok, dc} -> {:cont, {:ok, acc ++ [dc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, dcs} -> {:ok, {tag, dcs}}
      {:error, _} = err -> err
    end
  end

  def decode_cond_ir("permanent_left_under_your_control"),
    do: {:ok, :permanent_left_under_your_control}

  def decode_cond_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} ->
        {:ok, ref}

      :not_ref ->
        case str do
          "creature_died_this_turn" -> {:ok, :creature_died_this_turn}
          "during_your_turn" -> {:ok, :during_your_turn}
          "during_your_upkeep" -> {:ok, :during_your_upkeep}
          "before_your_attackers" -> {:ok, :before_your_attackers}
          "came_under_control_since_last_upkeep" -> {:ok, :came_under_control_since_last_upkeep}
          _ -> {:error, {:invalid_cond_ir, str}}
        end
    end
  end

  def decode_cond_ir(other), do: {:error, {:invalid_cond_ir, other}}

  @doc """
  Decodes an optional condition IR expression, returning `{:ok, nil}` for `nil`.
  """
  def decode_optional_cond_ir(nil), do: {:ok, nil}
  def decode_optional_cond_ir(raw), do: decode_cond_ir(raw)

  @doc """
  Decodes a predicate IR expression or `$slot` reference.
  """
  def decode_predicate_ref_any(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> decode_predicate_ir(str)
    end
  end

  def decode_predicate_ref_any(raw), do: decode_predicate_ir(raw)

  @doc """
  Decodes an optional predicate IR expression or `$slot` reference, returning
  `{:ok, nil}` for `nil`.
  """
  def decode_optional_predicate_ref_any(nil), do: {:ok, nil}
  def decode_optional_predicate_ref_any(raw), do: decode_predicate_ref_any(raw)

  @doc """
  Requires `str` to be a valid `$slot` reference, returning
  `{:ok, {:slot_ref, name}}` or `{:error, {err_tag, value}}`.
  """
  def decode_slot_ref_only(str, err_tag) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> {:error, {err_tag, str}}
    end
  end

  def decode_slot_ref_only(other, err_tag), do: {:error, {err_tag, other}}

  @doc """
  Decodes an integer value expression IR node.

  Supports integer literals, `$slot` references, dynamic runtime atoms (such as
  `:x` and triggering event amounts), arithmetic (`add`, `sub`, `mul`, `neg`,
  `max`, `divided`), counts and aggregations (`count`, `count_distinct`,
  `count_destroyed`, `count_moved`, `count_card_types`, `sum_stat`, `max_stat`,
  `sum_moved_stat`, `sum_excess_damage`, `sum_life_lost`), object/player stats
  (`object_stat`, `lki_counter_count`, `life_total`, `starting_life`,
  `life_gained_this_turn`, `spells_cast_before_this_turn`), `var_int`, and
  conditional `if` expressions.
  """
  def decode_value_ir(n) when is_integer(n), do: {:ok, n}

  def decode_value_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> decode_value_atom_ir(str)
    end
  end

  def decode_value_ir(["sum_excess_damage", ["var", var_str]]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var) do
      {:ok, {:sum_excess_damage, {:var, var}}}
    end
  end

  def decode_value_ir(["lki_counter_count", "self", kind_raw]) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw) do
      {:ok, {:lki_counter_count, :self, dk}}
    end
  end

  def decode_value_ir(["var_int", var_str]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var) do
      {:ok, {:var_int, var}}
    end
  end

  def decode_value_ir(["neg", inner_raw]) do
    with {:ok, di} <- decode_value_ir(inner_raw), do: {:ok, {:neg, di}}
  end

  def decode_value_ir(["max", a_raw, b_raw]) do
    with {:ok, da} <- decode_value_ir(a_raw),
         {:ok, db} <- decode_value_ir(b_raw) do
      {:ok, {:max, da, db}}
    end
  end

  def decode_value_ir(["sub", a_raw, b_raw]) do
    with {:ok, da} <- decode_value_ir(a_raw),
         {:ok, db} <- decode_value_ir(b_raw) do
      {:ok, {:sub, da, db}}
    end
  end

  def decode_value_ir(["divided", subj_raw, n_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, dn} <- decode_value_ir(n_raw) do
      {:ok, {:divided, ds, dn}}
    end
  end

  def decode_value_ir(["sum_life_lost", ["var", var_str]]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var) do
      {:ok, {:sum_life_lost, {:var, var}}}
    end
  end

  def decode_value_ir(["sum_moved_stat", ["var", var_str], stat_str])
      when is_binary(var_str) and stat_str in ["power", "toughness"] do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var) do
      stat = if stat_str == "power", do: :power, else: :toughness
      {:ok, {:sum_moved_stat, {:var, var}, stat}}
    end
  end

  def decode_value_ir(["count_distinct", key_str, subj_raw])
      when key_str in ["mana_value", "name"] do
    with {:ok, ds} <- decode_subject_ir(subj_raw) do
      key = if key_str == "mana_value", do: :mana_value, else: :name
      {:ok, {:count_distinct, key, ds}}
    end
  end

  def decode_value_ir(["spells_cast_before_this_turn", subj_raw, pred_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw),
         {:ok, dpred} <- decode_predicate_ir(pred_raw) do
      {:ok, {:spells_cast_before_this_turn, ds, dpred}}
    end
  end

  def decode_value_ir(["add", a_raw, b_raw]) do
    with {:ok, da} <- decode_value_ir(a_raw),
         {:ok, db} <- decode_value_ir(b_raw) do
      {:ok, {:add, da, db}}
    end
  end

  def decode_value_ir(["mul", a_raw, b_raw]) do
    with {:ok, da} <- decode_value_ir(a_raw),
         {:ok, db} <- decode_value_ir(b_raw) do
      {:ok, {:mul, da, db}}
    end
  end

  def decode_value_ir(["count", subj_raw]) do
    with {:ok, ds} <- decode_subject_ir(subj_raw), do: {:ok, {:count, ds}}
  end

  def decode_value_ir(["count_destroyed", ["var", var_str], pred_raw]) when is_binary(var_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, dpred} <- decode_predicate_ir(pred_raw) do
      {:ok, {:count_destroyed, {:var, var}, dpred}}
    end
  end

  def decode_value_ir(["count_moved", ["var", var_str], pred_raw, dest_str])
      when is_binary(var_str) and is_binary(dest_str) do
    with {:ok, var} <- fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var),
         {:ok, dpred} <- decode_predicate_ir(pred_raw),
         {:ok, dest} <- fetch_closed(Tables.zone_dest_atoms(), dest_str, :unknown_zone_dest) do
      {:ok, {:count_moved, {:var, var}, dpred, dest}}
    end
  end

  def decode_value_ir(["if", cond_raw, then_raw, else_raw]) do
    with {:ok, dc} <- decode_cond_ir(cond_raw),
         {:ok, dt} <- decode_value_ir(then_raw),
         {:ok, de} <- decode_value_ir(else_raw) do
      {:ok, {:if, dc, dt, de}}
    end
  end

  def decode_value_ir(["object_stat", ["counters", kind_raw], subj]) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:object_stat, {:counters, dk}, ds}}
    end
  end

  def decode_value_ir(["object_stat", stat_str, subj]) when is_binary(stat_str) do
    with {:ok, stat} <- fetch_closed(Tables.object_stat_atoms(), stat_str, :unknown_object_stat),
         {:ok, ds} <- decode_subject_ir(subj) do
      {:ok, {:object_stat, stat, ds}}
    end
  end

  def decode_value_ir(["life_total", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:life_total, ds}}
  end

  def decode_value_ir(["starting_life", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:starting_life, ds}}
  end

  def decode_value_ir(["life_gained_this_turn", subj]) do
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:life_gained_this_turn, ds}}
  end

  def decode_value_ir(["sum_stat", stat_str, subj]) when stat_str in ["power", "toughness"] do
    stat = if stat_str == "power", do: :power, else: :toughness
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:sum_stat, stat, ds}}
  end

  def decode_value_ir(["max_stat", stat_str, subj]) when stat_str in ["power", "toughness"] do
    stat = if stat_str == "power", do: :power, else: :toughness
    with {:ok, ds} <- decode_subject_ir(subj), do: {:ok, {:max_stat, stat, ds}}
  end

  def decode_value_ir(["count_card_types", scope_raw]) when is_binary(scope_raw) do
    case decode_slot_ref(scope_raw) do
      {:ok, ref} ->
        {:ok, {:count_card_types, ref}}

      :not_ref ->
        with {:ok, scope} <-
               fetch_closed(
                 %{
                   "all_graveyards" => :all_graveyards,
                   "your_graveyard" => :your_graveyard,
                   "opponents_graveyards" => :opponents_graveyards
                 },
                 scope_raw,
                 :unknown_gy_card_types_scope
               ) do
          {:ok, {:count_card_types, scope}}
        end
    end
  end

  def decode_value_ir(other), do: {:error, {:invalid_value_ir, other}}

  defp decode_value_atom_ir("x"), do: {:ok, :x}

  defp decode_value_atom_ir("ability_resolution_count_this_turn"),
    do: {:ok, :ability_resolution_count_this_turn}

  defp decode_value_atom_ir("convoked_count"), do: {:ok, :convoked_count}
  defp decode_value_atom_ir("snow_mana_spent"), do: {:ok, :snow_mana_spent}
  defp decode_value_atom_ir("triggering_damage_amount"), do: {:ok, :triggering_damage_amount}
  defp decode_value_atom_ir("triggering_life_amount"), do: {:ok, :triggering_life_amount}
  defp decode_value_atom_ir("triggering_event_amount"), do: {:ok, :triggering_event_amount}
  defp decode_value_atom_ir(str), do: {:error, {:invalid_value_ir, str}}

  @doc """
  Decodes a predefined token kind (`"$slot"` or a closed atom from
  `Preme.Templates.Decoder.Tables.predefined_token_atoms/0`, CR 111.10).
  """
  def decode_predefined_token_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.predefined_token_atoms(), str, :unknown_predefined_token)
    end
  end

  def decode_predefined_token_ir(other), do: {:error, {:invalid_predefined_token_ir, other}}

  @doc """
  Decodes a counter kind string (`"$slot"` or a counter name recognized by
  `Preme.Characteristics.valid_counter_kind_slot?/1` or
  `Preme.Characteristics.valid_player_counter_kind?/1`, CR 122.1).
  """
  def decode_counter_kind_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} ->
        {:ok, ref}

      :not_ref ->
        if Characteristics.valid_counter_kind_slot?(str) or
             Characteristics.valid_player_counter_kind?(str),
           do: {:ok, str},
           else: {:error, {:unknown_counter_kind, str}}
    end
  end

  def decode_counter_kind_ir(other), do: {:error, {:invalid_counter_kind_ir, other}}

  @doc """
  Decodes an optional counter kind, returning `{:ok, nil}` for `nil`.
  """
  def decode_optional_counter_kind(nil), do: {:ok, nil}
  def decode_optional_counter_kind(raw), do: decode_counter_kind_ir(raw)

  @doc """
  Reads an optional boolean key from `raw` (defaulting to `false`), returning
  `{:error, {err_tag, val}}` if a non-boolean value is supplied.
  """
  def decode_bool_opt(raw, key, err_tag) do
    val = Map.get(raw, key, false)
    if is_boolean(val), do: {:ok, val}, else: {:error, {err_tag, val}}
  end

  @doc """
  Decodes an optional positive integer or `$slot` reference, returning
  `{:ok, nil}` for `nil`.
  """
  def decode_optional_pos_int_or_ref(nil), do: {:ok, nil}
  def decode_optional_pos_int_or_ref(raw), do: decode_pos_int_or_ref(raw)

  @doc """
  Decodes a positive integer (`n > 0`) or a `$slot` reference.
  """
  def decode_pos_int_or_ref(n) when is_integer(n) and n > 0, do: {:ok, n}

  def decode_pos_int_or_ref(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_pos_int_or_ref)

  def decode_pos_int_or_ref(other), do: {:error, {:invalid_pos_int_or_ref, other}}

  @doc """
  Decodes an optional non-negative integer (`n >= 0`) or `$slot` reference,
  returning `{:ok, nil}` for `nil`.
  """
  def decode_optional_non_neg_int_or_ref(nil), do: {:ok, nil}
  def decode_optional_non_neg_int_or_ref(n) when is_integer(n) and n >= 0, do: {:ok, n}

  def decode_optional_non_neg_int_or_ref(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_token_pt_ir)

  def decode_optional_non_neg_int_or_ref(other), do: {:error, {:invalid_token_pt_ir, other}}
end
