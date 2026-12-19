defmodule Preme.Templates.Decoder.Replacements do
  @moduledoc false
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  alias Preme.Templates.Decoder.Tables

  import Preme.Templates.Decoder.Expressions,
    only: [
      decode_counter_kind_ir: 1,
      decode_pos_int_or_ref: 1,
      decode_predicate_ir: 1,
      decode_value_ir: 1
    ]

  import Preme.Templates.Decoder.Fields, only: [decode_slot_ref: 1, fetch_closed: 3]

  def decode_replacement_pattern(["damage", %{} = spec]) do
    allowed = ["source", "recipient", "source_or_recipient", "combat"]

    conflict? =
      Map.has_key?(spec, "source_or_recipient") and
        (Map.has_key?(spec, "source") or Map.has_key?(spec, "recipient"))

    with [] <- Map.keys(spec) -- allowed,
         true <- not conflict? || {:error, {:conflicting_damage_pattern_keys, spec}},
         {:ok, source} <- decode_pattern_pred(Map.get(spec, "source", "any")),
         {:ok, recipient} <- decode_pattern_pred(Map.get(spec, "recipient", "any")),
         {:ok, combat} <- decode_combat_flag(Map.get(spec, "combat", "any")) do
      base = %{source: source, recipient: recipient, combat: combat}

      case Map.fetch(spec, "source_or_recipient") do
        :error -> {:ok, {:damage, base}}
        {:ok, "self"} -> {:ok, {:damage, %{source_or_recipient: :self, combat: combat}}}
        {:ok, other} -> {:error, {:invalid_source_or_recipient, other}}
      end
    else
      extra when is_list(extra) -> {:error, {:unknown_damage_pattern_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_replacement_pattern(["gain_life", "you"]), do: {:ok, {:gain_life, :you}}
  def decode_replacement_pattern(["create_tokens", "you"]), do: {:ok, {:create_tokens, :you}}

  def decode_replacement_pattern(["enters", raw_pred]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred), do: {:ok, {:enters, pred}}
  end

  def decode_replacement_pattern(["put_counters", raw_pred]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred), do: {:ok, {:put_counters, pred}}
  end

  def decode_replacement_pattern(["put_counters_by", actor_str, recipient_raw, kind_raw])
      when is_binary(actor_str) do
    with {:ok, actor} <- fetch_closed(Tables.caster_atoms(), actor_str, :invalid_counter_actor),
         {:ok, recipient} <-
           if(recipient_raw == "permanent_or_player",
             do: {:ok, :permanent_or_player},
             else: decode_predicate_ir(recipient_raw)
           ),
         {:ok, kind} <-
           if(kind_raw == "any", do: {:ok, :any}, else: decode_counter_kind_ir(kind_raw)) do
      {:ok, {:put_counters_by, actor, recipient, kind}}
    end
  end

  def decode_replacement_pattern(["explore", raw_pred]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred), do: {:ok, {:explore, pred}}
  end

  def decode_replacement_pattern(["zone_move", %{"to" => to_str} = spec]) do
    with [] <- Map.keys(spec) -- ["object", "from", "to"],
         {:ok, to} <- fetch_closed(Tables.zone_atoms(), to_str, :unknown_zone),
         {:ok, from} <- decode_from_zone(Map.get(spec, "from", "any")),
         {:ok, object} <- decode_pattern_pred(Map.get(spec, "object", "any")) do
      {:ok, {:zone_move, %{object: object, from: from, to: to}}}
    else
      extra when is_list(extra) -> {:error, {:unknown_zone_move_pattern_keys, extra}}
      {:error, _} = err -> err
    end
  end

  def decode_replacement_pattern(["discard", %{"object" => "self", "by" => "opponent"} = spec]) do
    case Map.keys(spec) -- ["object", "by"] do
      [] -> {:ok, {:discard, %{object: :self, by: :opponent}}}
      extra -> {:error, {:unknown_discard_pattern_keys, extra}}
    end
  end

  def decode_replacement_pattern(other), do: {:error, {:invalid_replacement_pattern, other}}

  defp decode_from_zone("any"), do: {:ok, :any}
  defp decode_from_zone(str), do: fetch_closed(Tables.zone_atoms(), str, :unknown_zone)

  defp decode_pattern_pred("any"), do: {:ok, :any}
  defp decode_pattern_pred("affected"), do: {:ok, :affected}
  defp decode_pattern_pred(raw), do: decode_predicate_ir(raw)

  defp decode_combat_flag("any"), do: {:ok, :any}
  defp decode_combat_flag(b) when is_boolean(b), do: {:ok, b}

  defp decode_combat_flag(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> {:error, {:invalid_combat_flag, str}}
    end
  end

  defp decode_combat_flag(other), do: {:error, {:invalid_combat_flag, other}}

  def decode_replacement_modification("$" <> name = ref) when name != "", do: decode_slot_ref(ref)
  def decode_replacement_modification("prevent"), do: {:ok, :prevent}
  def decode_replacement_modification("enters_tapped"), do: {:ok, :enters_tapped}
  def decode_replacement_modification("halve_floor"), do: {:ok, :halve_floor}

  def decode_replacement_modification(["prevent_amount", raw_n]) do
    with {:ok, n} <- decode_pos_int_or_ref(raw_n), do: {:ok, {:prevent_amount, n}}
  end

  def decode_replacement_modification([tag, raw_n])
      when tag in ["multiply_amount", "add_amount"] do
    with {:ok, n} <- decode_value_ir(raw_n) do
      {:ok, {if(tag == "multiply_amount", do: :multiply_amount, else: :add_amount), n}}
    end
  end

  def decode_replacement_modification(["redirect", "exile"]), do: {:ok, {:redirect, :exile}}

  def decode_replacement_modification([
        "redirect",
        "battlefield",
        %{"controller" => "owner"} = opts
      ]) do
    case Map.keys(opts) -- ["controller"] do
      [] -> {:ok, {:redirect, :battlefield, %{controller: :owner}}}
      _ -> {:error, {:invalid_redirect_opts, opts}}
    end
  end

  def decode_replacement_modification(["redirect", "owner_library", %{} = opts]) do
    extra = Map.keys(opts) -- ["reveal", "shuffle"]
    rev? = Map.get(opts, "reveal", false)
    shuf? = Map.get(opts, "shuffle", false)

    if extra == [] and is_boolean(rev?) and is_boolean(shuf?) do
      {:ok, {:redirect, :owner_library, %{reveal?: rev?, shuffle?: shuf?}}}
    else
      {:error, {:invalid_redirect_opts, opts}}
    end
  end

  def decode_replacement_modification(["enters_with_counters", kind_raw, count_raw]) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, {:enters_with_counters, dk, dc}}
    end
  end

  def decode_replacement_modification(other),
    do: {:error, {:invalid_replacement_modification, other}}
end
