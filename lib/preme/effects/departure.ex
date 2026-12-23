defmodule Preme.Effects.Departure do
  @moduledoc """
  Continuation-recovery decisions when a player leaves a multiplayer game while an effect
  prompt is pending (CR 800.4).

  Called by `Preme.Effects.VM` on player departure:

  - When the departed player owned the pending prompt (`owner/3`), their unanswered choice is
    skipped or recorded as unpaid per CR 800.4f–g.
  - When a different player departed, the remaining helper functions prune departed players and
    objects from the active prompt offer and either refresh the prompt or advance the effect.

  `Preme.Effects.VM` executes the returned directive and retains ownership of serialized prompt
  callbacks.
  """
  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.ObjectChoices
  alias Preme.Effects.OptionalPayment
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Player
  alias Preme.Projection.Descriptions

  @doc """
  Decides how `Preme.Effects.VM` should advance when `pid` (the owner of the pending prompt)
  leaves the game (CR 800.4f–g).

  Dispatches on the saved VM callback `fun` and continuation `meta`, returning a VM recovery
  directive (such as `{:may, pids}`, `{:unpaid, pid, branch}`, `{:apply, events}`, or
  `:resume`), or `:fallback` when `meta` does not carry standard VM continuation keys.
  """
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

  # Single decisions have no player loop to advance.
  defp skip(_, fun, _)
       when fun in ~w(handle_choose_mana handle_choose_attach_host handle_choose_cast_from_exile handle_choose_color_for_protection handle_choose_exile_and_plot handle_choose_objects_to_play handle_choose_opponent_for_control handle_explore_may_graveyard handle_myriad handle_new_targets handle_proliferate handle_retarget_stack_object)a,
       do: :resume

  defp skip(_, fun, _),
    do:
      raise(
        ArgumentError,
        "unhandled chooser departure in effects/departure.ex for #{inspect(fun)}"
      )

  @doc """
  Filters `pids` to live players other than `departed`.
  """
  def remaining(state, pids, departed) do
    Enum.filter(pids, &(&1 != departed and live?(state, &1)))
  end

  defp live?(state, pid), do: Player.live?(state.players, pid)

  defp refresh(prompt, meta, changes) do
    {:refresh, %{prompt | options: Map.merge(prompt.options, changes)}, meta}
  end

  @doc """
  Refreshes an opponent-selection prompt with the remaining live `pids`, or returns `:resume`
  if no live opponents remain.
  """
  def opponents(_prompt, _meta, []), do: :resume

  def opponents(prompt, meta, pids),
    do:
      refresh(prompt, %{meta | opponents: pids}, %{
        players: pids
      })

  @doc """
  Refreshes a spell-copy new-targets prompt with recomputed target `slots`.
  """
  def targets(prompt, meta, slots) do
    public =
      Enum.map(slots, &Map.take(&1, [:slot_id, :spec, :current, :legal_targets, :kept_division]))

    refresh(prompt, %{meta | slots: slots}, %{slots: public})
  end

  @doc """
  Refreshes a cast-from-objects prompt with surviving candidate `ids`, or returns `:resume` if
  none remain.
  """
  def cast(_prompt, _meta, []), do: :resume

  def cast(prompt, meta, ids),
    do: refresh(prompt, %{meta | candidates: ids}, %{cards: ids})

  @doc """
  Prunes departed objects from a play-permission choice prompt, clamping `min` and `max` to
  the remaining candidate count or returning `:resume` if no candidates remain.
  """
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

  @doc """
  Refreshes a sacrifice-choice prompt against surviving candidate `ids` and `pids`, or skips
  to `{:sacrifice, pids}` when no legal sacrifices remain.
  """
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

  @doc """
  Refreshes a keep-one-per-type sacrifice prompt from `{controlled, by_type, types}`.

  Skips directly to `{:keep_types, pids, sac_oids}` when the player controls no permanents or
  when no types can be kept (adding all controlled permanents to `sac_oids`).
  """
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

  @doc """
  Refreshes a choose-and-move prompt with surviving `ids` and recalculated
  `{minimum, maximum, suffix}`, or skips to `{:move, pids}` when nothing can be moved.
  """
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

  @doc """
  Removes `departed` and any non-live players from `branch.more_pids` and appends them to
  `branch.unpaid_pids` so branch settlement treats them as unpaid (CR 800.4f).
  """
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

  @doc """
  Recomputes object candidates for an optional-cost prompt and prunes `meta.branch_acc`.

  Marks the prompt owner `{:unpaid, player_id, branch}` if fewer than `meta.count` legal
  candidates remain; otherwise refreshes the prompt with the updated candidate list.
  """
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

  @doc """
  Refreshes an optional named-cost prompt when still legal (`true`), or returns
  `{:declined, kind, {:unpaid, player_id, branch}}` when no longer payable (`false`).
  """
  def named_cost(prompt, meta, branch, true),
    do: {:refresh, prompt, %{meta | branch_acc: branch}}

  def named_cost(prompt, meta, branch, false),
    do: {:declined, meta.kind, {:unpaid, prompt.player_id, branch}}

  @doc """
  Refreshes an optional named-move prompt when still legal (`true`), or returns
  `{:declined, :move_zone, {:move, pids}}` when no longer possible (`false`).
  """
  def named_move(prompt, meta, pids, true),
    do: {:refresh, prompt, %{meta | remaining_pids: pids}}

  def named_move(_prompt, _meta, pids, false), do: {:declined, :move_zone, {:move, pids}}

  @doc """
  Refreshes a choose-and-untap prompt with surviving `ids` (clamping `max` to
  `meta.orig_max`), or returns `{:untap, pids}` when no candidates remain.
  """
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

  @doc """
  Builds the ordered option-tag list for an `:unless_player_acts` prompt (`legal` alternatives
  followed by `default`).
  """
  def unless_options(legal, default),
    do: Enum.map(legal, fn {alt, _} -> alt.option end) ++ [default.option]

  @doc """
  Refreshes either the top-level option prompt or the object-selection sub-prompt for an
  `:unless_player_acts` choice.

  If the player's previously selected alternative is no longer legal in `legal`, re-queues the
  player onto `{:unless, [player_id | pids]}`.
  """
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

  @doc """
  Resolves a pending attachment prompt after a departure.

  Applies `%Preme.Events.AttachPermanent{}` immediately when exactly one legal host remains,
  refreshes the prompt when multiple hosts remain, or returns `:resume` when no legal
  attachment pairs survive.
  """
  def attach(_prompt, _meta, [_ | _] = srcs, [host]),
    do: {:apply, Enum.map(srcs, &%Events.AttachPermanent{object_id: &1, target_id: host})}

  def attach(prompt, meta, [_ | _] = srcs, [_, _ | _] = hosts),
    do:
      refresh(prompt, %{meta | src_oids: srcs, candidates: hosts}, %{
        candidates: hosts
      })

  def attach(_, _, _, _), do: :resume

  @doc """
  Refreshes a `:may` confirmation prompt with the remaining live `pending_players`.
  """
  def confirm(prompt, meta, pids),
    do: {:refresh, prompt, %{meta | pending_players: pids}}
end
