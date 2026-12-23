defmodule Preme.Templates.Decoder.Options do
  @moduledoc """
  Decodes structured option maps, durations, token specifications, layer 4
  type-change specs, and auxiliary scalar/list fields for effect instructions.

  Called by `Preme.Templates.Decoder.Instructions` when decoding options for
  ops such as `look_top_and_pick`, `choose_and_move`, `search_library`,
  `cast_from_objects`, `create_token`, `manifest`, `create_delayed_trigger`,
  and continuous/prevention `register_effect` instructions. Clauses are
  recorded at compile time via `Preme.Templates.ClauseRecorder` for
  `Preme.Templates.Loader.__manifest_clauses__/0`.
  """
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  alias Preme.Subtypes
  alias Preme.Templates.Decoder.Tables
  alias Preme.Templates.Instantiator
  import Preme.Templates.Decoder.Costs, only: [decode_keyword_entry_ir: 1]

  import Preme.Templates.Decoder.Expressions,
    only: [
      decode_bool_opt: 3,
      decode_counter_kind_ir: 1,
      decode_optional_non_neg_int_or_ref: 1,
      decode_pos_int_or_ref: 1,
      decode_predicate_ref_any: 1,
      decode_slot_ref_only: 2,
      decode_subject_ir: 1,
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

  @doc """
  Decodes the options map for a `look_top_and_pick` instruction.

  Defaults `max` to `1`, `destination` to `:hand`, `reveal` and `reveal_all` to
  `false`, `up_to` to `true`, and `rest_destination` to `:bottom_random`.
  """
  def decode_look_pick_opts(opts_raw) when is_map(opts_raw) do
    allowed = [
      "max",
      "up_to",
      "destination",
      "reveal",
      "reveal_all",
      "rest_destination",
      "max_mv",
      "library_owner"
    ]

    with :ok <- check_allowed_keys(opts_raw, allowed, :unknown_look_pick_opt_keys),
         {:ok, max} <- decode_look_pick_max(Map.get(opts_raw, "max", 1)),
         {:ok, dest} <-
           fetch_closed(
             Tables.search_dest_atoms(),
             Map.get(opts_raw, "destination", "hand"),
             :unknown_search_dest
           ),
         {:ok, reveal?, reveal_all?, up_to?} <- decode_look_pick_booleans(opts_raw),
         {:ok, rest_dest} <-
           decode_rest_destination(Map.get(opts_raw, "rest_destination", "bottom_random")),
         {:ok, max_mv} <- decode_optional_map_field(opts_raw, "max_mv", &decode_value_ir/1),
         {:ok, lib_owner} <-
           decode_optional_map_field(opts_raw, "library_owner", &decode_subject_ir/1) do
      # Runtime defaults :up_to? to true, so emit it only when explicitly false.
      base =
        %{max: max, destination: dest, reveal?: reveal?, rest_destination: rest_dest}
        |> maybe_put_true(:reveal_all?, reveal_all?)
        |> maybe_put_non_nil(:up_to?, if(up_to? == false, do: false, else: nil))
        |> maybe_put_non_nil(:max_mv, max_mv)
        |> maybe_put_non_nil(:library_owner, lib_owner)

      {:ok, base}
    end
  end

  defp decode_look_pick_max("any_number"), do: {:ok, :any_number}
  defp decode_look_pick_max(raw_max), do: decode_value_ir(raw_max)

  defp decode_look_pick_booleans(opts_raw) do
    reveal? = Map.get(opts_raw, "reveal", false)
    reveal_all? = Map.get(opts_raw, "reveal_all", false)
    up_to? = Map.get(opts_raw, "up_to", true)

    if is_boolean(reveal?) and is_boolean(reveal_all?) and is_boolean(up_to?) do
      {:ok, reveal?, reveal_all?, up_to?}
    else
      {:error, {:invalid_look_pick_booleans, opts_raw}}
    end
  end

  defp decode_rest_destination("bottom_random"), do: {:ok, :bottom_random}
  defp decode_rest_destination("graveyard"), do: {:ok, :graveyard}
  defp decode_rest_destination("top_any_order"), do: {:ok, :top_any_order}
  defp decode_rest_destination("bottom_any_order"), do: {:ok, :bottom_any_order}
  defp decode_rest_destination(other), do: {:error, {:unknown_rest_destination, other}}

  @doc """
  Decodes a continuous- or replacement-effect duration into a `$slot` reference
  or a closed atom from `Preme.Templates.Decoder.Tables.duration_atoms/0`
  (CR 611.2a).
  """
  def decode_duration_ir(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.duration_atoms(), str, :unknown_duration)
    end
  end

  def decode_duration_ir(other), do: {:error, {:invalid_duration_ir, other}}

  @doc """
  Decodes the options map for a `choose_and_move` instruction.

  Rejects combining `"min"` and `"up_to"`. When `"up_to"` is `true`, `:min` is
  set to `0`; when `"up_to"` is `false`, `:min` is locked to the decoded `:max`
  (defaulting to `1`) after all keys are processed.
  """
  def decode_choose_and_move_opts(opts_raw) do
    if Map.has_key?(opts_raw, "min") and Map.has_key?(opts_raw, "up_to") do
      {:error, {:conflicting_choose_and_move_opts, opts_raw}}
    else
      apply_choose_and_move_up_to(do_decode_choose_and_move_opts(opts_raw), opts_raw)
    end
  end

  defp apply_choose_and_move_up_to({:ok, decoded}, %{"up_to" => false}) do
    {:ok, Map.put(decoded, :min, Map.get(decoded, :max, 1))}
  end

  defp apply_choose_and_move_up_to(result, _opts_raw), do: result

  defp do_decode_choose_and_move_opts(opts_raw) do
    Enum.reduce_while(opts_raw, {:ok, %{}}, fn
      {"min", n}, {:ok, acc} when is_integer(n) and n >= 0 ->
        {:cont, {:ok, Map.put(acc, :min, n)}}

      {"min", str}, {:ok, acc} when is_binary(str) ->
        case decode_slot_ref(str) do
          {:ok, ref} -> {:cont, {:ok, Map.put(acc, :min, ref)}}
          _ -> {:halt, {:error, {:invalid_choose_and_move_opt, {"min", str}}}}
        end

      {"max", "any_number"}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, :max, :any_number)}}

      {"max", n}, {:ok, acc} when is_integer(n) and n > 0 ->
        {:cont, {:ok, Map.put(acc, :max, n)}}

      {"max", str}, {:ok, acc} when is_binary(str) ->
        case decode_slot_ref(str) do
          {:ok, ref} -> {:cont, {:ok, Map.put(acc, :max, ref)}}
          _ -> {:halt, {:error, {:invalid_choose_and_move_opt, {"max", str}}}}
        end

      {"tapped", b}, {:ok, acc} when is_boolean(b) ->
        {:cont, {:ok, Map.put(acc, :tapped?, b)}}

      {"up_to", true}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, :min, 0)}}

      {"up_to", false}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      {"prompt_reason", "return"}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, :prompt_reason, :return)}}

      {"prompt_reason", "choose"}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, :prompt_reason, :choose)}}

      {"exclude_from_var", ["var", var_str, "controller"]}, {:ok, acc} when is_binary(var_str) ->
        case fetch_closed(Tables.let_var_atoms(), var_str, :unknown_let_var) do
          {:ok, var} -> {:cont, {:ok, Map.put(acc, :exclude_from_var, {:var, var, :controller})}}
          err -> {:halt, err}
        end

      other, _ ->
        {:halt, {:error, {:invalid_choose_and_move_opt, other}}}
    end)
  end

  @delayed_step_filter_atoms %{
    "any" => :any,
    "you" => :you,
    "controller" => :controller,
    "opponent" => :opponent
  }

  @doc """
  Decodes the turn-owner filter for a step-based delayed trigger (`"any"`,
  `"you"`, `"controller"`, or `"opponent"`).
  """
  def decode_delayed_step_filter(f),
    do: fetch_closed(@delayed_step_filter_atoms, f, :invalid_delayed_step_filter)

  @doc """
  Decodes an optional subject expression, returning `{:ok, nil}` for `nil`.
  """
  def decode_optional_subject_ir(nil), do: {:ok, nil}
  def decode_optional_subject_ir(raw), do: decode_subject_ir(raw)

  @doc """
  Decodes an optional positive integer `min_turn_offset` for delayed triggers
  that wait past the current turn (e.g., "at the beginning of your next upkeep").
  """
  def decode_optional_min_turn_offset(nil), do: {:ok, nil}

  def decode_optional_min_turn_offset(n) when is_integer(n) and n > 0, do: {:ok, n}

  def decode_optional_min_turn_offset(other),
    do: {:error, {:invalid_min_turn_offset, other}}

  @doc """
  Decodes a combat-damage filter flag (`"any"`, a boolean, or a `$slot`
  reference) for prevention shields.
  """
  def decode_combat_flag_or_ref("any"), do: {:ok, :any}
  def decode_combat_flag_or_ref(true), do: {:ok, true}
  def decode_combat_flag_or_ref(false), do: {:ok, false}

  def decode_combat_flag_or_ref("$" <> name) when name != "" do
    {:ok, {:slot_ref, name}}
  end

  def decode_combat_flag_or_ref(other), do: {:error, {:invalid_combat_flag, other}}

  @doc """
  Decodes the mutually exclusive `"to"` (recipient) or `"from"` (source) party
  of a finite prevention shield (CR 615.7), returning `{:ok, :to | :from, subj}`.
  """
  def decode_prevention_party(%{"to" => _, "from" => _} = raw),
    do: {:error, {:ambiguous_prevention_party, raw}}

  def decode_prevention_party(%{"to" => to_raw}) do
    with {:ok, ds} <- decode_subject_ir(to_raw), do: {:ok, :to, ds}
  end

  def decode_prevention_party(%{"from" => from_raw}) do
    with {:ok, ds} <- decode_subject_ir(from_raw), do: {:ok, :from, ds}
  end

  def decode_prevention_party(raw), do: {:error, {:missing_prevention_party, raw}}

  @doc """
  Decodes a delayed trigger expiry policy (`"end_of_turn"` or `"never"`).
  """
  def decode_expiry("end_of_turn"), do: {:ok, :end_of_turn}
  def decode_expiry("never"), do: {:ok, :never}
  def decode_expiry(other), do: {:error, {:invalid_expiry, other}}

  @doc """
  Decodes a list of `[counter_kind, count]` pairs into `[{kind_ir, value_ir}]`
  tuples (e.g., counters placed when moving an object onto the battlefield).
  """
  def decode_counter_pairs(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      [kind_raw, count_raw], {:ok, acc} ->
        with {:ok, k} <- decode_counter_kind_ir(kind_raw),
             {:ok, n} <- decode_value_ir(count_raw) do
          {:cont, {:ok, acc ++ [{k, n}]}}
        else
          {:error, _} = err -> {:halt, err}
        end

      other, _ ->
        {:halt, {:error, {:invalid_counter_pair, other}}}
    end)
  end

  def decode_counter_pairs(other), do: {:error, {:invalid_counter_pairs, other}}

  @doc """
  Decodes a list of supertype strings via
  `Preme.Templates.Decoder.Tables.supertype_atoms/0`.
  """
  def decode_supertypes_ir(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn st, {:ok, acc} ->
      case fetch_closed(Tables.supertype_atoms(), st, :unknown_supertype) do
        {:ok, atom} -> {:cont, {:ok, acc ++ [atom]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc """
  Decodes a keyword list (`[]`, a `$slot` reference, or a list of keyword
  entries decoded via `Preme.Templates.Decoder.Costs.decode_keyword_entry_ir/1`).
  """
  def decode_keywords_ir([]), do: {:ok, []}

  def decode_keywords_ir(str) when is_binary(str) do
    decode_slot_ref_only(str, :invalid_keywords_ir)
  end

  def decode_keywords_ir(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn k, {:ok, acc} ->
      case decode_keyword_entry_ir(k) do
        {:ok, kw} -> {:cont, {:ok, acc ++ [kw]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def decode_keywords_ir(other), do: {:error, {:invalid_keywords_ir, other}}

  @doc """
  Decodes the options map for a `search_library` instruction (CR 701.23).

  Requires `"max"` and `"destination"`. Defaults `up_to`, `tapped`, `reveal`,
  and `link_to_source` to `false`, and `shuffle` to `true`.
  """
  def decode_search_opts(opts_raw) when is_map(opts_raw) do
    allowed = ["max", "up_to", "destination", "tapped", "reveal", "shuffle", "link_to_source"]
    extra = Map.keys(opts_raw) -- allowed

    if extra != [] do
      {:error, {:unknown_search_opt_keys, extra}}
    else
      with {:ok, max} <- decode_value_ir(Map.get(opts_raw, "max")),
           {:ok, dest} <-
             fetch_closed(
               Tables.search_dest_atoms(),
               Map.get(opts_raw, "destination"),
               :unknown_search_dest
             ),
           up_to? = Map.get(opts_raw, "up_to", false),
           tapped? = Map.get(opts_raw, "tapped", false),
           reveal? = Map.get(opts_raw, "reveal", false),
           shuffle? = Map.get(opts_raw, "shuffle", true),
           link? = Map.get(opts_raw, "link_to_source", false),
           true <-
             (is_boolean(up_to?) and is_boolean(tapped?) and is_boolean(reveal?) and
                is_boolean(shuffle?) and is_boolean(link?)) ||
               {:error, {:invalid_search_opt_booleans, opts_raw}} do
        base = %{
          max: max,
          up_to?: up_to?,
          destination: dest,
          tapped?: tapped?,
          reveal?: reveal?,
          shuffle?: shuffle?
        }

        {:ok, if(link?, do: Map.put(base, :link_to_source?, true), else: base)}
      end
    end
  end

  @doc """
  Decodes the options map for a `cast_from_objects` instruction (`without_paying`,
  `any_number`, and optional `from_zone`, `max_casts`, `spell_filter`, and
  `max_mana_value`). Allowed keys are validated by the caller.
  """
  def decode_cast_from_objects_opts(opts_raw) do
    wp? = Map.get(opts_raw, "without_paying", false)
    an? = Map.get(opts_raw, "any_number", false)

    with true <-
           (is_boolean(wp?) and is_boolean(an?)) ||
             {:error, {:invalid_cast_from_objects_opts, opts_raw}},
         {:ok, from_zone} <-
           decode_optional_map_field(opts_raw, "from_zone", fn z ->
             fetch_closed(%{"exile" => :exile, "hand" => :hand}, z, :invalid_cast_from_zone)
           end),
         {:ok, max_casts} <-
           decode_optional_map_field(opts_raw, "max_casts", &decode_pos_int_or_ref/1),
         {:ok, spell_filter} <-
           decode_optional_map_field(opts_raw, "spell_filter", &decode_predicate_ref_any/1),
         {:ok, max_mv} <-
           decode_optional_map_field(opts_raw, "max_mana_value", &decode_max_mv_opt/1) do
      opts =
        %{without_paying?: wp?, any_number?: an?}
        |> maybe_put_non_nil(:from_zone, from_zone)
        |> maybe_put_non_nil(:max_casts, max_casts)
        |> maybe_put_non_nil(:spell_filter, spell_filter)
        |> maybe_put_non_nil(:max_mana_value, max_mv)

      {:ok, opts}
    end
  end

  defp decode_max_mv_opt("x"), do: {:ok, :x}
  defp decode_max_mv_opt(n) when is_integer(n) and n >= 0, do: {:ok, n}

  defp decode_max_mv_opt(str) when is_binary(str) do
    decode_slot_ref_only(str, :invalid_max_mana_value)
  end

  defp decode_max_mv_opt(other), do: {:error, {:invalid_max_mana_value, other}}

  @doc """
  Decodes a custom token specification (`"$slot"` or a map of token
  characteristics, CR 111.3).

  Requires `"colors"`, `"types"`, and `"subtypes"`. Enforces that creature and
  Vehicle tokens provide both `"power"` and `"toughness"`, rejects partial P/T
  pairs, rejects duplicate card types, and verifies literal subtypes are
  correlated with the token's card types (CR 205.3).
  """
  def decode_custom_token_spec_ir(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_token_spec_ref)

  def decode_custom_token_spec_ir(%{} = raw) when not is_struct(raw) do
    allowed = ["power", "toughness", "colors", "types", "subtypes", "supertypes", "name"]

    with :ok <- check_allowed_keys(raw, allowed, :unknown_token_spec_keys),
         {:ok, raw_colors} <- fetch_required_key(raw, "colors", :missing_token_spec_key),
         {:ok, raw_types} <- fetch_required_key(raw, "types", :missing_token_spec_key),
         {:ok, raw_subtypes} <- fetch_required_key(raw, "subtypes", :missing_token_spec_key),
         {:ok, colors} <- decode_colors_list_or_ref(raw_colors),
         {:ok, types} <- decode_token_types_ir(raw_types),
         {:ok, subtypes} <- decode_token_subtypes_ir(raw_subtypes, types),
         {:ok, power} <- decode_optional_non_neg_int_or_ref(Map.get(raw, "power")),
         {:ok, toughness} <- decode_optional_non_neg_int_or_ref(Map.get(raw, "toughness")),
         :ok <- validate_literal_token_pt_pair(power, toughness, types, subtypes, raw),
         {:ok, supertypes} <-
           (case Map.fetch(raw, "supertypes") do
              :error -> {:ok, []}
              {:ok, sts} -> decode_supertypes_ir(sts)
            end),
         {:ok, name} <-
           (case Map.fetch(raw, "name") do
              :error -> {:ok, nil}
              {:ok, n} -> decode_token_name_ir(n)
            end) do
      spec =
        %{
          power: power,
          toughness: toughness,
          colors: colors,
          types: types,
          subtypes: subtypes
        }
        |> Instantiator.maybe_put_supertypes(supertypes)
        |> maybe_put_non_nil(:name, name)

      {:ok, spec}
    end
  end

  def decode_custom_token_spec_ir(other), do: {:error, {:invalid_token_spec_ref, other}}

  # CR 111.3 / CR 302.4a: Creature and Vehicle tokens must define both power
  # and toughness; partial P/T pairs are invalid for any token.
  defp validate_literal_token_pt_pair(nil, nil, types, subtypes, raw) do
    if :creature in types or "Vehicle" in subtypes do
      {:error, {:missing_creature_token_pt, raw}}
    else
      :ok
    end
  end

  defp validate_literal_token_pt_pair(p, t, _types, _subtypes, raw)
       when is_nil(p) or is_nil(t) do
    {:error, {:partial_token_pt, raw}}
  end

  defp validate_literal_token_pt_pair(_p, _t, _types, _subtypes, _raw), do: :ok

  defp decode_token_types_ir(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      append_unique_token_type(elem, acc)
    end)
  end

  defp decode_token_types_ir(other), do: {:error, {:invalid_token_types_ir, other}}

  defp append_unique_token_type(elem, acc) do
    case fetch_closed(Tables.card_type_atoms(), elem, :unknown_card_type) do
      {:ok, atom} ->
        if atom in acc,
          do: {:halt, {:error, {:duplicate_token_type, atom}}},
          else: {:cont, {:ok, acc ++ [atom]}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp decode_token_subtypes_ir(str, _types) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_token_subtypes_ir)

  defp decode_token_subtypes_ir(list, types) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_token_subtype_elem(elem, types) do
        {:ok, st} -> {:cont, {:ok, acc ++ [st]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp decode_token_subtypes_ir(other, _types), do: {:error, {:invalid_token_subtypes_ir, other}}

  # CR 205.3: Every literal subtype on a token must be a permanent subtype that
  # belongs to at least one of the token's card types.
  defp decode_token_subtype_elem(str, types) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} ->
        {:ok, ref}

      :not_ref ->
        if Subtypes.permanent_subtype?(str) and Subtypes.correlated?(Subtypes.set_of(str), types) do
          {:ok, str}
        else
          {:error, {:invalid_token_subtype, str}}
        end
    end
  end

  defp decode_token_subtype_elem(other, _types), do: {:error, {:invalid_token_subtype, other}}

  @doc """
  Decodes a non-empty token name string into either a `$slot` reference or a
  literal name string.
  """
  def decode_token_name_ir(str) when is_binary(str) and str != "" do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> {:ok, str}
    end
  end

  def decode_token_name_ir(other), do: {:error, {:invalid_token_name_ir, other}}

  @doc """
  Decodes a `$slot` reference or a list of permanent subtypes, `$slot`
  references, and `["chosen", "creature_type"]` entries.
  """
  def decode_permanent_subtypes_or_ref(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_subtypes_ir)

  def decode_permanent_subtypes_or_ref(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_permanent_subtype_elem(elem) do
        {:ok, st} -> {:cont, {:ok, acc ++ [st]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def decode_permanent_subtypes_or_ref(other), do: {:error, {:invalid_subtypes_ir, other}}

  defp decode_permanent_subtype_elem(["chosen", "creature_type"]),
    do: {:ok, {:chosen, :creature_type}}

  defp decode_permanent_subtype_elem(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} ->
        {:ok, ref}

      :not_ref ->
        if Subtypes.permanent_subtype?(str),
          do: {:ok, str},
          else: {:error, {:unknown_subtype, str}}
    end
  end

  defp decode_permanent_subtype_elem(other), do: {:error, {:unknown_subtype, other}}

  @doc """
  Decodes the boolean `once` flag on a delayed triggered ability specification.
  """
  def decode_once_flag(b) when is_boolean(b), do: {:ok, b}
  def decode_once_flag(other), do: {:error, {:invalid_delayed_trigger_once, other}}

  @doc """
  Decodes a layer 4 `type_change` specification map (CR 613.1d, CR 205.1).

  Supports `"card_types"` (`"keep"` or `["set" | "add", types]`), `"subtypes"`
  (`"keep"` or `["set" | "add", subtypes_or_ref]`), and `"all_creature_types"`
  (boolean). Rejects no-op specs that perform no actual type change.
  """
  def decode_type_change_spec_ir(%{} = raw) when not is_struct(raw) do
    allowed = ["card_types", "subtypes", "all_creature_types"]

    with :ok <- check_allowed_keys(raw, allowed, :unknown_type_change_keys),
         true <- map_size(raw) > 0 || {:error, {:empty_type_change, raw}},
         {:ok, card_types} <-
           decode_optional_map_field(raw, "card_types", &decode_type_change_card_types/1),
         {:ok, subtypes} <-
           decode_optional_map_field(raw, "subtypes", &decode_type_change_subtypes/1),
         {:ok, all_ct?} <-
           decode_bool_opt(raw, "all_creature_types", :invalid_all_creature_types_flag),
         true <-
           ((not is_nil(card_types) and card_types != :keep) or
              (not is_nil(subtypes) and subtypes != :keep) or
              all_ct?) || {:error, {:empty_type_change, raw}} do
      spec =
        %{}
        |> maybe_put_non_nil(:card_types, card_types)
        |> maybe_put_non_nil(:subtypes, subtypes)
        |> maybe_put_true(:all_creature_types?, all_ct?)

      {:ok, spec}
    end
  end

  def decode_type_change_spec_ir(other), do: {:error, {:invalid_type_change_spec, other}}

  defp decode_type_change_card_types("keep"), do: {:ok, :keep}

  defp decode_type_change_card_types([tag, list])
       when tag in ["set", "add"] and is_list(list) and list != [] do
    mode = if tag == "set", do: :set, else: :add

    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case decode_card_type_or_ref(elem) do
        {:ok, ct} -> {:cont, {:ok, acc ++ [ct]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, cts} -> {:ok, {mode, cts}}
      {:error, _} = err -> err
    end
  end

  defp decode_type_change_card_types(other),
    do: {:error, {:invalid_type_change_card_types, other}}

  defp decode_card_type_or_ref(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.card_type_atoms(), str, :unknown_card_type)
    end
  end

  defp decode_card_type_or_ref(other), do: {:error, {:unknown_card_type, other}}

  defp decode_type_change_subtypes("keep"), do: {:ok, :keep}

  defp decode_type_change_subtypes([tag, raw]) when tag in ["set", "add"] do
    mode = if tag == "set", do: :set, else: :add

    case raw do
      str when is_binary(str) ->
        with {:ok, ref} <- decode_slot_ref_only(str, :invalid_type_change_subtypes),
             do: {:ok, {mode, ref}}

      list when is_list(list) and list != [] ->
        with {:ok, subs} <- decode_permanent_subtypes_or_ref(list),
             do: {:ok, {mode, subs}}

      _ ->
        {:error, {:invalid_type_change_subtypes, [tag, raw]}}
    end
  end

  defp decode_type_change_subtypes(other), do: {:error, {:invalid_type_change_subtypes, other}}

  @doc """
  Decodes a `$slot` reference or a deduplicated list of color atoms (from
  `Preme.Templates.Decoder.Tables.card_color_atoms/0`) and `$slot` references.
  """
  def decode_colors_list_or_ref(str) when is_binary(str),
    do: decode_slot_ref_only(str, :invalid_colors_ir)

  def decode_colors_list_or_ref(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      append_unique_color_or_ref(elem, acc)
    end)
  end

  def decode_colors_list_or_ref(other), do: {:error, {:invalid_colors_ir, other}}

  defp append_unique_color_or_ref(elem, acc) do
    case decode_color_or_ref(elem) do
      {:ok, c} when is_atom(c) ->
        if c in acc,
          do: {:halt, {:error, {:duplicate_color, c}}},
          else: {:cont, {:ok, acc ++ [c]}}

      {:ok, ref} ->
        {:cont, {:ok, acc ++ [ref]}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp decode_color_or_ref(str) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.card_color_atoms(), str, :unknown_card_color)
    end
  end

  defp decode_color_or_ref(other), do: {:error, {:unknown_card_color, other}}

  @doc """
  Decodes a card-type string into a `$slot` reference or a closed atom from
  `Preme.Templates.Decoder.Tables.card_type_atoms/0`.
  """
  def decode_card_type_ref(raw) when is_binary(raw) do
    case decode_slot_ref(raw) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(Tables.card_type_atoms(), raw, :unknown_card_type)
    end
  end

  def decode_card_type_ref(other), do: {:error, {:invalid_card_type, other}}

  @doc """
  Decodes the card source for a `manifest` or `cloak` instruction (`"hand"` or
  `["library_top", count]`, CR 701.40 / CR 701.58).
  """
  def decode_manifest_source_ir("hand"), do: {:ok, :hand}

  def decode_manifest_source_ir(["library_top", count_raw]) do
    with {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, {:library_top, dc}}
    end
  end

  def decode_manifest_source_ir(other), do: {:error, {:invalid_manifest_source, other}}

  @doc """
  Decodes the options map for a `manifest` instruction (empty map or
  `%{"then_put_counters" => [kind, count]}`).
  """
  def decode_manifest_opts_ir(opts_raw) when map_size(opts_raw) == 0, do: {:ok, %{}}

  def decode_manifest_opts_ir(%{"then_put_counters" => [kind_raw, count_raw]}) do
    with {:ok, dk} <- decode_counter_kind_ir(kind_raw),
         {:ok, dc} <- decode_value_ir(count_raw) do
      {:ok, %{then_put_counters: {dk, dc}}}
    end
  end

  def decode_manifest_opts_ir(other), do: {:error, {:invalid_manifest_opts, other}}
end
