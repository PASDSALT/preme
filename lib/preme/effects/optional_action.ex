defmodule Preme.Effects.OptionalAction do
  @moduledoc """
  Optional-action (`{:may, ...}`) legality guarding, player-binding preparation, prompt option
  formatting, and guard descriptions for `Preme.Effects.VM` and
  `Preme.Templates.RuntimeSemantics` (CR 608.2d, CR 701.17b).

  Prevents players from being offered impossible optional actions while preserving exemptions
  such as drawing from an empty library (CR 121.3) and searching a library (CR 701.23a).
  """
  alias Preme.Characteristics
  alias Preme.Effects.Bindings
  alias Preme.Effects.CounterMove
  alias Preme.Effects.Movement
  alias Preme.Effects.ObjectChoices
  alias Preme.Effects.OptionalPayment
  alias Preme.Effects.PlayerBinding
  alias Preme.EventPipeline
  alias Preme.GameObject
  alias Preme.IR.EffectShape
  alias Preme.IR.Eval
  alias Preme.Predicate
  alias Preme.Zones

  # The offer, its visible tag and named move preparation must all
  # inspect the same operation. Keep its parents innermost first.
  defp leading(op, path) do
    case EffectShape.leading_child(op) do
      {:ok, child, replacer} -> leading(child, [{op, replacer} | path])
      :none -> {op, path}
    end
  end

  @doc """
  Raises `:min` to at least `1` on a leading named-object `:choose_and_move` inside `:may`
  when the same player makes both decisions (CR 608.2d).

  Avoids a redundant second optional prompt while preserving any explicit `min > 1`.
  """
  def maybe_force_may_named_move_min(subj, inner_op) do
    case leading(inner_op, []) do
      {{:choose_and_move, _, _, _, _, opts} = move, path} when is_map(opts) ->
        rebind? = not PlayerBinding.explicit_payer?(inner_op, subj)
        updated = do_force_may_named_move_min(subj, move, rebind?)
        Enum.reduce(path, updated, fn {_parent, replace}, child -> replace.(child) end)

      _ ->
        inner_op
    end
  end

  defp do_force_may_named_move_min(
         subj,
         {:choose_and_move, inner_subj, from_zone, pred, dest, opts},
         rebind_ctrl?
       )
       when is_map(opts) do
    same_decider? =
      inner_subj in [subj, :may_player] or (rebind_ctrl? and inner_subj == :controller)

    if same_decider? and Predicate.names_single_object?(pred) do
      updated_opts =
        Map.update(opts, :min, 1, fn
          m when is_integer(m) -> max(m, 1)
          _ -> 1
        end)

      {:choose_and_move, inner_subj, from_zone, pred, dest, updated_opts}
    else
      {:choose_and_move, inner_subj, from_zone, pred, dest, opts}
    end
  end

  @doc """
  Returns `true` when `pid` may legally be offered the optional action `op` (CR 608.2d,
  CR 701.17b).

  Binds `pid` across the full `op` via `bind_consent/4`, evaluates enclosing `:let_int` and
  `:let_objects` wrappers into `env`, and verifies that the leading guarded instruction can
  legally be performed (returning `false` on `:no_information` or unmet prerequisites).
  Drawing from an empty library (CR 121.3) and searching (CR 701.23a) remain unguarded.
  """
  def may_option_legal?(state, pid, op, spec, ctx, env) do
    {first, path} = leading(bind_consent(op, [pid], spec, ctx), [])

    case bind_path(Enum.reverse(path), state, ctx, env) do
      :no_information -> false
      vars -> guard_legal?(state, first, ctx, vars)
    end
  end

  @doc """
  Rebinds `op` to the consenting `players` list via `Preme.Effects.PlayerBinding.bind/4`.

  Resolves the entire operation before inspecting any leading cost because a later explicit
  payer reference changes whether `:controller` is rebound. Leaves `op` unchanged only when
  rebinding is disabled in `spec`, the sole consenting player is the effect controller, and
  `op` has no explicit payer reference.
  """
  def bind_consent(op, [_ | _] = players, spec, ctx) do
    {bind?, original} = OptionalPayment.unpack_bind_spec(spec)

    if not bind? and players == [Map.get(ctx, :controller_id)] and
         not PlayerBinding.explicit_payer?(op, original) do
      op
    else
      PlayerBinding.bind(op, {:player_list, players}, original, :may)
    end
  end

  defp bind_path(path, state, ctx, env) do
    Enum.reduce_while(path, env, fn
      {{:let_int, var, expr, _}, _replace}, vars ->
        case Eval.eval_int_checked(state, expr, ctx, vars) do
          {:ok, n} -> {:cont, Bindings.bind(vars, var, n)}
          :no_information -> {:halt, :no_information}
        end

      {{:let_objects, var, subj, _}, _replace}, vars ->
        {:cont, Bindings.bind_objects(state, ctx, vars, var, subj)}

      _, vars ->
        {:cont, vars}
    end)
  end

  defp unwrap_may_guarded_op({:sacrifice_by, _payer, obj_subj}), do: {:sacrifice, obj_subj}
  defp unwrap_may_guarded_op({:attach_self, target_subj}), do: {:attach, :self, target_subj}
  defp unwrap_may_guarded_op(op), do: op

  defp guard_legal?(state, {:attach_self, target}, ctx, env),
    do: guard_legal?(state, {:attach, :self, target}, ctx, env)

  defp guard_legal?(state, {:move_counter, _, _, _} = op, ctx, env) do
    not is_nil(CounterMove.resolve(state, op, ctx, env))
  end

  defp guard_legal?(state, {:mill, subj, count_expr}, ctx, env) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      :no_information ->
        false

      {:ok, count} when count <= 0 ->
        true

      {:ok, count} ->
        affected = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        affected != [] and
          Enum.all?(affected, &(length(Zones.card_ids(state, {:library, &1})) >= count))
    end
  end

  defp guard_legal?(state, {kind, subj, count_expr}, ctx, env)
       when kind in [:discard_cards, :discard_cards_random] do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      :no_information ->
        false

      {:ok, count} when count <= 0 ->
        true

      {:ok, count} ->
        affected = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        affected != [] and
          Enum.all?(affected, &(length(Zones.ids(state, {:hand, &1})) >= count))
    end
  end

  defp guard_legal?(state, {:sacrifice, obj_subj}, ctx, env) do
    guard_legal?(state, {:sacrifice_by, :controller, obj_subj}, ctx, env)
  end

  defp guard_legal?(
         state,
         {:sacrifice_by, payer, obj_subj},
         ctx,
         env
       ) do
    affected = Eval.resolve_live_players_apnap(state, payer, ctx, env)

    state
    |> Eval.resolve_objects(obj_subj, ctx, env)
    |> Enum.any?(fn oid ->
      with {:ok, %GameObject{zone: :battlefield}} <- Map.fetch(state.objects, oid),
           {:ok, chars} <- Characteristics.get(state, oid) do
        chars.controller_id in affected
      else
        _ -> false
      end
    end)
  end

  defp guard_legal?(
         state,
         {:modify_counters, :add, :self, _kind, amt_expr},
         ctx,
         env
       ) do
    case Eval.eval_int_checked(state, amt_expr, ctx, env) do
      {:ok, _count} -> Eval.resolve_objects(state, :self, ctx, env) != []
      :no_information -> false
    end
  end

  defp guard_legal?(
         state,
         {:choose_and_sacrifice, subj, pred, count_expr},
         ctx,
         env
       ) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      :no_information ->
        false

      {:ok, count} when count <= 0 ->
        true

      {:ok, count} ->
        affected = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        if Predicate.names_single_object?(pred) do
          Enum.any?(
            affected,
            &(length(ObjectChoices.controlled_battlefield_candidates(state, &1, pred, ctx)) >=
                count)
          )
        else
          affected != [] and
            Enum.all?(
              affected,
              &(length(ObjectChoices.controlled_battlefield_candidates(state, &1, pred, ctx)) >=
                  count)
            )
        end
    end
  end

  # A wrapped move can require cards even when it has no named object.
  defp guard_legal?(
         state,
         {:choose_and_move, subj, from_zone, pred, dest, opts},
         ctx,
         env
       )
       when is_map(opts) do
    eff = Movement.effective_choose_and_move_opts(opts)

    if eff.min > 0 or Predicate.names_single_object?(pred) do
      affected = Eval.resolve_live_players_apnap(state, subj, ctx, env)

      Enum.any?(affected, fn target_pid ->
        movable =
          state
          |> Movement.choose_and_move_candidates(target_pid, from_zone, pred, opts, ctx, env)
          |> Enum.filter(&may_move_object_legal?(state, &1, dest, opts, ctx))

        movable != [] and Movement.resolve_choose_max(eff.max, length(movable)) > 0 and
          length(movable) >= eff.min
      end)
    else
      true
    end
  end

  defp guard_legal?(
         state,
         {:attach, src_subj, target_subj},
         ctx,
         env
       ) do
    src_oids =
      Movement.filter_live_battlefield(state, Eval.resolve_objects(state, src_subj, ctx, env))

    host_oids =
      state
      |> Eval.resolve_objects(target_subj, ctx, env)
      |> then(&Movement.filter_live_battlefield(state, &1))

    Enum.any?(src_oids, fn s ->
      Enum.any?(host_oids, fn h ->
        s != h and EventPipeline.legal_attachment?(state, s, h)
      end)
    end)
  end

  defp guard_legal?(
         state,
         {:move_zone, obj_subj, dest, opts},
         ctx,
         env
       )
       when dest in [:battlefield, :hand, :graveyard, :exile, :library] and is_map(opts) do
    oids = Eval.resolve_objects_tracking_zone_change(state, obj_subj, ctx, env)
    eff_opts = Map.put(opts, :from, Movement.effective_move_from(obj_subj, opts))
    Enum.any?(oids, &may_move_object_legal?(state, &1, dest, eff_opts, ctx))
  end

  # Binding the choosing player can turn a target slot into a player list.
  # Its damage still needs an evaluable amount before offering the choice.
  defp guard_legal?(state, {:deal_damage, {tag, _} = subj, amt}, ctx, env)
       when tag in [:slot, :player_list] do
    may_deal_damage_from_legal?(state, :self, subj, amt, ctx, env)
  end

  defp guard_legal?(state, {:deal_damage_from, src, subj, amt}, ctx, env)
       when (is_tuple(src) and elem(src, 0) == :slot) or
              (is_tuple(subj) and elem(subj, 0) in [:slot, :player_list]) do
    may_deal_damage_from_legal?(state, src, subj, amt, ctx, env)
  end

  defp guard_legal?(
         state,
         {:modify_counters, dir, {:slot, _} = subj, _kind, amt},
         ctx,
         env
       )
       when dir in [:add, :remove] do
    Eval.resolve_objects(state, subj, ctx, env) != [] and
      may_non_divided_amount_known?(state, amt, ctx, env)
  end

  defp guard_legal?(state, {:explore, {:slot, _} = subj, amt}, ctx, env) do
    Eval.resolve_objects(state, subj, ctx, env) != [] and
      may_non_divided_amount_known?(state, amt, ctx, env)
  end

  defp guard_legal?(
         state,
         {:register_effect, :continuous, %{target: {:slot, _} = subj}},
         ctx,
         env
       ) do
    Eval.resolve_objects(state, subj, ctx, env) != []
  end

  # Explicit fallbacks for custom-guarded ops when their guarded sub-pattern does not apply.
  defp guard_legal?(_state, {:deal_damage, _subj, _amt}, _ctx, _env), do: true
  defp guard_legal?(_state, {:deal_damage_from, _src, _subj, _amt}, _ctx, _env), do: true
  defp guard_legal?(_state, {:modify_counters, _dir, _subj, _kind, _amt}, _ctx, _env), do: true
  defp guard_legal?(_state, {:explore, _subj, _amt}, _ctx, _env), do: true
  defp guard_legal?(_state, {:register_effect, :continuous, _spec}, _ctx, _env), do: true

  defp guard_legal?(state, op, ctx, env) do
    case EffectShape.describe!(op) do
      %{optional_legality: {:slot_object, idx}} ->
        case elem(op, idx) do
          {:slot, _} = subj -> Eval.resolve_objects(state, subj, ctx, env) != []
          _ -> true
        end

      %{optional_legality: :always_possible} ->
        true

      %{optional_legality: :custom} ->
        raise ArgumentError, "missing custom optional-action legality guard for #{inspect(op)}"

      %{optional_legality: :unwrapped} ->
        raise ArgumentError, "unexpected unwrapped combinator in guard_legal?: #{inspect(op)}"
    end
  end

  defp empty_slot_object_subject(op) do
    case EffectShape.describe(op) do
      {:ok, %{optional_legality: {:slot_object, idx}}} ->
        case elem(op, idx) do
          {:slot, _} = subj -> {:ok, subj}
          _ -> :none
        end

      _ ->
        :none
    end
  end

  defp may_deal_damage_from_legal?(state, src, subj, amt, ctx, env) do
    src_ok? =
      case src do
        {:slot, _} -> Eval.resolve_objects(state, src, ctx, env) != []
        _ -> true
      end

    src_ok? and Eval.resolve_refs(state, subj, ctx, env) != [] and
      may_non_divided_amount_known?(state, amt, ctx, env)
  end

  defp may_non_divided_amount_known?(_state, {:divided, _}, _ctx, _env), do: true

  defp may_non_divided_amount_known?(state, amt, ctx, env) do
    Eval.eval_int_checked(state, amt, ctx, env) != :no_information
  end

  @doc """
  Delegates to `Preme.Effects.ZoneMove.offer?/5` to check whether moving `oid` to `dest` may
  be offered as an optional action (CR 111.8, CR 608.2d).
  """
  defdelegate may_move_object_legal?(state, oid, dest, opts, ctx),
    to: Preme.Effects.ZoneMove,
    as: :offer?

  @doc """
  Builds the prompt options map (`%{action: tag}` plus `:action_steps` for multi-step bodies)
  so projection can describe the offered sequence without inspecting the VM continuation.
  """
  def prompt_options(op) do
    options = %{action: may_action_tag(op)}

    case action_steps(op) do
      [_, _ | _] = steps -> Map.put(options, :action_steps, steps)
      _ -> options
    end
  end

  defp action_steps({:move_zone, {:objects_in, from, pred}, to, _}),
    do: [{:move_all, from, pred, to}]

  defp action_steps(op) do
    case EffectShape.child_flow(op) do
      {:sequential, ops} -> Enum.flat_map(ops, &action_steps/1)
      _ -> [action_tag(op)]
    end
  end

  # Extracts the leading action tag used in `:may` prompts and `OptionalActionDeclined` events.
  @doc false
  @spec may_action_tag(term()) :: atom()
  def may_action_tag(op) do
    {first, _} = leading(op, [])
    action_tag(first)
  end

  defp action_tag({:change_life, :gain, _, _}), do: :gain_life
  defp action_tag({:change_life, :lose, _, _}), do: :lose_life

  # A named-object `:choose_and_move` or `:choose_and_sacrifice` inside `:may` is decided
  # directly by the `:may` prompt, so its prompt and `OptionalActionDeclined` event carry the
  # concrete action tag (`:move_zone` or `:sacrifice`).
  defp action_tag({:choose_and_move, _subj, _from_zone, pred, _dest, opts})
       when is_map(opts) do
    if Predicate.names_single_object?(pred), do: :move_zone, else: :choose_and_move
  end

  defp action_tag({:choose_and_sacrifice, _subj, pred, _count}) do
    if Predicate.names_single_object?(pred), do: :sacrifice, else: :choose_and_sacrifice
  end

  defp action_tag(op) when is_tuple(op) and tuple_size(op) >= 1, do: elem(op, 0)
  defp action_tag(_), do: :unknown

  @doc """
  Describes the CR 608.2d / CR 701.17b impossible-action guard enforced by
  `may_option_legal?/6` for `op`, unwrapping the same leading wrappers as runtime execution.
  """
  @spec effective_may_guard(term()) :: {:guarded, String.t()} | :unguarded
  def effective_may_guard({:choose_and_move, subj, _, _, _, _} = op),
    do: effective_may_guard(subj, op)

  def effective_may_guard(op), do: effective_may_guard(nil, op)

  @doc """
  Describes the CR 608.2d / CR 701.17b impossible-action guard for `{:may, subj, op}`.
  """
  def effective_may_guard(subj, {:choose_and_move, subj, _, pred, _, _} = move) do
    if Predicate.names_single_object?(pred), do: do_effective_may_guard(move), else: :unguarded
  end

  def effective_may_guard(_, op) do
    {first, _} = leading(op, [])
    first |> unwrap_may_guarded_op() |> do_effective_may_guard()
  end

  defp do_effective_may_guard({:move_counter, _, _, _}) do
    {:guarded, "CR 122.5 / CR 608.2d: require distinct live permanents and an available counter"}
  end

  defp do_effective_may_guard({:mill, _subj, _count_expr}) do
    {:guarded,
     "CR 701.17b / CR 608.2d: guarded by `may_option_legal?` — requires each affected player's library to have at least N cards (auto-declines without prompting if fewer)"}
  end

  defp do_effective_may_guard({:discard_cards, _subj, _count_expr}) do
    {:guarded,
     "CR 608.2d: guarded by `may_option_legal?` — requires each affected player's hand to have at least N cards (auto-declines without prompting if fewer)"}
  end

  defp do_effective_may_guard({:sacrifice, _obj_subj}) do
    {:guarded,
     "CR 608.2d: guarded by `may_option_legal?` — requires at least one live battlefield permanent controlled by the player to sacrifice (auto-declines without prompting if none)"}
  end

  defp do_effective_may_guard({:choose_and_sacrifice, _subj, _pred, _count_expr}) do
    {:guarded,
     "CR 608.2d: guarded by `may_option_legal?` — requires at least N matching controlled battlefield permanents to sacrifice (auto-declines without prompting if fewer)"}
  end

  defp do_effective_may_guard({:choose_and_move, _subj, _from_zone, pred, _dest, opts})
       when is_map(opts) do
    cond do
      Predicate.names_single_object?(pred) ->
        {:guarded,
         "CR 608.2d: guarded by `may_option_legal?` — requires the named object to exist and be movable (auto-declines without prompting if not)"}

      Movement.effective_choose_and_move_opts(opts).min > 0 ->
        {:guarded,
         "CR 608.2d requires enough movable cards for the mandatory part of this optional action."}

      true ->
        :unguarded
    end
  end

  defp do_effective_may_guard({:modify_counters, :add, :self, _kind, _amt_expr}) do
    {:guarded,
     "CR 608.2d: guarded by `may_option_legal?` — requires source permanent to be live on the battlefield (auto-declines without prompting if absent)"}
  end

  defp do_effective_may_guard({:attach, _src_subj, _target_subj}) do
    {:guarded,
     "CR 608.2d / CR 701.3a: guarded by `may_option_legal?` — requires a live battlefield source and legal battlefield attachment host (auto-declines without prompting if impossible)"}
  end

  defp do_effective_may_guard({:move_zone, _obj_subj, _dest, opts}) when is_map(opts) do
    {:guarded,
     "CR 608.2d / CR 111.8: guarded by `may_option_legal?` — requires at least one live movable object (auto-declines without prompting if none)"}
  end

  defp do_effective_may_guard(op) do
    if may_empty_target_slot_guarded?(op) do
      {:guarded,
       "CR 608.2d / CR 115.6: guarded by `may_option_legal?` — requires the targeted slot to resolve to at least one live target (auto-declines without prompting if empty)"}
    else
      :unguarded
    end
  end

  defp may_empty_target_slot_guarded?({:deal_damage, {:slot, _}, _amt}), do: true
  defp may_empty_target_slot_guarded?({:deal_damage_from, {:slot, _}, _subj, _amt}), do: true
  defp may_empty_target_slot_guarded?({:deal_damage_from, _src, {:slot, _}, _amt}), do: true

  defp may_empty_target_slot_guarded?({:modify_counters, dir, {:slot, _}, _kind, _amt})
       when dir in [:add, :remove],
       do: true

  defp may_empty_target_slot_guarded?({:explore, {:slot, _}, _amt}), do: true

  defp may_empty_target_slot_guarded?({:register_effect, :continuous, %{target: {:slot, _}}}),
    do: true

  defp may_empty_target_slot_guarded?(op), do: empty_slot_object_subject(op) != :none
end
