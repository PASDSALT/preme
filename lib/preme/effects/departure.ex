defmodule Preme.Effects.Departure do
  @moduledoc """
  Decides how an interrupted effect continues after a departure (CR 800.4).
  A departing chooser leaves the choice unanswered. For a different player,
  refresh the current offer or resume with the remaining participants.
  The VM executes the decision and retains the saved prompt callbacks.
  """
  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.ObjectChoices
  alias Preme.Effects.OptionalPayment
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Player
  alias Preme.Projection.Descriptions

  def owner(pid, fun, %{frames: _, ctx: _, env: _, on_complete: _} = meta),
    do: skip(pid, fun, meta)

  def owner(_, _, _), do: :fallback

  defp skip(_, :handle_confirm_may, %{
         pending_players: pids,
         consenting: _,
         bind_players?: _,
         inner_op: _
       }),
       do: {:may, pids}

  defp skip(_, :handle_may_pay_cost, %{reflexive_body: _}), do: :skip_reflexive_payment

  # CR 800.4f: An interrupted payer is unpaid even if no longer in turn order.
  defp skip(pid, fun, %{branch_acc: branch})
       when fun in [
              :handle_may_pay_branch,
              :handle_optional_discard_cost,
              :handle_optional_named_cost,
              :handle_optional_sacrifice_cost
            ],
       do: {:unpaid, pid, branch}

  defp skip(_, :handle_pay_optional_cost, %{gather: gather}),
    do: {:counter_unless, %{gather | any_declined?: true}}

  defp skip(_, :handle_pay_optional_cost, %{stack_oids: ids}),
    do: {:apply, Enum.map(ids, &%Events.CounterStackObject{object_id: &1})}

  defp skip(_, :handle_scry, %{pending_players: pids, chosen_scries: choices}),
    do: {:scry, pids, choices}

  defp skip(_, :handle_sacrifice_objects, %{
         pending_players: pids,
         pred: _,
         count: _,
         chosen_oids: _
       }),
       do: {:sacrifice, pids}

  # A chooser who left never explicitly declined a named move.
  defp skip(_, fun, %{remaining_pids: pids, from_zone: _, pred: _, dest: _, opts: _, acc_oids: _})
       when fun in [:handle_optional_named_move, :handle_choose_and_move], do: {:move, pids}

  defp skip(_, :handle_owner_library_position, %{remaining_items: items, chosen: chosen}),
    do: {:position, items, chosen}

  defp skip(_, :handle_choose_keep_per_type, %{remaining_players: pids, sac_oids: pairs}),
    do: {:keep_types, pids, pairs}

  defp skip(_, fun, %{pending_players: pids, default_action: _, alternatives: _, decisions: _})
       when fun in [:handle_unless_option, :handle_unless_objects], do: {:unless, pids}

  defp skip(_, :handle_choose_and_untap, %{rest_pids: pids, pred: _, orig_max: _, chosen_pairs: _}),
       do: {:untap, pids}

  defp skip(_, :handle_choose_manifest_or_cloak_from_hand, %{
         kind: kind,
         more_pids: pids,
         opts: opts
       }),
       do: {:manifest_or_cloak_hand, kind, pids, opts}

  defp skip(_, :handle_choose_manifest_dread, %{more_pids: pids, opts: opts}),
    do: {:manifest_dread, pids, opts}

  defp skip(_, _, _), do: :resume

  def remaining(state, pids, departed) do
    Enum.filter(pids, &(&1 != departed and live?(state, &1)))
  end

  defp live?(state, pid), do: Player.live?(state.players, pid)

  defp refresh(prompt, meta, changes) do
    {:refresh, %{prompt | options: Map.merge(prompt.options, changes)}, meta}
  end

  def opponents(_prompt, _meta, []), do: :resume

  def opponents(prompt, meta, pids),
    do:
      refresh(prompt, %{meta | opponents: pids}, %{
        players: pids
      })

  def targets(prompt, meta, slots) do
    public =
      Enum.map(slots, &Map.take(&1, [:slot_id, :spec, :current, :legal_targets, :kept_division]))

    refresh(prompt, %{meta | slots: slots}, %{slots: public})
  end

  def cast(_prompt, _meta, []), do: :resume

  def cast(prompt, meta, ids),
    do: refresh(prompt, %{meta | candidates: ids}, %{cards: ids})

  def play(state, prompt, meta) do
    ids = Enum.filter(meta.candidates, &Map.has_key?(state.objects, &1))
    count = min(Map.get(meta.opts, :choose, meta.max), length(ids))

    if ids == [] or count <= 0 do
      :resume
    else
      player = Map.fetch!(state.players, prompt.player_id)
      updated = %{meta | candidates: ids, min: count, max: count}
      prompt = %{prompt | message: "#{player.name}: Choose #{count} card(s) you may play."}

      refresh(prompt, updated, %{
        min: count,
        max: count,
        candidates: ids
      })
    end
  end

  def sacrifice(state, prompt, meta, pids, ids) do
    count = min(meta.count, length(ids))

    if count == 0 do
      {:sacrifice, pids}
    else
      player = Map.fetch!(state.players, prompt.player_id)
      prompt = %{prompt | message: "#{player.name}: Choose #{count} permanent(s) to sacrifice."}
      updated = %{meta | pending_players: pids, required: count, candidates: ids}

      refresh(prompt, updated, %{
        count: count,
        min: count,
        max: count,
        candidates: ids
      })
    end
  end

  def keep_types(prompt, meta, pids, {controlled, by_type, types}) do
    all = Enum.map(controlled, &elem(&1, 0))

    cond do
      controlled == [] ->
        {:keep_types, pids, meta.sac_oids}

      types == [] ->
        {:keep_types, pids, meta.sac_oids ++ Enum.map(all, &{prompt.player_id, &1})}

      true ->
        updated = %{
          meta
          | types: types,
            candidates_by_type: by_type,
            all_controlled: all,
            remaining_players: pids
        }

        refresh(prompt, updated, %{
          types: types,
          candidates_by_type: by_type,
          all_controlled: all
        })
    end
  end

  def move(state, prompt, meta, pids, ids, {minimum, maximum, suffix}) do
    if ids == [] or maximum == 0 do
      {:move, pids}
    else
      player = Map.fetch!(state.players, prompt.player_id)

      prompt = %{
        prompt
        | message:
            "#{player.name}: Choose #{Descriptions.format_card_range(minimum, maximum)}#{suffix}."
      }

      updated = %{meta | candidates: ids, min: minimum, max: maximum, remaining_pids: pids}

      refresh(prompt, updated, %{
        min: minimum,
        max: maximum,
        candidates: ids
      })
    end
  end

  # Keep queued payers who left in the unpaid list for settlement (CR 800.4f).
  def prune_branch(state, branch, departed) do
    {live, dropped} = Enum.split_with(branch.more_pids, &(live?(state, &1) and &1 != departed))
    %{branch | more_pids: live, unpaid_pids: branch.unpaid_pids ++ dropped}
  end

  defp controlled(state, pid, candidates) do
    chars = Characteristics.all(state)

    Enum.filter(candidates, fn oid ->
      match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)) and
        match?(%Characteristics{controller_id: ^pid}, Map.get(chars, oid))
    end)
  end

  defp optional_candidates(state, pid, :sacrifice_objects, %{pred: pred, ctx: ctx}),
    do: ObjectChoices.controlled_battlefield_candidates(state, pid, pred, ctx)

  defp optional_candidates(state, pid, :discard, %{pred: pred, ctx: ctx}) do
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    OptionalPayment.optional_discard_candidates(
      state,
      pid,
      pred,
      MapSet.new(),
      Characteristics.all(state),
      base_ctx
    )
  end

  defp optional_candidates(state, pid, _, meta), do: controlled(state, pid, meta.candidates)

  def optional_objects(state, prompt, meta, departed) do
    ids = optional_candidates(state, prompt.player_id, prompt.kind, meta)
    branch = prune_branch(state, meta.branch_acc, departed)

    if length(ids) < meta.count do
      {:unpaid, prompt.player_id, branch}
    else
      refresh(
        prompt,
        %{meta | candidates: ids, branch_acc: branch},
        %{candidate_field(prompt) => ids}
      )
    end
  end

  def named_cost(prompt, meta, branch, true),
    do: {:refresh, prompt, %{meta | branch_acc: branch}}

  def named_cost(prompt, meta, branch, false),
    do: {:declined, meta.kind, {:unpaid, prompt.player_id, branch}}

  def named_move(prompt, meta, pids, true),
    do: {:refresh, prompt, %{meta | remaining_pids: pids}}

  def named_move(_prompt, _meta, pids, false), do: {:declined, :move_zone, {:move, pids}}

  def untap(_state, _prompt, _meta, pids, []), do: {:untap, pids}

  def untap(state, prompt, meta, pids, ids) do
    max_n = min(meta.orig_max, length(ids))
    player = Map.fetch!(state.players, prompt.player_id)
    prompt = %{prompt | message: "#{player.name}: Choose up to #{max_n} permanent(s) to untap."}

    refresh(
      prompt,
      %{meta | candidates: ids, max: max_n, rest_pids: pids},
      %{candidates: ids, max: max_n}
    )
  end

  defp candidate_field(%{kind: :discard}), do: :hand
  defp candidate_field(_), do: :candidates

  def unless_options(legal, default),
    do: Enum.map(legal, fn {alt, _} -> alt.option end) ++ [default.option]

  def unless_choice(prompt, %{legal_options: _} = meta, legal, pids) do
    options = unless_options(legal, meta.default_action)
    updated = %{meta | legal_alts: legal, legal_options: options, pending_players: pids}
    refresh(prompt, updated, %{options: options})
  end

  def unless_choice(prompt, meta, legal, pids) do
    case List.keyfind(legal, Map.get(meta, :alternative), 0) do
      nil ->
        {:unless, [prompt.player_id | pids]}

      {_, ids} ->
        refresh(prompt, %{meta | candidates: ids, pending_players: pids}, %{
          candidate_field(prompt) => ids
        })
    end
  end

  def attach(_prompt, _meta, [_ | _] = srcs, [host]),
    do: {:apply, Enum.map(srcs, &%Events.AttachPermanent{object_id: &1, target_id: host})}

  def attach(prompt, meta, [_ | _] = srcs, [_, _ | _] = hosts),
    do:
      refresh(prompt, %{meta | src_oids: srcs, candidates: hosts}, %{
        candidates: hosts
      })

  def attach(_, _, _, _), do: :resume

  def confirm(prompt, meta, pids),
    do: {:refresh, prompt, %{meta | pending_players: pids}}
end
