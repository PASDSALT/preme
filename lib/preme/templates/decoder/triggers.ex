defmodule Preme.Templates.Decoder.Triggers do
  @moduledoc """
  Decodes YAML activated and triggered ability prefix envelopes, trigger events,
  trigger filters, and optional triggered-ability qualifiers into IR maps/tuples.

  Called by `Preme.Templates.Loader` when decoding `prefixes.yaml` envelopes
  (`decode_envelope/1`) and by `Preme.Templates.Decoder.Instructions` when
  decoding full triggered abilities in `abilities.yaml` (`decode_trigger_event/1`,
  `decode_trigger_filter/1`, and `decode_triggered_envelope_extras/1`). Clauses
  are recorded at compile time via `Preme.Templates.ClauseRecorder` for
  `Preme.Templates.Loader.__manifest_clauses__/0`.
  """
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  alias Preme.Templates.Decoder.Tables

  import Preme.Templates.Decoder.Costs,
    only: [decode_cost_list_ir: 1, decode_optional_timing: 1, decode_zone_list: 1]

  import Preme.Templates.Decoder.Expressions,
    only: [
      decode_bool_opt: 3,
      decode_optional_cond_ir: 1,
      decode_optional_counter_kind: 1,
      decode_optional_pos_int_or_ref: 1,
      decode_predicate_ir: 1,
      decode_predicate_ref_any: 1,
      decode_value_ir: 1
    ]

  import Preme.Templates.Decoder.Fields,
    only: [
      check_allowed_keys: 3,
      decode_optional_closed_or_ref: 3,
      decode_slot_ref: 1,
      fetch_closed: 3,
      maybe_put_non_nil: 3,
      maybe_put_true: 3
    ]

  @doc """
  Decodes a `prefixes.yaml` ability envelope for either an activated ability
  (CR 602.2: cost, source zones, optional timing, activation condition, mode
  count, and per-turn activation cap) or a triggered ability (CR 603.1: event,
  filter, optional intervening-if condition, source zones, and extra qualifiers).

  Both forms default `source_zones` to `[:battlefield]` and initialize
  `targets: []` to be populated when the prefix is paired with a clause body.
  """
  def decode_envelope(%{"kind" => "activated", "cost" => raw_cost} = raw) do
    raw_zones = Map.get(raw, "source_zones", ["battlefield"])
    raw_timing = Map.get(raw, "timing")

    with :ok <-
           check_allowed_keys(
             raw,
             [
               "kind",
               "cost",
               "source_zones",
               "timing",
               "activation_condition",
               "max_per_turn",
               "mode_count"
             ],
             :unknown_envelope_keys
           ),
         {:ok, cost} <- decode_cost_list_ir(raw_cost),
         {:ok, zones} <- decode_zone_list(raw_zones),
         {:ok, timing} <- decode_optional_timing(raw_timing),
         {:ok, act_cond} <- decode_optional_cond_ir(Map.get(raw, "activation_condition")),
         {:ok, mode_count} <- decode_optional_pos_int_or_ref(Map.get(raw, "mode_count")),
         {:ok, max_pt} <- decode_optional_pos_int_or_ref(Map.get(raw, "max_per_turn")) do
      base =
        %{kind: :activated, cost: cost, targets: [], source_zones: zones}
        |> maybe_put_non_nil(:timing, timing)
        |> maybe_put_non_nil(:activation_condition, act_cond)
        |> maybe_put_non_nil(:mode_count, mode_count)
        |> maybe_put_non_nil(:max_per_turn, max_pt)

      {:ok, base}
    end
  end

  def decode_envelope(%{"kind" => "triggered", "event" => raw_ev, "filter" => raw_filter} = raw) do
    with :ok <-
           check_allowed_keys(
             raw,
             [
               "kind",
               "event",
               "filter",
               "source_zones",
               "condition",
               "trigger_condition",
               "source_controller",
               "caster",
               "sacrificer",
               "during",
               "counter_kind",
               "by_you",
               "first_time_each_turn",
               "other_card",
               "other_filter"
             ],
             :unknown_envelope_keys
           ),
         {:ok, ev} <- decode_trigger_event(raw_ev),
         {:ok, filter} <- decode_trigger_filter(raw_filter),
         {:ok, condition} <- decode_optional_cond_ir(Map.get(raw, "condition")),
         {:ok, zones} <- decode_zone_list(Map.get(raw, "source_zones", ["battlefield"])),
         {:ok, extras} <- decode_triggered_envelope_extras(raw) do
      base = %{
        kind: :triggered,
        event: ev,
        filter: filter,
        condition: condition,
        targets: [],
        source_zones: zones
      }

      {:ok, Map.merge(base, extras)}
    end
  end

  def decode_envelope(other), do: {:error, {:invalid_prefix_envelope, other}}

  @doc """
  Decodes a trigger event specification from YAML into canonical trigger-event IR
  (CR 603.6).

  Supports bare event atoms from `Preme.Templates.Decoder.Tables.trigger_event_atoms/0`,
  `["damage", status, recipient]` (delegated to `Preme.IR.DamageTrigger.decode/2`),
  `["step_begins", step_or_ref]`, `["nth_card_drawn", n]`,
  `["attacks_with_count", n]`, and composite `["any_of", events]`.
  """
  def decode_trigger_event(str) when is_binary(str) do
    fetch_closed(Tables.trigger_event_atoms(), str, :unknown_trigger_event)
  end

  def decode_trigger_event(["damage", status, recipient]),
    do: Preme.IR.DamageTrigger.decode(status, recipient)

  def decode_trigger_event(["step_begins", step_raw]) when is_binary(step_raw) do
    case decode_slot_ref(step_raw) do
      {:ok, ref} ->
        {:ok, {:step_begins, ref}}

      :not_ref ->
        with {:ok, s} <- fetch_closed(Tables.step_atoms(), step_raw, :unknown_step),
             do: {:ok, {:step_begins, s}}
    end
  end

  def decode_trigger_event(["nth_card_drawn", n_raw]) do
    with {:ok, n} <- decode_value_ir(n_raw), do: {:ok, {:nth_card_drawn, n}}
  end

  def decode_trigger_event(["attacks_with_count", n_raw]) do
    with {:ok, n} <- decode_value_ir(n_raw), do: {:ok, {:attacks_with_count, n}}
  end

  def decode_trigger_event(["any_of", list]) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case decode_trigger_event(item) do
        {:ok, ev} -> {:cont, {:ok, acc ++ [ev]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, evs} -> {:ok, {:any_of, evs}}
      {:error, _} = err -> err
    end
  end

  def decode_trigger_event(other), do: {:error, {:unknown_trigger_event, other}}

  @doc """
  Decodes a trigger event filter into a `$slot` reference, a closed atom from
  `Preme.Templates.Decoder.Tables.trigger_filter_atoms/0`, or
  `{:predicate, pred_ir}`.
  """
  def decode_trigger_filter(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.trigger_filter_atoms(), str, :unknown_trigger_filter)
    end
  end

  def decode_trigger_filter(["predicate", raw_pred]) do
    with {:ok, pred} <- decode_predicate_ir(raw_pred) do
      {:ok, {:predicate, pred}}
    end
  end

  def decode_trigger_filter(other), do: {:error, {:invalid_trigger_filter, other}}

  @source_controller_atoms %{"opponent" => :opponent, "you" => :you}
  @sacrificer_atoms %{"controller" => :controller, "opponent" => :opponent, "any" => :any}

  @doc """
  Decodes optional triggered-ability qualifier fields from a YAML envelope or
  ability map (such as `trigger_condition`, `source_controller`, `caster`,
  `sacrificer`, `during`, `counter_kind`, `other_filter`, and boolean flags
  `by_you`, `first_time_each_turn`, `other_card`, `echo`, and
  `cumulative_upkeep`).

  Only non-nil fields and `true` flags are emitted in the returned map. Callers
  are responsible for validating allowed keys before invoking this helper.
  """
  def decode_triggered_envelope_extras(raw) do
    with {:ok, trigger_condition} <- decode_optional_cond_ir(Map.get(raw, "trigger_condition")),
         {:ok, source_controller} <-
           decode_optional_closed_or_ref(
             Map.get(raw, "source_controller"),
             @source_controller_atoms,
             :unknown_source_controller
           ),
         {:ok, caster} <-
           decode_optional_closed_or_ref(
             Map.get(raw, "caster"),
             Tables.caster_atoms(),
             :unknown_caster
           ),
         {:ok, sacrificer} <-
           decode_optional_closed_or_ref(
             Map.get(raw, "sacrificer"),
             @sacrificer_atoms,
             :unknown_sacrificer
           ),
         {:ok, during} <-
           decode_optional_closed_or_ref(
             Map.get(raw, "during"),
             Tables.during_atoms(),
             :unknown_during
           ),
         {:ok, counter_kind} <- decode_optional_counter_kind(Map.get(raw, "counter_kind")),
         {:ok, by_you?} <- decode_bool_opt(raw, "by_you", :invalid_by_you_flag),
         {:ok, first_time?} <-
           decode_bool_opt(raw, "first_time_each_turn", :invalid_first_time_flag),
         {:ok, other_card?} <-
           decode_bool_opt(raw, "other_card", :invalid_other_card_flag),
         {:ok, echo?} <- decode_bool_opt(raw, "echo", :invalid_echo_flag),
         {:ok, cum_upkeep?} <-
           decode_bool_opt(raw, "cumulative_upkeep", :invalid_cumulative_upkeep_flag),
         {:ok, other_filter} <-
           (case Map.get(raw, "other_filter") do
              nil -> {:ok, nil}
              raw_pred -> decode_predicate_ref_any(raw_pred)
            end) do
      extras =
        %{}
        |> maybe_put_non_nil(:trigger_condition, trigger_condition)
        |> maybe_put_non_nil(:source_controller, source_controller)
        |> maybe_put_non_nil(:caster, caster)
        |> maybe_put_non_nil(:sacrificer, sacrificer)
        |> maybe_put_non_nil(:during, during)
        |> maybe_put_non_nil(:counter_kind, counter_kind)
        |> maybe_put_non_nil(:other_filter, other_filter)
        |> maybe_put_true(:by_you?, by_you?)
        |> maybe_put_true(:first_time_each_turn?, first_time?)
        |> maybe_put_true(:other_card?, other_card?)
        |> maybe_put_true(:echo?, echo?)
        |> maybe_put_true(:cumulative_upkeep?, cum_upkeep?)

      {:ok, extras}
    end
  end
end
