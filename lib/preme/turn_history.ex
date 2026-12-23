defmodule Preme.TurnHistory do
  @moduledoc """
  Pure, `:safe`-serializable historical tracking used by intervening-`if`
  conditions, replacement conditions, activation/trigger limits, and spell-cast
  predicates (CR 400.7, CR 508.3a, CR 508.4, CR 601.2i, CR 602.5b, CR 603.4,
  CR 606.3, CR 614.12, CR 700.4).

  Cleared at the start of each turn via `reset_for_turn/1` on
  `%Preme.Events.TurnStarted{}` in `Preme.EventPipeline`, which resets all
  per-turn fields while preserving cross-turn CR 400.7k
  `madness_graveyard_links` (garbage-collected by
  `Preme.GameState.prune_lki/1`).

  History updates enter through two paths:

    * `record_event/2`, invoked by `Preme.EventPipeline` Stage 2 after event
      execution (attackers, zone departures/deaths, damage, life changes, and
      discards)
    * dedicated mutators called at the point an action executes (draws, cycles,
      investigates, life-gain ordinals, spells cast, permission uses, and
      ability activations/resolutions/triggers)
  """

  alias Preme.Events
  alias Preme.GameObject
  alias Preme.LKI
  alias Preme.Player

  @typedoc """
  Per-turn event counters, sets, and spell-cast log stored in
  `state.turn_history`, plus cross-turn CR 400.7k `madness_graveyard_links`.
  """
  @type t :: %__MODULE__{
          permanent_departures: %{optional(Player.id()) => pos_integer()},
          attack_window_closed?: boolean(),
          players_attacked: MapSet.t(Player.id()),
          creatures_died: non_neg_integer(),
          loyalty_activated_objects: MapSet.t(GameObject.object_id()),
          ability_activations: %{optional({GameObject.object_id(), term()}) => non_neg_integer()},
          ability_resolutions: %{optional({GameObject.object_id(), term()}) => non_neg_integer()},
          ability_triggers: %{optional({GameObject.object_id(), term()}) => non_neg_integer()},
          damage_dealt_this_turn: MapSet.t({GameObject.object_id(), GameObject.object_id()}),
          combat_damage_to_players: MapSet.t({GameObject.object_id(), Player.id()}),
          damage_dealt_to_players: %{optional(Player.id()) => non_neg_integer()},
          attack_counts: %{optional(GameObject.object_id()) => non_neg_integer()},
          cards_drawn: %{optional(Player.id()) => non_neg_integer()},
          cards_discarded: %{optional(Player.id()) => non_neg_integer()},
          cards_cycled: %{optional(Player.id()) => non_neg_integer()},
          investigate_counts: %{optional(Player.id()) => non_neg_integer()},
          life_gained: %{optional(Player.id()) => non_neg_integer()},
          life_lost: %{optional(Player.id()) => non_neg_integer()},
          life_gain_events: %{optional(Player.id()) => non_neg_integer()},
          spells_cast: [map()],
          next_cast_seq: pos_integer(),
          permission_uses: %{optional({GameObject.object_id(), atom()}) => non_neg_integer()},
          put_in_graveyard_this_turn: MapSet.t(GameObject.object_id()),
          madness_graveyard_links: %{optional(GameObject.object_id()) => GameObject.object_id()}
        }

  defstruct attack_window_closed?: false,
            permanent_departures: %{},
            players_attacked: MapSet.new(),
            creatures_died: 0,
            loyalty_activated_objects: MapSet.new(),
            ability_activations: %{},
            ability_resolutions: %{},
            ability_triggers: %{},
            damage_dealt_this_turn: MapSet.new(),
            combat_damage_to_players: MapSet.new(),
            damage_dealt_to_players: %{},
            attack_counts: %{},
            cards_drawn: %{},
            cards_discarded: %{},
            cards_cycled: %{},
            investigate_counts: %{},
            life_gained: %{},
            life_lost: %{},
            life_gain_events: %{},
            spells_cast: [],
            next_cast_seq: 1,
            permission_uses: %{},
            put_in_graveyard_this_turn: MapSet.new(),
            madness_graveyard_links: %{}

  @doc "Returns an empty per-turn history."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Resets all per-turn fields for a new turn while preserving CR 400.7k
  `madness_graveyard_links` (garbage-collected by `GameState.prune_lki/1`).
  """
  @spec reset_for_turn(t()) :: t()
  def reset_for_turn(%__MODULE__{madness_graveyard_links: mlinks}) do
    %__MODULE__{madness_graveyard_links: mlinks}
  end

  @doc "CR 121.1: Records one card drawn by `pid` this turn (failed draws from an empty library are not draws)."
  @spec record_draw(t(), Player.id()) :: t()
  def record_draw(%__MODULE__{cards_drawn: drawn} = history, pid),
    do: %{history | cards_drawn: Map.update(drawn, pid, 1, &(&1 + 1))}

  @doc "Number of cards `pid` has drawn this turn."
  @spec cards_drawn(t(), Player.id()) :: non_neg_integer()
  def cards_drawn(%__MODULE__{cards_drawn: drawn}, pid), do: Map.get(drawn, pid, 0)

  @doc "CR 702.29: Records one card cycled by `pid` this turn and returns `{new_count, updated_history}`."
  @spec record_cycle(t(), Player.id()) :: {pos_integer(), t()}
  def record_cycle(%__MODULE__{cards_cycled: cycled} = history, pid) do
    next = Map.get(cycled, pid, 0) + 1
    {next, %{history | cards_cycled: Map.put(cycled, pid, next)}}
  end

  @doc "Number of cards `pid` has cycled this turn."
  @spec cards_cycled(t(), Player.id()) :: non_neg_integer()
  def cards_cycled(%__MODULE__{cards_cycled: cycled}, pid), do: Map.get(cycled, pid, 0)

  @doc "CR 701.16a: Records one investigate action by `pid` this turn and returns `{new_count, updated_history}`."
  @spec record_investigate(t(), Player.id()) :: {pos_integer(), t()}
  def record_investigate(%__MODULE__{investigate_counts: counts} = history, pid) do
    next = Map.get(counts, pid, 0) + 1
    {next, %{history | investigate_counts: Map.put(counts, pid, next)}}
  end

  @doc "Number of times `pid` has investigated this turn."
  @spec investigates(t(), Player.id()) :: non_neg_integer()
  def investigates(%__MODULE__{investigate_counts: counts}, pid), do: Map.get(counts, pid, 0)

  @doc """
  Updates `history` from an executed event in `Preme.EventPipeline` Stage 2.

    * `DeclareAttackers` with at least one attacker records `player_id` in
      `players_attacked` and increments `attack_counts` for each attacking
      `object_id` (CR 508.3a, CR 508.4).
    * `MoveZone` into `{:graveyard, _}` records `new_object_id` in
      `put_in_graveyard_this_turn`, increments `permanent_departures` when
      `from == :battlefield`, and increments `creatures_died` when a departing
      battlefield object's LKI has `:creature` in `characteristics.types`
      (CR 700.4, including tokens before CR 704.5d ceases them).
    * `MoveZone` leaving `:battlefield` for another zone and `CeaseToExist`
      from `:battlefield` increment `permanent_departures` for the departing
      LKI's controller (CR 603.6c, CR 603.10a).
    * `DealDamage` with `amount > 0` to `{:object, victim_oid}` records
      `{source_id, victim_oid}` in `damage_dealt_this_turn` (CR 120.8).
    * `DealDamage` with `amount > 0` to `{:player, victim_pid}` adds `amount`
      to `damage_dealt_to_players` (combat and noncombat) and, when
      `combat?: true`, records `{source_id, victim_pid}` in
      `combat_damage_to_players` (CR 120.2a, CR 510.2, CR 702.54a–b).
    * `LifeChange` with `delta > 0` adds `delta` to gross `life_gained`;
      `delta < 0` adds `-delta` to gross `life_lost` (CR 119.3, CR 119.4,
      CR 119.9).
    * `DiscardCard` increments `cards_discarded` for `player_id` (CR 701.9a).
    * All other events leave `history` unchanged.
  """
  @spec record_event(t(), Events.event()) :: t()
  def record_event(%__MODULE__{} = history, %Events.DeclareAttackers{
        player_id: pid,
        attackers: attackers
      })
      when not is_nil(pid) and is_map(attackers) and map_size(attackers) > 0 do
    next_counts =
      Enum.reduce(Map.keys(attackers), history.attack_counts, fn oid, acc ->
        Map.update(acc, oid, 1, &(&1 + 1))
      end)

    %{
      history
      | players_attacked: MapSet.put(history.players_attacked, pid),
        attack_counts: next_counts
    }
  end

  def record_event(%__MODULE__{} = history, %Events.MoveZone{
        from: from_zone,
        to: {:graveyard, _},
        new_object_id: new_oid,
        lki_snapshot: lki
      }) do
    history =
      if is_integer(new_oid) do
        %{
          history
          | put_in_graveyard_this_turn: MapSet.put(history.put_in_graveyard_this_turn, new_oid)
        }
      else
        history
      end

    history = record_departure(history, from_zone, lki)

    case {from_zone, lki} do
      {:battlefield, %LKI{characteristics: %{types: types}}} when is_list(types) ->
        if :creature in types do
          %{history | creatures_died: history.creatures_died + 1}
        else
          history
        end

      _ ->
        history
    end
  end

  def record_event(history, %Events.MoveZone{from: :battlefield, to: to, lki_snapshot: lki})
      when to != :battlefield do
    record_departure(history, :battlefield, lki)
  end

  def record_event(history, %Events.CeaseToExist{lki_snapshot: %{zone: :battlefield} = lki}) do
    record_departure(history, :battlefield, lki)
  end

  def record_event(%__MODULE__{} = history, %Events.DealDamage{
        source_id: src_oid,
        target: {:object, victim_oid},
        amount: amt
      })
      when is_integer(src_oid) and is_integer(victim_oid) and is_integer(amt) and amt > 0 do
    %{
      history
      | damage_dealt_this_turn: MapSet.put(history.damage_dealt_this_turn, {src_oid, victim_oid})
    }
  end

  # CR 510.2 / CR 120.2a / CR 702.54a–b: Track total damage dealt directly to players
  # (combat and noncombat, strictly from executed DealDamage > 0, never LifeChange) and
  # combat damage pairs.
  def record_event(%__MODULE__{} = history, %Events.DealDamage{
        source_id: src_oid,
        target: {:player, victim_pid},
        amount: amt,
        combat?: combat?
      })
      when not is_nil(victim_pid) and is_integer(amt) and amt > 0 do
    next_dmg = Map.update(history.damage_dealt_to_players, victim_pid, amt, &(&1 + amt))

    next_combat =
      if combat? and is_integer(src_oid) do
        MapSet.put(history.combat_damage_to_players, {src_oid, victim_pid})
      else
        history.combat_damage_to_players
      end

    %{
      history
      | damage_dealt_to_players: next_dmg,
        combat_damage_to_players: next_combat
    }
  end

  # CR 119.3 / CR 119.9: Gross post-replacement life gained this turn per player (not net life).
  def record_event(%__MODULE__{life_gained: gained} = history, %Events.LifeChange{
        player_id: pid,
        delta: delta
      })
      when not is_nil(pid) and is_integer(delta) and delta > 0 do
    %{history | life_gained: Map.update(gained, pid, delta, &(&1 + delta))}
  end

  # CR 119.3 / CR 119.4 / CR 120.3a: Gross life lost this turn per player (damage, direct loss, paying life).
  def record_event(%__MODULE__{life_lost: lost} = history, %Events.LifeChange{
        player_id: pid,
        delta: delta
      })
      when not is_nil(pid) and is_integer(delta) and delta < 0 do
    %{history | life_lost: Map.update(lost, pid, -delta, &(&1 + -delta))}
  end

  # CR 701.9a: Track cards discarded this turn per player.
  def record_event(%__MODULE__{cards_discarded: disc} = history, %Events.DiscardCard{
        player_id: pid
      })
      when not is_nil(pid) do
    %{history | cards_discarded: Map.update(disc, pid, 1, &(&1 + 1))}
  end

  def record_event(%__MODULE__{} = history, _event), do: history

  @doc "Number of cards `pid` has discarded this turn (CR 701.9a)."
  @spec cards_discarded(t(), Player.id()) :: non_neg_integer()
  def cards_discarded(%__MODULE__{cards_discarded: disc}, pid), do: Map.get(disc, pid, 0)

  @doc "Total gross life gained by `pid` this turn (CR 119.3)."
  @spec life_gained(t(), Player.id()) :: non_neg_integer()
  def life_gained(%__MODULE__{life_gained: gained}, pid), do: Map.get(gained, pid, 0)

  @doc "Total gross life lost by `pid` this turn (CR 119.3 / CR 119.4)."
  @spec life_lost(t(), Player.id()) :: non_neg_integer()
  def life_lost(%__MODULE__{life_lost: lost}, pid), do: Map.get(lost, pid, 0)

  @doc "CR 119.9: Records one positive life-gain event for `pid` this turn, returning `{gain_number, updated_history}`."
  @spec record_life_gain_event(t(), Player.id()) :: {pos_integer(), t()}
  def record_life_gain_event(%__MODULE__{life_gain_events: map} = history, pid) do
    n = Map.get(map, pid, 0) + 1
    {n, %{history | life_gain_events: Map.put(map, pid, n)}}
  end

  @doc "Number of positive life-gain events for `pid` this turn (CR 119.9)."
  @spec life_gain_events(t(), Player.id()) :: non_neg_integer()
  def life_gain_events(%__MODULE__{life_gain_events: map}, pid), do: Map.get(map, pid, 0)

  @doc "Increments resolution count for `{source_object_id, ability_id}` this turn (CR 400.7)."
  @spec record_ability_resolution(t(), GameObject.object_id(), term()) :: t()
  def record_ability_resolution(%__MODULE__{} = history, source_oid, ability_id)
      when is_integer(source_oid) do
    key = {source_oid, ability_id}
    next = Map.update(history.ability_resolutions, key, 1, &(&1 + 1))
    %{history | ability_resolutions: next}
  end

  @doc "Returns how many times `{source_object_id, ability_id}` has resolved this turn."
  @spec ability_resolution_count(t(), GameObject.object_id(), term()) :: non_neg_integer()
  def ability_resolution_count(%__MODULE__{ability_resolutions: map}, source_oid, ability_id) do
    Map.get(map, {source_oid, ability_id}, 0)
  end

  @doc "Returns how many times `object_id` was declared as an attacker this turn (CR 508.3a)."
  @spec attack_count(t(), GameObject.object_id()) :: non_neg_integer()
  def attack_count(%__MODULE__{attack_counts: map}, object_id) do
    Map.get(map, object_id, 0)
  end

  @doc "Total damage (combat and noncombat) dealt to `player_id` this turn (CR 702.54a–b)."
  @spec damage_dealt_to_player(t(), Player.id()) :: non_neg_integer()
  def damage_dealt_to_player(%__MODULE__{damage_dealt_to_players: map}, player_id) do
    Map.get(map, player_id, 0)
  end

  @doc """
  Total damage (combat and noncombat) dealt this turn to every player in
  `turn_order` other than `ctrl_id` (CR 702.54a–b).
  """
  @spec damage_dealt_to_opponents(t(), [Player.id()], Player.id()) :: non_neg_integer()
  def damage_dealt_to_opponents(%__MODULE__{damage_dealt_to_players: map}, turn_order, ctrl_id)
      when is_list(turn_order) do
    Enum.reduce(turn_order, 0, fn pid, acc ->
      if pid != ctrl_id, do: acc + Map.get(map, pid, 0), else: acc
    end)
  end

  @doc "Returns `true` if `source_oid` dealt combat damage (> 0) to `player_id` this turn (CR 510.2)."
  @spec dealt_combat_damage_to_player?(t(), GameObject.object_id(), Player.id()) :: boolean()
  def dealt_combat_damage_to_player?(
        %__MODULE__{combat_damage_to_players: set},
        source_oid,
        player_id
      ) do
    MapSet.member?(set, {source_oid, player_id})
  end

  @doc "Records that a loyalty ability of `object_id` was activated this turn (CR 606.3)."
  @spec record_loyalty_activation(t(), GameObject.object_id()) :: t()
  def record_loyalty_activation(%__MODULE__{} = history, object_id) when is_integer(object_id) do
    %{
      history
      | loyalty_activated_objects: MapSet.put(history.loyalty_activated_objects, object_id)
    }
  end

  @doc "Returns `true` if a loyalty ability of `object_id` was already activated this turn (CR 606.3)."
  @spec loyalty_activated?(t(), GameObject.object_id()) :: boolean()
  def loyalty_activated?(%__MODULE__{loyalty_activated_objects: set}, object_id) do
    MapSet.member?(set, object_id)
  end

  @doc "Increments activation count for `{object_id, ability_id}` this turn (CR 602.5b)."
  @spec record_ability_activation(t(), GameObject.object_id(), term()) :: t()
  def record_ability_activation(%__MODULE__{} = history, object_id, ability_id)
      when is_integer(object_id) do
    key = {object_id, ability_id}
    next = Map.update(history.ability_activations, key, 1, &(&1 + 1))
    %{history | ability_activations: next}
  end

  @doc "Returns how many times `{object_id, ability_id}` has been activated this turn (CR 602.5b)."
  @spec ability_activation_count(t(), GameObject.object_id(), term()) :: non_neg_integer()
  def ability_activation_count(%__MODULE__{ability_activations: map}, object_id, ability_id) do
    Map.get(map, {object_id, ability_id}, 0)
  end

  @doc "Returns `true` if `source_oid` dealt > 0 damage to `victim_oid` this turn (CR 120.8)."
  @spec dealt_damage_this_turn?(t(), GameObject.object_id(), GameObject.object_id()) :: boolean()
  def dealt_damage_this_turn?(%__MODULE__{damage_dealt_this_turn: set}, source_oid, victim_oid) do
    MapSet.member?(set, {source_oid, victim_oid})
  end

  @doc "Returns `true` if `player_id` declared at least one attacker this turn."
  @spec attacked_this_turn?(t(), Player.id()) :: boolean()
  def attacked_this_turn?(%__MODULE__{players_attacked: set}, player_id) do
    MapSet.member?(set, player_id)
  end

  # Compatibility migration for older snapshots whose `permanent_departures`
  # field was stored as a `MapSet` of controllers (at most one per controller)
  # or omitted altogether.
  @doc false
  def upgrade_departures(%{permanent_departures: %MapSet{} = controllers} = history),
    do: %{history | permanent_departures: Map.new(controllers, &{&1, 1})}

  def upgrade_departures(history), do: Map.put_new(history, :permanent_departures, %{})

  @doc """
  Returns how many permanents have left the battlefield under `controller`'s
  control this turn (CR 603.6c, CR 603.10a).
  """
  def departure_count(history, controller),
    do: Map.get(upgrade_departures(history).permanent_departures, controller, 0)

  # CR 603.6c / CR 603.10a / CR 734.1: Track exact counts rather than a boolean
  # set so each mana-ability or rollback undo can decrement its own contribution
  # even when another permanent had already left earlier in the turn.
  defp record_departure(history, :battlefield, %LKI{controller_id: controller}) do
    history = upgrade_departures(history)
    counts = Map.update(history.permanent_departures, controller, 1, &(&1 + 1))
    %{history | permanent_departures: counts}
  end

  defp record_departure(history, _, _), do: history

  @doc "Returns `true` if at least one creature died this turn (CR 700.4)."
  @spec creature_died_this_turn?(t()) :: boolean()
  def creature_died_this_turn?(%__MODULE__{creatures_died: n}), do: n > 0

  @doc """
  Records a spell cast this turn (CR 601.2i) with its monotonic `seq`, `object_id`,
  `player_id`, `kind`, and full `%Characteristics{}` snapshot for predicates such as
  `{:spells_cast_before_this_turn, ...}`. Returns `{seq, updated_history}`.
  """
  @spec record_spell_cast(
          t(),
          GameObject.object_id(),
          Player.id(),
          GameObject.kind(),
          map() | nil,
          atom() | nil
        ) ::
          {pos_integer(), t()}
  def record_spell_cast(
        %__MODULE__{next_cast_seq: seq, spells_cast: list} = history,
        oid,
        pid,
        kind,
        chars,
        origin_zone \\ nil
      ) do
    entry = %{
      seq: seq,
      object_id: oid,
      player_id: pid,
      kind: kind,
      characteristics: chars,
      origin_zone: origin_zone
    }

    {seq, %{history | spells_cast: list ++ [entry], next_cast_seq: seq + 1}}
  end

  @doc """
  Records one per-turn use of a per-permanent-type zone-play permission keyed by
  `{source_object_id, permanent_type}` (CR 400.7: resets if the source leaves and returns).
  """
  @spec record_permission_use(t(), GameObject.object_id(), atom()) :: t()
  def record_permission_use(%__MODULE__{permission_uses: uses} = history, source_oid, perm_type)
      when is_integer(source_oid) and is_atom(perm_type) do
    %{history | permission_uses: Map.update(uses, {source_oid, perm_type}, 1, &(&1 + 1))}
  end

  @doc "Returns `true` if `source_oid` already used its per-turn permission for `perm_type`."
  @spec permission_type_used?(t(), GameObject.object_id(), atom()) :: boolean()
  def permission_type_used?(%__MODULE__{permission_uses: uses}, source_oid, perm_type) do
    Map.get(uses, {source_oid, perm_type}, 0) > 0
  end

  @doc "Increments trigger count for `{source_object_id, ability_id}` this turn (CR 603.2)."
  @spec record_ability_trigger(t(), GameObject.object_id(), term()) :: t()
  def record_ability_trigger(%__MODULE__{} = history, source_oid, ability_id)
      when is_integer(source_oid) do
    key = {source_oid, ability_id}
    %{history | ability_triggers: Map.update(history.ability_triggers, key, 1, &(&1 + 1))}
  end

  @doc "Returns how many times `{source_object_id, ability_id}` has triggered this turn."
  @spec ability_trigger_count(t(), GameObject.object_id(), term()) :: non_neg_integer()
  def ability_trigger_count(%__MODULE__{ability_triggers: map}, source_oid, ability_id) do
    Map.get(map, {source_oid, ability_id}, 0)
  end

  @doc "Returns `true` if `object_id` was put into a graveyard this turn (CR 400.7)."
  @spec put_in_graveyard_this_turn?(t(), GameObject.object_id()) :: boolean()
  def put_in_graveyard_this_turn?(%__MODULE__{put_in_graveyard_this_turn: set}, oid) do
    MapSet.member?(set, oid)
  end
end
