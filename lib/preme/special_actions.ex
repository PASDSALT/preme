defmodule Preme.SpecialActions do
  @moduledoc """
  Coordinator for CR 116.2 special actions that do not use the stack
  (dispatched from `Preme.Engine`; land plays under CR 116.2a live in
  `Preme.Engine`).

  ## Supported special actions

    * `:turn_face_up` — Turning a controlled face-down permanent on the
      battlefield face up via morph, megamorph, disguise, or — for manifested
      or cloaked creature cards — its printed mana cost (CR 116.2b,
      CR 701.40b–d, CR 701.58b–d, CR 702.37e, CR 702.168d, CR 708.7–708.8,
      CR 708.11, CR 712.12).
    * `:suspend` — Exiling a nonland card with suspend from hand with time
      counters whenever the player could begin to cast it (CR 116.2f,
      CR 702.62a, CR 702.62c, CR 702.61a).
    * `:foretell` — Exiling a card with foretell face down from hand during
      the player's turn (or any turn when permitted by `Preme.RuleEffects`)
      for `{2}` minus foretell cost reductions (CR 116.2h, CR 702.143a–b).
    * `:plot` — Exiling a card with plot face up from hand at sorcery timing
      by paying its plot cost (CR 116.2k, CR 702.170a–b).

  ## Pipeline and invariants

    * **Priority and retention:** Every action requires the acting player to
      hold priority, clears `passed_priority` on commit (CR 117.4), runs events
      through `Preme.EventPipeline`, checks SBAs and queues triggers via
      `Preme.Turn.grant_priority_with_sba/3`, and retains priority for the
      acting player.
    * **Library-top freeze (CR 401.5):** `Preme.Stack.freeze_library_tops/1`
      freezes top-of-library views before prompting or paying costs;
      `frozen_library_tops` is restored from `pre_action_state` on commit,
      rollback, or player departure.
    * **Multi-step payment:** Actions advance sequentially through optional
      `:choose_x` (`X >= 1` for suspend with `{X}` time counters; `X >= 0` for
      morph/megamorph/disguise costs with `{X}`; manifested/cloaked `:mana_cost`
      substitutes `0` for `{X}` per CR 107.3g–h without prompting), `:pay_mana`
      (allowing mana abilities and spending under `spend_context: %{kind:
      :optional_cost, chars: nil}` per CR 106.6), and non-mana turn-face-up
      costs permitted by `Preme.TurnFaceUpCost` (`{:pay_life, amount}` and
      `:pay_cost_objects`).
    * **Revalidation and two-stage flip:** Object eligibility is rechecked
      after mana payment and again immediately before commit. For
      `:turn_face_up`, cost events run in a first `Preme.EventPipeline` pass
      (with an `on_illegal_filtered_discard` rollback hook) and
      `%Preme.Events.TurnedFaceUp{}` runs in a second pass only if the
      permanent is still face down on the battlefield.
    * **Rollback, departure, and determinization:** `:cancel` during any prompt
      rolls back via `Preme.Stack.Cancellation.special/5` (CR 734.1).
      `cancellable_continuation?/2`, `handle_player_departed/5`,
      `rebuild_announcement/4`, and `determinize_prompt/3` integrate with
      `Preme.Prompt`, `Preme.Prompt.Announcement`, and `Preme.Determinize`.
  """

  alias Preme.Characteristics
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentConstraints
  alias Preme.PaymentPlanner
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.Stack
  alias Preme.Stack.Cancellation
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CostEvents
  alias Preme.Stack.CostFeasibility
  alias Preme.Stack.ObjectCostPrompt
  alias Preme.Turn
  require Preme.TurnFaceUpCost, as: TurnFaceUpCost
  alias Preme.Zones

  @typedoc """
  Kind of CR 116.2 special action dispatched through `perform/5`:

    * `:turn_face_up` — turn a face-down permanent face up via morph,
      megamorph, disguise, or its printed mana cost (manifest/cloak)
    * `:suspend` — exile a card with suspend from hand with time counters
    * `:foretell` — exile a card with foretell face down from hand
    * `:plot` — exile a card with plot face up from hand at sorcery timing
  """
  @type action_kind :: :turn_face_up | :suspend | :foretell | :plot

  @doc """
  Performs a CR 116.2 special action for `player_id` on `object_id`.

  Validates that `player_id` holds priority and that the object, timing,
  ability, and `opts` are legal for `action`, then either commits immediately
  or pauses with an interactive payment prompt (`:choose_x`, `:pay_mana`, or
  `:pay_cost_objects`).

  ## Options (`opts` map)

    * `:x` — value for `{X}` when suspending a card with `{X}` time counters
      (integer `>= 1`, CR 107.3c) or turning a permanent face up with a morph,
      megamorph, or disguise cost containing `{X}` (integer `>= 0`, CR 107.3d).
      Omit to receive a `:choose_x` prompt; supplying `:x` on an action without
      a choosable `X` returns `{:error, :unexpected_x}`.
    * `:using` (`:turn_face_up` only) — explicit method atom (`:mana_cost`,
      `:morph`, `:megamorph`, or `:disguise`). Optional when exactly one method
      is available; required when multiple methods apply (otherwise returns
      `{:error, :ambiguous_turn_face_up_method}`).

  ## Return values

    * `{:ok, state, events}` — action committed without further input.
    * `{:awaiting_input, player_id, prompt, state, events}` — paused for a
      payment prompt or a replacement/trigger choice during commit.
    * `{:error, reason}` — rejected before mutating state (for example,
      `:not_priority_player`, `{:unknown_special_action, action}`,
      `:card_not_in_hand`, `:foretell_own_turn_only`,
      `:sorcery_timing_required`, `:cannot_suspend_land`, `:invalid_suspend_x`,
      `:invalid_x`, `:unexpected_x`, `:not_face_down_permanent`,
      `:not_controller`, `:no_turn_face_up_ability`,
      `:ambiguous_turn_face_up_method`,
      `{:invalid_turn_face_up_method, value}`,
      `{:turn_face_up_method_unavailable, method}`, `:unpayable_cost`, or
      split-second / legendary-spell restrictions from `Preme.Stack`).
  """
  @spec perform(GameState.t(), Player.id(), GameObject.object_id(), action_kind(), map()) ::
          Preme.Engine.result()
  def perform(%GameState{priority_player_id: pid}, player_id, _oid, _action, _opts)
      when pid != player_id do
    {:error, :not_priority_player}
  end

  def perform(%GameState{} = state, player_id, object_id, :foretell, opts) when is_map(opts) do
    do_foretell(state, player_id, object_id, opts)
  end

  def perform(%GameState{} = state, player_id, object_id, :plot, opts) when is_map(opts) do
    do_plot(state, player_id, object_id, opts)
  end

  def perform(%GameState{} = state, player_id, object_id, :suspend, opts) when is_map(opts) do
    do_suspend(state, player_id, object_id, opts)
  end

  def perform(%GameState{} = state, player_id, object_id, :turn_face_up, opts)
      when is_map(opts) do
    do_turn_face_up(state, player_id, object_id, opts)
  end

  def perform(_state, _player_id, _object_id, action, _opts) do
    {:error, {:unknown_special_action, action}}
  end

  # `Preme.Prompt` callback (CR 734.1): all three payment prompts are
  # cancellable whenever a saved `pre_action_state` rollback checkpoint exists.
  @doc false
  @spec cancellable_continuation?(atom(), map()) :: boolean()
  def cancellable_continuation?(fun, %{pre_action_state: %GameState{}})
      when fun in [:handle_choose_x, :handle_pay_mana, :handle_pay_cost_objects],
      do: true

  def cancellable_continuation?(_fun, _ctx), do: false

  # `Preme.Prompt` callback (CR 800.4a): invoked when the player performing a
  # special action leaves the game mid-prompt; restores `frozen_library_tops`
  # from `pre_action_state` and falls back to normal priority recovery.
  @doc false
  @spec handle_player_departed(GameState.t(), Prompt.t(), atom(), map(), [Events.event()]) ::
          {:fallback, GameState.t(), [Events.event()]}
  def handle_player_departed(state, _prompt, _fun, %{pre_action_state: before}, events) do
    {:fallback, %{state | frozen_library_tops: before.frozen_library_tops}, events}
  end

  @doc """
  Enumerates candidate `{:special_action, object_id, action_kind, opts}` tuples
  for `player_id` from a pre-evaluated `Preme.Layers.snapshot/0`.

  Scans `{:hand, player_id}` for `:foretell`, `:plot`, and `:suspend` abilities
  satisfying timing and type/legendary checks, and scans `:battlefield` for
  controlled face-down permanents with available turn-face-up methods (emitting
  one tuple per method with `%{using: method}`).

  Called by `Preme.LegalActions` before probing cost payment and completability;
  split-second suppression for `:suspend` (CR 702.61a) is enforced when
  `perform/5` executes.
  """
  @spec candidate_special_actions(GameState.t(), Player.id(), Layers.snapshot()) :: [
          {:special_action, GameObject.object_id(), action_kind(), map()}
        ]
  def candidate_special_actions(%GameState{} = state, player_id, %{chars: chars_map, rules: rules}) do
    sorcery_ok? = Turn.sorcery_timing_check(state, player_id) == :ok

    foretell_ok? =
      state.active_player_id == player_id or RuleEffects.can_foretell_any_turn?(rules, player_id)

    hand_actions =
      state
      |> Zones.ids({:hand, player_id})
      |> Enum.flat_map(
        &hand_special_actions_for_oid(
          state,
          player_id,
          &1,
          chars_map,
          rules,
          sorcery_ok?,
          foretell_ok?
        )
      )

    bf_actions =
      state
      |> Zones.ids(:battlefield)
      |> Enum.flat_map(&bf_special_actions_for_oid(state, player_id, &1, chars_map))

    hand_actions ++ bf_actions
  end

  defp hand_special_actions_for_oid(
         state,
         player_id,
         oid,
         chars_map,
         rules,
         sorcery_ok?,
         foretell_ok?
       ) do
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)

    foretell =
      if foretell_ok? and find_ability(chars, :foretell) != nil,
        do: [{:special_action, oid, :foretell, %{}}],
        else: []

    plot =
      if sorcery_ok? and find_ability(chars, :plot) != nil,
        do: [{:special_action, oid, :plot, %{}}],
        else: []

    suspend =
      if can_candidate_suspend?(state, player_id, obj, chars, chars_map, rules, sorcery_ok?),
        do: [{:special_action, oid, :suspend, %{}}],
        else: []

    foretell ++ plot ++ suspend
  end

  defp can_candidate_suspend?(state, player_id, obj, chars, chars_map, rules, sorcery_ok?) do
    find_ability(chars, :suspend) != nil and :land not in chars.types and
      Stack.ensure_legendary_spell_restriction(state, player_id, chars, chars_map) == :ok and
      suspend_timing_ok?(state, player_id, obj, chars, chars_map, rules, sorcery_ok?)
  end

  defp bf_special_actions_for_oid(state, player_id, oid, chars_map) do
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)

    if obj.face_down? and chars.controller_id == player_id do
      {methods, _hyp} = available_turn_face_up_methods(state, oid, obj)
      turn_face_up_actions_for_methods(oid, methods)
    else
      []
    end
  end

  defp turn_face_up_actions_for_methods(oid, methods) do
    Enum.map(methods, fn %{method: m} -> {:special_action, oid, :turn_face_up, %{using: m}} end)
  end

  # --- Foretell (CR 116.2h, CR 702.143a–b) ---

  defp do_foretell(state, player_id, object_id, opts) do
    snapshot = Layers.evaluate_snapshot(state)

    with :ok <- ensure_no_unexpected_x(opts),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         :ok <- ensure_in_player_hand(obj, player_id),
         chars = Map.fetch!(snapshot.chars, object_id),
         {:ok, ab} <- fetch_ability(chars, :foretell, :no_foretell_ability),
         :ok <- ensure_foretell_timing(state, snapshot.rules, player_id) do
      pay_cost =
        RuleEffects.apply_foretell_cost_reductions(snapshot.rules, player_id, %{generic: 2})

      action_ctx = %{
        kind: :foretell,
        pre_action_state: state,
        player_id: player_id,
        object_id: object_id,
        entity_id: obj.entity_id,
        card_name: chars.name,
        mana_cost: pay_cost,
        non_mana_costs: [],
        foretold_cost: ab.cost,
        selected_cost_events: [],
        selected_cost_oids: MapSet.new(),
        mana_payment: nil,
        locked_abilities: MapSet.new(),
        mana_abilities_activated: [],
        non_reversible?: false
      }

      begin_payment_or_commit(state, action_ctx)
    end
  end

  defp ensure_foretell_timing(state, rules, player_id) do
    if state.active_player_id == player_id or RuleEffects.can_foretell_any_turn?(rules, player_id) do
      :ok
    else
      {:error, :foretell_own_turn_only}
    end
  end

  # --- Plot (CR 116.2k, CR 702.170a–b) ---

  defp do_plot(state, player_id, object_id, opts) do
    snapshot = Layers.evaluate_snapshot(state)

    with :ok <- ensure_no_unexpected_x(opts),
         :ok <- Turn.sorcery_timing_check(state, player_id),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         :ok <- ensure_in_player_hand(obj, player_id),
         chars = Map.fetch!(snapshot.chars, object_id),
         {:ok, ab} <- fetch_ability(chars, :plot, :no_plot_ability) do
      action_ctx = %{
        kind: :plot,
        pre_action_state: state,
        player_id: player_id,
        object_id: object_id,
        entity_id: obj.entity_id,
        card_name: chars.name,
        mana_cost: ab.cost,
        non_mana_costs: [],
        selected_cost_events: [],
        selected_cost_oids: MapSet.new(),
        mana_payment: nil,
        locked_abilities: MapSet.new(),
        mana_abilities_activated: [],
        non_reversible?: false
      }

      begin_payment_or_commit(state, action_ctx)
    end
  end

  # --- Suspend (CR 116.2f, CR 702.62a, CR 702.62c) ---

  # CR 702.62a permits suspending a card only when the player could begin to cast
  # it from hand, so split second (CR 702.61a) and legendary instant/sorcery
  # restrictions (CR 205.4e) apply here even though they do not block foretell,
  # plot, or turning a permanent face up.
  defp do_suspend(state, player_id, object_id, opts) do
    snapshot = Layers.evaluate_snapshot(state)

    with :ok <- Stack.ensure_no_split_second(state, snapshot.chars),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         :ok <- ensure_in_player_hand(obj, player_id),
         chars = Map.fetch!(snapshot.chars, object_id),
         {:ok, ab} <- fetch_ability(chars, :suspend, :no_suspend_ability),
         :ok <- ensure_not_land(chars),
         :ok <- Stack.ensure_legendary_spell_restriction(state, player_id, chars, snapshot.chars),
         :ok <-
           ensure_suspend_timing(state, player_id, obj, chars, snapshot.chars, snapshot.rules) do
      start_suspend_x_or_pay(state, player_id, obj, chars, ab, opts)
    end
  end

  defp ensure_not_land(%Characteristics{types: types}) do
    if :land in types, do: {:error, :cannot_suspend_land}, else: :ok
  end

  defp ensure_suspend_timing(state, player_id, obj, chars, chars_map, rules) do
    sorcery_ok? = Turn.sorcery_timing_check(state, player_id) == :ok

    if suspend_timing_ok?(state, player_id, obj, chars, chars_map, rules, sorcery_ok?) do
      :ok
    else
      {:error, :sorcery_timing_required}
    end
  end

  # CR 702.62a / CR 601.3b: Any timing permission that allows beginning to cast
  # the card at instant speed (including optional flash surcharges or delayed
  # flash-sacrifice abilities, whose cast-only penalties do not apply when
  # suspending) satisfies suspend timing.
  defp suspend_timing_ok?(state, player_id, obj, chars, chars_map, rules, sorcery_ok?) do
    :instant in chars.types or MapSet.member?(chars.keywords, :flash) or sorcery_ok? or
      Characteristics.self_conditional_flash_met?(
        state,
        player_id,
        obj,
        chars.abilities,
        %{chars: chars_map}
      ) or
      RuleEffects.matching_conditional_flash_sources(rules, state, player_id, obj, chars) != [] or
      Enum.any?(chars.abilities, &(&1.kind == :conditional_flash_sacrifice)) or
      Enum.any?(chars.abilities, &(&1.kind == :conditional_flash_cost))
  end

  # CR 107.3c / CR 702.62a: Suspend with {X} time counters requires X >= 1.
  # When `:x` is omitted, freeze library tops (CR 401.5) before prompting while
  # keeping the pre-freeze state in `pre_action_state` for rollback/restoration.
  defp start_suspend_x_or_pay(
         state,
         player_id,
         obj,
         chars,
         %{count: :x_nonzero, cost: raw_cost},
         opts
       ) do
    case Map.fetch(opts, :x) do
      {:ok, x_val} when is_integer(x_val) and x_val >= 1 ->
        pay_suspend_with_count(
          state,
          player_id,
          obj,
          chars,
          x_val,
          ManaCost.substitute_x(raw_cost, x_val)
        )

      {:ok, _invalid} ->
        {:error, :invalid_suspend_x}

      :error ->
        frozen_state = Stack.freeze_library_tops(state)
        player = Map.fetch!(frozen_state.players, player_id)
        {prompt_id, state_alloc} = GameState.allocate_prompt_id(frozen_state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: player_id,
          kind: :choose_x,
          message: "#{player.name}: Choose a value for X (at least 1) to suspend #{chars.name}.",
          allow_mana_abilities?: false,
          options: %{
            source_kind: :special_action,
            object_id: obj.object_id,
            source_entity_id: obj.entity_id,
            card_name: chars.name,
            min: 1
          },
          continuation:
            {__MODULE__, :handle_choose_x,
             %{
               kind: :suspend,
               pre_action_state: state,
               player_id: player_id,
               object_id: obj.object_id,
               entity_id: obj.entity_id,
               card_name: chars.name,
               raw_cost: raw_cost
             }}
        }

        {:awaiting_input, player_id, prompt,
         %{state_alloc | priority_player_id: nil, pending_prompt: prompt}, []}
    end
  end

  defp start_suspend_x_or_pay(state, player_id, obj, chars, %{count: n, cost: raw_cost}, opts)
       when is_integer(n) and n > 0 do
    if is_nil(Map.get(opts, :x)) do
      pay_suspend_with_count(state, player_id, obj, chars, n, raw_cost)
    else
      {:error, :unexpected_x}
    end
  end

  defp pay_suspend_with_count(state, player_id, obj, chars, time_count, mana_cost) do
    action_ctx = %{
      kind: :suspend,
      pre_action_state: state,
      player_id: player_id,
      object_id: obj.object_id,
      entity_id: obj.entity_id,
      card_name: chars.name,
      mana_cost: mana_cost,
      non_mana_costs: [],
      time_count: time_count,
      selected_cost_events: [],
      selected_cost_oids: MapSet.new(),
      mana_payment: nil,
      locked_abilities: MapSet.new(),
      mana_abilities_activated: [],
      non_reversible?: false
    }

    begin_payment_or_commit(state, action_ctx)
  end

  # Serialized `:choose_x` prompt continuation for `:suspend` (`X >= 1`),
  # `:turn_face_up` (`X >= 0`), and CR 734.1 `:cancel` rollback.
  @doc false
  def handle_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pre_action_state: pre_state, entity_id: eid} = ctx
      ) do
    Cancellation.special(state, pre_state, player_id, eid, ctx)
  end

  def handle_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        x_val,
        %{
          kind: :suspend,
          pre_action_state: pre_state,
          object_id: oid,
          entity_id: eid,
          card_name: card_name,
          raw_cost: raw_cost
        }
      )
      when is_integer(x_val) and x_val >= 1 do
    action_ctx = %{
      kind: :suspend,
      pre_action_state: pre_state,
      player_id: player_id,
      object_id: oid,
      entity_id: eid,
      card_name: card_name,
      mana_cost: ManaCost.substitute_x(raw_cost, x_val),
      non_mana_costs: [],
      time_count: x_val,
      selected_cost_events: [],
      selected_cost_oids: MapSet.new(),
      mana_payment: nil,
      locked_abilities: MapSet.new(),
      mana_abilities_activated: [],
      non_reversible?: false
    }

    begin_payment_or_commit(%{state | pending_prompt: nil}, action_ctx)
  end

  def handle_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        x_val,
        %{
          kind: :turn_face_up,
          pre_action_state: pre_state,
          object_id: oid,
          entity_id: eid,
          card_name: card_name,
          method: method,
          raw_cost: raw_cost,
          non_mana_costs: non_mana
        }
      )
      when is_integer(x_val) and x_val >= 0 do
    action_ctx =
      build_turn_face_up_ctx(%{
        pre_state: pre_state,
        player_id: player_id,
        oid: oid,
        eid: eid,
        card_name: card_name,
        method: method,
        mana_cost: ManaCost.substitute_x(raw_cost, x_val),
        non_mana: non_mana,
        x_value: x_val
      })

    begin_payment_or_commit(%{state | pending_prompt: nil}, action_ctx)
  end

  def handle_choose_x(_state, _prompt, _answer, %{kind: :turn_face_up}),
    do: {:error, :invalid_x}

  def handle_choose_x(_state, _prompt, _answer, _ctx), do: {:error, :invalid_suspend_x}

  # --- Turning a permanent face up (CR 116.2b, CR 702.37e, CR 702.168d, CR 708.7–708.8, CR 708.11) ---

  defp do_turn_face_up(state, player_id, object_id, opts) do
    snapshot = Layers.evaluate_snapshot(state)

    with {:ok, using} <- validate_turn_face_up_using(Map.get(opts, :using)),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         :ok <- ensure_face_down_on_battlefield(obj),
         chars = Map.fetch!(snapshot.chars, object_id),
         :ok <- ensure_controlled_by(chars, player_id),
         {:ok, method, raw_cost_elems, hyp_chars} <-
           select_turn_face_up_method(state, object_id, obj, using) do
      {mana_cost, non_mana} = split_turn_face_up_costs(raw_cost_elems, method, snapshot.rules)

      req = %{
        obj: obj,
        hyp_chars: hyp_chars,
        method: method,
        mana_cost: mana_cost,
        non_mana: non_mana,
        opts: opts
      }

      start_turn_face_up_x_or_pay(state, player_id, req)
    end
  end

  defp start_turn_face_up_x_or_pay(state, player_id, req) do
    # CR 107.3g–h: Paying a manifested/cloaked permanent's printed mana cost
    # treats {X} as 0 (already substituted in `mana_cost_turn_face_up_method/1`
    # and never prompts `:choose_x`); morph, megamorph, and disguise allow
    # choosing X >= 0 (CR 107.3d).
    if req.method != :mana_cost and ManaCost.has_x?(req.mana_cost) do
      start_turn_face_up_with_x(state, player_id, req)
    else
      start_turn_face_up_without_x(state, player_id, req)
    end
  end

  defp start_turn_face_up_without_x(state, player_id, req) do
    with :ok <- ensure_no_unexpected_x(req.opts) do
      action_ctx =
        build_turn_face_up_ctx(%{
          pre_state: state,
          player_id: player_id,
          oid: req.obj.object_id,
          eid: req.obj.entity_id,
          card_name: req.hyp_chars.name,
          method: req.method,
          mana_cost: req.mana_cost,
          non_mana: req.non_mana,
          x_value: nil
        })

      begin_payment_or_commit(state, action_ctx)
    end
  end

  defp start_turn_face_up_with_x(state, player_id, req) do
    case Map.fetch(req.opts, :x) do
      {:ok, x_val} when is_integer(x_val) and x_val >= 0 ->
        action_ctx =
          build_turn_face_up_ctx(%{
            pre_state: state,
            player_id: player_id,
            oid: req.obj.object_id,
            eid: req.obj.entity_id,
            card_name: req.hyp_chars.name,
            method: req.method,
            mana_cost: ManaCost.substitute_x(req.mana_cost, x_val),
            non_mana: req.non_mana,
            x_value: x_val
          })

        begin_payment_or_commit(state, action_ctx)

      {:ok, _invalid} ->
        {:error, :invalid_x}

      :error ->
        prompt_turn_face_up_x(state, player_id, req)
    end
  end

  defp prompt_turn_face_up_x(state, player_id, req) do
    frozen_state = Stack.freeze_library_tops(state)
    player = Map.fetch!(frozen_state.players, player_id)
    {prompt_id, state_alloc} = GameState.allocate_prompt_id(frozen_state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_x,
      message: "#{player.name}: Choose a value for X to turn #{req.hyp_chars.name} face up.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :special_action,
        object_id: req.obj.object_id,
        source_entity_id: req.obj.entity_id,
        card_name: req.hyp_chars.name,
        min: 0
      },
      continuation:
        {__MODULE__, :handle_choose_x,
         %{
           kind: :turn_face_up,
           pre_action_state: state,
           player_id: player_id,
           object_id: req.obj.object_id,
           entity_id: req.obj.entity_id,
           card_name: req.hyp_chars.name,
           method: req.method,
           raw_cost: req.mana_cost,
           non_mana_costs: req.non_mana
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state_alloc | priority_player_id: nil, pending_prompt: prompt}, []}
  end

  defp build_turn_face_up_ctx(spec) do
    %{
      kind: :turn_face_up,
      pre_action_state: spec.pre_state,
      player_id: spec.player_id,
      object_id: spec.oid,
      entity_id: spec.eid,
      card_name: spec.card_name,
      method: spec.method,
      x_value: spec.x_value,
      mana_cost: spec.mana_cost,
      non_mana_costs: spec.non_mana,
      selected_cost_events: [],
      selected_cost_oids: MapSet.new(),
      mana_payment: nil,
      locked_abilities: MapSet.new(),
      mana_abilities_activated: [],
      non_reversible?: false
    }
  end

  defp ensure_no_unexpected_x(opts) do
    if is_nil(Map.get(opts, :x)), do: :ok, else: {:error, :unexpected_x}
  end

  defp ensure_face_down_on_battlefield(%GameObject{zone: :battlefield, face_down?: true}), do: :ok
  defp ensure_face_down_on_battlefield(_obj), do: {:error, :not_face_down_permanent}

  defp ensure_controlled_by(%Characteristics{controller_id: ctrl}, player_id)
       when ctrl == player_id,
       do: :ok

  defp ensure_controlled_by(_chars, _player_id), do: {:error, :not_controller}

  defp validate_turn_face_up_using(nil), do: {:ok, nil}

  defp validate_turn_face_up_using(using)
       when using in [:mana_cost, :morph, :megamorph, :disguise],
       do: {:ok, using}

  defp validate_turn_face_up_using(other), do: {:error, {:invalid_turn_face_up_method, other}}

  defp select_turn_face_up_method(state, oid, obj, using) do
    {methods, hyp_chars} = available_turn_face_up_methods(state, oid, obj)

    case {using, methods} do
      {nil, []} ->
        {:error, :no_turn_face_up_ability}

      {nil, [%{method: m, raw_cost: cost}]} ->
        {:ok, m, cost, hyp_chars}

      {nil, [_first, _second | _]} ->
        {:error, :ambiguous_turn_face_up_method}

      {req_method, list} ->
        case Enum.find(list, &(&1.method == req_method)) do
          %{method: m, raw_cost: cost} -> {:ok, m, cost, hyp_chars}
          nil -> {:error, {:turn_face_up_method_unavailable, req_method}}
        end
    end
  end

  # CR 701.40b–d / CR 701.58b–d / CR 702.37e / CR 702.168d / CR 712.12:
  # - `:mana_cost` inspects the underlying card's printed front face (ignoring
  #   Layer 4 type changes and Layer 6 ability removal, substituting 0 for {X}
  #   per CR 107.3g–h).
  # - `:morph`, `:megamorph`, and `:disguise` evaluate the permanent
  #   hypothetically face up under live continuous effects, so ability-removing
  #   effects block them while copy effects can grant them.
  defp available_turn_face_up_methods(state, oid, obj) do
    hyp_obj = %{obj | face_down?: false, meta: %{obj.meta | face_down_kind: nil}}
    hyp_state = %{state | objects: Map.put(state.objects, oid, hyp_obj)}
    hyp_snap = Layers.evaluate_snapshot(hyp_state)
    hyp_chars = Map.fetch!(hyp_snap.chars, oid)

    methods =
      mana_cost_turn_face_up_method(obj) ++
        morph_turn_face_up_method(hyp_chars) ++
        disguise_turn_face_up_method(hyp_chars)

    {methods, hyp_chars}
  end

  defp mana_cost_turn_face_up_method(%GameObject{
         meta: %{face_down_kind: kind},
         base: %Preme.CardDefinition{} = base
       })
       when kind in [:manifest, :cloak] do
    case Preme.CardDefinition.face_at(base, 1) do
      {:ok, %{mana_cost: mc, types: types}} when not is_nil(mc) ->
        if :creature in types do
          [%{method: :mana_cost, raw_cost: [{:mana, ManaCost.substitute_x(mc, 0)}]}]
        else
          []
        end

      _ ->
        []
    end
  end

  defp mana_cost_turn_face_up_method(_obj), do: []

  defp morph_turn_face_up_method(hyp_chars) do
    case find_ability(hyp_chars, :morph) do
      nil ->
        []

      morph ->
        m = if Map.get(morph, :megamorph?, false), do: :megamorph, else: :morph
        [%{method: m, raw_cost: normalize_cost_list(morph.cost)}]
    end
  end

  defp disguise_turn_face_up_method(hyp_chars) do
    case find_ability(hyp_chars, :disguise) do
      nil -> []
      disguise -> [%{method: :disguise, raw_cost: normalize_cost_list(disguise.cost)}]
    end
  end

  defp normalize_cost_list(costs) when is_list(costs), do: costs
  defp normalize_cost_list(mc) when is_map(mc), do: [{:mana, mc}]
  defp normalize_cost_list(_), do: []

  defp split_turn_face_up_costs(cost_elems, method, rules) do
    {base_mana, non_mana} =
      Enum.reduce(cost_elems, {%{}, []}, fn
        {:mana, mc}, {mana_acc, nm_acc} ->
          {ManaCost.merge(mana_acc, mc), nm_acc}

        other, {mana_acc, nm_acc} ->
          {mana_acc, nm_acc ++ [other]}
      end)

    # CR 702.37b / CR 702.37e: Morph cost increases from other permanents apply
    # to `:morph` and `:megamorph` costs (including non-mana morph costs), never
    # to `:disguise` or `:mana_cost`.
    final_mana =
      if method in [:morph, :megamorph] do
        RuleEffects.apply_morph_cost_increases(rules, base_mana)
      else
        base_mana
      end

    {final_mana, non_mana}
  end

  # --- Shared payment and cost-object pipeline ---

  # CR 401.5 / CR 116.2b / CR 601.2f–h: Freeze top-of-library views before
  # prompting or paying costs. When there is no mana cost, check non-mana
  # feasibility immediately; otherwise `handle_pay_mana/4` checks live resources
  # after the player finishes activating mana abilities.
  defp begin_payment_or_commit(state, %{mana_cost: mana_cost} = action_ctx) do
    state = Stack.freeze_library_tops(state)

    if map_size(mana_cost) == 0 do
      with :ok <-
             check_non_mana_costs(
               state,
               action_ctx.player_id,
               action_ctx,
               action_ctx.non_mana_costs,
               nil
             ) do
        continue_non_mana_costs(
          state,
          action_ctx.player_id,
          action_ctx.non_mana_costs,
          action_ctx
        )
      end
    else
      prompt_pay_mana(state, action_ctx)
    end
  end

  defp prompt_pay_mana(state, %{player_id: player_id, mana_cost: mana_cost} = action_ctx) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state_alloc} = GameState.allocate_prompt_id(state)
    # CR 106.6: Special actions are neither spells nor abilities, so mana
    # restricted to casting spells or activating abilities cannot pay for them.
    spend_ctx = %{kind: :optional_cost, chars: nil}

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :pay_mana,
      message:
        "#{player.name}: Pay mana for #{format_action_kind(action_ctx.kind)} (#{action_ctx.card_name}).",
      allow_mana_abilities?: true,
      options: %{
        source_kind: :special_action,
        object_id: action_ctx.object_id,
        cost: mana_cost,
        pool: ManaPool.non_zero_map(player.mana_pool),
        usable_pool: ManaPool.usable_mana(player.mana_pool, spend_ctx),
        usable_snow_pool: ManaPool.usable_snow_by_type(player.mana_pool, spend_ctx)
      },
      continuation:
        {__MODULE__, :handle_pay_mana,
         %{
           action_ctx: action_ctx,
           pre_action_state: action_ctx.pre_action_state,
           object_id: action_ctx.object_id,
           entity_id: action_ctx.entity_id,
           cost: mana_cost,
           spend_context: spend_ctx,
           locked_abilities: MapSet.new(),
           mana_abilities_activated: [],
           non_reversible?: false
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state_alloc | priority_player_id: nil, pending_prompt: prompt}, []}
  end

  defp format_action_kind(:turn_face_up), do: "turning face up"
  defp format_action_kind(:foretell), do: "foretelling"
  defp format_action_kind(:plot), do: "plotting"
  defp format_action_kind(:suspend), do: "suspending"

  # Serialized `:pay_mana` prompt continuation handling `:cancel` rollback,
  # explicit `%{pay: allocation}` answers (forwarding rollback metadata into
  # `action_ctx` before checking live non-mana costs), and auto-pay policies
  # delegated to `Preme.PaymentPlanner.auto_pay/3`.
  @doc false
  def handle_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pre_action_state: pre_state, entity_id: eid} = ctx
      ) do
    Cancellation.special(state, pre_state, player_id, eid, ctx)
  end

  def handle_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        %{pay: allocation} = answer,
        %{cost: cost, action_ctx: action_ctx} = ctx
      ) do
    player = Map.fetch!(state.players, player_id)
    spend_ctx = Map.get(ctx, :spend_context, %{kind: :optional_cost, chars: nil})
    mana_opts = [any_type?: false, spend_context: spend_ctx]

    with :ok <- ensure_action_object_still_valid(state, player_id, action_ctx),
         {:ok, validated, prefer_units} <-
           ManaPool.validate_payment_with_units(player.mana_pool, cost, allocation, mana_opts),
         {:ok, prefer_tags} <- ManaPool.answer_tags(answer) do
      updated_ctx = %{
        action_ctx
        | mana_payment: {validated, prefer_tags, prefer_units},
          mana_abilities_activated: Map.get(ctx, :mana_abilities_activated, []),
          non_reversible?: Map.get(ctx, :non_reversible?, false)
      }

      with :ok <-
             check_non_mana_costs(state, player_id, updated_ctx, updated_ctx.non_mana_costs, nil) do
        continue_non_mana_costs(
          %{state | pending_prompt: nil},
          player_id,
          updated_ctx.non_mana_costs,
          updated_ctx
        )
      end
    end
  end

  def handle_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cost: _cost}
      ) do
    case Preme.Stack.PaymentAnswer.auto_policy(answer) do
      {:ok, policy} -> PaymentPlanner.auto_pay(state, player_id, sources: policy)
      :error -> {:error, :invalid_mana_payment_response}
    end
  end

  def handle_pay_mana(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_mana_payment_response}
  end

  # `Preme.Prompt.Announcement` callback (CR 800.4a): revalidates the target
  # object and rebuilds an in-progress special-action prompt after another
  # player leaves the game.
  @doc false
  def rebuild_announcement(state, prompt, :handle_choose_x, action) do
    with :ok <- ensure_action_object_still_valid(state, prompt.player_id, action) do
      {:awaiting_input, prompt.player_id, prompt, state, []}
    end
  end

  def rebuild_announcement(state, prompt, :handle_pay_mana, %{action_ctx: action}) do
    with :ok <- ensure_action_object_still_valid(state, prompt.player_id, action) do
      Prompt.PaymentResume.refresh(state, prompt, [])
    end
  end

  def rebuild_announcement(state, prompt, :handle_pay_cost_objects, %{
        action_ctx: action,
        remaining_non_mana: rest
      }) do
    # `rest` is the exact suffix after the currently-prompted non-mana element,
    # so taking the last `length(rest) + 1` elements restarts at that element.
    costs = Enum.take(action.non_mana_costs, -(length(rest) + 1))
    pid = prompt.player_id

    with :ok <- ensure_action_object_still_valid(state, pid, action),
         :ok <- check_non_mana_costs(state, pid, action, costs, nil) do
      continue_non_mana_costs(state, pid, costs, action)
    end
  end

  def rebuild_announcement(state, prompt, _, _),
    do: {:awaiting_input, prompt.player_id, prompt, state, []}

  defp continue_non_mana_costs(state, player_id, [], action_ctx) do
    commit_special_action(state, player_id, action_ctx)
  end

  defp continue_non_mana_costs(state, player_id, [{:pay_life, amount} | rest], action_ctx)
       when is_integer(amount) and amount > 0 do
    with {:ok, updated} <- CostEvents.reserve_life(state, player_id, action_ctx, amount) do
      continue_non_mana_costs(state, player_id, rest, updated)
    end
  end

  defp continue_non_mana_costs(state, player_id, [{cost_kind, pred, count} | rest], action_ctx)
       when (TurnFaceUpCost.hand(cost_kind) or TurnFaceUpCost.leaving(cost_kind)) and
              is_integer(count) and count >= 0 do
    if count == 0 do
      continue_non_mana_costs(state, player_id, rest, action_ctx)
    else
      # Prompt labels and `CostEvents.special_action/5` use `:return`, whereas
      # IR cost tuples and `TurnFaceUpCost.leaving/1` use `:return_to_hand`.
      prompt_cost_kind = if cost_kind == :return_to_hand, do: :return, else: cost_kind

      candidates =
        CostCandidates.special_action(state, player_id, prompt_cost_kind, pred, action_ctx, nil)

      if length(candidates) < count do
        {:error, :unpayable_cost}
      else
        player = Map.fetch!(state.players, player_id)
        {prompt_id, state_alloc} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: player_id,
          kind: :pay_cost_objects,
          message:
            "#{player.name}: Choose #{count} object(s) to #{ObjectCostPrompt.verb(prompt_cost_kind)} for #{action_ctx.card_name}.",
          allow_mana_abilities?: false,
          options: %{
            source_kind: :special_action,
            object_id: action_ctx.object_id,
            source_entity_id: action_ctx.entity_id,
            card_name: action_ctx.card_name,
            cost_kind: prompt_cost_kind,
            filter: pred,
            count: count,
            min: count,
            max: count,
            candidates: candidates
          },
          continuation:
            {__MODULE__, :handle_pay_cost_objects,
             %{
               pre_action_state: action_ctx.pre_action_state,
               entity_id: action_ctx.entity_id,
               action_ctx: action_ctx,
               mana_abilities_activated: action_ctx.mana_abilities_activated,
               non_reversible?: action_ctx.non_reversible?,
               cost_kind: prompt_cost_kind,
               filtered_cost?:
                 prompt_cost_kind == :discard and CostEvents.filtered_discard?(pred),
               count: count,
               candidates: candidates,
               remaining_non_mana: rest
             }}
        }

        {:awaiting_input, player_id, prompt,
         %{state_alloc | priority_player_id: nil, pending_prompt: prompt}, []}
      end
    end
  end

  defp continue_non_mana_costs(_state, _player_id, [other | _], _action_ctx) do
    {:error, {:unsupported_cost_element, other}}
  end

  # Serialized `:pay_cost_objects` prompt continuation validating count,
  # uniqueness, proper-list shape, and candidate membership before reserving
  # the chosen objects/events and checking remaining non-mana costs.
  @doc false
  def handle_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pre_action_state: pre_state, entity_id: eid} = ctx
      ) do
    Cancellation.special(state, pre_state, player_id, eid, ctx)
  end

  def handle_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        oids,
        %{
          action_ctx: action_ctx,
          cost_kind: cost_kind,
          filtered_cost?: filtered?,
          count: count,
          candidates: candidates,
          remaining_non_mana: rest
        }
      )
      when is_list(oids) do
    cand_set = MapSet.new(candidates)

    cond do
      List.improper?(oids) ->
        {:error, :invalid_cost_object}

      length(oids) != count ->
        {:error, :wrong_cost_object_count}

      length(Enum.uniq(oids)) != count ->
        {:error, :duplicate_cost_object}

      not Enum.all?(oids, &MapSet.member?(cand_set, &1)) ->
        {:error, :invalid_cost_object}

      true ->
        new_events = CostEvents.special_action(state, player_id, cost_kind, oids, filtered?)

        updated_ctx = %{
          action_ctx
          | selected_cost_events: action_ctx.selected_cost_events ++ new_events,
            selected_cost_oids:
              CostCandidates.reserve(cost_kind, oids, action_ctx.selected_cost_oids)
        }

        with :ok <- check_non_mana_costs(state, player_id, updated_ctx, rest, nil) do
          continue_non_mana_costs(%{state | pending_prompt: nil}, player_id, rest, updated_ctx)
        end
    end
  end

  def handle_pay_cost_objects(_state, _prompt, _answer, _ctx), do: {:error, :invalid_cost_object}

  # --- Commit and event pipeline continuations ---

  # Revalidate object eligibility immediately before committing (a mana ability
  # activated during `:pay_mana` could have moved, lost control of, or flipped
  # it), clear `passed_priority` (CR 117.4), and order in-place cost events
  # ahead of zone-leaving cost events.
  defp commit_special_action(state, player_id, action_ctx) do
    with :ok <- ensure_action_object_still_valid(state, player_id, action_ctx) do
      state = %{state | pending_prompt: nil, passed_priority: MapSet.new()}

      mana_events =
        case action_ctx.mana_payment do
          nil ->
            []

          {alloc, prefer_tags, prefer_units} ->
            [
              %Events.SpendMana{
                player_id: player_id,
                allocation: alloc,
                prefer_tags: prefer_tags,
                prefer_units: prefer_units,
                spend_context: %{kind: :optional_cost, chars: nil}
              }
            ]
        end

      cost_events = mana_events ++ CostEvents.order(action_ctx.selected_cost_events)
      commit_by_kind(state, player_id, action_ctx, cost_events)
    end
  end

  defp ensure_action_object_still_valid(state, player_id, %{kind: kind, object_id: oid})
       when kind in [:foretell, :plot, :suspend] do
    case Map.get(state.objects, oid) do
      %GameObject{zone: {:hand, ^player_id}} -> :ok
      _ -> {:error, :object_no_longer_valid}
    end
  end

  defp ensure_action_object_still_valid(
         state,
         player_id,
         %{kind: :turn_face_up, object_id: oid, method: method}
       ) do
    with %GameObject{zone: :battlefield, face_down?: true} = obj <- Map.get(state.objects, oid),
         chars = Layers.evaluate_object(state, oid),
         :ok <- ensure_controlled_by(chars, player_id),
         {methods, _hyp} <- available_turn_face_up_methods(state, oid, obj),
         true <- Enum.any?(methods, &(&1.method == method)) do
      :ok
    else
      _ -> {:error, :object_no_longer_valid}
    end
  end

  defp commit_by_kind(state, player_id, %{kind: :foretell} = ctx, cost_events) do
    obj = Map.fetch!(state.objects, ctx.object_id)

    move = %Events.MoveZone{
      object_id: ctx.object_id,
      to: :exile,
      controller_id: obj.owner_id,
      reason: :foretell,
      position: :bottom,
      meta: %{
        face_down?: true,
        face_down_kind: :foretold,
        foretold_turn: state.turn_number,
        foretold_cost: ctx.foretold_cost
      }
    }

    EventPipeline.apply_all_and_continue(
      state,
      cost_events ++ [move],
      {__MODULE__, :after_special_action,
       %{player_id: player_id, prior_frozen_tops: ctx.pre_action_state.frozen_library_tops}}
    )
  end

  defp commit_by_kind(state, player_id, %{kind: :plot} = ctx, cost_events) do
    obj = Map.fetch!(state.objects, ctx.object_id)

    move = %Events.MoveZone{
      object_id: ctx.object_id,
      to: :exile,
      controller_id: obj.owner_id,
      reason: :plot,
      position: :bottom,
      meta: %{face_down?: false, plotted_turn: state.turn_number}
    }

    EventPipeline.apply_all_and_continue(
      state,
      cost_events ++ [move],
      {__MODULE__, :after_special_action,
       %{player_id: player_id, prior_frozen_tops: ctx.pre_action_state.frozen_library_tops}}
    )
  end

  defp commit_by_kind(state, player_id, %{kind: :suspend} = ctx, cost_events) do
    obj = Map.fetch!(state.objects, ctx.object_id)

    move = %Events.MoveZone{
      object_id: ctx.object_id,
      to: :exile,
      controller_id: obj.owner_id,
      reason: :suspend,
      position: :bottom,
      enters_with_counters: %{"time" => ctx.time_count},
      meta: %{face_down?: false}
    }

    EventPipeline.apply_all_and_continue(
      state,
      cost_events ++ [move],
      {__MODULE__, :after_special_action,
       %{player_id: player_id, prior_frozen_tops: ctx.pre_action_state.frozen_library_tops}}
    )
  end

  # Execute `:turn_face_up` cost events before `TurnedFaceUp` so an illegal
  # filtered discard can roll back the action before flipping, and self-leaving
  # costs (e.g., sacrificing or bouncing the permanent) prevent flipping an
  # object no longer face down on the battlefield.
  defp commit_by_kind(state, _player_id, %{kind: :turn_face_up} = ctx, cost_events) do
    if cost_events == [] do
      execute_turn_face_up_batch(state, ctx, [])
    else
      EventPipeline.apply_all_and_continue(
        state,
        cost_events,
        {__MODULE__, :after_turn_face_up_costs, ctx},
        [],
        on_illegal_filtered_discard:
          {__MODULE__, :rollback_illegal_special_discard, %{player_id: ctx.player_id, ctx: ctx}}
      )
    end
  end

  # `Preme.EventPipeline` callback invoked if a replacement effect renders a
  # filtered discard cost illegal during `:turn_face_up` cost execution.
  @doc false
  def rollback_illegal_special_discard(state, %{player_id: player_id, ctx: ctx}) do
    Cancellation.special(state, ctx.pre_action_state, player_id, ctx.entity_id, ctx)
  end

  # `Preme.EventPipeline` continuation advancing from `:turn_face_up` cost
  # payment to the `TurnedFaceUp` event batch.
  @doc false
  def after_turn_face_up_costs(%GameState{} = state, ctx, cost_events) do
    execute_turn_face_up_batch(state, ctx, cost_events)
  end

  # CR 702.37b / CR 708.11: Submit `TurnedFaceUp` through `Preme.EventPipeline`
  # so Stage 1 replacements (megamorph +1/+1 counter, "As this permanent is
  # turned face up" counters, and counter modifiers evaluated against face-up
  # characteristics) apply atomically before Stage 2 flips the permanent and
  # adds counters prior to SBAs. If paying costs already moved or flipped the
  # permanent, unfreeze library tops and return priority with `prior_events`.
  defp execute_turn_face_up_batch(
         state,
         %{object_id: oid, player_id: player_id, method: method} = ctx,
         prior_events
       ) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield, face_down?: true} ->
        turn_ev = %Events.TurnedFaceUp{
          object_id: oid,
          player_id: player_id,
          method: method,
          x_value: Map.get(ctx, :x_value)
        }

        EventPipeline.apply_all_and_continue(
          state,
          [turn_ev],
          {__MODULE__, :after_special_action,
           %{
             player_id: player_id,
             prior_events: prior_events,
             prior_frozen_tops: ctx.pre_action_state.frozen_library_tops
           }}
        )

      _ ->
        unfrozen = %{state | frozen_library_tops: ctx.pre_action_state.frozen_library_tops}
        Turn.grant_priority_with_sba(unfrozen, player_id, prior_events)
    end
  end

  # `Preme.EventPipeline` continuation completing every special action:
  # restores `frozen_library_tops` (CR 401.5), runs SBAs, queues triggers, and
  # returns priority to the acting player.
  @doc false
  def after_special_action(%GameState{} = state, %{player_id: player_id} = ctx, events) do
    prior = Map.get(ctx, :prior_events, [])
    state = %{state | frozen_library_tops: Map.get(ctx, :prior_frozen_tops, %{})}
    Turn.grant_priority_with_sba(state, player_id, prior ++ events)
  end

  # --- Helpers, feasibility, and determinization ---

  defp ensure_in_player_hand(%GameObject{zone: {:hand, pid}}, player_id) when pid == player_id,
    do: :ok

  defp ensure_in_player_hand(_obj, _player_id), do: {:error, :card_not_in_hand}

  defp find_ability(%Characteristics{abilities: abilities}, kind) do
    Enum.find(abilities, &(Map.get(&1, :kind) == kind))
  end

  defp fetch_ability(chars, kind, err_atom) do
    case find_ability(chars, kind) do
      nil -> {:error, err_atom}
      ab -> {:ok, ab}
    end
  end

  @doc """
  Checks whether all remaining non-mana `costs` for a special action are
  jointly payable against `state` and any already-reserved life/objects in
  `action_ctx`.

  Evaluates cumulative `{:pay_life, n}` requirements via
  `Preme.Stack.CostFeasibility` and joint hand/leaving object assignments via
  `Preme.Stack.CostFeasibility.special_objects/5` (reusing `chars_map` when
  provided). Used internally before prompting and by
  `Preme.PaymentPlanner.Resources` to avoid mana plans that leave post-mana
  costs unpayable.

  Returns `:ok`, `{:error, :unpayable_cost}`, or
  `{:error, {:unsupported_cost_element, element}}`.
  """
  def check_non_mana_costs(_state, _player_id, _ctx, [], _chars_map), do: :ok

  def check_non_mana_costs(state, player_id, action_ctx, costs, chars_map) do
    chars_map = chars_map || Characteristics.all(state)

    life_needed =
      Enum.reduce(costs, 0, fn
        {:pay_life, n}, acc when is_integer(n) -> acc + n
        _, acc -> acc
      end)

    available = CostFeasibility.available_life(state, player_id, action_ctx)

    if CostFeasibility.can_pay_life?(available, life_needed),
      do: CostFeasibility.special_objects(state, player_id, action_ctx, costs, chars_map),
      else: {:error, :unpayable_cost}
  end

  # Delegates payment-conflict discovery for post-mana special-action costs to
  # `Preme.PaymentConstraints.special_action_conflicts/4`.
  @doc false
  @spec conflict_oids(GameState.t(), Player.id(), map(), Layers.snapshot()) :: map()
  defdelegate conflict_oids(state, player_id, ctx, snapshot),
    to: PaymentConstraints,
    as: :special_action_conflicts

  @prompt_handlers [:handle_choose_x, :handle_pay_mana, :handle_pay_cost_objects]

  # `Preme.Determinize` callback: accepts the three known prompt handlers and
  # fails closed for unknown shapes. Candidate and source IDs need no remapping
  # because `Preme.Determinize` only permits sampling on prompts owned by
  # `viewer` (whose own hand and public battlefield objects are never permuted)
  # and remaps saved `%Preme.GameState{}` checkpoints automatically.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
