defmodule Preme.Combat.Damage do
  @moduledoc """
  Stateless combat damage step planning, validation, and event generation (CR 510.1–510.4).

  Called by `Preme.Combat` to initialize first-strike vs. regular damage steps, compute
  non-trivial attacker and blocker damage-assignment specs, validate attacker assignments
  with cross-attacker trample lethal checks, and translate final assignments into ordered
  `%Preme.Events.DealDamage{combat?: true}` events.

  `Preme.Combat` owns prompt lifecycles, continuations, and recomputing choices after
  mid-step interruptions such as a player leaving the game.
  """

  alias Preme.{CombatState, Events, GameState, Player}
  alias Preme.Combat.{Combatant, DamageAssignment, DamageStep}
  @typep chars :: map()

  @doc """
  Computes combat damage division specs for all live blockers controlled by `def_pid`
  that must divide damage across two or more live attackers (CR 510.1d).

  Blockers ineligible in the current damage step, with non-positive power, or blocking
  fewer than two live attackers have forced assignments and are omitted. Each spec reuses
  `Preme.Combat.DamageAssignment.spec/0` with `trample?: false`, `attack_target: nil`,
  `lethal: %{}`, and the live blocked attacker IDs stored under `:blockers`.
  """
  @spec blocker_choices(GameState.t(), CombatState.t(), chars(), Player.id()) ::
          DamageAssignment.specs()
  def blocker_choices(state, combat, chars_map, def_pid) do
    combat.blockers
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(%{}, fn {bid, aids}, acc ->
      with {:ok, %{controller_id: ^def_pid, power: power}} <-
             damage_source(bid, state, combat, chars_map),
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

  @doc """
  Initializes `combat.damage_step` when entering combat damage for the first time
  (CR 510.4, CR 702.7b).

  Snapshots every live attacking or blocking creature on the battlefield with first strike
  or double strike—regardless of whether its power is positive—into
  `had_first_strike_at_start`. Sets `damage_step` to `:first_strike` when at least one
  such combatant exists, or directly to `:regular` otherwise. Returns `combat` unchanged
  if combat damage has already started.
  """
  @spec start(GameState.t(), CombatState.t(), chars()) :: CombatState.t()
  def start(state, %CombatState{damage_step: :none} = combat, chars_map) do
    fs_ids = collect_first_strike_combatants(state, combat, chars_map)

    if MapSet.size(fs_ids) > 0 do
      %{combat | damage_step: :first_strike, had_first_strike_at_start: fs_ids}
    else
      %{combat | damage_step: :regular, had_first_strike_at_start: MapSet.new()}
    end
  end

  def start(_state, combat, _chars_map), do: combat

  @doc """
  Computes combat damage division specs for all live attacking creatures that require a
  player assignment choice in the current damage step (CR 510.1c, CR 702.19b).

  Unblocked attackers, blocked attackers with zero live blockers (CR 509.1h, CR 702.19d),
  and single-blocker attackers unable to trample past lethal have forced assignments and
  are omitted.
  """
  @spec attacker_choices(GameState.t(), CombatState.t(), chars()) :: DamageAssignment.specs()
  def attacker_choices(state, combat, chars_map) do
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
    with {:ok, chars} <- damage_source(aid, state, combat, chars_map),
         true <- MapSet.member?(combat.blocked_attackers, aid),
         blockers = live_blockers_for(state, combat, chars_map, aid),
         true <- blockers != [] do
      build_damage_assignment_spec(state, combat, chars_map, aid, chars, blockers)
    else
      _ -> :none
    end
  end

  defp trample?(chars), do: MapSet.member?(chars.keywords, :trample)

  defp build_damage_assignment_spec(state, combat, chars_map, aid, chars, blockers) do
    target = live_attack_target(state, chars_map, combat.attackers[aid])

    # When a single blocker blocks multiple attackers, every other eligible attacker
    # sharing that blocker can contribute toward lethal damage for trample spillover.
    support =
      case blockers do
        [bid] ->
          for other <- Map.get(combat.blockers, bid, []),
              other != aid,
              {:ok, co} <- [damage_source(other, state, combat, chars_map)] do
            {co.power, :deathtouch in co.keywords}
          end

        _ ->
          []
      end

    attacker = %{
      power: chars.power,
      deathtouch?: :deathtouch in chars.keywords,
      trample?: trample?(chars),
      target: target
    }

    DamageAssignment.offer(attacker, blockers, blocker_facts(blockers, state, chars_map), support)
  end

  defp blocker_facts(ids, state, chars_map) do
    Map.new(ids, &{&1, {chars_map[&1].toughness, state.objects[&1].damage_marked}})
  end

  @doc """
  Validates the active player's submitted attacker damage `answer` against `specs`
  (CR 510.1c, CR 702.19b, CR 702.2c).

  First validates per-attacker shapes, recipients, and totals via
  `Preme.Combat.DamageAssignment.validate/2`, then verifies trample lethal thresholds
  across all positive-power attackers (including forced single-blocker assignments) via
  `Preme.Combat.DamageAssignment.check_trample/3`.
  """
  @spec validate_attackers(
          map(),
          DamageAssignment.specs(),
          GameState.t(),
          CombatState.t(),
          chars()
        ) ::
          {:ok, DamageAssignment.assignments()} | {:error, term()}
  def validate_attackers(answer, specs, state, combat, chars_map) do
    with {:ok, chosen} <- DamageAssignment.validate(answer, specs) do
      sources =
        for {id, target} <- combat.attackers,
            dist = attacker_distribution(id, target, state, combat, chosen, chars_map),
            map_size(dist) > 0,
            into: %{} do
          {id, {dist, :deathtouch in chars_map[id].keywords}}
        end

      ids = Enum.flat_map(specs, fn {_, spec} -> spec.blockers end)

      with :ok <-
             DamageAssignment.check_trample(
               specs,
               blocker_facts(ids, state, chars_map),
               sources
             ) do
        {:ok, chosen}
      end
    end
  end

  @doc """
  Builds the deterministic list of `%Preme.Events.DealDamage{combat?: true}` events for
  the current damage step (CR 510.2).

  Emits attacker damage events followed by blocker damage events, each ordered by source
  creature ID and recipient. Uses submitted distributions in `attackers` and `blockers`
  when present and falls back to forced CR 510.1c–d / CR 509.1h / CR 702.19d
  distributions otherwise. Zero-damage assignments are omitted.
  """
  @spec events(
          GameState.t(),
          CombatState.t(),
          DamageAssignment.assignments(),
          DamageAssignment.assignments(),
          chars()
        ) :: [Events.event()]
  def events(state, combat, attackers, blockers, chars_map) do
    attacker_combat_damage_events(state, combat, attackers, chars_map) ++
      blocker_combat_damage_events(state, combat, blockers, chars_map)
  end

  defp attacker_combat_damage_events(state, combat, chosen_assignments, chars_map) do
    combat.attackers
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {aid, target} ->
      attacker_damage_events(aid, target, state, combat, chosen_assignments, chars_map)
    end)
  end

  defp attacker_damage_events(aid, target, state, combat, chosen_assignments, chars_map) do
    distribution =
      attacker_distribution(aid, target, state, combat, chosen_assignments, chars_map)

    chosen_damage_events(aid, distribution)
  end

  # CR 510.1a: A creature assigns combat damage only if it is on the battlefield with
  # positive power and eligible in the current damage step.
  defp damage_source(id, state, combat, chars_map) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, id),
         {:ok, chars} <- Map.fetch(chars_map, id),
         true <- :creature in chars.types,
         true <-
           DamageStep.eligible?(
             combat.damage_step,
             MapSet.member?(combat.had_first_strike_at_start, id),
             chars.keywords
           ),
         true <- is_integer(chars.power) and chars.power > 0 do
      {:ok, chars}
    else
      _ -> :none
    end
  end

  # Chosen and forced distributions use identical recipient keys: bare integer IDs for
  # blockers and tagged {:player, _} / {:object, _} tuples for attack targets.
  defp attacker_distribution(aid, target, state, combat, chosen, chars_map) do
    case damage_source(aid, state, combat, chars_map) do
      :none ->
        %{}

      {:ok, chars} ->
        Map.get_lazy(chosen, aid, fn ->
          live = live_attack_target(state, chars_map, target)
          blocked? = MapSet.member?(combat.blocked_attackers, aid)
          blockers = if blocked?, do: live_blockers_for(state, combat, chars_map, aid), else: []
          # CR 509.1h / CR 702.19d: Losing the last blocker does not unblock an attacker;
          # only trample assigns damage to the defender when no blockers remain.
          case blockers do
            [id] ->
              %{id => chars.power}

            [] when not is_nil(live) ->
              if not blocked? or trample?(chars),
                do: %{live => chars.power},
                else: %{}

            _ ->
              %{}
          end
        end)
    end
  end

  # Sorting keys uses Erlang term order (bare integer blocker IDs before tagged target tuples).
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
    with {:ok, %{power: power}} <- damage_source(bid, state, combat, chars_map) do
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
      Combatant.live?(state, chars_map, aid) and Map.has_key?(combat.attackers, aid)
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

  defp live_attack_target(state, _chars_map, {:player, pid} = target) do
    if Player.live?(state.players, pid), do: target, else: nil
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

  defp collect_first_strike_combatants(state, combat, chars_map) do
    (Map.keys(combat.attackers) ++ Map.keys(combat.blockers))
    |> Enum.filter(&first_strike_combatant?(state, chars_map, &1))
    |> MapSet.new()
  end

  defp first_strike_combatant?(state, chars_map, oid) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, oid),
         {:ok, chars} <- Map.fetch(chars_map, oid),
         true <- :creature in chars.types do
      DamageStep.strikes_first?(chars.keywords)
    else
      _ -> false
    end
  end

  defp normalize_damage_target({:player, _} = t), do: t
  defp normalize_damage_target({:object, _} = t), do: t
  defp normalize_damage_target(oid) when is_integer(oid), do: {:object, oid}

  defp live_blockers_for(state, combat, chars_map, aid) do
    combat.blocked_by
    |> Map.get(aid, [])
    |> Enum.filter(&Combatant.live?(state, chars_map, &1))
  end
end
