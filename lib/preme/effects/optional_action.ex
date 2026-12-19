defmodule Preme.Effects.OptionalAction do
  @moduledoc false
  alias Preme.Characteristics
  alias Preme.Effects.CounterMove
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.Movement
  alias Preme.Effects.ObjectChoices
  alias Preme.Effects.OptionalPayment
  alias Preme.Effects.PlayerBinding
  alias Preme.EventPipeline
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Predicate
  alias Preme.Zones

  # CR 608.2d: the `:may` wrapper already supplies the single optional decision, so a named
  # `:choose_and_move` inside it must not offer a second `may`. The scope matches the parity
  # helpers (`unwrap_may_guarded_op/1`, `may_option_legal?/6`, `may_action_tag/1`,
  # `do_effective_may_guard/1`) and `PlayerBinding.bind/4`: a direct child whose subject resolves
  # to this `:may` player (`subj`, `:may_player`, or `:controller` when `PlayerBinding.bind/4`
  # rebinds `:controller`), or one unwrapped through `:seq`/`:let` (producer)/`:let_objects`/
  # `:let_int`. Raises `min` to at least 1 (`max(min, 1)`) so default `min: 0` does not emit a
  # second `:confirm_may`, while preserving any declared `min > 1` for `may_option_legal?/6`.
  def maybe_force_may_named_move_min(subj, inner_op) do
    rebind_ctrl? = not PlayerBinding.explicit_payer?(inner_op, subj)
    do_force_may_named_move_min(subj, inner_op, rebind_ctrl?)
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

  defp do_force_may_named_move_min(subj, {:seq, [first | rest_ops]}, rebind_ctrl?) do
    {:seq, [do_force_may_named_move_min(subj, first, rebind_ctrl?) | rest_ops]}
  end

  defp do_force_may_named_move_min(subj, {:let, var, producer_op, body_op}, rebind_ctrl?) do
    {:let, var, do_force_may_named_move_min(subj, producer_op, rebind_ctrl?), body_op}
  end

  defp do_force_may_named_move_min(subj, {:let_objects, var, obj_subj, body_op}, rebind_ctrl?) do
    {:let_objects, var, obj_subj, do_force_may_named_move_min(subj, body_op, rebind_ctrl?)}
  end

  defp do_force_may_named_move_min(subj, {:let_int, var, value_expr, body_op}, rebind_ctrl?) do
    {:let_int, var, value_expr, do_force_may_named_move_min(subj, body_op, rebind_ctrl?)}
  end

  defp do_force_may_named_move_min(_subj, op, _rebind_ctrl?), do: op

  # CR 608.2d & CR 701.17b: A player can't choose an illegal or impossible optional action
  # (exempting drawing from an empty library per CR 121.3 and searching per CR 701.23a).
  # Resolves the actual affected player(s) from `subj`, applying `bind_spec` rebinding rules
  # so multi-player `:may` checks each prompted player while single-player `:may` targeting
  # another player (e.g. "you may have target player mill two cards") checks that player's zone.
  # Evaluates `:let_int` and `:let_objects` bindings into `env` while unwrapping so guarded
  # inner ops see bound `{:var_int, _}` / `{:var, _}` values at run time.
  def may_option_legal?(state, pid, {:seq, [first | _]}, bind_spec, ctx, env) do
    may_option_legal?(state, pid, first, bind_spec, ctx, env)
  end

  def may_option_legal?(state, pid, {:let, _var, producer_op, _body}, bind_spec, ctx, env) do
    may_option_legal?(state, pid, producer_op, bind_spec, ctx, env)
  end

  def may_option_legal?(state, pid, {:let_int, var, expr, body}, bind_spec, ctx, env)
      when is_atom(var) do
    case Eval.eval_int_checked(state, expr, ctx, env) do
      {:ok, n} -> may_option_legal?(state, pid, body, bind_spec, ctx, Map.put(env, var, n))
      :no_information -> false
    end
  end

  def may_option_legal?(state, pid, {:let_objects, var, subj, body}, bind_spec, ctx, env)
      when is_atom(var) do
    refs = Eval.resolve_refs(state, subj, ctx, env)
    illegal_vars = Map.get(env, :"$illegal_vars", MapSet.new())

    next_illegal_vars =
      if Eval.illegal_target_subject?(subj, ctx, env),
        do: MapSet.put(illegal_vars, var),
        else: MapSet.delete(illegal_vars, var)

    next_env =
      env
      |> Map.put(var, refs)
      |> Map.put(:"$illegal_vars", next_illegal_vars)

    may_option_legal?(state, pid, body, bind_spec, ctx, next_env)
  end

  def may_option_legal?(state, pid, {:attach_self, target_subj}, bind_spec, ctx, env) do
    do_may_option_legal?(state, pid, {:attach, :self, target_subj}, bind_spec, ctx, env)
  end

  def may_option_legal?(state, pid, inner_op, bind_spec, ctx, env) do
    do_may_option_legal?(state, pid, inner_op, bind_spec, ctx, env)
  end

  defp leading_op({:seq, [first | _]}), do: leading_op(first)

  defp leading_op({:let, _var, producer_op, _body}),
    do: leading_op(producer_op)

  defp leading_op({:let_objects, _var, _subj, body}), do: leading_op(body)
  defp leading_op({:let_int, _var, _expr, body}), do: leading_op(body)
  defp leading_op(op), do: op

  defp unwrap_may_guarded_op({:sacrifice_by, _payer, obj_subj}), do: {:sacrifice, obj_subj}
  defp unwrap_may_guarded_op({:attach_self, target_subj}), do: {:attach, :self, target_subj}
  defp unwrap_may_guarded_op(op), do: op

  defp do_may_option_legal?(state, _pid, {:move_counter, _, _, _} = op, _bind, ctx, env) do
    not is_nil(CounterMove.resolve(state, op, ctx, env))
  end

  defp do_may_option_legal?(state, pid, {:mill, subj, count_expr}, bind_spec, ctx, env) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      :no_information ->
        false

      {:ok, count} when count <= 0 ->
        true

      {:ok, count} ->
        affected = resolve_may_affected_players(state, pid, subj, bind_spec, ctx, env)

        affected != [] and
          Enum.all?(affected, &(length(Zones.card_ids(state, {:library, &1})) >= count))
    end
  end

  defp do_may_option_legal?(state, pid, {:discard_cards, subj, count_expr}, bind_spec, ctx, env) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      :no_information ->
        false

      {:ok, count} when count <= 0 ->
        true

      {:ok, count} ->
        affected = resolve_may_affected_players(state, pid, subj, bind_spec, ctx, env)

        affected != [] and
          Enum.all?(affected, &(length(Zones.ids(state, {:hand, &1})) >= count))
    end
  end

  defp do_may_option_legal?(state, pid, {:sacrifice, obj_subj}, bind_spec, ctx, env) do
    do_may_option_legal?(state, pid, {:sacrifice_by, :controller, obj_subj}, bind_spec, ctx, env)
  end

  defp do_may_option_legal?(
         state,
         pid,
         {:sacrifice_by, payer, obj_subj},
         bind_spec,
         ctx,
         env
       ) do
    affected = resolve_may_affected_players(state, pid, payer, bind_spec, ctx, env)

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

  defp do_may_option_legal?(
         state,
         _pid,
         {:modify_counters, :add, :self, _kind, amt_expr},
         _bind_spec,
         ctx,
         env
       ) do
    case Eval.eval_int_checked(state, amt_expr, ctx, env) do
      {:ok, _count} -> Eval.resolve_objects(state, :self, ctx, env) != []
      :no_information -> false
    end
  end

  defp do_may_option_legal?(
         state,
         pid,
         {:choose_and_sacrifice, subj, pred, count_expr},
         bind_spec,
         ctx,
         env
       ) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      :no_information ->
        false

      {:ok, count} when count <= 0 ->
        true

      {:ok, count} ->
        affected = resolve_may_affected_players(state, pid, subj, bind_spec, ctx, env)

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

  # SCENARIOS.md 2026-12-10: a named-object `:choose_and_move` inside `:may` is guarded like
  # every other `:may` option — the named object must exist and be movable by an affected
  # player. A non-named predicate never reaches `may_option_legal?/6` through this route (it
  # collapses to `min: 0` `:choose_objects` in `step/6`), so it keeps the previous unguarded
  # `true`.
  defp do_may_option_legal?(
         state,
         pid,
         {:choose_and_move, subj, from_zone, pred, dest, opts},
         bind_spec,
         ctx,
         env
       )
       when is_map(opts) do
    if Predicate.names_single_object?(pred) do
      eff = Movement.effective_choose_and_move_opts(opts)
      affected = resolve_may_affected_players(state, pid, subj, bind_spec, ctx, env)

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

  defp do_may_option_legal?(
         state,
         _pid,
         {:attach, src_subj, target_subj},
         _bind_spec,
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

  defp do_may_option_legal?(
         state,
         _pid,
         {:move_zone, obj_subj, dest, opts},
         _bind_spec,
         ctx,
         env
       )
       when dest in [:battlefield, :hand, :graveyard, :exile, :library] and is_map(opts) do
    oids = Eval.resolve_objects_tracking_zone_change(state, obj_subj, ctx, env)
    eff_opts = Map.put(opts, :from, Movement.effective_move_from(obj_subj, opts))
    Enum.any?(oids, &may_move_object_legal?(state, &1, dest, eff_opts, ctx))
  end

  defp do_may_option_legal?(state, _pid, {:deal_damage, {:slot, _} = subj, amt}, _bs, ctx, env) do
    Eval.resolve_refs(state, subj, ctx, env) != [] and
      may_non_divided_amount_known?(state, amt, ctx, env)
  end

  defp do_may_option_legal?(
         state,
         _pid,
         {:deal_damage_from, {:slot, _} = src, subj, amt},
         _bs,
         ctx,
         env
       ) do
    may_deal_damage_from_legal?(state, src, subj, amt, ctx, env)
  end

  defp do_may_option_legal?(
         state,
         _pid,
         {:deal_damage_from, src, {:slot, _} = subj, amt},
         _bs,
         ctx,
         env
       ) do
    may_deal_damage_from_legal?(state, src, subj, amt, ctx, env)
  end

  defp do_may_option_legal?(
         state,
         _pid,
         {:modify_counters, dir, {:slot, _} = subj, _kind, amt},
         _bs,
         ctx,
         env
       )
       when dir in [:add, :remove] do
    Eval.resolve_objects(state, subj, ctx, env) != [] and
      may_non_divided_amount_known?(state, amt, ctx, env)
  end

  defp do_may_option_legal?(state, _pid, {:explore, {:slot, _} = subj, amt}, _bs, ctx, env) do
    Eval.resolve_objects(state, subj, ctx, env) != [] and
      may_non_divided_amount_known?(state, amt, ctx, env)
  end

  defp do_may_option_legal?(
         state,
         _pid,
         {:register_effect, :continuous, %{target: {:slot, _} = subj}},
         _bs,
         ctx,
         env
       ) do
    Eval.resolve_objects(state, subj, ctx, env) != []
  end

  defp do_may_option_legal?(state, _pid, op, _bs, ctx, env) do
    case empty_slot_object_subject(op) do
      {:ok, subj} -> Eval.resolve_objects(state, subj, ctx, env) != []
      :none -> true
    end
  end

  defp empty_slot_object_subject({tag, {:slot, _} = subj})
       when tag in [:destroy, :tap, :untap, :regenerate, :counter_stack_object],
       do: {:ok, subj}

  defp empty_slot_object_subject({tag, {:slot, _} = subj, _arg})
       when tag in [
              :destroy,
              :exile_until,
              :double_counters,
              :double_power,
              :exile_and_suspend,
              :counter_and_suspend,
              :skip_next_untap
            ],
       do: {:ok, subj}

  defp empty_slot_object_subject(_op), do: :none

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

  def may_move_object_legal?(state, oid, :battlefield, opts, ctx) do
    eff = Movement.effective_move_zone_opts(:battlefield, opts)

    case Map.get(state.objects, oid) do
      %GameObject{zone: z, owner_id: owner, kind: kind}
      when z != :battlefield and kind != :token ->
        ctrl = if eff.controller == :owner, do: owner, else: Map.fetch!(ctx, :controller_id)

        Movement.from_zone_matches?(z, eff.from, ctx) and
          ExecutionContext.live_player?(state, ctrl)

      _ ->
        false
    end
  end

  def may_move_object_legal?(state, oid, dest, opts, ctx)
      when dest in [:hand, :graveyard, :exile, :library] do
    from_req = Map.get(opts, :from)

    case Map.get(state.objects, oid) do
      %GameObject{zone: z, owner_id: owner, kind: kind}
      when not (kind == :token and z != :battlefield) ->
        if Movement.from_zone_matches?(z, from_req, ctx) do
          may_non_bf_dest_legal?(state, z, owner, dest, opts)
        else
          false
        end

      _ ->
        false
    end
  end

  defp may_non_bf_dest_legal?(state, _z, owner, :library, opts) do
    if Map.get(opts, :position) == :owner_choice,
      do: ExecutionContext.live_player?(state, owner),
      else: true
  end

  defp may_non_bf_dest_legal?(_state, z, owner, dest, opts) do
    {to_zone, _pos} = Movement.non_bf_zone_dest(dest, owner, opts)
    z != to_zone
  end

  defp resolve_may_affected_players(state, pid, subj, bind_spec, ctx, env) do
    {bind_players?, orig_subj} = OptionalPayment.unpack_bind_spec(bind_spec)

    cond do
      subj == :may_player ->
        [pid]

      bind_players? and (subj == :controller or (not is_nil(orig_subj) and subj == orig_subj)) ->
        [pid]

      true ->
        Eval.resolve_live_players_apnap(state, subj, ctx, env)
    end
  end

  # Preserve the leading tag used by decisions and decline events. Give
  # projection the ordered actions without exposing the continuation.
  def prompt_options(op) do
    options = %{action: may_action_tag(op)}

    case action_steps(op) do
      [_, _ | _] = steps -> Map.put(options, :action_steps, steps)
      _ -> options
    end
  end

  defp action_steps({:seq, ops}), do: Enum.flat_map(ops, &action_steps/1)
  defp action_steps({:let, _, producer, body}), do: action_steps(producer) ++ action_steps(body)
  defp action_steps({op, _, _, body}) when op in [:let_objects, :let_int], do: action_steps(body)

  defp action_steps({:move_zone, {:objects_in, from, pred}, to, _}),
    do: [{:move_all, from, pred, to}]

  defp action_steps(op), do: [action_tag(op)]

  @doc false
  @spec may_action_tag(term()) :: atom()
  def may_action_tag(op), do: action_tag(leading_op(op))

  defp action_tag({:change_life, :gain, _, _}), do: :gain_life
  defp action_tag({:change_life, :lose, _, _}), do: :lose_life

  # SCENARIOS.md 2026-12-10: a named-object `:choose_and_move` / `:choose_and_sacrifice`
  # inside `:may` is answered by `may`, so its prompt and `OptionalActionDeclined` tag
  # carry the concrete action (`Descriptions.describe_may_action/1` has no entry for
  # `:choose_and_sacrifice`, and "move object" is the named-object wording of `:move_zone`).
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
  `may_option_legal?/6` for `{:may, subj, inner_op}`, sharing the same wrapper
  unwrapping as runtime execution so documentation and meaning dumps cannot drift.
  """
  @spec effective_may_guard(term()) :: {:guarded, String.t()} | :unguarded
  def effective_may_guard(inner_op),
    do: inner_op |> leading_op() |> unwrap_may_guarded_op() |> do_effective_may_guard()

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

  # Only a named-object `:choose_and_move` inside `:may` reaches `may_option_legal?/6`;
  # a non-named predicate still collapses to `min: 0` `:choose_objects` in `step/6` and is
  # never guarded, so this clause reports `:unguarded` for it (finding 2).
  defp do_effective_may_guard({:choose_and_move, _subj, _from_zone, pred, _dest, opts})
       when is_map(opts) do
    if Predicate.names_single_object?(pred) do
      {:guarded,
       "CR 608.2d: guarded by `may_option_legal?` — requires the named object to exist and be movable (auto-declines without prompting if not)"}
    else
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
