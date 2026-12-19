defmodule Preme.CombatState do
  @moduledoc """
  Active combat phase state (CR 506–511), stored on `%Preme.GameState{}.combat`
  while `phase == :combat` and cleared to `nil` when `:end_of_combat` ends
  (CR 511.3).
  """

  alias Preme.GameObject
  alias Preme.Player

  @type attack_target :: {:player, Player.id()} | {:object, GameObject.object_id()} | nil
  @type damage_step :: :none | :first_strike | :regular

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

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec has_attackers?(t() | nil) :: boolean()
  def has_attackers?(%__MODULE__{attackers: attackers}), do: map_size(attackers) > 0
  def has_attackers?(nil), do: false

  @doc """
  CR 508.8: True iff at least one creature was declared as an attacker (or put
  onto the battlefield attacking) this combat, even if later removed from combat.
  """
  @spec any_attacker_declared?(t() | nil) :: boolean()
  def any_attacker_declared?(%__MODULE__{any_attacker_declared?: true}), do: true
  def any_attacker_declared?(%__MODULE__{attackers: attackers}), do: map_size(attackers) > 0
  def any_attacker_declared?(nil), do: false

  @spec attacking?(t() | nil, GameObject.object_id()) :: boolean()
  def attacking?(%__MODULE__{attackers: attackers}, object_id),
    do: Map.has_key?(attackers, object_id)

  def attacking?(nil, _object_id), do: false

  @spec blocking?(t() | nil, GameObject.object_id()) :: boolean()
  def blocking?(%__MODULE__{blockers: blockers}, object_id),
    do: Map.has_key?(blockers, object_id)

  def blocking?(nil, _object_id), do: false

  @spec blocked?(t() | nil, GameObject.object_id()) :: boolean()
  def blocked?(%__MODULE__{blocked_attackers: blocked}, object_id),
    do: MapSet.member?(blocked, object_id)

  def blocked?(nil, _object_id), do: false

  @spec unblocked?(t() | nil, GameObject.object_id()) :: boolean()
  def unblocked?(%__MODULE__{unblocked_attackers: unblocked}, object_id),
    do: MapSet.member?(unblocked, object_id)

  def unblocked?(nil, _object_id), do: false

  @doc """
  Removes `object_id` from combat (CR 506.4).

  * If `object_id` was an attacker, removes it from `attackers`, `blocked_by`,
    `blocked_attackers`, and each blocker's blocked-attacker list.
  * If `object_id` was a blocker, removes it from `blockers` and `blocked_by`
    while preserving `blocked_attackers` (CR 509.1h / CR 510.1c).
  * If `object_id` was an attacked planeswalker, clears its attack target (`nil`)
    while keeping attackers in combat (CR 506.4c).
  """
  @spec remove_from_combat(t() | nil, GameObject.object_id()) :: t() | nil
  def remove_from_combat(nil, _object_id), do: nil

  def remove_from_combat(%__MODULE__{} = combat, object_id) do
    combat
    |> remove_combatant(object_id)
    |> remove_attack_target(object_id)
  end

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
