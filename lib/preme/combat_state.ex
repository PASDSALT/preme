defmodule Preme.CombatState do
  @moduledoc """
  Active combat phase state (CR 506–511), stored on `%Preme.GameState{}.combat`
  while `phase == :combat` and cleared to `nil` when `:end_of_combat` ends
  (CR 511.3).

  ## Key invariants

    * `any_attacker_declared?` and `attacked_players` persist historical facts
      for the rest of the combat phase even if attackers later leave combat
      (CR 508.8, CR 508.6).
    * `blocked_attackers` persists even if all blockers assigned to an attacker
      leave combat (CR 509.1h, CR 510.1c); only removing the attacker itself
      clears its membership.
    * `blockers` retains a blocking creature with an empty list `[]` if all
      attackers it was blocking leave combat, preserving `blocking?/2` as `true`
      for the remainder of combat (CR 509.1h).
    * Removing an attacked planeswalker or player clears the affected
      attacker's target to `nil` while keeping the attacker in combat
      (CR 506.4c, CR 800.4e).
    * `had_first_strike_at_start` snapshots live combatants that had first
      strike or double strike when the first combat damage step began (CR 510.4,
      CR 702.7b).
  """

  alias Preme.GameObject
  alias Preme.Player

  @typedoc """
  Attack destination for an attacking creature: a defending player, an
  attacked planeswalker, or `nil` if the original target left the battlefield
  or game while the attacker remained in combat (CR 506.4c, CR 800.4e).
  """
  @type attack_target :: {:player, Player.id()} | {:object, GameObject.object_id()} | nil

  @typedoc """
  Current combat damage progression within the combat phase: `:none` before
  combat damage begins, `:first_strike` during a first-strike combat damage
  step (CR 510.4), or `:regular` during the regular combat damage step.
  """
  @type damage_step :: :none | :first_strike | :regular

  @typedoc """
  Combat phase state tracking declared attackers, defending players, blocking
  relationships, blocked/unblocked sets, and combat damage step state.
  """
  @type t :: %__MODULE__{
          attackers_declared?: boolean(),
          attacked_players: MapSet.t(Player.id()),
          any_attacker_declared?: boolean(),
          blockers_declared?: boolean(),
          attackers: %{optional(GameObject.object_id()) => attack_target()},
          attacker_defenders: %{optional(GameObject.object_id()) => Player.id()},
          blockers: %{optional(GameObject.object_id()) => [GameObject.object_id()]},
          blocked_by: %{optional(GameObject.object_id()) => [GameObject.object_id()]},
          blocked_attackers: MapSet.t(GameObject.object_id()),
          unblocked_attackers: MapSet.t(GameObject.object_id()),
          damage_step: damage_step(),
          had_first_strike_at_start: MapSet.t(GameObject.object_id())
        }

  defstruct attackers_declared?: false,
            attacked_players: MapSet.new(),
            any_attacker_declared?: false,
            blockers_declared?: false,
            attackers: %{},
            attacker_defenders: %{},
            blockers: %{},
            blocked_by: %{},
            blocked_attackers: MapSet.new(),
            unblocked_attackers: MapSet.new(),
            damage_step: :none,
            had_first_strike_at_start: MapSet.new()

  @doc "Creates a fresh, empty `CombatState` for the start of a combat phase."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns `true` if at least one creature is currently attacking in `combat`."
  @spec has_attackers?(t() | nil) :: boolean()
  def has_attackers?(%__MODULE__{attackers: attackers}), do: map_size(attackers) > 0
  def has_attackers?(nil), do: false

  @doc """
  Returns `true` if at least one creature was declared as an attacker (or put
  onto the battlefield attacking) during this combat phase, even if later
  removed from combat (CR 508.8).
  """
  @spec any_attacker_declared?(t() | nil) :: boolean()
  def any_attacker_declared?(%__MODULE__{any_attacker_declared?: true}), do: true
  def any_attacker_declared?(%__MODULE__{attackers: attackers}), do: map_size(attackers) > 0
  def any_attacker_declared?(nil), do: false

  @doc "Returns `true` if `object_id` is currently an attacking creature."
  @spec attacking?(t() | nil, GameObject.object_id()) :: boolean()
  def attacking?(%__MODULE__{attackers: attackers}, object_id),
    do: Map.has_key?(attackers, object_id)

  def attacking?(nil, _object_id), do: false

  @doc """
  Returns `true` if `object_id` is currently a blocking creature (including
  when all attackers it blocked have left combat per CR 509.1h).
  """
  @spec blocking?(t() | nil, GameObject.object_id()) :: boolean()
  def blocking?(%__MODULE__{blockers: blockers}, object_id),
    do: Map.has_key?(blockers, object_id)

  def blocking?(nil, _object_id), do: false

  @doc """
  Returns `true` if `object_id` became a blocked attacking creature this combat
  (CR 509.1h), even if all of its blockers have since left combat.
  """
  @spec blocked?(t() | nil, GameObject.object_id()) :: boolean()
  def blocked?(%__MODULE__{blocked_attackers: blocked}, object_id),
    do: MapSet.member?(blocked, object_id)

  def blocked?(nil, _object_id), do: false

  @doc """
  Returns `true` if `object_id` is recorded as an unblocked attacking creature
  this combat (CR 509.1h).
  """
  @spec unblocked?(t() | nil, GameObject.object_id()) :: boolean()
  def unblocked?(%__MODULE__{unblocked_attackers: unblocked}, object_id),
    do: MapSet.member?(unblocked, object_id)

  def unblocked?(nil, _object_id), do: false

  @doc """
  Removes `object_id` from combat in both combatant and attack-target roles
  (CR 506.4).

  Applies `remove_combatant/2` followed by `remove_attack_target/2`:

    * If `object_id` was an attacker, removes it from `attackers`,
      `attacker_defenders`, `blocked_by`, `blocked_attackers`,
      `unblocked_attackers`, `had_first_strike_at_start`, and each blocker's
      blocked-attacker list (leaving blockers in `blockers` with `[]` if no
      other blocked attackers remain, per CR 509.1h).
    * If `object_id` was a blocker, removes it from `blockers`, `blocked_by`,
      and `had_first_strike_at_start` while preserving `blocked_attackers`
      (CR 509.1h, CR 510.1c).
    * If `object_id` was an attacked planeswalker, clears its attack target to
      `nil` while keeping the attackers in combat (CR 506.4c).
  """
  @spec remove_from_combat(t() | nil, GameObject.object_id()) :: t() | nil
  def remove_from_combat(nil, _object_id), do: nil

  def remove_from_combat(%__MODULE__{} = combat, object_id) do
    combat
    |> remove_combatant(object_id)
    |> remove_attack_target(object_id)
  end

  @doc """
  Removes `object_id` as an attacking or blocking creature (CR 506.4) without
  clearing `{:object, object_id}` attack targets.

  Preserves `blocked_attackers` for attackers whose blockers were removed and
  preserves `blockers` keys (with remaining attacker lists, possibly `[]`) for
  blockers whose attackers were removed (CR 509.1h).
  """
  @spec remove_combatant(t() | nil, GameObject.object_id()) :: t() | nil
  def remove_combatant(nil, _object_id), do: nil

  def remove_combatant(%__MODULE__{} = combat, object_id) do
    new_attackers = Map.delete(combat.attackers, object_id)

    new_blockers =
      combat.blockers
      |> Map.delete(object_id)
      |> Map.new(fn {bid, aids} -> {bid, List.delete(aids, object_id)} end)

    new_blocked_by =
      combat.blocked_by
      |> Map.delete(object_id)
      |> Map.new(fn {aid, bids} -> {aid, List.delete(bids, object_id)} end)

    %__MODULE__{
      combat
      | attackers: new_attackers,
        attacker_defenders: Map.delete(combat.attacker_defenders, object_id),
        blockers: new_blockers,
        blocked_by: new_blocked_by,
        blocked_attackers: MapSet.delete(combat.blocked_attackers, object_id),
        unblocked_attackers: MapSet.delete(combat.unblocked_attackers, object_id),
        had_first_strike_at_start: MapSet.delete(combat.had_first_strike_at_start, object_id)
    }
  end

  @doc """
  Clears `{:object, object_id}` attack targets to `nil` when an attacked
  planeswalker ceases to be a valid target, keeping attackers in combat
  (CR 506.4c).
  """
  @spec remove_attack_target(t() | nil, GameObject.object_id()) :: t() | nil
  def remove_attack_target(nil, _object_id), do: nil

  def remove_attack_target(%__MODULE__{} = combat, object_id) do
    new_attackers =
      Map.new(combat.attackers, fn
        {aid, {:object, ^object_id}} -> {aid, nil}
        entry -> entry
      end)

    %__MODULE__{combat | attackers: new_attackers}
  end

  @doc """
  Updates `combat` when `player_id` leaves the game (CR 800.4e): clears
  `{:player, player_id}` attack targets to `nil` (keeping those attackers in
  combat) and removes `player_id` from `attacker_defenders`. Preserves
  historical `attacked_players` (CR 508.6).
  """
  @spec remove_player(t() | nil, Player.id()) :: t() | nil
  def remove_player(nil, _player_id), do: nil

  def remove_player(%__MODULE__{} = combat, player_id) do
    new_attackers =
      Map.new(combat.attackers, fn
        {aid, {:player, ^player_id}} -> {aid, nil}
        entry -> entry
      end)

    new_attacker_defenders =
      Map.reject(combat.attacker_defenders, fn {_aid, def_pid} -> def_pid == player_id end)

    %{combat | attackers: new_attackers, attacker_defenders: new_attacker_defenders}
  end
end
