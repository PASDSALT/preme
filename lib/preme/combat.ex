defmodule Preme.Combat do
  @moduledoc """
  Coordinator for CR 506–511 combat phase turn-based actions, invoked by
  `Preme.Turn` on step entry.

  ## Step pipeline

    * **CR 508 (`:declare_attackers`)** — `enter_declare_attackers/2` always
      prompts the active player (unless they have already lost) using options
      prepared by `Preme.Combat.Attacks.prepare/4`. Submissions are validated
      atomically by `Preme.Combat.AttackDeclaration.validate/2`, followed by
      optional enlist helper prompts (CR 702.154a, CR 508.1g) before any taps
      or events are committed. Committing taps non-vigilance attackers
      (CR 508.1f) and enlisted helpers, emits `%Preme.Events.DeclareAttackers{}`
      (CR 508.3a, CR 508.4), records CR 508.6 `attacked_players`, and grants
      priority to the active player (CR 508.2) before `Preme.Turn` evaluates
      the CR 508.8 skip on step exit.
    * **CR 509 (`:declare_blockers`)** — `enter_declare_blockers/2` prompts
      each live attacked defending player sequentially in APNAP order with
      options from `Preme.Combat.Blocks.options/3`. Submissions are validated
      atomically by `Preme.Combat.Blocks.validate/4` without tapping blockers,
      updating `blockers`, `blocked_by`, and `blocked_attackers`, and emitting
      `%Preme.Events.DeclareBlockers{}`. Once all defending players finish,
      every remaining attacker becomes unblocked (CR 509.1h) and priority is
      granted (CR 509.2).
    * **CR 510 (`:combat_damage`)** — `enter_combat_damage/2` initializes the
      first-strike vs. regular damage step snapshot (`Preme.Combat.Damage.start/3`,
      CR 510.4, CR 702.7b), prompts the active player for any multi-blocker or
      trample attacker divisions (CR 510.1c free division without a damage
      assignment order; CR 702.19b), and then prompts each defending player in
      APNAP order for any multi-attacker blocker divisions (CR 510.1d).
      Creatures with `power <= 0` assign none (CR 510.1a); blocked attackers
      with zero live blockers (lacking trample) and blockers with zero live
      attackers assign none (CR 509.1h, CR 510.1c–d, CR 702.19d). All combat
      damage events are dealt simultaneously via `Preme.EventPipeline`
      (CR 510.2, permitting CR 616.1 replacement and prevention ordering),
      followed by SBAs and active player priority (CR 510.3).

  ## Multiplayer departure recovery & query helpers

  Exports `Preme.Prompt` / `Preme.Engine` departure callbacks
  (`handle_player_departed/5`, `handle_other_player_departed/5`, CR 800.4) and
  `Preme.Determinize` checkpoint support (`determinize_prompt/3`), as well as
  delegates to `Preme.Combat.Attacks` (`valid_attack_targets/3`) and
  `Preme.Combat.Offer` (`legal_next_assignments/3`, `repair_partial_plan/2`).
  """

  alias Preme.Characteristics
  alias Preme.Combat.{AttackDeclaration, Attacks, Blocks, Damage, DamageAssignment}
  alias Preme.CombatState
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Turn
  alias Preme.Zones

  # --- CR 508: Declare attackers ---

  @doc """
  Enters the `:declare_attackers` step turn-based action (CR 508.1).

  Ensures `state.combat` is initialized and prompts the active player with
  `:declare_attackers` options from `Preme.Combat.Attacks.prepare/4`. If the
  active player has already lost the game, skips the prompt and advances to
  SBAs and priority via `Preme.Turn.grant_priority_with_sba/3`.
  """
  @spec enter_declare_attackers(GameState.t(), [Events.event()]) :: term()
  def enter_declare_attackers(%GameState{active_player_id: active_pid} = state, prior_events) do
    state = %{state | combat: state.combat || CombatState.new()}
    active_player = Map.fetch!(state.players, active_pid)

    if active_player.lost? do
      Turn.grant_priority_with_sba(state, active_pid, prior_events)
    else
      %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: active_pid,
        kind: :declare_attackers,
        message: "#{active_player.name}: Declare attackers.",
        options: Attacks.prepare(state, active_pid, chars_map, rules).options,
        continuation: {__MODULE__, :handle_declare_attackers, %{}}
      }

      {:awaiting_input, active_pid, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, prior_events}
    end
  end

  # Serialized prompt continuation for `:declare_attackers`. Validates the
  # active player's `%{attacker_id => target}` map atomically, then collects
  # any optional enlist helper taps before committing taps and events.
  @doc false
  @spec handle_declare_attackers(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_declare_attackers(
        %GameState{active_player_id: active_pid} = state,
        _prompt,
        answer,
        _ctx
      )
      when is_map(answer) and not is_struct(answer) do
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
    plan = Attacks.prepare(state, active_pid, chars_map, rules)

    with :ok <- AttackDeclaration.validate(plan, answer) do
      # CR 508.1g / CR 702.154a: Gather all optional enlist choices before
      # committing any taps or events. A creature with vigilance is still attacking.
      instances =
        for oid <- Enum.sort(Map.keys(answer)),
            %{event: :enlist, id: id} <- chars_map[oid].abilities,
            do: {oid, id}

      if instances == [] do
        commit_attackers(state, answer, chars_map, [])
      else
        candidates = enlist_candidates(state, answer, chars_map)
        choose_enlist(state, answer, instances, candidates, [])
      end
    end
  end

  def handle_declare_attackers(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_attacker_declaration}
  end

  # CR 702.154a: Any non-attacking untapped creature without summoning sickness
  # controlled by the active player can be tapped for enlist (defender does not
  # prevent a creature from enlisting).
  defp enlist_candidates(state, answer, chars_map) do
    state
    |> Zones.ids(:battlefield)
    |> Enum.filter(fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      not Map.has_key?(answer, oid) and
        chars.controller_id == state.active_player_id and
        :creature in chars.types and
        not obj.tapped? and
        not Characteristics.summoning_sick_for?(obj, chars)
    end)
    |> Enum.sort()
  end

  defp choose_enlist(state, answer, remaining, candidates, payments)
       when remaining == [] or candidates == [] do
    commit_attackers(state, answer, Characteristics.all(state), payments)
  end

  defp choose_enlist(state, answer, [{oid, _} = instance | rest], candidates, payments) do
    {id, state} = GameState.allocate_prompt_id(state)
    ctx = %{attackers: answer, instance: instance, remaining: rest, payments: payments}

    prompt = %Prompt{
      id: id,
      player_id: state.active_player_id,
      kind: :choose_objects,
      message: "Choose up to one creature to tap for Enlist.",
      options: %{min: 0, max: 1, candidates: candidates, source_object_id: oid},
      continuation: {__MODULE__, :handle_enlist, ctx}
    }

    {:awaiting_input, prompt.player_id, prompt, %{state | pending_prompt: prompt}, []}
  end

  # Serialized `:choose_objects` continuation for optional enlist helper taps
  # (CR 702.154a, CR 508.1g). Each chosen helper is removed from remaining
  # candidates so the same creature cannot be tapped for two enlist instances.
  @doc false
  def handle_enlist(state, prompt, answer, ctx) do
    candidates = prompt.options.candidates

    case answer do
      [] ->
        choose_enlist(state, ctx.attackers, ctx.remaining, candidates, ctx.payments)

      [helper] ->
        if helper in candidates do
          payments = [{ctx.instance, helper} | ctx.payments]

          choose_enlist(
            state,
            ctx.attackers,
            ctx.remaining,
            List.delete(candidates, helper),
            payments
          )
        else
          {:error, :invalid_enlist_choice}
        end

      _ ->
        {:error, :invalid_enlist_choice}
    end
  end

  defp commit_attackers(%{active_player_id: active_pid} = state, answer, chars_map, payments) do
    prev_combat = state.combat || CombatState.new()

    attacker_defenders =
      Map.new(answer, fn
        {aid, {:player, def_pid}} -> {aid, def_pid}
        {aid, {:object, pw_oid}} -> {aid, Map.fetch!(chars_map, pw_oid).controller_id}
      end)

    combat = %{
      prev_combat
      | attackers_declared?: true,
        any_attacker_declared?: prev_combat.any_attacker_declared? or map_size(answer) > 0,
        # CR 508.6: Record players declared as attack targets; preserve this
        # history even if an attacker leaves combat or another enters attacking.
        attacked_players: for({_, {:player, pid}} <- answer, into: MapSet.new(), do: pid),
        attackers: answer,
        attacker_defenders: attacker_defenders
    }

    state = %{state | combat: combat, pending_prompt: nil}

    # CR 508.1f: Tap declared attackers that do not have vigilance.
    tap_events =
      answer
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reject(fn aid ->
        MapSet.member?(Map.fetch!(chars_map, aid).keywords, :vigilance)
      end)
      |> Enum.map(&%Events.TapPermanent{object_id: &1, player_id: active_pid})

    costs =
      for {_, oid} <- Enum.reverse(payments),
          do: %Events.TapPermanent{object_id: oid, player_id: active_pid}

    # CR 508.3a / CR 508.4: Emit DeclareAttackers alongside tapping so all
    # declared attackers (including those with vigilance) trigger `:attacks`
    # abilities and record that `active_pid` attacked this turn.
    declare_events =
      if map_size(answer) > 0 do
        [
          %Events.DeclareAttackers{
            player_id: active_pid,
            attackers: answer,
            enlisted: Map.new(payments)
          }
        ]
      else
        []
      end

    {next_state, events} = EventPipeline.apply_all(state, tap_events ++ costs ++ declare_events)
    # CR 508.2: Active player always receives priority in declare attackers
    # before CR 508.8 skips later steps on step exit.
    Turn.grant_priority_with_sba(next_state, active_pid, events)
  end

  # --- CR 509: Declare blockers ---

  @doc """
  Enters the `:declare_blockers` step turn-based action (CR 509.1).

  Collects every live defending player currently being attacked (directly or
  via a planeswalker they control) in APNAP order and prompts each sequentially
  to declare blockers. Once all defenders finish (or if none remain), marks
  unblocked attackers (CR 509.1h) and grants priority (CR 509.2).
  """
  @spec enter_declare_blockers(GameState.t(), [Events.event()]) :: term()
  def enter_declare_blockers(%GameState{} = state, prior_events) do
    combat = state.combat || CombatState.new()
    attacked_set = combat.attacker_defenders |> Map.values() |> MapSet.new()

    defenders =
      state
      |> GameState.apnap_order(include_lost?: false)
      |> Enum.filter(&MapSet.member?(attacked_set, &1))

    prompt_next_defender(state, defenders, prior_events)
  end

  defp prompt_next_defender(%GameState{active_player_id: active_pid} = state, [], prior_events) do
    prev_combat = state.combat || CombatState.new()

    # CR 509.1h: Every attacking creature with no blockers declared becomes an unblocked creature.
    unblocked =
      prev_combat.attackers
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(prev_combat.blocked_attackers, &1))
      |> MapSet.new()

    combat = %{
      prev_combat
      | blockers_declared?: true,
        unblocked_attackers: MapSet.union(prev_combat.unblocked_attackers, unblocked)
    }

    state = %{state | combat: combat}

    prio_pid =
      case Map.get(state.players, active_pid) do
        %Preme.Player{lost?: false} -> active_pid
        _ -> GameState.next_player(state, active_pid)
      end

    Turn.grant_priority_with_sba(state, prio_pid, prior_events)
  end

  defp prompt_next_defender(%GameState{} = state, [def_pid | rest], prior_events) do
    case Map.get(state.players, def_pid) do
      %Preme.Player{lost?: false} = def_player ->
        prompt_live_defender(state, def_pid, def_player, rest, prior_events)

      _ ->
        prompt_next_defender(state, rest, prior_events)
    end
  end

  defp prompt_live_defender(state, def_pid, def_player, rest, prior_events) do
    options = Blocks.options(state, def_pid, Characteristics.snapshot(state))
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: def_pid,
      kind: :declare_blockers,
      message: "#{def_player.name}: Declare blockers.",
      options: options,
      continuation: {__MODULE__, :handle_declare_blockers, %{def_pid: def_pid, remaining: rest}}
    }

    {:awaiting_input, def_pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     prior_events}
  end

  # --- Multiplayer departure recovery (CR 800.4) ---

  # `Preme.Prompt` departure callback invoked when the currently prompted player
  # leaves the game: marks attacker declaration done for active-player prompts,
  # skips to the next defender for blocker prompts, or advances combat damage
  # assignment without the departed player.
  @doc false
  def handle_player_departed(
        %GameState{active_player_id: active_pid} = state,
        %Prompt{},
        fun,
        _ctx,
        events
      )
      when fun in [:handle_declare_attackers, :handle_enlist] do
    prev_combat = state.combat || CombatState.new()
    combat = %{prev_combat | attackers_declared?: true}
    next_pid = GameState.next_player(state, active_pid)
    Turn.grant_priority_with_sba(%{state | combat: combat}, next_pid, events)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_declare_blockers,
        %{remaining: rest},
        events
      ) do
    prompt_next_defender(state, rest, events)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_assign_combat_damage,
        ctx,
        events
      ) do
    combat = state.combat || CombatState.new()
    chars_map = Characteristics.all(state)

    case Map.get(ctx, :role, :attackers) do
      :attackers ->
        remaining_defenders =
          refresh_remaining_defenders(
            Map.get(ctx, :remaining_defenders, []),
            %{},
            MapSet.new(),
            nil,
            state,
            combat,
            chars_map
          )

        prompt_next_blocker_damage_assignment(
          state,
          %{},
          %{},
          remaining_defenders,
          chars_map,
          events
        )

      :blockers ->
        refresh_blocker_damage_after_departure(state, nil, combat, chars_map, ctx, events)
    end
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  # `Preme.Engine` departure callback invoked when another player leaves the
  # game while a combat prompt is pending: refreshes live options/targets or
  # re-prompts when prior combat assignments were invalidated.
  @doc false
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_assign_combat_damage,
        {_departed_pid, ctx},
        events
      ) do
    combat = state.combat || CombatState.new()
    chars_map = Characteristics.all(state)

    case Map.get(ctx, :role, :attackers) do
      :attackers ->
        to_assign = Damage.attacker_choices(state, combat, chars_map)

        remaining_defenders =
          refresh_remaining_defenders(
            Map.get(ctx, :remaining_defenders, []),
            %{},
            MapSet.new(),
            nil,
            state,
            combat,
            chars_map
          )

        if map_size(to_assign) == 0 do
          prompt_next_blocker_damage_assignment(
            %{state | pending_prompt: nil},
            %{},
            %{},
            remaining_defenders,
            chars_map,
            events
          )
        else
          updated = %{
            prompt
            | options: %{attackers: to_assign},
              continuation:
                {__MODULE__, :handle_assign_combat_damage,
                 %{
                   role: :attackers,
                   to_assign: to_assign,
                   remaining_defenders: remaining_defenders
                 }}
          }

          {:awaiting_input, prompt.player_id, updated,
           %{state | priority_player_id: nil, pending_prompt: updated}, events}
        end

      :blockers ->
        refresh_blocker_damage_after_departure(state, prompt, combat, chars_map, ctx, events)
    end
  end

  # A departing player can invalidate an attack target, attacker, or reserved
  # enlist helper. Because no taps have been committed yet, rebuild a fresh
  # `:declare_attackers` prompt while preserving `prompt_id`.
  def handle_other_player_departed(state, %Prompt{id: prompt_id}, :handle_enlist, _ctx, events) do
    case enter_declare_attackers(state, events) do
      {:awaiting_input, pid, %Prompt{} = rebuilt, next_state, next_events} ->
        updated = %{rebuilt | id: prompt_id}
        {:awaiting_input, pid, updated, %{next_state | pending_prompt: updated}, next_events}

      other ->
        other
    end
  end

  def handle_other_player_departed(
        %GameState{active_player_id: active_pid} = state,
        %Prompt{} = prompt,
        :handle_declare_attackers,
        {_departed_pid, _ctx},
        events
      ) do
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
    updated = %{prompt | options: Attacks.prepare(state, active_pid, chars_map, rules).options}

    {:awaiting_input, prompt.player_id, updated,
     %{state | priority_player_id: nil, pending_prompt: updated}, events}
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_declare_blockers,
        {_departed_pid, %{def_pid: def_pid, remaining: rest} = ctx},
        events
      ) do
    pruned_rest = Enum.filter(rest, &Player.live?(state.players, &1))
    options = Blocks.options(state, def_pid, Characteristics.snapshot(state))

    if options.attackers == [] do
      prompt_next_defender(%{state | pending_prompt: nil}, pruned_rest, events)
    else
      updated = %{
        prompt
        | options: options,
          continuation: {__MODULE__, :handle_declare_blockers, %{ctx | remaining: pruned_rest}}
      }

      {:awaiting_input, prompt.player_id, updated,
       %{state | priority_player_id: nil, pending_prompt: updated}, events}
    end
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # Serialized prompt continuation for `:declare_blockers`. Validates the
  # defending player's `%{blocker_id => attacker_id | [attacker_id]}` map
  # atomically, updates combat blocking maps, emits `DeclareBlockers`, and
  # advances to the next defending player.
  @doc false
  @spec handle_declare_blockers(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_declare_blockers(
        %GameState{} = state,
        _prompt,
        answer,
        %{def_pid: def_pid, remaining: rest}
      )
      when is_map(answer) and not is_struct(answer) do
    with {:ok, normalized} <-
           Blocks.validate(state, def_pid, Characteristics.snapshot(state), answer) do
      next_combat = record_blocker_assignments(state.combat, normalized)
      next_state = %{state | combat: next_combat, pending_prompt: nil}
      block_ev = %Events.DeclareBlockers{player_id: def_pid, blockers: normalized}
      {state_after_ev, emitted} = EventPipeline.apply_all(next_state, [block_ev])
      prompt_next_defender(state_after_ev, rest, emitted)
    end
  end

  def handle_declare_blockers(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_blocker_declaration}
  end

  defp record_blocker_assignments(combat, normalized) do
    {new_blocked_by, new_blocked_attackers} =
      normalized
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(
        {combat.blocked_by, combat.blocked_attackers},
        &record_blocker_targets/2
      )

    %{
      combat
      | blockers: Map.merge(combat.blockers, normalized),
        blocked_by: new_blocked_by,
        blocked_attackers: new_blocked_attackers
    }
  end

  defp record_blocker_targets({bid, aids}, acc) do
    Enum.reduce(aids, acc, fn aid, {bb_acc, ba_acc} ->
      {Map.update(bb_acc, aid, [bid], &(&1 ++ [bid])), MapSet.put(ba_acc, aid)}
    end)
  end

  # --- CR 510: Combat damage ---

  @doc """
  Enters a `:combat_damage` step turn-based action (CR 510.1–510.4).

  Initializes `damage_step` (`:first_strike` or `:regular`) on first entry via
  `Preme.Combat.Damage.start/3`, prompts the active player for any required
  attacker damage divisions (CR 510.1c), then prompts defending players in
  APNAP order for any required blocker damage divisions (CR 510.1d), and
  finally deals all combat damage simultaneously (CR 510.2).
  """
  @spec enter_combat_damage(GameState.t(), [Events.event()]) :: term()
  def enter_combat_damage(%GameState{active_player_id: active_pid} = state, prior_events) do
    combat = state.combat || CombatState.new()
    chars_map = Characteristics.all(state)
    combat = Damage.start(state, combat, chars_map)
    state = %{state | combat: combat}
    to_assign = Damage.attacker_choices(state, combat, chars_map)
    defender_prompts = defenders_requiring_blocker_damage_assignment(state, combat, chars_map)

    if map_size(to_assign) == 0 do
      prompt_next_blocker_damage_assignment(
        state,
        %{},
        %{},
        defender_prompts,
        chars_map,
        prior_events
      )
    else
      active_player = Map.fetch!(state.players, active_pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: active_pid,
        kind: :assign_combat_damage,
        message: "#{active_player.name}: Assign combat damage.",
        options: %{attackers: to_assign},
        continuation:
          {__MODULE__, :handle_assign_combat_damage,
           %{role: :attackers, to_assign: to_assign, remaining_defenders: defender_prompts}}
      }

      {:awaiting_input, active_pid, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, prior_events}
    end
  end

  defp prompt_next_blocker_damage_assignment(
         state,
         attacker_assignments,
         blocker_assignments,
         [],
         chars_map,
         prior_events
       ) do
    deal_combat_damage(
      state,
      attacker_assignments,
      blocker_assignments,
      chars_map,
      prior_events
    )
  end

  defp prompt_next_blocker_damage_assignment(
         state,
         attacker_assignments,
         blocker_assignments,
         [{def_pid, _cached} | rest],
         chars_map,
         prior_events
       ) do
    combat = state.combat || CombatState.new()

    with %Player{lost?: false} = def_player <- Map.get(state.players, def_pid),
         to_assign when map_size(to_assign) > 0 <-
           Damage.blocker_choices(state, combat, chars_map, def_pid) do
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      # Blocker division prompts reuse the `:attackers` key in `options` to hold
      # `%{blocker_id => DamageAssignment.spec()}` so callers handle one shape.
      prompt = %Prompt{
        id: prompt_id,
        player_id: def_pid,
        kind: :assign_combat_damage,
        message: "#{def_player.name}: Assign combat damage.",
        options: %{attackers: to_assign},
        continuation:
          {__MODULE__, :handle_assign_combat_damage,
           %{
             role: :blockers,
             to_assign: to_assign,
             attacker_assignments: attacker_assignments,
             blocker_assignments: blocker_assignments,
             remaining_defenders: rest
           }}
      }

      {:awaiting_input, def_pid, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, prior_events}
    else
      _ ->
        prompt_next_blocker_damage_assignment(
          state,
          attacker_assignments,
          blocker_assignments,
          rest,
          chars_map,
          prior_events
        )
    end
  end

  # Reconciles previously submitted attacker and blocker damage assignments
  # after a player leaves mid-blocker-assignment (CR 800.4): re-prompts the
  # active player if their attacker assignment became invalid, otherwise prunes
  # stale blocker assignments and refreshes or advances defender prompts.
  defp refresh_blocker_damage_after_departure(state, prompt, combat, chars_map, ctx, events) do
    def_pid = prompt && prompt.player_id
    attacker_specs = Damage.attacker_choices(state, combat, chars_map)

    pruned_attackers =
      Map.get(ctx, :attacker_assignments, %{})
      |> prune_attacker_assignments(state, combat, chars_map)
      |> Map.take(Map.keys(attacker_specs))

    attackers_still_valid? =
      map_size(attacker_specs) == 0 or
        (Map.keys(attacker_specs) -- Map.keys(pruned_attackers) == [] and
           match?(
             {:ok, _},
             Damage.validate_attackers(pruned_attackers, attacker_specs, state, combat, chars_map)
           ))

    if map_size(attacker_specs) > 0 and not attackers_still_valid? do
      # A departing player took a blocker or target that invalidated the active
      # player's earlier damage assignment; re-prompt attacker damage cleanly.
      active_pid = state.active_player_id
      active_player = Map.fetch!(state.players, active_pid)
      defender_prompts = defenders_requiring_blocker_damage_assignment(state, combat, chars_map)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      reprompt = %Prompt{
        id: prompt_id,
        player_id: active_pid,
        kind: :assign_combat_damage,
        message: "#{active_player.name}: Assign combat damage.",
        options: %{attackers: attacker_specs},
        continuation:
          {__MODULE__, :handle_assign_combat_damage,
           %{role: :attackers, to_assign: attacker_specs, remaining_defenders: defender_prompts}}
      }

      {:awaiting_input, active_pid, reprompt,
       %{state | priority_player_id: nil, pending_prompt: reprompt}, events}
    else
      {pruned_blockers, invalidated_defenders} =
        prune_blocker_assignments(
          Map.get(ctx, :blocker_assignments, %{}),
          state,
          combat,
          chars_map
        )

      remaining_defenders =
        refresh_remaining_defenders(
          Map.get(ctx, :remaining_defenders, []),
          pruned_blockers,
          invalidated_defenders,
          def_pid,
          state,
          combat,
          chars_map
        )

      to_assign =
        if is_nil(def_pid),
          do: %{},
          else: Damage.blocker_choices(state, combat, chars_map, def_pid)

      if is_nil(prompt) or map_size(to_assign) == 0 do
        prompt_next_blocker_damage_assignment(
          %{state | pending_prompt: nil},
          pruned_attackers,
          pruned_blockers,
          remaining_defenders,
          chars_map,
          events
        )
      else
        updated = %{
          prompt
          | options: %{attackers: to_assign},
            continuation:
              {__MODULE__, :handle_assign_combat_damage,
               %{
                 ctx
                 | to_assign: to_assign,
                   attacker_assignments: pruned_attackers,
                   blocker_assignments: pruned_blockers,
                   remaining_defenders: remaining_defenders
               }}
        }

        {:awaiting_input, def_pid, updated,
         %{state | priority_player_id: nil, pending_prompt: updated}, events}
      end
    end
  end

  defp prune_attacker_assignments(assignments, state, combat, chars_map) do
    for {aid, dist} <- assignments,
        Map.has_key?(combat.attackers, aid),
        Map.has_key?(state.objects, aid),
        live_blockers = MapSet.new(Map.get(combat.blocked_by, aid, [])),
        live_target <- [live_attack_target_for_prune(state, chars_map, combat.attackers[aid])],
        Enum.all?(dist, fn {rec, _amt} ->
          (is_integer(rec) and MapSet.member?(live_blockers, rec)) or
            (not is_nil(live_target) and rec == live_target)
        end),
        into: %{} do
      {aid, dist}
    end
  end

  defp live_attack_target_for_prune(state, _chars_map, {:player, pid} = target) do
    if Player.live?(state.players, pid), do: target, else: nil
  end

  defp live_attack_target_for_prune(state, chars_map, {:object, oid} = target) do
    if Map.has_key?(state.objects, oid) and Map.has_key?(chars_map, oid), do: target, else: nil
  end

  defp live_attack_target_for_prune(_state, _chars_map, _), do: nil

  defp prune_blocker_assignments(assignments, state, combat, chars_map) do
    specs_by_player =
      for pid <- GameState.apnap_order(state, include_lost?: false),
          into: %{},
          do: {pid, Damage.blocker_choices(state, combat, chars_map, pid)}

    Enum.reduce(assignments, {%{}, MapSet.new()}, fn {bid, dist}, {kept, invalidated} ->
      with true <- Map.has_key?(combat.blockers, bid) and Map.has_key?(state.objects, bid),
           %{controller_id: ctrl} <- Map.get(chars_map, bid),
           true <- Player.live?(state.players, ctrl) do
        live_specs = Map.get(specs_by_player, ctrl, %{})

        case Map.fetch(live_specs, bid) do
          {:ok, spec} ->
            if match?({:ok, _}, DamageAssignment.validate(%{bid => dist}, %{bid => spec})) do
              {Map.put(kept, bid, dist), invalidated}
            else
              {kept, MapSet.put(invalidated, ctrl)}
            end

          :error ->
            # Blocker no longer needs a division choice (<= 1 live attacker or
            # power <= 0); drop the stale assignment so `Damage.events/5` uses
            # the automatic or zero distribution.
            {kept, invalidated}
        end
      else
        _ ->
          {kept, invalidated}
      end
    end)
  end

  defp refresh_remaining_defenders(
         remaining,
         pruned_blockers,
         invalidated,
         current_def,
         state,
         combat,
         chars_map
       ) do
    live_remaining = Enum.filter(remaining, fn {dpid, _} -> Player.live?(state.players, dpid) end)
    already = MapSet.new(live_remaining, &elem(&1, 0))
    already = if current_def, do: MapSet.put(already, current_def), else: already

    extra =
      for pid <- GameState.apnap_order(state, include_lost?: false),
          not MapSet.member?(already, pid),
          specs = Damage.blocker_choices(state, combat, chars_map, pid),
          map_size(specs) > 0,
          MapSet.member?(invalidated, pid) or
            Enum.any?(Map.keys(specs), &(not Map.has_key?(pruned_blockers, &1))) do
        {pid, specs}
      end

    live_remaining ++ extra
  end

  # CR 510.1d: Defending players in APNAP order who control a live eligible
  # blocker blocking 2+ live attackers with power > 0 must divide its damage.
  defp defenders_requiring_blocker_damage_assignment(state, combat, chars_map) do
    state
    |> GameState.apnap_order(include_lost?: false)
    |> Enum.flat_map(fn pid ->
      specs = Damage.blocker_choices(state, combat, chars_map, pid)
      if map_size(specs) > 0, do: [{pid, specs}], else: []
    end)
  end

  # Serialized prompt continuation for `:assign_combat_damage`. Handles both
  # `:attackers` (CR 510.1c + trample check) and `:blockers` (CR 510.1d) roles,
  # advancing to the next defender prompt or simultaneous combat damage dealing.
  @doc false
  @spec handle_assign_combat_damage(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_assign_combat_damage(
        %GameState{} = state,
        _prompt,
        answer,
        %{role: :blockers, to_assign: to_assign} = ctx
      )
      when is_map(answer) and not is_struct(answer) do
    with {:ok, validated} <- DamageAssignment.validate(answer, to_assign) do
      chars_map = Characteristics.all(state)
      next_state = %{state | pending_prompt: nil}

      prompt_next_blocker_damage_assignment(
        next_state,
        Map.get(ctx, :attacker_assignments, %{}),
        Map.merge(Map.get(ctx, :blocker_assignments, %{}), validated),
        Map.get(ctx, :remaining_defenders, []),
        chars_map,
        []
      )
    end
  end

  def handle_assign_combat_damage(
        %GameState{} = state,
        _prompt,
        answer,
        %{to_assign: to_assign} = ctx
      )
      when is_map(answer) and not is_struct(answer) do
    chars_map = Characteristics.all(state)
    combat = state.combat || CombatState.new()

    with {:ok, validated} <-
           Damage.validate_attackers(answer, to_assign, state, combat, chars_map) do
      next_state = %{state | pending_prompt: nil}

      prompt_next_blocker_damage_assignment(
        next_state,
        validated,
        %{},
        Map.get(ctx, :remaining_defenders, []),
        chars_map,
        []
      )
    end
  end

  def handle_assign_combat_damage(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_damage_assignment}
  end

  defp deal_combat_damage(
         %GameState{active_player_id: active_pid} = state,
         chosen_attacker_assignments,
         chosen_blocker_assignments,
         chars_map,
         prior_events
       ) do
    combat = state.combat || CombatState.new()

    # CR 510.2: Deal all combat damage simultaneously; CR 616.1: affected
    # players may order replacement and prevention effects first.
    EventPipeline.apply_all_and_continue(
      state,
      Damage.events(
        state,
        combat,
        chosen_attacker_assignments,
        chosen_blocker_assignments,
        chars_map
      ),
      {__MODULE__, :after_combat_damage, %{active_pid: active_pid}},
      prior_events
    )
  end

  # `Preme.EventPipeline` continuation after simultaneous combat damage resolves
  # (CR 510.3: run SBAs and grant priority to the active player).
  @doc false
  def after_combat_damage(state, %{active_pid: active_pid}, events) do
    Turn.grant_priority_with_sba(state, active_pid, events)
  end

  # --- Public query delegates and checkpoint determinization ---

  @doc """
  Returns valid attack targets for `active_pid` against `chars_map`: live
  opponents (`{:player, pid}`) followed by opponent-controlled planeswalkers on
  `:battlefield` (`{:object, oid}`). Delegates to
  `Preme.Combat.Attacks.valid_attack_targets/3`.
  """
  defdelegate valid_attack_targets(state, active_pid, chars_map), to: Attacks

  @doc """
  Returns every assignment for `next_id` in `offer` that admits at least one
  legal completion extending `partial`. Use `:skip` in `partial` for skipped
  combatants and omit skipped keys when submitting the final declaration.
  Delegates to `Preme.Combat.Offer.legal_next_assignments/3`.
  """
  defdelegate legal_next_assignments(offer, partial, next_id), to: Preme.Combat.Offer

  @doc """
  Completes or repairs `plan` into a full legal declaration for `offer`,
  preferring entries already present in `plan` when legal, or returns `nil` if
  no completion exists. Delegates to `Preme.Combat.Offer.repair_partial_plan/2`.
  """
  defdelegate repair_partial_plan(offer, plan), to: Preme.Combat.Offer

  @prompt_handlers [
    :handle_assign_combat_damage,
    :handle_declare_attackers,
    :handle_declare_blockers,
    :handle_enlist
  ]

  # `Preme.Determinize` callback. Combat prompts only reference public
  # battlefield objects and player IDs, so no hidden-zone ID remapping is needed.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
