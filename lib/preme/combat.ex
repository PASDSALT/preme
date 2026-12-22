defmodule Preme.Combat do
  @moduledoc """
  CR 506–511 Combat Phase turn-based actions.

  - CR 508: Always prompts `:declare_attackers` to the active player, validates
    atomically, taps non-vigilance attackers, and always grants active player
    priority in `:declare_attackers` (CR 508.2) before CR 508.8 skip on exit.
  - CR 509: Prompts each attacked defending player in APNAP order (D17), validates
    untapped creatures without tapping blockers, records `blocked_attackers`
    (CR 509.1h), and grants active player priority (CR 509.2).
  - CR 510: Post-*Foundations* CR 510.1c free multi-blocker damage division
    without damage assignment order, `power <= 0` assigns none (CR 510.1a),
    blocked-with-0-blockers and blocker-with-0-attackers assign none (CR 509.1h,
    510.1c–d), deals all combat damage simultaneously (CR 510.2), then SBAs and
    active player priority (CR 510.3).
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

  # --- CR 508: Declare Attackers ---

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
      # CR 508.1g. Gather all choices before committing any taps or
      # triggering events. A creature with vigilance is still attacking.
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

  # A nonattacker with defender can help even though it cannot attack.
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
        # CR 508.6 records declarations against players. Keep this history
        # even if an attacker leaves combat or another enters attacking.
        attacked_players: for({_, {:player, pid}} <- answer, into: MapSet.new(), do: pid),
        attackers: answer,
        attacker_defenders: attacker_defenders
    }

    state = %{state | combat: combat, pending_prompt: nil}

    # CR 508.1f: Tap declared attackers lacking vigilance.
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
    # declared attackers (including those with vigilance) trigger :attacks
    # abilities and record that active_pid attacked this turn.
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
    # CR 508.2: Active player always receives priority in declare attackers.
    Turn.grant_priority_with_sba(next_state, active_pid, events)
  end

  # --- CR 509: Declare Blockers ---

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

  # A concession can invalidate a defender, an attacker or a reserved
  # helper. No tap has been committed, so ask for a fresh declaration.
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

  # --- CR 510: Combat Damage ---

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

  # CR 510.1d: Defending players in APNAP order who control a live eligible blocker
  # blocking 2+ live attackers with power > 0 must divide its combat damage.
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
            # Blocker no longer needs a division choice (<=1 live attacker or power <= 0);
            # drop stale assignment so Damage.events uses forced/zero distribution.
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

  defp defenders_requiring_blocker_damage_assignment(state, combat, chars_map) do
    state
    |> GameState.apnap_order(include_lost?: false)
    |> Enum.flat_map(fn pid ->
      specs = Damage.blocker_choices(state, combat, chars_map, pid)
      if map_size(specs) > 0, do: [{pid, specs}], else: []
    end)
  end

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

    # CR 510.2: All combat damage is dealt simultaneously; CR 616.1: the affected players
    # may need to order replacement and prevention effects first.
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

  @doc false
  # CR 510.3: SBAs then active player priority.
  def after_combat_damage(state, %{active_pid: active_pid}, events) do
    Turn.grant_priority_with_sba(state, active_pid, events)
  end

  @doc false
  defdelegate valid_attack_targets(state, active_pid, chars_map), to: Attacks

  @doc "Assignments admitting a legal completion. Use :skip in a prefix and omit skipped keys on submission."
  defdelegate legal_next_assignments(offer, partial, next_id), to: Preme.Combat.Offer

  @doc "Explicitly complete or repair a declaration. Record substitutions separately in the driver."
  defdelegate repair_partial_plan(offer, plan), to: Preme.Combat.Offer

  @prompt_handlers [
    :handle_assign_combat_damage,
    :handle_declare_attackers,
    :handle_declare_blockers,
    :handle_enlist
  ]

  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
