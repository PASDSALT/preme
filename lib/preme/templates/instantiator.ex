defmodule Preme.Templates.Instantiator do
  @moduledoc false
  alias Preme.TargetSpec

  @doc """
  Instantiates a template's decoded IR blueprint by substituting `{:slot_ref, name}`
  nodes with values from `bindings` (`%{name => ir_value}`).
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
  Expands a parsed type phrase into layer modifications (CR 205.1, 613.1d–e, 613.4b).
  `mode` is `:set` (CR 205.1a/b: replaces named parts, retaining prior card types for
  `"artifact creature"`), `:replace` (explicit `"loses all other card types"`, always
  replacing card types without CR 205.1b retention), or `:add` (CR 205.1b: "in addition
  to its other types", "It's still a land"). A part the phrase leaves out is `:keep`,
  never an empty set.
  """
  @spec type_phrase_mods(map(), :set | :replace | :add) :: [term()]
  def type_phrase_mods(%{} = phrase, mode) when mode in [:set, :replace, :add] do
    type_change_mods(Map.get(phrase, :card_types, []), Map.get(phrase, :subtypes, []), mode) ++
      color_change_mods(Map.get(phrase, :colors)) ++
      pt_change_mods(Map.get(phrase, :pt))
  end

  # CR 205.1b: "becomes an [creature type(s)] artifact creature" retains prior card
  # types and non-creature subtypes (unless the effect explicitly removes other card
  # types via `:replace`), while replacing existing creature types if any are named.
  # CR 107.1b: Floor X to 0 in +X/+X / -X/-X effects when the underlying value
  # expression can be negative (power, toughness, life total, subtraction, negation),
  # while leaving provably non-negative counts untouched so their IR stays unchanged.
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

  def maybe_put_supertypes(spec, []), do: spec
  def maybe_put_supertypes(spec, supertypes), do: Map.put(spec, :supertypes, supertypes)

  defp flatten_token_abilities(list) when is_list(list),
    do: Enum.flat_map(list, &flatten_token_abilities/1)

  defp flatten_token_abilities(%{kind: :static_group, statics: statics}) when is_list(statics),
    do: statics

  defp flatten_token_abilities(%{} = ab), do: [ab]
end
