defmodule Preme.Templates.Instantiator do
  @moduledoc """
  Instantiates decoded YAML template IR blueprints against runtime slot bindings.

  Called by `Preme.Templates.Matcher`, `Preme.Templates.Slots`, and
  `Preme.Templates.SubjectGrammar.Parser` (and delegated from
  `Preme.Templates.Loader`) to turn parameterized IR structures produced by
  `Preme.Templates.Decoder.*` into concrete runtime IR terms:

    * substitutes `{:slot_ref, name}` placeholders from `bindings`;
    * expands decoder macro nodes for additional/appended costs, custom tokens,
      copy exceptions (flattening nested `:static_group` entries), and
      battlefield predicate unwrapping;
    * splices list-level layer modification macros (`:expand_layer6_keywords`,
      `:expand_type_phrase`, and `:expand_signed_x_pt` with CR 107.1b clamping);
    * post-normalizes instantiated self-flash static abilities to function on
      the stack (CR 113.6, CR 113.6e).
  """
  alias Preme.TargetSpec

  @doc """
  Recursively instantiates a decoded IR blueprint by substituting `{:slot_ref, name}`
  nodes with values from `bindings` (`%{slot_name => ir_value}`).

  Traverses plain maps, lists, tuples, and `%Preme.TargetSpec{}` (`:filter` and
  `:count` fields); other structs and scalar values pass through unchanged.

  Special blueprint nodes expanded during traversal:

    * `{:slot_ref, name}` — looks up `name` in `bindings` (returns
      `{:error, {:unbound_slot_ref, name}}` if absent).
    * `{:extract_additional_cost, inner}` — extracts the `:cost` list from an
      instantiated additional-cost map.
    * `{:append_cost, list_ref, extra_elem}` — appends an instantiated cost term
      to an instantiated cost list.
    * `{:custom_with_abilities, spec_ref, kws_raw, abs_ref}`,
      `{:custom_named, name_ref, supertypes, spec_ref, kws_raw}`, and
      `{:custom_named_with_abilities, name_ref, supertypes, spec_ref, kws_raw, abs_ref}`
      — builds `{:custom, full_spec, keywords}` token descriptors, flattening
      any nested `:static_group` abilities into a flat list.
    * `{:copy_of_exceptions, exc_map}` — instantiates a copy-exception map and
      flattens any `:add_abilities` entry.
    * `{:unwrap_bf_predicate, inner}` — extracts `pred` from an instantiated
      `{:objects_in, :battlefield, pred}` term.

  When appearing as direct elements of a list (typically a continuous effect's
  `modifications` list), the following macro tuples splice zero or more layer
  modifications into the enclosing list:

    * `{:expand_layer6_keywords, inner}` — maps each keyword atom to
      `{:layer6, {:grant_keyword, kw}}`.
    * `{:expand_type_phrase, mode, inner}` — splices `type_phrase_mods/2`.
    * `{:expand_signed_x_pt, pt_inner, val_inner}` — substitutes signed `X`
      power/toughness offsets into a `{:layer7c, {:modify_pt, {dp, dt}}}`
      modification, flooring potentially negative value expressions to `0`
      per CR 107.1b.

  Instantiated static ability maps targeting `:self` from `[:battlefield]` are
  post-normalized so `:flash` grants operate on `[:stack]` (splitting mixed
  modifications into a `:static_group` per CR 113.6 and CR 113.6e).

  Returns `{:ok, instantiated_ir}` or `{:error, reason}` when a slot reference
  is unbound or a macro binding does not match its expected shape.
  """
  @spec instantiate(term(), map()) :: {:ok, term()} | {:error, term()}
  def instantiate({:extract_additional_cost, inner}, bindings) do
    case instantiate(inner, bindings) do
      {:ok, %{cost: cost}} when is_list(cost) -> {:ok, cost}
      {:ok, other} -> {:error, {:invalid_additional_cost_binding, other}}
      {:error, _} = err -> err
    end
  end

  def instantiate({:append_cost, list_ref, extra_elem}, bindings) do
    with {:ok, list} when is_list(list) <- instantiate(list_ref, bindings),
         {:ok, elem} <- instantiate(extra_elem, bindings) do
      {:ok, list ++ [elem]}
    else
      {:ok, other} -> {:error, {:invalid_append_cost_binding, other}}
      {:error, _} = err -> err
    end
  end

  def instantiate({:custom_with_abilities, spec_ref, kws_raw, abs_ref}, bindings) do
    with {:ok, %{} = spec} <- instantiate(spec_ref, bindings),
         {:ok, kws} when is_list(kws) <- instantiate(kws_raw, bindings),
         {:ok, abs} <- instantiate(abs_ref, bindings) do
      abs_list = flatten_token_abilities(abs)
      {:ok, {:custom, Map.put(spec, :abilities, abs_list), kws}}
    else
      {:error, _} = err -> err
      other -> {:error, {:invalid_custom_token_with_abilities_binding, other}}
    end
  end

  def instantiate({:custom_named, name_ref, supertypes, spec_ref, kws_raw}, bindings) do
    with {:ok, name} when is_binary(name) and byte_size(name) > 0 <-
           instantiate(name_ref, bindings),
         {:ok, %{} = spec} <- instantiate(spec_ref, bindings),
         {:ok, kws} when is_list(kws) <- instantiate(kws_raw, bindings) do
      full_spec =
        spec
        |> Map.put(:name, name)
        |> maybe_put_supertypes(supertypes)

      {:ok, {:custom, full_spec, kws}}
    else
      {:error, _} = err -> err
      other -> {:error, {:invalid_custom_named_token_binding, other}}
    end
  end

  def instantiate(
        {:custom_named_with_abilities, name_ref, supertypes, spec_ref, kws_raw, abs_ref},
        bindings
      ) do
    with {:ok, name} when is_binary(name) and byte_size(name) > 0 <-
           instantiate(name_ref, bindings),
         {:ok, %{} = spec} <- instantiate(spec_ref, bindings),
         {:ok, kws} when is_list(kws) <- instantiate(kws_raw, bindings),
         {:ok, abs} <- instantiate(abs_ref, bindings) do
      full_spec =
        spec
        |> Map.put(:name, name)
        |> maybe_put_supertypes(supertypes)
        |> Map.put(:abilities, flatten_token_abilities(abs))

      {:ok, {:custom, full_spec, kws}}
    else
      {:error, _} = err -> err
      other -> {:error, {:invalid_custom_named_token_with_abilities_binding, other}}
    end
  end

  def instantiate({:copy_of_exceptions, exc_map}, bindings) when is_map(exc_map) do
    with {:ok, inst} <- instantiate(exc_map, bindings) do
      {:ok,
       case Map.fetch(inst, :add_abilities) do
         {:ok, abs} -> Map.put(inst, :add_abilities, flatten_token_abilities(abs))
         :error -> inst
       end}
    end
  end

  def instantiate({:slot_ref, name}, bindings) do
    case Map.fetch(bindings, name) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {:unbound_slot_ref, name}}
    end
  end

  def instantiate({:unwrap_bf_predicate, inner}, bindings) do
    case instantiate(inner, bindings) do
      {:ok, {:objects_in, :battlefield, pred}} -> {:ok, pred}
      {:ok, other} -> {:error, {:invalid_unwrap_bf_predicate_binding, other}}
      {:error, _} = err -> err
    end
  end

  def instantiate(tuple, bindings) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> instantiate_list(bindings)
    |> case do
      {:ok, list} -> {:ok, List.to_tuple(list)}
      {:error, _} = err -> err
    end
  end

  def instantiate(list, bindings) when is_list(list) do
    instantiate_list(list, bindings)
  end

  def instantiate(%TargetSpec{filter: filter, count: count} = spec, bindings) do
    with {:ok, df} <- instantiate(filter, bindings),
         {:ok, dc} <- instantiate(count, bindings) do
      {:ok, %{spec | filter: df, count: dc}}
    end
  end

  def instantiate(map, bindings) when is_map(map) and not is_struct(map) do
    case instantiate_map_entries(map, bindings) do
      {:ok, inst} -> {:ok, normalize_instantiated_map(inst)}
      {:error, _} = err -> err
    end
  end

  def instantiate(other, _bindings), do: {:ok, other}

  defp instantiate_map_entries(map, bindings) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case instantiate(v, bindings) do
        {:ok, iv} -> {:cont, {:ok, Map.put(acc, k, iv)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # CR 113.6e (second sentence) & CR 113.6: An object's static ability granting itself
  # `:flash` functions only on the stack, whereas other permanent modifications function
  # on the battlefield. Pure self-flash statics move to `[:stack]`; mixed compound statics
  # split into a `:static_group` so `:flash` applies on `[:stack]` and the remaining
  # modifications stay on `[:battlefield]`.
  defp normalize_instantiated_map(
         %{kind: :static, filter: :self, source_zones: [:battlefield], modifications: mods} = ab
       )
       when is_list(mods) do
    case Enum.split_with(mods, &match?({:layer6, {:grant_keyword, :flash}}, &1)) do
      {[], _non_flash} ->
        ab

      {_flash, []} ->
        %{ab | source_zones: [:stack]}

      {flash_mods, non_flash_mods} ->
        %{
          kind: :static_group,
          statics: [
            %{ab | modifications: flash_mods, source_zones: [:stack]},
            %{ab | modifications: non_flash_mods, source_zones: [:battlefield]}
          ]
        }
    end
  end

  defp normalize_instantiated_map(map), do: map

  # Splices list-level modification macros (`:expand_*`) into the enclosing list
  # while recursively instantiating all other elements in order.
  defp instantiate_list(list, bindings) do
    Enum.reduce_while(list, {:ok, []}, fn
      {:expand_layer6_keywords, inner}, {:ok, acc} ->
        case instantiate(inner, bindings) do
          {:ok, kws} when is_list(kws) ->
            mods = Enum.map(kws, &{:layer6, {:grant_keyword, &1}})
            {:cont, {:ok, acc ++ mods}}

          {:ok, other} ->
            {:halt, {:error, {:invalid_keyword_list_binding, other}}}

          {:error, _} = err ->
            {:halt, err}
        end

      {:expand_type_phrase, mode, inner}, {:ok, acc} ->
        case instantiate(inner, bindings) do
          {:ok, %{} = phrase} -> {:cont, {:ok, acc ++ type_phrase_mods(phrase, mode)}}
          {:ok, other} -> {:halt, {:error, {:invalid_type_phrase_binding, other}}}
          {:error, _} = err -> {:halt, err}
        end

      {:expand_signed_x_pt, pt_inner, val_inner}, {:ok, acc} ->
        with {:ok, {dx_spec, dy_spec}} <- instantiate(pt_inner, bindings),
             {:ok, val_expr} <- instantiate(val_inner, bindings) do
          clamped_val = maybe_floor_signed_x_val(val_expr)
          dp = substitute_signed_x_pt(dx_spec, clamped_val)
          dt = substitute_signed_x_pt(dy_spec, clamped_val)
          {:cont, {:ok, acc ++ [{:layer7c, {:modify_pt, {dp, dt}}}]}}
        else
          {:error, _} = err -> {:halt, err}
          {:ok, other} -> {:halt, {:error, {:invalid_signed_x_pt_binding, other}}}
        end

      elem, {:ok, acc} ->
        case instantiate(elem, bindings) do
          {:ok, ie} -> {:cont, {:ok, acc ++ [ie]}}
          {:error, _} = err -> {:halt, err}
        end
    end)
  end

  @doc """
  Expands a parsed type phrase map into layer modifications (CR 205.1a–b,
  CR 613.1d–e, CR 613.4b).

  Supported modes:

    * `:set` — replaces named card types and subtypes, except `[:artifact, :creature]`
      retains prior card types per CR 205.1b.
    * `:replace` — explicit `"loses all other card types"` wording; always
      replaces card types without CR 205.1b retention.
    * `:add` — additive `"in addition to its other types"` wording (CR 205.1b).

  Omitted type or subtype lists produce `:keep` rather than an empty set, and
  optional `:colors` and `:pt` keys emit Layer 5 and Layer 7b modifications.
  """
  @spec type_phrase_mods(map(), :set | :replace | :add) :: [term()]
  def type_phrase_mods(%{} = phrase, mode) when mode in [:set, :replace, :add] do
    type_change_mods(Map.get(phrase, :card_types, []), Map.get(phrase, :subtypes, []), mode) ++
      color_change_mods(Map.get(phrase, :colors)) ++
      pt_change_mods(Map.get(phrase, :pt))
  end

  # CR 107.1b: Floor X to 0 in +X/+X and -X/-X effects when the underlying value
  # expression can evaluate to a negative number (power, toughness, life total,
  # subtraction, negation), while leaving provably non-negative counts untouched
  # so their IR stays unchanged.
  defp maybe_floor_signed_x_val(val_expr) do
    if value_expr_can_be_negative?(val_expr), do: {:max, val_expr, 0}, else: val_expr
  end

  defp value_expr_can_be_negative?({:max, _a, b}) when is_integer(b) and b >= 0, do: false
  defp value_expr_can_be_negative?({:max, a, _b}) when is_integer(a) and a >= 0, do: false

  defp value_expr_can_be_negative?({:object_stat, stat, _}) when stat in [:power, :toughness],
    do: true

  defp value_expr_can_be_negative?({:max_stat, stat, _}) when stat in [:power, :toughness],
    do: true

  defp value_expr_can_be_negative?({:sum_stat, stat, _}) when stat in [:power, :toughness],
    do: true

  defp value_expr_can_be_negative?({:lki_stat, stat, _}) when stat in [:power, :toughness],
    do: true

  defp value_expr_can_be_negative?({:sum_moved_stat, _, stat}) when stat in [:power, :toughness],
    do: true

  defp value_expr_can_be_negative?({:life_total, _}), do: true
  defp value_expr_can_be_negative?({:neg, _}), do: true
  defp value_expr_can_be_negative?({:sub, _, _}), do: true
  defp value_expr_can_be_negative?(n) when is_integer(n), do: n < 0

  defp value_expr_can_be_negative?({op, a, b}) when op in [:add, :mul, :min, :max],
    do: value_expr_can_be_negative?(a) or value_expr_can_be_negative?(b)

  defp value_expr_can_be_negative?({:if, _cond, then_expr, else_expr}),
    do: value_expr_can_be_negative?(then_expr) or value_expr_can_be_negative?(else_expr)

  defp value_expr_can_be_negative?(_), do: false

  defp substitute_signed_x_pt(:x, val_expr), do: val_expr
  defp substitute_signed_x_pt({:neg, :x}, val_expr), do: {:neg, val_expr}
  defp substitute_signed_x_pt(n, _val_expr), do: n

  defp type_change_mods([], [], _mode), do: []

  defp type_change_mods(cts, sts, mode) do
    ct = card_type_change(cts, mode)
    st = subtype_change(sts, mode)
    [{:layer4, {:type_change, %{card_types: ct, subtypes: st}}}]
  end

  # CR 205.1b: "becomes an [creature type(s)] artifact creature" retains prior
  # card types unless the effect explicitly removes other card types (`:replace`),
  # while named creature subtypes still replace existing creature subtypes.
  defp card_type_change([], _mode), do: :keep
  defp card_type_change(cts, :replace), do: {:set, cts}
  defp card_type_change([:artifact, :creature] = cts, :set), do: {:add, cts}
  defp card_type_change(cts, mode), do: {mode, cts}

  defp subtype_change([], _mode), do: :keep
  defp subtype_change(sts, :replace), do: {:set, sts}
  defp subtype_change(sts, mode), do: {mode, sts}

  defp color_change_mods(nil), do: []
  defp color_change_mods(colors), do: [{:layer5, {:set_colors, colors}}]

  defp pt_change_mods(nil), do: []
  defp pt_change_mods(pt), do: [{:layer7b, {:set_base_pt, pt}}]

  @doc """
  Attaches `supertypes` to a custom token specification map when non-empty.

  Shared with `Preme.Templates.Decoder.Options` when assembling custom token IR.
  """
  def maybe_put_supertypes(spec, []), do: spec
  def maybe_put_supertypes(spec, supertypes), do: Map.put(spec, :supertypes, supertypes)

  defp flatten_token_abilities(list) when is_list(list),
    do: Enum.flat_map(list, &flatten_token_abilities/1)

  defp flatten_token_abilities(%{kind: :static_group, statics: statics}) when is_list(statics),
    do: statics

  defp flatten_token_abilities(%{} = ab), do: [ab]
end
