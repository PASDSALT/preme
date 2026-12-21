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
  alias Preme.CombatState
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Prompt
  alias Preme.RuleEffects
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
        options: attack_options(state, active_pid, chars_map, rules),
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
    candidates = MapSet.new(legal_attackers(state, active_pid, chars_map, rules))
    valid_targets = MapSet.new(valid_attack_targets(state, active_pid, chars_map))

    with :ok <- validate_attackers(answer, candidates, valid_targets, rules, chars_map) do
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
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
    candidates = legal_blockers(state, def_pid, chars_map, rules)

    attackers =
      state.combat.attacker_defenders
      |> Enum.filter(fn {aid, pid} ->
        pid == def_pid and live_creature?(state, chars_map, aid)
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: def_pid,
      kind: :declare_blockers,
      message: "#{def_player.name}: Declare blockers.",
      options: block_options(candidates, attackers, chars_map, state, rules),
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
    chars_map = Characteristics.all(state)

    case Map.get(ctx, :role, :attackers) do
      :attackers ->
        prompt_next_blocker_damage_assignment(
          state,
          %{},
          %{},
          Map.get(ctx, :remaining_defenders, []),
          chars_map,
          events
        )

      :blockers ->
        prompt_next_blocker_damage_assignment(
          state,
          Map.get(ctx, :attacker_assignments, %{}),
          Map.get(ctx, :blocker_assignments, %{}),
          Map.get(ctx, :remaining_defenders, []),
          chars_map,
          events
        )
    end
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  @doc false
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_assign_combat_damage,
        {departed_pid, ctx},
        events
      ) do
    combat = state.combat || CombatState.new()
    chars_map = Characteristics.all(state)

    case Map.get(ctx, :role, :attackers) do
      :attackers ->
        to_assign = attackers_requiring_damage_assignment(state, combat, chars_map)

        remaining_defenders =
          ctx
          |> Map.get(:remaining_defenders, [])
          |> Enum.reject(fn {dpid, _} -> dpid == departed_pid end)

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
        def_pid = prompt.player_id
        to_assign = blocker_damage_specs_for_defender(state, combat, chars_map, def_pid)

        remaining_defenders =
          ctx
          |> Map.get(:remaining_defenders, [])
          |> Enum.reject(fn {dpid, _} -> dpid == departed_pid end)

        if map_size(to_assign) == 0 do
          prompt_next_blocker_damage_assignment(
            %{state | pending_prompt: nil},
            Map.get(ctx, :attacker_assignments, %{}),
            Map.get(ctx, :blocker_assignments, %{}),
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
                     remaining_defenders: remaining_defenders
                 }}
          }

          {:awaiting_input, def_pid, updated,
           %{state | priority_player_id: nil, pending_prompt: updated}, events}
        end
    end
  end

  # A concession can invalidate a defender, an attacker or a reserved
  # helper. No tap has been committed, so ask for a fresh declaration.
  def handle_other_player_departed(state, _prompt, :handle_enlist, _ctx, events) do
    enter_declare_attackers(state, events)
  end

  def handle_other_player_departed(
        %GameState{active_player_id: active_pid} = state,
        %Prompt{} = prompt,
        :handle_declare_attackers,
        {_departed_pid, _ctx},
        events
      ) do
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
    updated = %{prompt | options: attack_options(state, active_pid, chars_map, rules)}

    {:awaiting_input, prompt.player_id, updated,
     %{state | priority_player_id: nil, pending_prompt: updated}, events}
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_declare_blockers,
        {departed_pid, %{def_pid: def_pid, remaining: rest} = ctx},
        events
      ) do
    pruned_rest = List.delete(rest, departed_pid)
    combat = state.combat || CombatState.new()
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)

    attacking_me =
      combat.attacker_defenders
      |> Enum.filter(fn {aid, pid} ->
        pid == def_pid and live_creature?(state, chars_map, aid)
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    if attacking_me == [] do
      prompt_next_defender(%{state | pending_prompt: nil}, pruned_rest, events)
    else
      candidates = legal_blockers(state, def_pid, chars_map, rules)

      updated = %{
        prompt
        | options: block_options(candidates, attacking_me, chars_map, state, rules),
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
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
    candidates = MapSet.new(legal_blockers(state, def_pid, chars_map, rules))

    valid_attackers =
      state.combat.attacker_defenders
      |> Enum.filter(fn {aid, pid} ->
        pid == def_pid and live_creature?(state, chars_map, aid)
      end)
      |> Enum.map(&elem(&1, 0))
      |> MapSet.new()

    with {:ok, normalized} <-
           normalize_and_validate_blockers(
             answer,
             candidates,
             valid_attackers,
             chars_map,
             state,
             rules
           ) do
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
    combat = init_damage_step(state, combat, chars_map)
    state = %{state | combat: combat}
    to_assign = attackers_requiring_damage_assignment(state, combat, chars_map)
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
           blocker_damage_specs_for_defender(state, combat, chars_map, def_pid) do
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
  defp defenders_requiring_blocker_damage_assignment(state, combat, chars_map) do
    state
    |> GameState.apnap_order(include_lost?: false)
    |> Enum.flat_map(fn pid ->
      specs = blocker_damage_specs_for_defender(state, combat, chars_map, pid)
      if map_size(specs) > 0, do: [{pid, specs}], else: []
    end)
  end

  defp blocker_damage_specs_for_defender(state, combat, chars_map, def_pid) do
    combat.blockers
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(%{}, fn {bid, aids}, acc ->
      with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, bid),
           {:ok, chars} <- Map.fetch(chars_map, bid),
           ^def_pid <- chars.controller_id,
           true <- :creature in chars.types,
           true <- eligible_for_damage_step?(bid, chars, combat),
           power when is_integer(power) and power > 0 <- chars.power,
           live_aids when length(live_aids) >= 2 <-
             live_blocked_attackers(state, combat, chars_map, aids) do
        Map.put(acc, bid, %{
          power: power,
          blockers: live_aids,
          trample?: false,
          attack_target: nil,
          lethal: %{}
        })
      else
        _ -> acc
      end
    end)
  end

  # CR 510.4 / CR 702.7b: Determine first-strike step when entering combat damage
  # for the first time, snapshotting every live attacker/blocker with first strike
  # or double strike regardless of whether it assigns or deals damage.
  defp init_damage_step(state, %CombatState{damage_step: :none} = combat, chars_map) do
    fs_ids = collect_first_strike_combatants(state, combat, chars_map)

    if MapSet.size(fs_ids) > 0 do
      %{combat | damage_step: :first_strike, had_first_strike_at_start: fs_ids}
    else
      %{combat | damage_step: :regular, had_first_strike_at_start: MapSet.new()}
    end
  end

  defp init_damage_step(_state, combat, _chars_map), do: combat

  defp attackers_requiring_damage_assignment(state, combat, chars_map) do
    combat.attackers
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(%{}, fn aid, acc ->
      case attacker_damage_assignment_spec(state, combat, chars_map, aid) do
        {:ok, spec} -> Map.put(acc, aid, spec)
        :none -> acc
      end
    end)
  end

  defp attacker_damage_assignment_spec(state, combat, chars_map, aid) do
    with {:ok, obj} <- Map.fetch(state.objects, aid),
         :battlefield <- obj.zone,
         {:ok, chars} <- Map.fetch(chars_map, aid),
         true <- :creature in chars.types,
         true <- eligible_for_damage_step?(aid, chars, combat),
         true <- is_integer(chars.power) and chars.power > 0,
         true <- MapSet.member?(combat.blocked_attackers, aid),
         blockers = live_blockers_for(state, combat, chars_map, aid),
         true <- blockers != [] do
      build_damage_assignment_spec(state, combat, chars_map, aid, chars, blockers)
    else
      _ -> :none
    end
  end

  defp build_damage_assignment_spec(state, combat, chars_map, aid, chars, blockers) do
    trample? = MapSet.member?(chars.keywords, :trample)
    attack_target = live_attack_target(state, chars_map, Map.get(combat.attackers, aid))

    lethal_map =
      Map.new(blockers, fn bid ->
        b_obj = Map.fetch!(state.objects, bid)
        b_chars = Map.fetch!(chars_map, bid)
        {bid, lethal_damage_needed(chars, b_obj, b_chars)}
      end)

    # CR 510.1c / CR 510.1e / CR 702.19b: Prompt iff >= 2 blockers OR trample with >= 1 blocker
    # where excess over lethal is actually achievable (accounting for co-attackers blocked by
    # the same multi-blocker, including co-attackers with deathtouch).
    min_possible_total_lethal =
      Enum.reduce(blockers, 0, fn bid, acc ->
        base_lethal = Map.fetch!(lethal_map, bid)
        acc + min_lethal_after_co_attackers(bid, base_lethal, aid, state, combat, chars_map)
      end)

    needs_prompt? =
      length(blockers) >= 2 or
        (trample? and not is_nil(attack_target) and chars.power > min_possible_total_lethal)

    if needs_prompt? do
      {:ok,
       %{
         power: chars.power,
         blockers: blockers,
         trample?: trample?,
         attack_target: if(trample?, do: attack_target, else: nil),
         lethal: lethal_map
       }}
    else
      :none
    end
  end

  defp min_lethal_after_co_attackers(_bid, 0, _aid, _state, _combat, _chars_map), do: 0

  defp min_lethal_after_co_attackers(bid, base_lethal, aid, state, combat, chars_map) do
    co_attackers =
      combat.blockers
      |> Map.get(bid, [])
      |> Enum.flat_map(&co_attacker_damage_profile(&1, aid, state, combat, chars_map))

    if Enum.any?(co_attackers, fn {_pwr, dt?} -> dt? end) do
      0
    else
      co_power = Enum.reduce(co_attackers, 0, fn {pwr, _dt?}, sum -> sum + pwr end)
      max(base_lethal - co_power, 0)
    end
  end

  defp co_attacker_damage_profile(other_aid, aid, _state, _combat, _chars_map)
       when other_aid == aid,
       do: []

  defp co_attacker_damage_profile(other_aid, _aid, state, combat, chars_map) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, other_aid),
         {:ok, other_chars} <- Map.fetch(chars_map, other_aid),
         true <- :creature in other_chars.types,
         true <- eligible_for_damage_step?(other_aid, other_chars, combat),
         true <- is_integer(other_chars.power) and other_chars.power > 0 do
      [{other_chars.power, MapSet.member?(other_chars.keywords, :deathtouch)}]
    else
      _ -> []
    end
  end

  @spec handle_assign_combat_damage(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_assign_combat_damage(
        %GameState{} = state,
        _prompt,
        answer,
        %{role: :blockers, to_assign: to_assign} = ctx
      )
      when is_map(answer) and not is_struct(answer) do
    with {:ok, validated} <- validate_damage_assignments(answer, to_assign) do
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
           validate_attacker_damage_assignments(answer, to_assign, state, combat, chars_map) do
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

    attacker_damage =
      attacker_combat_damage_events(state, combat, chosen_attacker_assignments, chars_map)

    blocker_damage =
      blocker_combat_damage_events(state, combat, chosen_blocker_assignments, chars_map)

    # CR 510.2: All combat damage is dealt simultaneously; CR 616.1: the affected players
    # may need to order replacement and prevention effects first.
    EventPipeline.apply_all_and_continue(
      state,
      attacker_damage ++ blocker_damage,
      {__MODULE__, :after_combat_damage, %{active_pid: active_pid}},
      prior_events
    )
  end

  defp attacker_combat_damage_events(state, combat, chosen_assignments, chars_map) do
    combat.attackers
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {aid, target} ->
      attacker_damage_events(aid, target, state, combat, chosen_assignments, chars_map)
    end)
  end

  defp attacker_damage_events(aid, target, state, combat, chosen_assignments, chars_map) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, aid),
         {:ok, chars} <- Map.fetch(chars_map, aid),
         true <- :creature in chars.types,
         true <- eligible_for_damage_step?(aid, chars, combat),
         # CR 510.1a: 0 or less power assigns no combat damage.
         power when is_integer(power) and power > 0 <- chars.power do
      case Map.fetch(chosen_assignments, aid) do
        {:ok, distribution} ->
          chosen_damage_events(aid, distribution)

        :error ->
          unassigned_attacker_damage_events(aid, target, chars, power, state, combat, chars_map)
      end
    else
      _ -> []
    end
  end

  defp unassigned_attacker_damage_events(aid, target, chars, power, state, combat, chars_map) do
    trample? = MapSet.member?(chars.keywords, :trample)
    live_target = live_attack_target(state, chars_map, target)

    if MapSet.member?(combat.blocked_attackers, aid) do
      # CR 509.1h / CR 510.1c / CR 702.19d: Blocked attacker.
      blocked_attacker_damage_events(
        aid,
        power,
        trample?,
        live_target,
        live_blockers_for(state, combat, chars_map, aid)
      )
    else
      # CR 510.1b / CR 506.4c: Unblocked attacker assigns to its live attack target.
      unblocked_attacker_damage_events(aid, power, live_target)
    end
  end

  defp blocked_attacker_damage_events(aid, power, true, live_target, [])
       when not is_nil(live_target) do
    [combat_damage_event(aid, live_target, power)]
  end

  defp blocked_attacker_damage_events(aid, power, _trample?, _live_target, [single_blocker]) do
    [combat_damage_event(aid, {:object, single_blocker}, power)]
  end

  defp blocked_attacker_damage_events(_aid, _power, _trample?, _live_target, _blockers), do: []

  defp unblocked_attacker_damage_events(_aid, _power, nil), do: []

  defp unblocked_attacker_damage_events(aid, power, live_target) do
    [combat_damage_event(aid, live_target, power)]
  end

  defp chosen_damage_events(aid, distribution) do
    distribution
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.filter(fn {_rec, amt} -> amt > 0 end)
    |> Enum.map(fn {rec, amt} ->
      combat_damage_event(aid, normalize_damage_target(rec), amt)
    end)
  end

  defp blocker_combat_damage_events(state, combat, chosen_blocker_assignments, chars_map) do
    combat.blockers
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {bid, aids} ->
      blocker_damage_events(bid, aids, state, combat, chosen_blocker_assignments, chars_map)
    end)
  end

  defp blocker_damage_events(bid, aids, state, combat, chosen_blocker_assignments, chars_map) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, bid),
         {:ok, chars} <- Map.fetch(chars_map, bid),
         true <- :creature in chars.types,
         true <- eligible_for_damage_step?(bid, chars, combat),
         power when is_integer(power) and power > 0 <- chars.power do
      case Map.fetch(chosen_blocker_assignments, bid) do
        {:ok, distribution} -> chosen_damage_events(bid, distribution)
        :error -> auto_blocker_damage_events(bid, aids, power, state, combat, chars_map)
      end
    else
      _ -> []
    end
  end

  defp auto_blocker_damage_events(bid, aids, power, state, combat, chars_map) do
    case live_blocked_attackers(state, combat, chars_map, aids) do
      [aid] -> [combat_damage_event(bid, {:object, aid}, power)]
      _ -> []
    end
  end

  defp live_blocked_attackers(state, combat, chars_map, aids) do
    Enum.filter(aids, fn aid ->
      live_creature?(state, chars_map, aid) and Map.has_key?(combat.attackers, aid)
    end)
  end

  defp combat_damage_event(source_id, target, amount) do
    %Events.DealDamage{
      source_id: source_id,
      target: target,
      amount: amount,
      combat?: true
    }
  end

  @doc false
  # CR 510.3: SBAs then active player priority.
  def after_combat_damage(state, %{active_pid: active_pid}, events) do
    Turn.grant_priority_with_sba(state, active_pid, events)
  end

  # --- Validation & Queries ---

  # Pairwise eligibility helps drivers choose blockers. The whole
  # declaration still has to satisfy requirements such as menace.
  defp block_options(candidates, attackers, chars, state, rules) do
    restricted =
      for aid <- attackers,
          :skulk in chars[aid].keywords or Map.has_key?(rules.cant_be_blocked_by, aid),
          into: %{} do
        {aid, Enum.filter(candidates, &can_legally_block_pair?(&1, aid, chars, state, rules))}
      end

    options = %{candidates: candidates, attackers: attackers}

    options =
      if restricted == %{}, do: options, else: Map.put(options, :eligible_blockers, restricted)

    options
    |> with_company_options(rules.special_rules.cant_block_alone)
    |> with_compulsory_pair(chars, state, rules)
  end

  # A driver declining a solo block may still owe a compulsory block.
  # Offer a legal pair for a single demand. Multiple demands still need
  # the whole-declaration check.
  defp with_compulsory_pair(%{needs_company: _} = opts, chars, state, rules) do
    with [aid] <- Enum.filter(opts.attackers, &(RuleEffects.must_be_blocked_count(rules, &1) > 0)),
         false <- exceeds_blocker_limit?(rules, aid, 2),
         [x, y] <- eligible_pair(opts.candidates, aid, chars, state, rules) do
      Map.put(opts, :compulsory_pair, %{x => [aid], y => [aid]})
    else
      _ -> opts
    end
  end

  defp with_compulsory_pair(opts, _, _, _), do: opts

  defp eligible_pair(candidates, aid, chars, state, rules) do
    candidates
    |> Stream.filter(&can_legally_block_pair?(&1, aid, chars, state, rules))
    |> Enum.take(2)
  end

  defp with_company_options(options, restricted) do
    case Enum.filter(options.candidates, &(&1 in restricted)) do
      [] -> options
      ids -> Map.put(options, :needs_company, ids)
    end
  end

  defp attack_options(state, active_pid, chars_map, rules) do
    targets = valid_attack_targets(state, active_pid, chars_map)
    candidates = legal_attackers(state, active_pid, chars_map, rules)

    choices = Map.new(candidates, &{&1, attack_choices(&1, targets, rules, chars_map)})
    choices = reject_unaccompanied(choices, rules)
    by_attacker = for {id, {[_ | _] = legal, _}} <- choices, into: %{}, do: {id, legal}

    %{
      candidates: Enum.filter(candidates, &Map.has_key?(by_attacker, &1)),
      valid_targets: targets,
      targets_by_attacker: by_attacker,
      required_attackers: Enum.filter(candidates, &match?({_, true}, choices[&1]))
    }
    |> with_company_options(rules.special_rules.cant_attack_alone)
  end

  # CR 506.5, 508.1c–d. An attack requirement cannot compel an
  # impossible solo attack. Count only creatures with a legal destination.
  defp reject_unaccompanied(choices, rules) do
    case for({id, {[_ | _], _}} <- choices, do: id) do
      [id] ->
        if id in rules.special_rules.cant_attack_alone, do: Map.delete(choices, id), else: choices

      _ ->
        choices
    end
  end

  # CR 508.1c–d. Restrict the prompt and validate answers with the same
  # choices. A required opponent only takes precedence if attackable.
  defp attack_choices(id, targets, rules, chars_map) do
    legal = Enum.filter(targets, &RuleEffects.can_attack_target?(rules, id, &1, chars_map))
    required = RuleEffects.must_attack_players(rules, id)

    case for({:player, pid} = target <- legal, MapSet.member?(required, pid), do: target) do
      [] -> {legal, legal != [] and RuleEffects.must_attack?(rules, id)}
      specific -> {specific, true}
    end
  end

  defp legal_attackers(state, active_pid, chars_map, rules) do
    state
    |> Zones.ids(:battlefield)
    |> Enum.filter(fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      chars.controller_id == active_pid and
        :creature in chars.types and
        not obj.tapped? and
        not Characteristics.summoning_sick_for?(obj, chars) and
        not MapSet.member?(chars.keywords, :defender) and
        RuleEffects.can_attack?(rules, oid)
    end)
    |> Enum.sort()
  end

  # CR 506.3 / CR 508.1b: Opponents and planeswalkers controlled by opponents.
  @doc false
  def valid_attack_targets(state, active_pid, chars_map) do
    opponents =
      state
      |> GameState.active_players()
      |> Enum.reject(&(&1 == active_pid))

    opponent_set = MapSet.new(opponents)

    player_targets = Enum.map(opponents, &{:player, &1})

    pw_targets =
      state
      |> Zones.ids(:battlefield)
      |> Enum.filter(fn oid ->
        chars = Map.fetch!(chars_map, oid)
        :planeswalker in chars.types and MapSet.member?(opponent_set, chars.controller_id)
      end)
      |> Enum.sort()
      |> Enum.map(&{:object, &1})

    player_targets ++ pw_targets
  end

  defp live_attack_target(state, _chars_map, {:player, pid} = target) do
    if match?(%Player{lost?: false}, Map.get(state.players, pid)), do: target, else: nil
  end

  defp live_attack_target(state, chars_map, {:object, oid} = target) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, oid),
         {:ok, chars} <- Map.fetch(chars_map, oid),
         true <- :planeswalker in chars.types do
      target
    else
      _ -> nil
    end
  end

  defp live_attack_target(_state, _chars_map, _target), do: nil

  defp legal_blockers(state, def_pid, chars_map, rules) do
    state
    |> Zones.ids(:battlefield)
    |> Enum.filter(fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      chars.controller_id == def_pid and
        :creature in chars.types and
        not obj.tapped? and
        RuleEffects.can_block?(rules, oid)
    end)
    |> Enum.sort()
  end

  defp validate_attackers(answer, candidates, valid_targets, rules, chars_map) do
    with :ok <- validate_each_attacker(answer, candidates, valid_targets, rules, chars_map),
         :ok <-
           validate_company(answer, rules.special_rules.cant_attack_alone, :cant_attack_alone) do
      validate_must_attack_requirements(answer, candidates, valid_targets, rules, chars_map)
    end
  end

  defp validate_each_attacker(answer, candidates, valid_targets, rules, chars_map) do
    Enum.reduce_while(answer, :ok, fn {aid, target}, :ok ->
      cond do
        not MapSet.member?(candidates, aid) ->
          {:halt, {:error, {:illegal_attacker, aid}}}

        not MapSet.member?(valid_targets, target) ->
          {:halt, {:error, {:illegal_attack_target, aid, target}}}

        not RuleEffects.can_attack_target?(rules, aid, target, chars_map) ->
          {:halt, {:error, {:illegal_attack_target, aid, target}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # CR 508.1c–d / CR 702.141a: Every legal attacker with a "must attack if able" or
  # "must attack [player] if able" requirement must satisfy it when legal targets exist,
  # obeying all per-target attack restrictions first (CR 508.1d).
  defp validate_must_attack_requirements(answer, candidates, valid_targets, rules, chars_map) do
    choices =
      candidates
      |> Map.new(&{&1, attack_choices(&1, valid_targets, rules, chars_map)})
      |> reject_unaccompanied(rules)

    missing =
      Enum.find(candidates, fn id ->
        case choices[id] do
          {targets, true} -> Map.get(answer, id) not in targets
          _ -> false
        end
      end)

    if missing, do: {:error, {:must_attack_requirement_violated, missing}}, else: :ok
  end

  # Count distinct declared creatures across the whole declaration.
  # A single creature assigned to multiple attackers still blocks alone.
  defp validate_company(declaration, restricted, reason) when map_size(declaration) == 1 do
    [id] = Map.keys(declaration)
    if id in restricted, do: {:error, {reason, id}}, else: :ok
  end

  defp validate_company(_, _, _), do: :ok

  defp normalize_and_validate_blockers(
         answer,
         candidates,
         valid_attackers,
         chars_map,
         state,
         rules
       ) do
    with {:ok, normalized} <-
           validate_each_blocker(answer, candidates, valid_attackers, chars_map, state, rules),
         :ok <-
           validate_company(normalized, rules.special_rules.cant_block_alone, :cant_block_alone),
         counts_by_attacker = count_blockers_by_attacker(normalized),
         :ok <- validate_blocker_limits(counts_by_attacker, rules),
         :ok <- validate_menace_requirements(counts_by_attacker, chars_map) do
      check_must_be_blocked_requirements(
        normalized,
        counts_by_attacker,
        candidates,
        valid_attackers,
        chars_map,
        state,
        rules
      )
    end
  end

  defp validate_each_blocker(answer, candidates, valid_attackers, chars_map, state, rules) do
    Enum.reduce_while(answer, {:ok, %{}}, fn {bid, target_spec}, {:ok, acc} ->
      case validate_single_blocker(
             bid,
             target_spec,
             candidates,
             valid_attackers,
             chars_map,
             state,
             rules
           ) do
        {:ok, aids} -> {:cont, {:ok, Map.put(acc, bid, aids)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_single_blocker(
         bid,
         target_spec,
         candidates,
         valid_attackers,
         chars_map,
         state,
         rules
       ) do
    aids = normalize_blocker_targets(target_spec)
    max_cap = RuleEffects.max_blocks(rules, bid)

    cond do
      not MapSet.member?(candidates, bid) ->
        {:error, {:illegal_blocker, bid}}

      invalid_blocker_assignment_shape?(aids, max_cap) ->
        {:error, {:illegal_block_assignment, bid, target_spec}}

      not Enum.all?(aids, &MapSet.member?(valid_attackers, &1)) ->
        {:error, {:illegal_blocked_attacker, bid, aids}}

      true ->
        validate_blocker_evasion_all(bid, aids, chars_map, state, rules)
    end
  end

  defp invalid_blocker_assignment_shape?(:invalid, _max_cap), do: true
  defp invalid_blocker_assignment_shape?([], _max_cap), do: true

  defp invalid_blocker_assignment_shape?(aids, max_cap) do
    length(Enum.uniq(aids)) != length(aids) or
      (max_cap != :infinity and length(aids) > max_cap)
  end

  defp validate_blocker_evasion_all(bid, aids, chars_map, state, rules) do
    Enum.reduce_while(aids, {:ok, aids}, fn aid, acc ->
      case validate_blocker_evasion(bid, aid, chars_map, state, rules) do
        :ok -> {:cont, acc}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp normalize_blocker_targets(list) when is_list(list) do
    if List.improper?(list), do: :invalid, else: list
  end

  defp normalize_blocker_targets(single) when is_integer(single), do: [single]
  defp normalize_blocker_targets(_other), do: :invalid

  # CR 702.9b / CR 702.16f / CR 702.17b / CR 702.28b / CR 702.36b / CR 509.1b:
  # Protection, flying, fear, shadow, landwalk, and continuous evasion/blocker restrictions.
  defp validate_blocker_evasion(bid, aid, chars_map, state, rules) do
    blocker_chars = Map.fetch!(chars_map, bid)
    attacker_chars = Map.fetch!(chars_map, aid)
    blocker_ctx = Predicate.context_for_object(Map.fetch!(state.objects, bid), %{})
    attacker_ctx = Predicate.context_for_object(Map.fetch!(state.objects, aid), %{})

    with :ok <- check_keyword_evasion(bid, aid, attacker_chars, blocker_chars, blocker_ctx, rules) do
      check_rule_and_landwalk_evasion(
        {bid, aid},
        {attacker_chars, blocker_chars},
        {attacker_ctx, blocker_ctx},
        chars_map,
        state,
        rules
      )
    end
  end

  defp check_keyword_evasion(bid, aid, attacker_chars, blocker_chars, blocker_ctx, rules) do
    cond do
      Characteristics.protected_from?(attacker_chars.keywords, blocker_chars, blocker_ctx, nil) ->
        {:error, {:blocked_by_protection, bid, aid}}

      flying_unblockable?(attacker_chars, blocker_chars) ->
        {:error, {:cannot_block_flying, bid, aid}}

      fear_unblockable?(attacker_chars, blocker_chars) ->
        {:error, {:cannot_block_fear, bid, aid}}

      intimidate_unblockable?(attacker_chars, blocker_chars) ->
        {:error, {:cannot_block_intimidate, bid, aid}}

      # CR 702.118b: compare current powers at declaration, including ties.
      skulk_unblockable?(attacker_chars, blocker_chars) ->
        {:error, {:cannot_block_skulk, bid, aid}}

      shadow_mismatch?(bid, attacker_chars, blocker_chars, rules) ->
        {:error, {:cannot_block_shadow, bid, aid}}

      horsemanship_unblockable?(attacker_chars, blocker_chars) ->
        {:error, {:cannot_block_horsemanship, bid, aid}}

      true ->
        :ok
    end
  end

  defp check_rule_and_landwalk_evasion(
         {bid, aid},
         {attacker_chars, blocker_chars},
         {attacker_ctx, blocker_ctx},
         chars_map,
         state,
         rules
       ) do
    cond do
      not RuleEffects.can_block_attacker?(rules, aid, bid, blocker_chars, blocker_ctx, chars_map) ->
        {:error, {:cant_be_blocked_by, bid, aid}}

      not RuleEffects.blocker_can_block_attacker?(rules, bid, aid, attacker_chars, attacker_ctx) ->
        {:error, {:blocker_restricted, bid, aid}}

      landwalk_unblockable?(aid, attacker_chars, blocker_chars, chars_map, state, rules) ->
        {:error, {:blocked_by_landwalk, bid, aid}}

      true ->
        :ok
    end
  end

  defp skulk_unblockable?(attacker_chars, blocker_chars),
    do: :skulk in attacker_chars.keywords and blocker_chars.power > attacker_chars.power

  defp flying_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :flying) and
      not MapSet.member?(blocker_chars.keywords, :flying) and
      not MapSet.member?(blocker_chars.keywords, :reach)
  end

  # CR 702.31b: One-way evasion — an attacker with horsemanship can only be blocked by a
  # creature with horsemanship; a creature with horsemanship can block any creature.
  defp horsemanship_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :horsemanship) and
      not MapSet.member?(blocker_chars.keywords, :horsemanship)
  end

  defp fear_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :fear) and
      :artifact not in blocker_chars.types and
      :black not in blocker_chars.colors
  end

  # CR 702.13b / CR 105.4: A creature with intimidate can't be blocked except by artifact
  # creatures and/or creatures that share a color with it (colorless shares no color).
  defp intimidate_unblockable?(attacker_chars, blocker_chars) do
    MapSet.member?(attacker_chars.keywords, :intimidate) and
      :artifact not in blocker_chars.types and
      not Enum.any?(attacker_chars.colors, &(&1 in blocker_chars.colors))
  end

  # CR 702.28b / CR 609.4: A creature with shadow can block or be blocked only by
  # creatures with shadow, modified by "as though it had shadow" or "as though they
  # didn't have shadow" exceptions.
  defp shadow_mismatch?(bid, attacker_chars, blocker_chars, rules) do
    attacker_shadow? =
      MapSet.member?(attacker_chars.keywords, :shadow) and
        not RuleEffects.can_block_shadow_ignore?(rules, bid)

    blocker_shadow? =
      MapSet.member?(blocker_chars.keywords, :shadow) or
        (attacker_shadow? and RuleEffects.can_block_shadow_as_shadow?(rules, bid))

    attacker_shadow? != blocker_shadow?
  end

  # CR 702.14c: A creature with landwalk can't be blocked as long as the defending player
  # controls at least one land matching that landwalk quality (unless ignored by a rule effect).
  defp landwalk_unblockable?(aid, attacker_chars, blocker_chars, chars_map, state, rules) do
    active_walks =
      Enum.filter(Characteristics.landwalk_keywords(), fn kw ->
        MapSet.member?(attacker_chars.keywords, kw) and
          not RuleEffects.landwalk_ignored?(rules, kw)
      end)

    if active_walks == [] do
      false
    else
      def_pid = defending_player_for_attacker(state.combat, aid, blocker_chars.controller_id)
      defending_controls_matching_land?(state, chars_map, def_pid, active_walks)
    end
  end

  defp defending_player_for_attacker(%CombatState{attacker_defenders: defs}, aid, fallback),
    do: Map.get(defs, aid, fallback)

  defp defending_player_for_attacker(_combat, _aid, fallback), do: fallback

  defp defending_controls_matching_land?(state, chars_map, def_pid, active_walks) do
    Enum.any?(Zones.ids(state, :battlefield), fn oid ->
      case Map.get(chars_map, oid) do
        %Characteristics{controller_id: ^def_pid} = land_chars ->
          Enum.any?(active_walks, &Characteristics.matches_landwalk?(land_chars, &1))

        _ ->
          false
      end
    end)
  end

  defp count_blockers_by_attacker(normalized) do
    Enum.reduce(normalized, %{}, fn {_bid, aids}, acc ->
      Enum.reduce(aids, acc, fn aid, inner -> Map.update(inner, aid, 1, &(&1 + 1)) end)
    end)
  end

  # CR 509.1b counts creatures assigned to each attacker across the whole declaration.
  defp validate_blocker_limits(counts, rules) do
    case Enum.find(counts, fn {id, count} -> exceeds_blocker_limit?(rules, id, count) end) do
      nil -> :ok
      {id, _} -> {:error, {:too_many_blockers, id}}
    end
  end

  defp exceeds_blocker_limit?(rules, id, count),
    do: count > 1 and RuleEffects.max_one_blocker?(rules, id)

  # CR 702.111b: Menace attacker cannot be blocked by exactly one creature.
  defp validate_menace_requirements(counts_by_attacker, chars_map) do
    menace_violation =
      Enum.find(counts_by_attacker, fn {aid, count} ->
        attacker_chars = Map.fetch!(chars_map, aid)
        MapSet.member?(attacker_chars.keywords, :menace) and count == 1
      end)

    case menace_violation do
      nil -> :ok
      {aid, 1} -> {:error, {:menace_requires_two_blockers, aid}}
    end
  end

  # CR 509.1c: Declaration of blockers must maximize the total number of obeyed
  # blocking requirements without violating any restrictions (including menace).
  defp check_must_be_blocked_requirements(
         normalized,
         counts_by_attacker,
         candidates,
         valid_attackers,
         chars_map,
         state,
         rules
       ) do
    req_attackers =
      collect_blocking_requirements(valid_attackers, candidates, chars_map, state, rules)

    if req_attackers == [] do
      {:ok, normalized}
    else
      verify_max_blocking_requirements(
        normalized,
        counts_by_attacker,
        candidates,
        req_attackers,
        rules
      )
    end
  end

  defp collect_blocking_requirements(valid_attackers, candidates, chars_map, state, rules) do
    valid_attackers
    |> MapSet.to_list()
    |> Enum.sort()
    |> Enum.flat_map(&blocking_requirement_for(&1, candidates, chars_map, state, rules))
    |> Enum.filter(&possible_company?(&1, valid_attackers, candidates, chars_map, state, rules))
  end

  # A mandatory block is feasible with one eligible solo-restricted
  # blocker only if a different creature can join the declaration.
  defp possible_company?(req, attackers, candidates, chars, state, rules) do
    Enum.any?(req.eligible, fn bid ->
      bid not in rules.special_rules.cant_block_alone or
        (MapSet.size(req.eligible) >= 2 and not exceeds_blocker_limit?(rules, req.aid, 2)) or
        Enum.any?(attackers, fn aid ->
          aid != req.aid and companion_available?(aid, bid, candidates, chars, state, rules)
        end)
    end)
  end

  defp companion_available?(aid, bid, candidates, chars, state, rules) do
    needed = if :menace in chars[aid].keywords, do: 2, else: 1

    others =
      Enum.count(candidates, fn id ->
        id != bid and can_legally_block_pair?(id, aid, chars, state, rules)
      end)

    extra =
      RuleEffects.max_blocks(rules, bid) != 1 and
        can_legally_block_pair?(bid, aid, chars, state, rules)

    others > 0 and not exceeds_blocker_limit?(rules, aid, needed) and (others >= needed or extra)
  end

  defp blocking_requirement_for(aid, candidates, chars_map, state, rules) do
    case RuleEffects.must_be_blocked_count(rules, aid) do
      w when is_integer(w) and w > 0 ->
        attacker_chars = Map.fetch!(chars_map, aid)
        min_needed = if MapSet.member?(attacker_chars.keywords, :menace), do: 2, else: 1

        eligible =
          candidates
          |> MapSet.to_list()
          |> Enum.filter(&can_legally_block_pair?(&1, aid, chars_map, state, rules))

        if length(eligible) >= min_needed and not exceeds_blocker_limit?(rules, aid, min_needed) do
          [%{aid: aid, weight: w, min_needed: min_needed, eligible: MapSet.new(eligible)}]
        else
          []
        end

      _ ->
        []
    end
  end

  defp verify_max_blocking_requirements(
         normalized,
         counts_by_attacker,
         candidates,
         req_attackers,
         rules
       ) do
    actual_weight =
      Enum.reduce(req_attackers, 0, fn %{aid: aid, weight: w}, acc ->
        if Map.get(counts_by_attacker, aid, 0) > 0, do: acc + w, else: acc
      end)

    total_possible = Enum.reduce(req_attackers, 0, &(&1.weight + &2))
    avail_caps = Map.new(candidates, fn bid -> {bid, RuleEffects.max_blocks(rules, bid)} end)

    cond do
      actual_weight >= total_possible ->
        {:ok, normalized}

      actual_weight <
          max_requirement_weight(order_requirements(req_attackers), avail_caps, 0, actual_weight) ->
        {:error, :must_be_blocked_requirement_unmet}

      true ->
        {:ok, normalized}
    end
  end

  # Sort highest-weight / tightest attackers first for rapid branch-and-bound pruning.
  defp order_requirements(req_attackers) do
    Enum.sort_by(req_attackers, fn r -> {-r.weight, MapSet.size(r.eligible), r.aid} end)
  end

  defp can_legally_block_pair?(bid, aid, chars_map, state, rules) do
    validate_blocker_evasion(bid, aid, chars_map, state, rules) == :ok
  end

  defp max_requirement_weight([], _avail, current, best), do: max(current, best)

  defp max_requirement_weight([req | rest], avail_caps, current, best) do
    rem_upper = current + req.weight + Enum.reduce(rest, 0, &(&1.weight + &2))

    if rem_upper <= best do
      best
    else
      best_after_take = best_weight_taking_requirement(req, rest, avail_caps, current, best)

      # Also try skipping this requirement if remaining attackers could still beat best_after_take.
      max_requirement_weight(rest, avail_caps, current, best_after_take)
    end
  end

  defp best_weight_taking_requirement(req, rest, avail_caps, current, best) do
    elig_list =
      for {bid, cap} <- avail_caps,
          cap != 0 and MapSet.member?(req.eligible, bid),
          do: bid

    if length(elig_list) >= req.min_needed do
      # Deduplicate blockers with identical capacity & eligibility across remaining attackers.
      combos = distinct_blocker_choices(elig_list, req.min_needed, rest, avail_caps)

      Enum.reduce(combos, best, fn chosen, acc_best ->
        next_avail = decrement_blocker_caps(avail_caps, chosen)
        max_requirement_weight(rest, next_avail, current + req.weight, acc_best)
      end)
    else
      best
    end
  end

  defp decrement_blocker_caps(avail_caps, chosen) do
    Enum.reduce(chosen, avail_caps, fn bid, acc ->
      Map.update!(acc, bid, &decrement_cap/1)
    end)
  end

  defp decrement_cap(:infinity), do: :infinity
  defp decrement_cap(c), do: c - 1

  defp distinct_blocker_choices(elig_list, 1, rest, avail_caps) do
    elig_list
    |> Enum.uniq_by(&blocker_signature(&1, rest, avail_caps))
    |> Enum.map(&[&1])
  end

  defp distinct_blocker_choices(elig_list, 2, rest, avail_caps) do
    # Group blockers by signature; keep at most 2 per signature (enough to form any pair).
    grouped =
      elig_list
      |> Enum.group_by(&blocker_signature(&1, rest, avail_caps))
      |> Enum.flat_map(fn {_sig, bids} -> Enum.take(bids, 2) end)

    for {b1, i} <- Enum.with_index(grouped),
        {b2, j} <- Enum.with_index(grouped),
        i < j do
      sig1 = blocker_signature(b1, rest, avail_caps)
      sig2 = blocker_signature(b2, rest, avail_caps)
      key = if sig1 <= sig2, do: {sig1, sig2}, else: {sig2, sig1}
      {key, [b1, b2]}
    end
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp blocker_signature(bid, rest, avail_caps) do
    {Map.get(avail_caps, bid), Enum.map(rest, &MapSet.member?(&1.eligible, bid))}
  end

  # CR 702.19b / CR 510.1e: Validate attacker damage assignments collectively so that a
  # blocker shared by multiple attackers counts the combined damage (and deathtouch) from
  # all attackers assigned to it when checking trample lethal thresholds.
  defp validate_attacker_damage_assignments(answer, to_assign, state, combat, chars_map) do
    required_aids = MapSet.new(Map.keys(to_assign))
    given_aids = MapSet.new(Map.keys(answer))

    if given_aids != required_aids do
      {:error, :damage_assignment_attacker_mismatch}
    else
      with {:ok, validated} <- validate_each_damage_totals(answer, to_assign),
           :ok <-
             validate_combined_trample_lethal(validated, to_assign, state, combat, chars_map) do
        {:ok, validated}
      end
    end
  end

  defp validate_damage_assignments(answer, to_assign) do
    required_aids = MapSet.new(Map.keys(to_assign))
    given_aids = MapSet.new(Map.keys(answer))

    if given_aids != required_aids do
      {:error, :damage_assignment_attacker_mismatch}
    else
      validate_each_damage_totals(answer, to_assign)
    end
  end

  defp validate_each_damage_totals(answer, to_assign) do
    Enum.reduce_while(to_assign, {:ok, %{}}, fn {aid, spec}, {:ok, acc} ->
      case validate_attacker_damage_entry(Map.fetch(answer, aid), aid, spec) do
        {:ok, norm} -> {:cont, {:ok, Map.put(acc, aid, norm)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_attacker_damage_entry({:ok, dist}, _aid, spec)
       when is_map(dist) and not is_struct(dist) do
    validate_single_distribution(dist, spec)
  end

  defp validate_attacker_damage_entry(_other, aid, _spec) do
    {:error, {:invalid_damage_distribution, aid}}
  end

  defp validate_single_distribution(dist, %{power: required_power} = spec) do
    with {:ok, norm, total} <- collect_damage_distribution(dist, spec),
         :ok <- validate_damage_total(total, required_power) do
      {:ok, norm}
    end
  end

  defp validate_combined_trample_lethal(validated, to_assign, state, combat, chars_map) do
    {combined_dmg, dt_blockers} =
      collect_combined_blocker_damage(validated, state, combat, chars_map)

    Enum.reduce_while(to_assign, :ok, fn {aid, spec}, :ok ->
      norm = Map.fetch!(validated, aid)

      case check_trample_combined(norm, spec, combined_dmg, dt_blockers, state, chars_map) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp collect_combined_blocker_damage(validated, state, combat, chars_map) do
    # Include both chosen attacker distributions AND auto-assigned single-blocker attackers.
    chosen_acc =
      Enum.reduce(validated, {%{}, MapSet.new()}, fn {aid, dist}, {dmg_acc, dt_acc} ->
        dt? =
          case Map.fetch(chars_map, aid) do
            {:ok, %{keywords: kws}} -> MapSet.member?(kws, :deathtouch)
            _ -> false
          end

        Enum.reduce(dist, {dmg_acc, dt_acc}, fn
          {bid, amt}, {da, dta} when is_integer(bid) and amt > 0 ->
            {Map.update(da, bid, amt, &(&1 + amt)), if(dt?, do: MapSet.put(dta, bid), else: dta)}

          _, acc ->
            acc
        end)
      end)

    Enum.reduce(combat.attackers, chosen_acc, fn {aid, _target}, acc ->
      if Map.has_key?(validated, aid) do
        acc
      else
        add_auto_assigned_blocker_damage(acc, state, combat, chars_map, aid)
      end
    end)
  end

  defp add_auto_assigned_blocker_damage({dmg_acc, dt_acc} = acc, state, combat, chars_map, aid) do
    case auto_assigned_single_blocker(state, combat, chars_map, aid) do
      {:ok, bid, power, dt?} ->
        {Map.update(dmg_acc, bid, power, &(&1 + power)),
         if(dt?, do: MapSet.put(dt_acc, bid), else: dt_acc)}

      :none ->
        acc
    end
  end

  defp auto_assigned_single_blocker(state, combat, chars_map, aid) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, aid),
         {:ok, chars} <- Map.fetch(chars_map, aid),
         true <- :creature in chars.types,
         true <- eligible_for_damage_step?(aid, chars, combat),
         power when is_integer(power) and power > 0 <- chars.power,
         true <- MapSet.member?(combat.blocked_attackers, aid),
         [bid] <- live_blockers_for(state, combat, chars_map, aid) do
      {:ok, bid, power, MapSet.member?(chars.keywords, :deathtouch)}
    else
      _ -> :none
    end
  end

  defp check_trample_combined(
         norm,
         %{trample?: true, attack_target: attack_target, blockers: blockers},
         combined_dmg,
         dt_blockers,
         state,
         chars_map
       )
       when not is_nil(attack_target) do
    if Map.get(norm, attack_target, 0) > 0 do
      check_blockers_lethal(blockers, combined_dmg, dt_blockers, state, chars_map)
    else
      :ok
    end
  end

  defp check_trample_combined(_norm, _spec, _combined_dmg, _dt_blockers, _state, _chars_map),
    do: :ok

  defp check_blockers_lethal(blockers, combined_dmg, dt_blockers, state, chars_map) do
    case Enum.find(
           blockers,
           &blocker_short_of_lethal?(&1, combined_dmg, dt_blockers, state, chars_map)
         ) do
      nil -> :ok
      short_blocker -> {:error, {:trample_less_than_lethal, short_blocker}}
    end
  end

  defp blocker_short_of_lethal?(bid, combined_dmg, dt_blockers, state, chars_map) do
    b_obj = Map.fetch!(state.objects, bid)
    b_chars = Map.fetch!(chars_map, bid)
    toughness = if is_integer(b_chars.toughness), do: b_chars.toughness, else: 0
    remaining = max(toughness - b_obj.damage_marked, 0)
    dmg = Map.get(combined_dmg, bid, 0)
    remaining > 0 and not MapSet.member?(dt_blockers, bid) and dmg < remaining
  end

  defp collect_damage_distribution(dist, %{
         blockers: blockers,
         trample?: trample?,
         attack_target: attack_target
       }) do
    allowed_blockers = MapSet.new(blockers)

    Enum.reduce_while(dist, {:ok, %{}, 0}, fn {recipient, amt}, {:ok, acc, total} ->
      cond do
        not allowed_damage_recipient?(recipient, allowed_blockers, trample?, attack_target) ->
          {:halt, {:error, {:illegal_damage_recipient, recipient}}}

        not (is_integer(amt) and amt >= 0) ->
          {:halt, {:error, {:invalid_damage_amount, amt}}}

        true ->
          {:cont, {:ok, Map.put(acc, recipient, amt), total + amt}}
      end
    end)
  end

  defp allowed_damage_recipient?(recipient, allowed_blockers, trample?, attack_target) do
    MapSet.member?(allowed_blockers, recipient) or
      (trample? and not is_nil(attack_target) and recipient == attack_target)
  end

  defp validate_damage_total(required_power, required_power), do: :ok

  defp validate_damage_total(total, required_power) do
    {:error, {:damage_assignment_wrong_total, total, required_power}}
  end

  defp collect_first_strike_combatants(state, combat, chars_map) do
    (Map.keys(combat.attackers) ++ Map.keys(combat.blockers))
    |> Enum.filter(&first_strike_combatant?(state, chars_map, &1))
    |> MapSet.new()
  end

  defp first_strike_combatant?(state, chars_map, oid) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, oid),
         {:ok, chars} <- Map.fetch(chars_map, oid),
         true <- :creature in chars.types do
      MapSet.member?(chars.keywords, :first_strike) or
        MapSet.member?(chars.keywords, :double_strike)
    else
      _ -> false
    end
  end

  defp eligible_for_damage_step?(_oid, chars, %CombatState{damage_step: :first_strike}) do
    MapSet.member?(chars.keywords, :first_strike) or
      MapSet.member?(chars.keywords, :double_strike)
  end

  defp eligible_for_damage_step?(oid, chars, %CombatState{
         damage_step: :regular,
         had_first_strike_at_start: fs_set
       }) do
    not MapSet.member?(fs_set, oid) or MapSet.member?(chars.keywords, :double_strike)
  end

  defp eligible_for_damage_step?(_oid, _chars, _combat), do: true

  # CR 702.2c / CR 702.19b: Lethal damage needed on a blocker.
  defp lethal_damage_needed(attacker_chars, blocker_obj, blocker_chars) do
    toughness = if is_integer(blocker_chars.toughness), do: blocker_chars.toughness, else: 0
    remaining = max(toughness - blocker_obj.damage_marked, 0)

    cond do
      remaining == 0 -> 0
      MapSet.member?(attacker_chars.keywords, :deathtouch) -> 1
      true -> remaining
    end
  end

  defp normalize_damage_target({:player, _} = t), do: t
  defp normalize_damage_target({:object, _} = t), do: t
  defp normalize_damage_target(oid) when is_integer(oid), do: {:object, oid}

  defp live_blockers_for(state, combat, chars_map, aid) do
    combat.blocked_by
    |> Map.get(aid, [])
    |> Enum.filter(&live_creature?(state, chars_map, &1))
  end

  defp live_creature?(state, chars_map, oid) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, oid),
         {:ok, %{types: types}} <- Map.fetch(chars_map, oid) do
      :creature in types
    else
      _ -> false
    end
  end
end
