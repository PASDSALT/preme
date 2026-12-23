defmodule Preme.Effects.FaceDown do
  @moduledoc """
  Execution helpers for manifest (CR 701.40), cloak (CR 701.58), and manifest dread
  (CR 701.62), invoked by `Preme.Effects.VM`.

  Prompt and pipeline continuations keep pointing at `Preme.Effects.VM` (which delegates back
  here) so serialized checkpoints retain stable callback targets. A completed player loop
  returns `{:continue, state, frames, ctx, env, events, on_complete}` for the VM to step
  directly, preserving the distinction between stepping and resuming after a prompt.
  """
  alias Preme.Effects.ExecutionContext
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Prompt
  alias Preme.Zones

  # --- Manifest and cloak ---

  @doc """
  Executes a manifest (CR 701.40) or cloak (CR 701.58) instruction for `player_subj`.

  Supports `{:library_top, count_expr}` (putting top library cards face down onto the
  battlefield one at a time, stopping cleanly on an empty library per CR 701.40e / CR 701.58e)
  and `:hand` (prompting each live player in APNAP order to choose a card from hand).
  """
  def step_manifest_or_cloak(state, kind, player_subj, {:library_top, count_expr}, opts, vm) do
    case Eval.eval_int_checked(state, count_expr, vm.ctx, vm.env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, player_subj, vm.ctx, vm.env)
        run_manifest_or_cloak_library_players(state, kind, pids, n, opts, vm)

      _ ->
        {:continue, state, vm.frames, vm.ctx, vm.env, vm.events, vm.on_complete}
    end
  end

  def step_manifest_or_cloak(state, kind, player_subj, :hand, opts, vm) do
    pids = Eval.resolve_live_players_apnap(state, player_subj, vm.ctx, vm.env)
    run_manifest_or_cloak_hand_players(state, kind, pids, opts, vm)
  end

  defp run_manifest_or_cloak_library_players(state, _kind, [], _count, _opts, vm) do
    {:continue, state, vm.frames, vm.ctx, vm.env, vm.events, vm.on_complete}
  end

  defp run_manifest_or_cloak_library_players(state, kind, [pid | more_pids], count, opts, vm) do
    run_manifest_or_cloak_library_loop(
      state,
      %{
        kind: kind,
        pid: pid,
        remaining: count,
        more_pids: more_pids,
        count_per_player: count,
        opts: opts,
        frames: vm.frames,
        ctx: vm.ctx,
        env: vm.env,
        on_complete: vm.on_complete
      },
      vm.events
    )
  end

  # CR 701.40e / CR 701.58e: Manifest/cloak top cards of library one at a time; empty library stops cleanly.
  defp run_manifest_or_cloak_library_loop(state, %{remaining: rem} = meta, events)
       when rem <= 0 do
    next_manifest_or_cloak_player(state, meta, events)
  end

  defp run_manifest_or_cloak_library_loop(
         state,
         %{kind: kind, pid: pid, remaining: rem} = meta,
         events
       ) do
    case Zones.card_ids(state, {:library, pid}) do
      [top_oid | _] ->
        move = %Events.MoveZone{
          object_id: top_oid,
          to: :battlefield,
          controller_id: pid,
          reason: :effect,
          position: :bottom,
          meta: %{face_down?: true, face_down_kind: kind}
        }

        EventPipeline.apply_all_with_batch_events(
          state,
          [move],
          {Preme.Effects.VM, :resume_after_manifest_or_cloak_top, %{meta | remaining: rem - 1}},
          events
        )

      [] ->
        next_manifest_or_cloak_player(state, meta, events)
    end
  end

  defp next_manifest_or_cloak_player(state, meta, events) do
    vm = %{
      frames: meta.frames,
      ctx: meta.ctx,
      env: meta.env,
      events: events,
      on_complete: meta.on_complete
    }

    run_manifest_or_cloak_library_players(
      state,
      meta.kind,
      meta.more_pids,
      meta.count_per_player,
      meta.opts,
      vm
    )
  end

  # Pipeline callback delegated from Preme.Effects.VM after manifesting/cloaking one library card.
  @doc false
  def resume_after_manifest_or_cloak_top(
        state,
        %{pid: pid, opts: opts, ctx: ctx, env: env} = meta,
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    next_meta = %{meta | ctx: next_ctx, env: next_env}

    counter_events =
      case Map.get(opts, :then_put_counters) do
        {counter_kind, val_expr} ->
          build_post_manifest_counter_events(
            state,
            batch_events,
            counter_kind,
            val_expr,
            pid,
            next_ctx,
            next_env
          )

        _ ->
          []
      end

    if counter_events == [] do
      run_manifest_or_cloak_library_loop(state, next_meta, caller_events)
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        counter_events,
        {Preme.Effects.VM, :resume_after_manifest_counters, next_meta},
        caller_events
      )
    end
  end

  # Pipeline callback delegated from Preme.Effects.VM after post-manifest counters are placed.
  @doc false
  def resume_after_manifest_counters(
        state,
        %{ctx: ctx, env: env} = meta,
        caller_events,
        batch_events
      ) do
    {ctx, next_env} = ExecutionContext.after_batch(ctx, env, caller_events, batch_events)
    next_meta = %{meta | ctx: ctx, env: next_env}
    run_manifest_or_cloak_library_loop(state, next_meta, caller_events)
  end

  defp build_post_manifest_counter_events(
         state,
         batch_events,
         counter_kind,
         val_expr,
         by_pid,
         ctx,
         env
       ) do
    with {:ok, n} when n > 0 <- Eval.eval_int_checked(state, val_expr, ctx, env),
         %Events.MoveZone{to: :battlefield, new_object_id: new_oid} when is_integer(new_oid) <-
           Enum.find(batch_events, &match?(%Events.MoveZone{to: :battlefield}, &1)),
         %GameObject{zone: :battlefield} <- Map.get(state.objects, new_oid) do
      [
        %Events.AddCounter{
          object_id: new_oid,
          kind: counter_kind,
          amount: n,
          by_player_id: by_pid,
          from_effect?: true
        }
      ]
    else
      _ -> []
    end
  end

  @doc """
  Steps through `pids` in order, prompting each live player with a non-empty hand to choose one
  card to manifest or cloak face down onto the battlefield.
  """
  def run_manifest_or_cloak_hand_players(state, _kind, [], _opts, vm) do
    {:continue, state, vm.frames, vm.ctx, vm.env, vm.events, vm.on_complete}
  end

  def run_manifest_or_cloak_hand_players(state, kind, [pid | more_pids], opts, vm) do
    candidates = Zones.card_ids(state, {:hand, pid})

    if candidates == [] or not ExecutionContext.live_player?(state, pid) do
      run_manifest_or_cloak_hand_players(state, kind, more_pids, opts, vm)
    else
      %{frames: rest, ctx: ctx, env: env, events: events, on_complete: on_complete} = vm
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      {reason, verb} =
        if kind == :cloak,
          do: {:choose_cloak_from_hand, "cloak"},
          else: {:choose_manifest_from_hand, "manifest"}

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :choose_objects,
        message: "#{player.name}: Choose a card from your hand to #{verb}.",
        allow_mana_abilities?: false,
        options: %{
          candidates: candidates,
          min: 1,
          max: 1,
          reason: reason,
          zone: {:hand, pid}
        },
        continuation:
          {Preme.Effects.VM, :handle_choose_manifest_or_cloak_from_hand,
           %{
             kind: kind,
             pid: pid,
             candidates: candidates,
             more_pids: more_pids,
             opts: opts,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    end
  end

  # Prompt callback delegated from Preme.Effects.VM for hand manifest/cloak selection.
  @doc false
  def handle_choose_manifest_or_cloak_from_hand(
        %GameState{} = state,
        %Prompt{player_id: pid},
        [chosen_oid],
        %{kind: kind, candidates: candidates} = meta
      )
      when is_integer(chosen_oid) do
    if chosen_oid in candidates do
      cleared = %{state | pending_prompt: nil}

      move = %Events.MoveZone{
        object_id: chosen_oid,
        to: :battlefield,
        controller_id: pid,
        reason: :effect,
        position: :bottom,
        meta: %{face_down?: true, face_down_kind: kind}
      }

      EventPipeline.apply_all_with_batch_events(
        cleared,
        [move],
        {Preme.Effects.VM, :resume_after_manifest_or_cloak_hand, meta},
        []
      )
    else
      {:error, :invalid_object_choice}
    end
  end

  def handle_choose_manifest_or_cloak_from_hand(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_object_choice}

  # Pipeline callback delegated from Preme.Effects.VM after moving the chosen hand card.
  @doc false
  def resume_after_manifest_or_cloak_hand(
        state,
        %{
          kind: kind,
          more_pids: more_pids,
          opts: opts,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        caller_events,
        batch_events
      ) do
    {ctx, next_env} = ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    vm = %{
      frames: rest,
      ctx: ctx,
      env: next_env,
      events: caller_events,
      on_complete: on_complete
    }

    run_manifest_or_cloak_hand_players(state, kind, more_pids, opts, vm)
  end

  # --- Manifest dread ---

  @doc """
  Steps through live players in APNAP order for manifest dread (CR 701.62a).

  Each player looks at up to the top two cards of their library, manifests the sole card
  automatically (or chooses one when two are present), moves any remaining looked-at card to
  its owner's graveyard, and optionally attaches the source permanent when `opts[:attach_self?]`
  is `true`.
  """
  def run_manifest_dread_players(state, [], _opts, rest, ctx, env, events, on_complete) do
    {:continue, state, rest, ctx, env, events, on_complete}
  end

  def run_manifest_dread_players(
        state,
        [pid | more_pids],
        opts,
        rest,
        ctx,
        env,
        events,
        on_complete
      ) do
    if not ExecutionContext.live_player?(state, pid) do
      run_manifest_dread_players(state, more_pids, opts, rest, ctx, env, events, on_complete)
    else
      top_oids = state |> Zones.card_ids({:library, pid}) |> Enum.take(2)

      meta = %{
        pid: pid,
        looked_oids: top_oids,
        more_pids: more_pids,
        opts: opts,
        frames: rest,
        ctx: ctx,
        env: env,
        on_complete: on_complete
      }

      case top_oids do
        [] ->
          run_manifest_dread_players(state, more_pids, opts, rest, ctx, env, events, on_complete)

        [only_oid] ->
          eid = Map.fetch!(state.objects, only_oid).entity_id
          look_ev = %Events.CardsShown{entity_ids: [eid], viewers: [pid], reason: :look}

          move_ev = %Events.MoveZone{
            object_id: only_oid,
            to: :battlefield,
            controller_id: pid,
            reason: :effect,
            position: :bottom,
            meta: %{face_down?: true, face_down_kind: :manifest}
          }

          EventPipeline.apply_all_with_batch_events(
            state,
            [look_ev, move_ev],
            {Preme.Effects.VM, :resume_after_manifest_dread_entry, meta},
            events
          )

        [c1, c2] ->
          eids = [
            Map.fetch!(state.objects, c1).entity_id,
            Map.fetch!(state.objects, c2).entity_id
          ]

          look_ev = %Events.CardsShown{entity_ids: eids, viewers: [pid], reason: :look}
          {after_look, emitted_look} = EventPipeline.apply_all(state, [look_ev])
          player = Map.fetch!(after_look.players, pid)
          {prompt_id, after_alloc} = GameState.allocate_prompt_id(after_look)

          prompt = %Prompt{
            id: prompt_id,
            player_id: pid,
            kind: :choose_objects,
            message: "#{player.name}: Choose a card to manifest (manifest dread).",
            allow_mana_abilities?: false,
            options: %{
              candidates: [c1, c2],
              min: 1,
              max: 1,
              reason: :choose_manifest_dread,
              zone: {:library, pid}
            },
            continuation: {Preme.Effects.VM, :handle_choose_manifest_dread, meta}
          }

          {:awaiting_input, pid, prompt,
           %{after_alloc | priority_player_id: nil, pending_prompt: prompt},
           events ++ emitted_look}
      end
    end
  end

  # Prompt callback delegated from Preme.Effects.VM for choosing which looked-at card to manifest.
  @doc false
  def handle_choose_manifest_dread(
        %GameState{} = state,
        %Prompt{player_id: pid},
        [chosen_oid],
        %{looked_oids: looked_oids} = meta
      )
      when is_integer(chosen_oid) do
    if chosen_oid in looked_oids do
      cleared = %{state | pending_prompt: nil}

      move = %Events.MoveZone{
        object_id: chosen_oid,
        to: :battlefield,
        controller_id: pid,
        reason: :effect,
        position: :bottom,
        meta: %{face_down?: true, face_down_kind: :manifest}
      }

      EventPipeline.apply_all_with_batch_events(
        cleared,
        [move],
        {Preme.Effects.VM, :resume_after_manifest_dread_entry, meta},
        []
      )
    else
      {:error, :invalid_object_choice}
    end
  end

  def handle_choose_manifest_dread(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_object_choice}

  # CR 701.62a / CR 701.40f: Move every looked-at card still in the library to its owner's
  # graveyard, then optionally attach the source permanent to the manifested creature.
  # Pipeline callback delegated from Preme.Effects.VM.
  @doc false
  def resume_after_manifest_dread_entry(
        state,
        %{pid: pid, looked_oids: looked_oids, ctx: ctx, env: env} = meta,
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    manifested_oid =
      Enum.find_value(batch_events, fn
        %Events.MoveZone{to: :battlefield, new_object_id: new_oid} when is_integer(new_oid) ->
          new_oid

        _ ->
          nil
      end)

    gy_moves =
      Enum.flat_map(looked_oids, fn oid ->
        case Map.get(state.objects, oid) do
          %GameObject{zone: {:library, ^pid}, owner_id: owner_id} ->
            [
              %Events.MoveZone{
                object_id: oid,
                to: {:graveyard, owner_id},
                controller_id: owner_id,
                reason: :effect,
                position: :top
              }
            ]

          _ ->
            []
        end
      end)

    next_meta =
      meta
      |> Map.put(:ctx, next_ctx)
      |> Map.put(:env, next_env)
      |> Map.put(:manifested_oid, manifested_oid)

    if gy_moves == [] do
      resume_after_manifest_dread_gy(state, next_meta, caller_events, [])
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        gy_moves,
        {Preme.Effects.VM, :resume_after_manifest_dread_gy, next_meta},
        caller_events
      )
    end
  end

  # Pipeline callback delegated from Preme.Effects.VM after the graveyard move in manifest dread.
  @doc false
  def resume_after_manifest_dread_gy(
        state,
        %{
          manifested_oid: manifested_oid,
          more_pids: more_pids,
          opts: opts,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        caller_events,
        batch_events
      ) do
    {ctx, next_env} = ExecutionContext.after_batch(ctx, env, caller_events, batch_events)
    src_oid = Map.get(ctx, :source_object_id)

    attach_evs =
      if Map.get(opts, :attach_self?, false) and is_integer(src_oid) and
           is_integer(manifested_oid) and
           match?(%GameObject{zone: :battlefield}, Map.get(state.objects, src_oid)) and
           match?(%GameObject{zone: :battlefield}, Map.get(state.objects, manifested_oid)) do
        [%Events.AttachPermanent{object_id: src_oid, target_id: manifested_oid}]
      else
        []
      end

    if attach_evs == [] do
      run_manifest_dread_players(
        state,
        more_pids,
        opts,
        rest,
        ctx,
        next_env,
        caller_events,
        on_complete
      )
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        attach_evs,
        {Preme.Effects.VM, :resume_after_manifest_dread_attach,
         %{
           more_pids: more_pids,
           opts: opts,
           frames: rest,
           ctx: ctx,
           env: next_env,
           on_complete: on_complete
         }},
        caller_events
      )
    end
  end

  # Pipeline callback delegated from Preme.Effects.VM after optional attachment in manifest dread.
  @doc false
  def resume_after_manifest_dread_attach(
        state,
        %{
          more_pids: more_pids,
          opts: opts,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        caller_events,
        batch_events
      ) do
    {ctx, next_env} = ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    run_manifest_dread_players(
      state,
      more_pids,
      opts,
      rest,
      ctx,
      next_env,
      caller_events,
      on_complete
    )
  end
end
