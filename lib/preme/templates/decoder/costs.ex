defmodule Preme.Templates.Decoder.Costs do
  @moduledoc """
  Decodes YAML cost lists, mana specifications and spending restrictions,
  additional/alternative/reduction cost clauses, activation timings, zone lists,
  and keyword entries into canonical IR (CR 106.6, CR 118.1, CR 601.2f).

  Called by `Preme.Templates.Decoder.Instructions`,
  `Preme.Templates.Decoder.Triggers`, and `Preme.Templates.Decoder.Options`.
  Clauses are recorded at compile time via `Preme.Templates.ClauseRecorder` for
  `Preme.Templates.Loader.__manifest_clauses__/0`.
  """
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  alias Preme.Templates.Decoder.Tables

  import Preme.Templates.Decoder.Expressions,
    only: [
      decode_counter_kind_ir: 1,
      decode_pos_int_or_ref: 1,
      decode_predicate_ir: 1,
      decode_predicate_ref_any: 1,
      decode_slot_ref_only: 2,
      decode_value_ir: 1
    ]

  import Preme.Templates.Decoder.Fields,
    only: [
      check_allowed_keys: 3,
      decode_optional_closed_or_ref: 3,
      decode_slot_ref: 1,
      fetch_closed: 3,
      fetch_required_key: 3,
      maybe_put_non_nil: 3
    ]

  @doc """
  Decodes a cost list from YAML into IR (CR 118.1).

  Accepts a non-empty list of cost elements (tap, mana, loyalty, life,
  sacrifice, discard, exile, counter manipulation, energy, reveal, return,
  tapping objects), a `$slot` reference, or `["append_cost", base_cost, extra]`
  to extend a slot-bound cost list with an additional element.
  """
  def decode_cost_list_ir(["append_cost", list_raw, extra_raw]) do
    with {:ok, list_ref} <- decode_cost_list_ir(list_raw),
         {:ok, extra_elem} <- decode_cost_elem_ir(extra_raw) do
      {:ok, {:append_cost, list_ref, extra_elem}}
    end
  end

  def decode_cost_list_ir(str) when is_binary(str), do: decode_cost_ref(str)

  def decode_cost_list_ir(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_cost_elem_ir(elem) do
        {:ok, dec} -> {:cont, {:ok, acc ++ [dec]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def decode_cost_list_ir(other), do: {:error, {:invalid_cost_list_ir, other}}

  defp decode_cost_elem_ir("tap"), do: {:ok, :tap}
  defp decode_cost_elem_ir(["sacrifice", "self"]), do: {:ok, {:sacrifice, :self}}
  defp decode_cost_elem_ir(["exile", "self"]), do: {:ok, {:exile, :self}}

  defp decode_cost_elem_ir(["exile_from_graveyard", "self"]),
    do: {:ok, {:exile_from_graveyard, :self}}

  defp decode_cost_elem_ir(["return_to_hand", "self"]), do: {:ok, {:return_to_hand, :self}}

  defp decode_cost_elem_ir(["return_to_hand", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw),
         {:ok, n} <- decode_pos_int_or_ref(count_raw),
         do: {:ok, {:return_to_hand, pred, n}}
  end

  defp decode_cost_elem_ir(["exile_from_graveyard", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw),
         {:ok, n} <- decode_pos_int_or_ref(count_raw),
         do: {:ok, {:exile_from_graveyard, pred, n}}
  end

  defp decode_cost_elem_ir(["exile_permanent", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw),
         {:ok, n} <- decode_pos_int_or_ref(count_raw),
         do: {:ok, {:exile_permanent, pred, n}}
  end

  defp decode_cost_elem_ir(["add_counters_other", pred_raw, kind_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw),
         {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, n} <- decode_pos_int_or_ref(count_raw),
         do: {:ok, {:add_counters_other, pred, dk, n}}
  end

  defp decode_cost_elem_ir(["reveal_from_hand", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw),
         {:ok, n} <- decode_pos_int_or_ref(count_raw),
         do: {:ok, {:reveal_from_hand, pred, n}}
  end

  defp decode_cost_elem_ir(["tap_object", "grantor"]), do: {:ok, {:tap_object, :grantor}}

  defp decode_cost_elem_ir(["tap_objects", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:tap_objects, pred, n}}
    end
  end

  defp decode_cost_elem_ir(["tap_creatures_total_power", n_raw]) do
    with {:ok, dn} <- decode_value_ir(n_raw), do: {:ok, {:tap_creatures_total_power, dn}}
  end

  defp decode_cost_elem_ir(["sacrifice", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:sacrifice, pred, n}}
    end
  end

  defp decode_cost_elem_ir(["discard", "self"]), do: {:ok, {:discard, :self}}
  defp decode_cost_elem_ir("discard_hand"), do: {:ok, :discard_hand}

  defp decode_cost_elem_ir(["discard", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:discard, pred, n}}
    end
  end

  defp decode_cost_elem_ir(["discard_random", pred_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:discard_random, pred, n}}
    end
  end

  defp decode_cost_elem_ir(["remove_counters", "self", kind_raw, count_raw]) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:remove_counters, :self, dk, n}}
    end
  end

  defp decode_cost_elem_ir(["add_counters", "self", kind_raw, count_raw]) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:add_counters, :self, dk, n}}
    end
  end

  defp decode_cost_elem_ir(["remove_counters_among", pred_raw, "any", count_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:remove_counters_among, pred, :any, n}}
    end
  end

  defp decode_cost_elem_ir(["remove_counters_among", pred_raw, kind_raw, count_raw]) do
    with {:ok, pred} <- decode_predicate_ir(pred_raw),
         {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, n} <- decode_value_ir(count_raw) do
      {:ok, {:remove_counters_among, pred, dk, n}}
    end
  end

  defp decode_cost_elem_ir(["pay_energy", n_raw]) do
    with {:ok, n} <- decode_value_ir(n_raw), do: {:ok, {:pay_energy, n}}
  end

  defp decode_cost_elem_ir("reveal_self_from_hand"), do: {:ok, :reveal_self_from_hand}

  defp decode_cost_elem_ir(["return_unblocked_attacker", n_raw]) do
    with {:ok, n} <- decode_value_ir(n_raw), do: {:ok, {:return_unblocked_attacker, n}}
  end

  defp decode_cost_elem_ir(["mana", "chosen_x"]), do: {:ok, {:mana, :chosen_x}}
  defp decode_cost_elem_ir(["mana", "card_mana_cost"]), do: {:ok, {:mana, :card_mana_cost}}

  # Literal mana strings ("{2}{G}", etc.) are parsed at template load time via
  # Preme.ManaCost.parse/1 so invalid mana symbols fail fast during loading.
  defp decode_cost_elem_ir(["mana", "{" <> _ = literal]) do
    with {:ok, cost} <- Preme.ManaCost.parse(literal), do: {:ok, {:mana, cost}}
  end

  defp decode_cost_elem_ir(["mana", ref]) when is_binary(ref) do
    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_mana_cost_ref), do: {:ok, {:mana, r}}
  end

  defp decode_cost_elem_ir(["mana", %{"X" => n} = m])
       when is_integer(n) and n > 0 and map_size(m) == 1 do
    {:ok, {:mana, %{X: n}}}
  end

  defp decode_cost_elem_ir(["loyalty", ref]) when is_binary(ref) do
    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_loyalty_cost_ref),
         do: {:ok, {:loyalty, r}}
  end

  defp decode_cost_elem_ir(["pay_life", n]) when is_integer(n) and n > 0,
    do: {:ok, {:pay_life, n}}

  defp decode_cost_elem_ir(["pay_life", ref]) when is_binary(ref) do
    with {:ok, r} <- decode_slot_ref_only(ref, :invalid_pay_life_ref), do: {:ok, {:pay_life, r}}
  end

  defp decode_cost_elem_ir(other), do: {:error, {:invalid_cost_elem_ir, other}}

  @doc """
  Decodes an optional activation-timing restriction (`nil`, `"sorcery"`, or
  `"instant"`, CR 602.5d) via `Preme.Templates.Decoder.Tables.timing_atoms/0`.
  """
  def decode_optional_timing(nil), do: {:ok, nil}

  def decode_optional_timing(str) when is_binary(str) do
    fetch_closed(Tables.timing_atoms(), str, :unknown_timing)
  end

  def decode_optional_timing(other), do: {:error, {:invalid_timing, other}}

  @doc """
  Decodes a required `$slot` cost reference, returning `{:ok, {:slot_ref, name}}`
  or `{:error, {:invalid_cost_ref, value}}`.
  """
  def decode_cost_ref(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> {:error, {:invalid_cost_ref, str}}
    end
  end

  def decode_cost_ref(other), do: {:error, {:invalid_cost_ref, other}}

  @doc """
  Decodes a list of zone name strings into zone atoms via
  `Preme.Templates.Decoder.Tables.zone_atoms/0`.
  """
  def decode_zone_list(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn z, {:ok, acc} ->
      case fetch_closed(Tables.zone_atoms(), z, :unknown_zone) do
        {:ok, atom} -> {:cont, {:ok, acc ++ [atom]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def decode_zone_list(other), do: {:error, {:invalid_zone_list, other}}

  @doc """
  Decodes a mana specification for `add_mana` / `add_mana_choice` ops.

  Accepts `["chosen", "color"]`, a `$slot` reference, a single mana symbol
  string (`"W"`, `"U"`, `"B"`, `"R"`, `"G"`, `"C"`), or a map of mana symbols
  to positive integer amounts.
  """
  def decode_mana_spec(["chosen", "color"]), do: {:ok, {:chosen, :color}}

  def decode_mana_spec(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.mana_atoms(), str, :unknown_mana_type)
    end
  end

  def decode_mana_spec(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      with {:ok, mt} <- fetch_closed(Tables.mana_atoms(), k, :unknown_mana_type),
           true <- (is_integer(v) and v > 0) || {:error, {:invalid_mana_amount, v}} do
        {:cont, {:ok, Map.put(acc, mt, v)}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def decode_mana_spec(other), do: {:error, {:invalid_mana_spec, other}}

  @doc """
  Decodes a list of mana specifications via `decode_mana_spec/1`.
  """
  def decode_mana_list(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case decode_mana_spec(item) do
        {:ok, v} -> {:cont, {:ok, acc ++ [v]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc """
  Decodes a mana spending restriction (`only_for`) into IR (CR 106.6).

  Accepts a non-empty map with `"spell"` and/or `"ability_source"` predicates,
  `["forbid_spell", pred]`, or a bare predicate / `$slot` reference.
  """
  def decode_mana_restriction_ir(%{} = spec) when not is_struct(spec) do
    allowed = ["spell", "ability_source"]

    with [] <- Map.keys(spec) -- allowed,
         true <- map_size(spec) > 0 || {:error, {:empty_mana_restriction, spec}},
         {:ok, spell_p} <-
           (case Map.fetch(spec, "spell") do
              :error -> {:ok, nil}
              {:ok, raw} -> decode_predicate_ref_any(raw)
            end),
         {:ok, ab_p} <-
           (case Map.fetch(spec, "ability_source") do
              :error -> {:ok, nil}
              {:ok, raw} -> decode_predicate_ref_any(raw)
            end) do
      res = %{}
      res = if is_nil(spell_p), do: res, else: Map.put(res, :spell, spell_p)
      res = if is_nil(ab_p), do: res, else: Map.put(res, :ability_source, ab_p)
      {:ok, res}
    else
      extra when is_list(extra) -> {:error, {:unknown_mana_restriction_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_mana_restriction_ir(["forbid_spell", pred_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw) do
      {:ok, {:forbid_spell, pred}}
    end
  end

  def decode_mana_restriction_ir(raw), do: decode_predicate_ref_any(raw)

  @doc """
  Decodes the list of alternative actions for an `unless_player_acts`
  instruction. Each entry is either a `$slot` reference or a map specifying
  `"option"`, `"kind"` (`"sacrifice"` or `"discard"`), `"filter"`, and
  `"count"`.
  """
  def decode_unless_alts_ir(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_unless_alt_entry_ir(elem) do
        {:ok, dec} -> {:cont, {:ok, acc ++ [dec]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp decode_unless_alt_entry_ir(elem) when is_binary(elem) do
    case decode_slot_ref(elem) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> {:error, {:invalid_unless_alt_ref, elem}}
    end
  end

  @unless_kind_atoms %{"sacrifice" => :sacrifice, "discard" => :discard}

  defp decode_unless_alt_entry_ir(%{} = raw) when not is_struct(raw) do
    with :ok <-
           check_allowed_keys(
             raw,
             ["option", "kind", "filter", "count"],
             :unknown_unless_alt_keys
           ),
         {:ok, opt_str} <- fetch_required_key(raw, "option", :missing_unless_alt_key),
         {:ok, kind_str} <- fetch_required_key(raw, "kind", :missing_unless_alt_key),
         {:ok, pred_raw} <- fetch_required_key(raw, "filter", :missing_unless_alt_key),
         {:ok, count_raw} <- fetch_required_key(raw, "count", :missing_unless_alt_key),
         {:ok, opt} <- fetch_closed(@unless_kind_atoms, opt_str, :invalid_unless_alt_option),
         {:ok, kind} <- fetch_closed(@unless_kind_atoms, kind_str, :invalid_unless_alt_kind),
         {:ok, filter} <- decode_predicate_ref_any(pred_raw),
         {:ok, count} <- decode_pos_int_or_ref(count_raw) do
      {:ok, %{option: opt, kind: kind, filter: filter, count: count}}
    end
  end

  defp decode_unless_alt_entry_ir(other), do: {:error, {:invalid_unless_alt_ref, other}}

  @doc """
  Decodes the mutually exclusive `"mana"` (slot reference) or `"amount"`
  (value expression) payload for a `cost_reduction` ability (CR 601.2f).
  """
  def decode_cost_reduction_base(raw_mana, nil, _raw) when not is_nil(raw_mana) do
    with {:ok, m} <- decode_cost_ref(raw_mana),
         do: {:ok, %{kind: :cost_reduction, mana: m}}
  end

  def decode_cost_reduction_base(nil, raw_amount, _raw) when not is_nil(raw_amount) do
    with {:ok, a} <- decode_value_ir(raw_amount),
         do: {:ok, %{kind: :cost_reduction, amount: a}}
  end

  def decode_cost_reduction_base(_raw_mana, _raw_amount, raw),
    do: {:error, {:invalid_cost_reduction_ir, raw}}

  @additional_cost_choice_ids %{
    "sacrifice" => :sacrifice,
    "discard" => :discard,
    "pay" => :pay,
    "pay_life" => :pay_life,
    "exile" => :exile,
    "reveal" => :reveal,
    "return" => :return,
    "put_counter" => :put_counter
  }

  @doc """
  Decodes one branch of a modal `additional_cost` choice (`"$slot"` or a map
  with required `"cost"` and optional choice `"id"`).
  """
  def decode_additional_cost_choice_entry(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_additional_cost_choice_entry)

  def decode_additional_cost_choice_entry(%{"cost" => raw_cost} = raw)
      when not is_struct(raw) do
    with :ok <- check_allowed_keys(raw, ["cost", "id"], :unknown_additional_cost_choice_keys),
         {:ok, cost} <- decode_cost_list_ir(raw_cost),
         {:ok, id} <-
           decode_optional_closed_or_ref(
             Map.get(raw, "id"),
             @additional_cost_choice_ids,
             :invalid_additional_cost_choice_id
           ) do
      {:ok, maybe_put_non_nil(%{cost: cost}, :id, id)}
    end
  end

  def decode_additional_cost_choice_entry(other),
    do: {:error, {:invalid_additional_cost_choice_entry, other}}

  @doc """
  Decodes a single keyword entry used in token specs, layer 6 keyword grants,
  and copy exceptions.

  Supports `"bloodthirst_x"`, `$slot` references, bare keyword atoms from
  `Preme.Templates.Decoder.Tables.keyword_atoms/0`, and parameterized forms
  (`bloodthirst`, `toxic`, `backup`, `crew`, `ward`, `hexproof_from`, and
  `["protection", "everything"]`).
  """
  def decode_keyword_entry_ir("bloodthirst_x"), do: {:ok, :bloodthirst_x}

  def decode_keyword_entry_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.keyword_atoms(), str, :unknown_keyword_atom)
    end
  end

  def decode_keyword_entry_ir(["bloodthirst", n_raw]) do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw), do: {:ok, {:bloodthirst, n}}
  end

  def decode_keyword_entry_ir(["toxic", n_raw]) do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw), do: {:ok, {:toxic, n}}
  end

  def decode_keyword_entry_ir(["backup", n_raw]) do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw), do: {:ok, {:backup, n}}
  end

  def decode_keyword_entry_ir(["crew", n_raw]) do
    with {:ok, n} <- decode_pos_int_or_ref(n_raw), do: {:ok, {:crew, n}}
  end

  def decode_keyword_entry_ir(["ward", costs_raw]) do
    with {:ok, costs} <- decode_cost_list_ir(costs_raw), do: {:ok, {:ward, costs}}
  end

  def decode_keyword_entry_ir(["hexproof_from", pred_raw]) do
    with {:ok, pred} <- decode_predicate_ref_any(pred_raw), do: {:ok, {:hexproof_from, pred}}
  end

  def decode_keyword_entry_ir(["protection", "everything"]),
    do: {:ok, {:protection, :everything}}

  def decode_keyword_entry_ir(other), do: {:error, {:invalid_keyword_entry_ir, other}}
end
