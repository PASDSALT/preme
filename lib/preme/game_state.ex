defmodule Preme.GameState do
  @moduledoc """
  Root immutable, `:safe`-serializable state of a Magic: The Gathering game.

  All randomness uses an exported `:rand.export_state()` (`:exsss`) stored in
  `rng` with no closures or runtime-minted atoms, and no Scryfall catalog is
  embedded in the state.
  """

  alias Preme.CardDefinition
  alias Preme.CombatState
  alias Preme.ContinuationFrame
  alias Preme.ContinuousEffect
  alias Preme.GameObject
  alias Preme.GameState.Counters
  alias Preme.GameState.TurnSchedule
  alias Preme.LKI
  alias Preme.PendingTrigger
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.TurnHistory
  alias Preme.Zones

  @format_version 10

  @type status :: :pregame | :in_progress | :finished
  @type outcome :: {:win, Player.id()} | :draw | nil
  @type phase ::
          :pregame
          | :beginning
          | :precombat_main
          | :combat
          | :postcombat_main
          | :ending
  @type step ::
          :pregame
          | :untap
          | :upkeep
          | :draw
          | :beginning_of_combat
          | :declare_attackers
          | :declare_blockers
          | :combat_damage
          | :end_of_combat
          | :end_step
          | :cleanup
          | nil
  @type seed :: integer() | {integer(), integer(), integer()}

  @type t :: %__MODULE__{
          format_version: pos_integer(),
          seed: seed(),
          rng: :rand.export_state(),
          status: status(),
          outcome: outcome(),
          turn_number: non_neg_integer(),
          turn_order: [Player.id()],
          active_player_id: Player.id() | nil,
          priority_player_id: Player.id() | nil,
          passed_priority: MapSet.t(Player.id()),
          phase: phase(),
          step: step(),
          turn_schedule: TurnSchedule.t(),
          combat: CombatState.t() | nil,
          players: %{required(Player.id()) => Player.t()},
          zones: %{required(Zones.zone_key()) => [GameObject.object_id()]},
          objects: %{optional(GameObject.object_id()) => GameObject.t()},
          phased_out: %{
            optional(GameObject.object_id()) =>
              {Player.id() | {:indirect, Player.id()}, GameObject.t()}
          },
          lki: %{optional(GameObject.object_id()) => LKI.t()},
          counters: Counters.t(),
          pending_prompt: Prompt.t() | nil,
          suspended_prompts: [ContinuationFrame.t()],
          pending_triggers: [PendingTrigger.t()],
          in_flight_state_triggers: MapSet.t({GameObject.object_id(), term()}),
          delayed_triggers: [term()],
          replacement_effects: [term()],
          continuous_effects: [term()],
          predefined_tokens: %{optional(atom()) => CardDefinition.t()},
          turn_history: TurnHistory.t(),
          exile_links: [
            %{
              source_object_id: GameObject.object_id(),
              exiled_object_id: GameObject.object_id()
            }
          ],
          frozen_library_tops: %{optional(Player.id()) => GameObject.object_id() | nil},
          mandatory_loop_tracker: map() | nil
        }

  @enforce_keys [
    :seed,
    :rng,
    :turn_order,
    :active_player_id,
    :players,
    :zones
  ]
  # Phased-out permanents persist across turns independently of live objects and LKI.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :seed,
    :rng,
    :turn_order,
    :active_player_id,
    :players,
    :zones,
    format_version: @format_version,
    status: :in_progress,
    outcome: nil,
    turn_number: 1,
    priority_player_id: nil,
    passed_priority: MapSet.new(),
    phase: :precombat_main,
    step: nil,
    turn_schedule: %TurnSchedule{},
    combat: nil,
    objects: %{},
    # CR 702.26b/d: Keep the same battlefield objects outside ordinary live
    # lookups, paired with the player whose untap step will restore them.
    phased_out: %{},
    lki: %{},
    counters: %Counters{},
    pending_prompt: nil,
    suspended_prompts: [],
    pending_triggers: [],
    in_flight_state_triggers: MapSet.new(),
    delayed_triggers: [],
    replacement_effects: [],
    continuous_effects: [],
    predefined_tokens: %{},
    turn_history: %TurnHistory{},
    exile_links: [],
    frozen_library_tops: %{},
    mandatory_loop_tracker: nil
  ]

  @spec format_version() :: pos_integer()
  def format_version, do: @format_version

  @spec init_rng(seed()) :: :rand.export_state()
  def init_rng(seed) when is_integer(seed) do
    :rand.seed_s(:exsss, {seed, seed + 1, seed + 2}) |> :rand.export_seed_s()
  end

  def init_rng({a, b, c}) when is_integer(a) and is_integer(b) and is_integer(c) do
    :rand.seed_s(:exsss, {a, b, c}) |> :rand.export_seed_s()
  end

  @doc """
  Deterministically shuffles `list` using the state's explicit PRNG.
  """
  @spec shuffle_list(t(), [term()]) :: {[term()], t()}
  def shuffle_list(%__MODULE__{rng: exported_rng} = state, list) when is_list(list) do
    rng = :rand.seed_s(exported_rng)
    {shuffled, next_rng} = do_shuffle(list, rng)
    {shuffled, %{state | rng: :rand.export_seed_s(next_rng)}}
  end

  @doc """
  Deterministically picks one element uniformly at random from non-empty `list`
  using the state's explicit PRNG.
  """
  @spec pick_random(t(), [term(), ...]) :: {term(), t()}
  def pick_random(%__MODULE__{rng: exported_rng} = state, [_ | _] = list) do
    rng = :rand.seed_s(exported_rng)
    {idx_1based, next_rng} = :rand.uniform_s(length(list), rng)
    {Enum.at(list, idx_1based - 1), %{state | rng: :rand.export_seed_s(next_rng)}}
  end

  @doc """
  Deterministically picks `min(max(n, 0), length(list))` distinct elements
  uniformly at random without replacement from `list` using the state's
  explicit PRNG (Fisher–Yates).
  """
  @spec pick_random(t(), [term()], integer()) :: {[term()], t()}
  def pick_random(%__MODULE__{} = state, list, n) when is_list(list) and is_integer(n) do
    len = length(list)
    k = min(max(n, 0), len)

    cond do
      k == 0 ->
        {[], state}

      k == len ->
        {list, state}

      true ->
        {shuffled, next_state} = shuffle_list(state, list)
        {Enum.take(shuffled, k), next_state}
    end
  end

  defp do_shuffle([], rng), do: {[], rng}
  defp do_shuffle([x], rng), do: {[x], rng}

  defp do_shuffle(list, rng) do
    tuple = List.to_tuple(list)
    n = tuple_size(tuple)

    {shuffled_tuple, final_rng} =
      Enum.reduce((n - 1)..1//-1, {tuple, rng}, fn i, {acc_t, acc_rng} ->
        {j_1based, next_rng} = :rand.uniform_s(i + 1, acc_rng)
        j = j_1based - 1
        vi = elem(acc_t, i)
        vj = elem(acc_t, j)
        swapped = acc_t |> put_elem(i, vj) |> put_elem(j, vi)
        {swapped, next_rng}
      end)

    {Tuple.to_list(shuffled_tuple), final_rng}
  end

  @spec to_binary(t()) :: binary()
  def to_binary(%__MODULE__{format_version: version} = state) do
    :erlang.term_to_binary({:preme_game_state, version, state})
  end

  @spec from_binary(binary()) ::
          {:ok, t()} | {:error, {:unsupported_state_version, term()} | :invalid_saved_state}
  def from_binary(binary) when is_binary(binary) do
    case :erlang.binary_to_term(binary, [:safe]) do
      {:preme_game_state, @format_version, %__MODULE__{format_version: @format_version} = state} ->
        state = Map.put_new(state, :phased_out, %{})

        if valid_saved_state?(state),
          do: {:ok, state |> restore_designations() |> restore_departures()},
          else: {:error, :invalid_saved_state}

      {:preme_game_state, version, _payload} when version != @format_version ->
        {:error, {:unsupported_state_version, version}}

      _ ->
        {:error, :invalid_saved_state}
    end
  rescue
    ArgumentError -> {:error, :invalid_saved_state}
  end

  def from_binary(_), do: {:error, :invalid_saved_state}

  # Earlier saves have no record of departures before the save point.
  defp restore_departures(state) do
    %{state | turn_history: Map.put_new(state.turn_history, :permanent_departures, MapSet.new())}
  end

  # Earlier v10 saves predate Renown. New permanents in those games
  # could not have earned the designation, even if they had counters.
  defp restore_designations(state) do
    objects =
      Map.new(state.objects, fn {id, obj} -> {id, restore_designation(obj)} end)

    phased =
      Map.new(state.phased_out, fn {id, {pid, obj}} ->
        {id, {pid, restore_designation(obj)}}
      end)

    %{state | objects: objects, phased_out: phased}
  end

  defp restore_designation(obj), do: %{obj | meta: Map.put_new(obj.meta, :renowned?, false)}

  defp valid_saved_state?(%__MODULE__{
         objects: objects,
         phased_out: phased_out,
         counters: %Counters{},
         turn_schedule: %TurnSchedule{},
         turn_history: %TurnHistory{
           cards_discarded: cards_discarded,
           madness_graveyard_links: madness_links
         },
         combat: combat,
         continuous_effects: continuous_effects
       })
       when is_map(objects) and is_map(cards_discarded) and is_list(continuous_effects) and
              is_map(madness_links) do
    valid_saved_objects?(objects) and valid_saved_combat?(combat) and
      valid_continuous_effects?(continuous_effects) and is_map(phased_out) and
      Enum.all?(phased_out, fn
        {id, {_, %GameObject{zone: :battlefield, object_id: id} = obj}} ->
          not Map.has_key?(objects, id) and valid_saved_objects?(%{id => obj})

        _ ->
          false
      end)
  end

  defp valid_saved_state?(_), do: false

  defp valid_saved_objects?(objects) do
    Enum.all?(objects, fn
      {_oid, %GameObject{meta: %GameObject.Meta{snow_mana_spent: sms}, active_face: face} = obj}
      when face in [1, 2, :both] and is_integer(sms) and sms >= 0 ->
        is_boolean(Map.get(obj.meta, :renowned?, false))

      _ ->
        false
    end)
  end

  defp valid_saved_combat?(nil), do: true

  defp valid_saved_combat?(%CombatState{
         blockers_declared?: blockers_declared?,
         unblocked_attackers: %MapSet{}
       })
       when is_boolean(blockers_declared?),
       do: true

  defp valid_saved_combat?(_), do: false

  defp valid_continuous_effects?(effects) do
    Enum.all?(effects, fn
      %ContinuousEffect{duration: dur} -> valid_continuous_duration?(dur)
      _ -> false
    end)
  end

  defp valid_continuous_duration?(:until_end_of_turn), do: true
  defp valid_continuous_duration?(:until_end_of_your_next_turn), do: true
  defp valid_continuous_duration?(:permanent), do: true

  defp valid_continuous_duration?({:until_end_of_player_next_turn, _pid, turn})
       when is_integer(turn) and turn >= 0,
       do: true

  defp valid_continuous_duration?({:until_next_untap_step, :any_controller}), do: true
  defp valid_continuous_duration?({:until_next_untap_step, {:player, _pid}}), do: true
  defp valid_continuous_duration?({:until_control_changes, _pid}), do: true
  defp valid_continuous_duration?(_), do: false

  @spec allocate_object_id(t()) :: {GameObject.object_id(), t()}
  def allocate_object_id(%__MODULE__{counters: %Counters{next_object_id: id} = counters} = state) do
    {id, %{state | counters: %{counters | next_object_id: id + 1}}}
  end

  @spec allocate_entity_id(t()) :: {GameObject.entity_id(), t()}
  def allocate_entity_id(%__MODULE__{counters: %Counters{next_entity_id: id} = counters} = state) do
    {id, %{state | counters: %{counters | next_entity_id: id + 1}}}
  end

  @spec allocate_timestamp(t()) :: {pos_integer(), t()}
  def allocate_timestamp(%__MODULE__{counters: %Counters{next_timestamp: ts} = counters} = state) do
    {ts, %{state | counters: %{counters | next_timestamp: ts + 1}}}
  end

  @spec allocate_prompt_id(t()) :: {pos_integer(), t()}
  def allocate_prompt_id(%__MODULE__{counters: %Counters{next_prompt_id: id} = counters} = state) do
    {id, %{state | counters: %{counters | next_prompt_id: id + 1}}}
  end

  @spec allocate_trigger_id(t()) :: {pos_integer(), t()}
  def allocate_trigger_id(
        %__MODULE__{counters: %Counters{next_trigger_id: id} = counters} = state
      ) do
    {id, %{state | counters: %{counters | next_trigger_id: id + 1}}}
  end

  @spec allocate_effect_id(t()) :: {pos_integer(), t()}
  def allocate_effect_id(%__MODULE__{counters: %Counters{next_effect_id: id} = counters} = state) do
    {id, %{state | counters: %{counters | next_effect_id: id + 1}}}
  end

  @spec fetch_object(t(), GameObject.object_id()) ::
          {:ok, GameObject.t()} | {:error, {:unknown_object, GameObject.object_id()}}
  def fetch_object(%__MODULE__{objects: objects}, object_id) do
    case Map.fetch(objects, object_id) do
      {:ok, obj} -> {:ok, obj}
      :error -> {:error, {:unknown_object, object_id}}
    end
  end

  @spec fetch_player(t(), Player.id()) ::
          {:ok, Player.t()} | {:error, {:unknown_player, Player.id()}}
  def fetch_player(%__MODULE__{players: players}, player_id) do
    case Map.fetch(players, player_id) do
      {:ok, player} -> {:ok, player}
      :error -> {:error, {:unknown_player, player_id}}
    end
  end

  @doc "CR 104.3a: a rollback snapshot is stale if a player has since left."
  def departure_since?(%__MODULE__{players: players}, %__MODULE__{players: saved}) do
    Enum.any?(players, fn {pid, player} -> player.lost? and not Map.fetch!(saved, pid).lost? end)
  end

  @spec active_players(t()) :: [Player.id()]
  def active_players(%__MODULE__{turn_order: order, players: players}) do
    Enum.reject(order, fn pid -> Map.fetch!(players, pid).lost? end)
  end

  @spec apnap_order(t(), keyword()) :: [Player.id()]
  def apnap_order(
        %__MODULE__{turn_order: order, active_player_id: active_pid} = state,
        opts \\ []
      ) do
    include_lost? = Keyword.get(opts, :include_lost?, false)
    rotated = rotate_to_first(order, active_pid)

    if include_lost? do
      rotated
    else
      Enum.reject(rotated, fn pid -> Map.fetch!(state.players, pid).lost? end)
    end
  end

  @spec next_player(t(), Player.id()) :: Player.id() | nil
  def next_player(%__MODULE__{turn_order: order, players: players}, current_pid) do
    rotated = rotate_to_first(order, current_pid)

    case Enum.drop(rotated, 1) |> Enum.reject(&Map.fetch!(players, &1).lost?) do
      [next | _] ->
        next

      [] ->
        if Map.get(players, current_pid) && not Map.fetch!(players, current_pid).lost? do
          current_pid
        else
          nil
        end
    end
  end

  @doc """
  Prunes `state.lki` entries not referenced by any live GC root: stack objects,
  pending triggers, delayed triggers, continuous effects, floating replacement and
  prevention effects, `pending_prompt`, or `suspended_prompts` (preserving cross-step
  LKI per PIE finding #10).
  """
  @spec prune_lki(t()) :: t()
  def prune_lki(
        %__MODULE__{lki: lki, turn_history: %TurnHistory{madness_graveyard_links: mlinks}} = state
      )
      when map_size(lki) == 0 and map_size(mlinks) == 0,
      do: state

  def prune_lki(
        %__MODULE__{lki: lki, turn_history: %TurnHistory{madness_graveyard_links: mlinks} = hist} =
          state
      ) do
    roots = [
      Zones.objects(state, :battlefield),
      state.phased_out,
      Zones.objects(state, :stack),
      state.exile_links,
      state.pending_triggers,
      state.delayed_triggers,
      state.continuous_effects,
      state.replacement_effects,
      state.pending_prompt,
      state.suspended_prompts
    ]

    candidates = MapSet.new(Map.keys(lki))
    initial = collect_referenced_oids(roots, candidates, MapSet.new())
    referenced = expand_lki_closure(initial, lki, candidates)
    kept = Map.take(lki, MapSet.to_list(referenced))

    kept_mlinks =
      if map_size(mlinks) == 0 do
        %{}
      else
        link_keys = MapSet.new(Map.keys(mlinks))
        live_link_keys = collect_referenced_oids([kept | roots], link_keys, MapSet.new())
        Map.take(mlinks, MapSet.to_list(live_link_keys))
      end

    %{state | lki: kept, turn_history: %{hist | madness_graveyard_links: kept_mlinks}}
  end

  defp expand_lki_closure(known, lki, candidates) do
    next =
      known
      |> MapSet.to_list()
      |> Enum.reduce(known, fn oid, acc ->
        case Map.fetch(lki, oid) do
          {:ok, entry} -> collect_referenced_oids(entry, candidates, acc)
          :error -> acc
        end
      end)

    if MapSet.size(next) == MapSet.size(known) do
      known
    else
      expand_lki_closure(next, lki, candidates)
    end
  end

  defp collect_referenced_oids(term, candidates, acc) do
    cond do
      is_integer(term) ->
        if MapSet.member?(candidates, term), do: MapSet.put(acc, term), else: acc

      is_list(term) ->
        Enum.reduce(term, acc, &collect_referenced_oids(&1, candidates, &2))

      is_tuple(term) ->
        term
        |> Tuple.to_list()
        |> Enum.reduce(acc, &collect_referenced_oids(&1, candidates, &2))

      is_struct(term) ->
        term
        |> Map.from_struct()
        |> Map.values()
        |> Enum.reduce(acc, &collect_referenced_oids(&1, candidates, &2))

      is_map(term) ->
        Enum.reduce(term, acc, fn {k, v}, a ->
          a = collect_referenced_oids(k, candidates, a)
          collect_referenced_oids(v, candidates, a)
        end)

      true ->
        acc
    end
  end

  @doc """
  Rotates `list` cyclically so `target` becomes the first element (CR 103.1).
  """
  @spec rotate_to_first([term()], term()) :: [term()]
  def rotate_to_first(list, target) do
    case Enum.split_while(list, &(&1 != target)) do
      {prefix, [match | rest]} -> [match | rest] ++ prefix
      {_, []} -> list
    end
  end
end
