defmodule Preme.LegalActions do
  @moduledoc """
  Pure query enumerating confirmed and conservatively unresolved legal actions for a
  player in a `%Preme.GameState{}` (CR 104.3a, CR 116.2, CR 305.1, CR 601.2, CR 602.2,
  CR 605.3a, CR 702.61a).

  ## Pipeline

    * Finished games and lost or unknown players return `[]`.
    * While a prompt is pending, the prompt's owner receives
      `{:respond_prompt, prompt.id, prompt.kind}`, any legal mana abilities permitted by
      `prompt.allow_mana_abilities?` (CR 605.3a), and `:concede`; all other live players
      receive `[:concede]`.
    * When no prompt is pending and `player_id` holds priority, returns
      `:pass_priority`, candidate land plays (`Preme.Engine`), special actions
      (`Preme.SpecialActions`), spell casts (`Preme.Stack`), non-mana activated abilities,
      mana abilities, and `:concede`. Split second (CR 702.61a) suppresses spell casts and
      non-mana activated abilities while still allowing special actions and mana abilities.
    * When no prompt is pending and `player_id` does not hold priority, returns
      `[:concede]` (CR 104.3a).

  ## Constructive verification and invariants

    * Candidate discovery is shared directly with `Preme.Engine`, `Preme.SpecialActions`,
      and `Preme.Stack` so action legality stays aligned with execution.
    * Each non-trivial candidate is verified constructively by driving real prompts
      through `Preme.Engine.handle_action/3` and `Preme.PaymentPlanner` (reusing mana-source
      probes lazily from the first candidate that reaches `:pay_mana`, with no synthetic
      prompts).
    * Exploration fails open: if a candidate exceeds the prompt depth limit (`32`), per-action
      answer/search budget (`96`), encounters a dynamic `X` cost, or receives an inconclusive
      payment-planner verdict, the action is retained and recorded in `stats().unsure_actions`.
  """

  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Op
  alias Preme.Layers
  alias Preme.LegalActions.ChoiceBounds
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.Choices
  alias Preme.PaymentPlanner.Helpers
  alias Preme.PaymentPlanner.Result
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Predicate.Facts
  alias Preme.Prompt
  alias Preme.Prompt.ActionFacts
  alias Preme.Prompt.PaymentSpec
  alias Preme.Prompt.StackContext
  alias Preme.SpecialActions
  alias Preme.Stack
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Zones

  @max_drive_depth 32
  @answer_budget 96
  @rejected {:no, :incomplete, :branch}
  @accepted {:yes, :committed}

  @typedoc """
  Exploration statistics returned alongside legal actions by `for_player_with_stats/2`.

    * `:payment_attempts` — number of `:pay_mana` prompts evaluated through
      `Preme.PaymentPlanner.feasibility_with_budget/3`.
    * `:unsure_count` — number of candidate actions retained conservatively after an
      inconclusive search (`{:unknown, reason}`).
    * `:unsure_actions` — those unresolved candidate actions in discovery order.
  """
  @type stats :: %{
          payment_attempts: non_neg_integer(),
          unsure_count: non_neg_integer(),
          unsure_actions: [Engine.legal_action()]
        }

  @doc """
  Lists legal actions for `player_id` in `state`, including conservatively retained
  unresolved announcements.

  Convenience wrapper over `for_player_with_stats/2`.
  """
  @spec for_player(GameState.t(), Player.id()) :: [Engine.legal_action()]
  def for_player(%GameState{} = state, player_id) do
    {actions, _stats} = for_player_with_stats(state, player_id)
    actions
  end

  @doc """
  Computes the legal action list for `player_id` in `state` paired with `stats()`.

  Each candidate that remains inconclusive after trying its alternatives is kept in the
  returned action list, counted once in `:unsure_count`, and recorded in `:unsure_actions`.
  Returns `{[], empty_stats}` when the game is `:finished` or `player_id` has lost or is
  not a player in `state`.
  """
  @spec for_player_with_stats(GameState.t(), Player.id()) :: {[Engine.legal_action()], stats()}
  def for_player_with_stats(%GameState{status: :finished}, _player_id) do
    {[], empty_stats()}
  end

  def for_player_with_stats(%GameState{} = state, player_id) do
    case Map.get(state.players, player_id) do
      %Player{lost?: false} -> compute_for_live_player(state, player_id)
      _ -> {[], empty_stats()}
    end
  end

  defp empty_stats do
    %{payment_attempts: 0, unsure_count: 0, unsure_actions: []}
  end

  defp init_acc do
    %{
      probes: nil,
      unsure_count: 0,
      unsure_actions: [],
      remaining: @answer_budget,
      payment_attempts: 0,
      cancel_target: nil,
      sources: :all_sources,
      handle_opts: []
    }
  end

  defp finalize_stats(acc) do
    %{
      payment_attempts: acc.payment_attempts,
      unsure_count: acc.unsure_count,
      unsure_actions: Enum.reverse(acc.unsure_actions)
    }
  end

  defp compute_for_live_player(
         %GameState{pending_prompt: %Prompt{} = prompt} = state,
         player_id
       ) do
    if prompt.player_id == player_id do
      {mana_actions, acc} =
        if prompt.allow_mana_abilities? do
          snapshot = Layers.evaluate_snapshot(state)
          legal_mana_abilities(state, player_id, {:prompt, prompt}, snapshot, init_acc())
        else
          {[], init_acc()}
        end

      {[{:respond_prompt, prompt.id, prompt.kind}] ++ mana_actions ++ [:concede],
       finalize_stats(acc)}
    else
      {[:concede], empty_stats()}
    end
  end

  defp compute_for_live_player(
         %GameState{status: :in_progress, pending_prompt: nil, priority_player_id: pid} = state,
         player_id
       )
       when pid == player_id do
    snapshot = Layers.evaluate_snapshot(state)
    acc0 = init_acc()
    lands = Engine.candidate_land_plays(state, player_id, snapshot)
    {specials, acc0b} = legal_special_actions(state, player_id, snapshot, acc0)
    {spells, acc1} = legal_spell_casts(state, player_id, snapshot, acc0b)
    {abilities, acc2} = legal_non_mana_abilities(state, player_id, snapshot, acc1)
    {mana, acc3} = legal_mana_abilities(state, player_id, :priority, snapshot, acc2)

    {[:pass_priority] ++ lands ++ specials ++ spells ++ abilities ++ mana ++ [:concede],
     finalize_stats(acc3)}
  end

  defp compute_for_live_player(%GameState{}, _player_id), do: {[:concede], empty_stats()}

  # --- Special action enumeration ---

  # CR 702.61b: Special actions remain legal even while a spell with split second is on
  # the stack, so they are not gated by Stack.split_second_on_stack?/2.
  defp legal_special_actions(state, player_id, snapshot, acc) do
    candidates = SpecialActions.candidate_special_actions(state, player_id, snapshot)
    filter_completable(candidates, state, player_id, nil, acc)
  end

  # --- Spell cast enumeration ---

  defp legal_spell_casts(state, player_id, %{chars: chars_map, rules: rules} = snapshot, acc) do
    if Stack.split_second_on_stack?(state, chars_map) do
      {[], acc}
    else
      candidates =
        candidate_spell_oids(state, player_id, rules)
        |> Enum.flat_map(fn oid ->
          obj = Map.fetch!(state.objects, oid)
          chars = Map.fetch!(chars_map, oid)
          Stack.candidate_cast_actions(state, player_id, obj, chars, snapshot)
        end)

      filter_completable(candidates, state, player_id, nil, acc)
    end
  end

  # Always scan own hand, own graveyard, and exile; only scan opponents' graveyards and
  # library tops when continuous play permissions are active in the snapshot.
  defp candidate_spell_oids(state, player_id, rules) do
    hand = Zones.ids(state, {:hand, player_id})
    own_gy = Zones.ids(state, {:graveyard, player_id})
    exile = Zones.ids(state, :exile)

    extra =
      if rules.play_permissions == [] do
        []
      else
        other_gys =
          state.turn_order
          |> Enum.reject(&(&1 == player_id))
          |> Enum.flat_map(&Zones.ids(state, {:graveyard, &1}))

        lib_tops = Enum.flat_map(state.turn_order, &List.wrap(Zones.top(state, {:library, &1})))
        other_gys ++ lib_tops
      end

    Enum.uniq(hand ++ own_gy ++ exile ++ extra)
  end

  # --- Activated ability enumeration (non-mana and mana) ---

  defp legal_non_mana_abilities(state, player_id, %{chars: chars_map} = snapshot, acc) do
    if Stack.split_second_on_stack?(state, chars_map) do
      {[], acc}
    else
      candidates =
        state
        |> controlled_ability_objects(player_id, chars_map)
        |> Enum.flat_map(&eligible_non_mana_ability_actions(&1, state, player_id, snapshot))

      filter_completable(candidates, state, player_id, nil, acc)
    end
  end

  defp eligible_non_mana_ability_actions({obj, chars}, state, player_id, snapshot) do
    chars.abilities
    |> Enum.filter(fn ab ->
      ab.kind == :activated and
        not Characteristics.mana_ability?(ab) and
        Stack.quick_non_mana_ability_eligible?(state, player_id, obj, chars, ab, snapshot)
    end)
    |> Enum.map(&{:activate_ability, obj.object_id, &1.id})
  end

  defp legal_mana_abilities(state, player_id, mode, %{chars: chars_map} = snapshot, acc) do
    outer_id =
      case mode do
        {:prompt, %Prompt{id: id}} -> id
        :priority -> nil
      end

    entries =
      controlled_ability_objects(state, player_id, chars_map)
      |> Enum.flat_map(fn {obj, chars} ->
        chars.abilities
        |> Enum.filter(fn ab ->
          Characteristics.mana_ability?(ab) and
            Stack.quick_mana_ability_eligible?(state, player_id, obj, chars, ab, mode, snapshot)
        end)
        |> Enum.map(&{obj, &1})
      end)

    Enum.reduce(entries, {[], acc}, fn entry, {kept, a} ->
      eval_mana_ability_entry(entry, state, player_id, outer_id, {kept, a})
    end)
    |> then(fn {kept, a} -> {Enum.reverse(kept), a} end)
  end

  defp eval_mana_ability_entry({obj, ab}, state, player_id, outer_id, {kept, acc}) do
    action = {:activate_mana_ability, obj.object_id, ab.id}

    if trivial_mana_ability_cost?(obj, Map.get(ab, :cost, [])) do
      {[action | kept], acc}
    else
      {ok?, next_a} = completable_action?(state, player_id, action, outer_id, acc)
      if ok?, do: {[action | kept], next_a}, else: {kept, next_a}
    end
  end

  # Battlefield mana abilities whose only costs are tapping and/or sacrificing self have
  # already cleared Stack.quick_mana_ability_eligible?/7 and cannot fail cost payment.
  defp trivial_mana_ability_cost?(%GameObject{zone: :battlefield}, cost) when is_list(cost) do
    Enum.all?(cost, &(&1 in [:tap, {:sacrifice, :self}]))
  end

  defp trivial_mana_ability_cost?(_obj, _cost), do: false

  defp controlled_ability_objects(state, player_id, chars_map) do
    zones_oids =
      Zones.ids(state, :battlefield) ++
        Zones.ids(state, {:hand, player_id}) ++
        Zones.ids(state, {:graveyard, player_id}) ++
        Zones.ids(state, :exile)

    Enum.flat_map(zones_oids, fn oid ->
      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
        {%GameObject{} = obj, %Characteristics{controller_id: ^player_id} = chars} ->
          [{obj, chars}]

        _ ->
          []
      end
    end)
  end

  defp filter_completable(candidates, state, player_id, outer_prompt_id, acc) do
    Enum.reduce(candidates, {[], acc}, fn action, {kept, a} ->
      {ok?, next_a} = completable_action?(state, player_id, action, outer_prompt_id, a)
      if ok?, do: {[action | kept], next_a}, else: {kept, next_a}
    end)
    |> then(fn {kept, a} -> {Enum.reverse(kept), a} end)
  end

  # --- Constructive completability driver ---

  @typedoc """
  Three-way constructive reachability verdict returned by `reachability/3`:

    * `:reachable` — constructively verified a legal path to the target stage.
    * `{:unknown, reason}` — exploration hit a depth/budget limit, dynamic `X`
      cost, or inconclusive payment-planner verdict; preserved rather than
      collapsed into a boolean.
    * `:unreachable` — every explored continuation failed or cancelled.
  """
  @type reachability_result :: :reachable | {:unknown, term()} | :unreachable

  @typedoc """
  Provenance of the sound upper bound in `t:choice_bounds/0`:

    * `:prompt_bound` — closed by an explicit finite integer `prompt.options[:max]`.
    * `:payment_bound` — closed by a sound engine payment/capacity proof showing no
      higher integer can be paid under the requested `:sources` policy.
    * `:unproven` — no sound upper bound could be proven (`upper_bound: nil`);
      higher values above `examined_max` may still be legal.
  """
  @type upper_bound_proof :: :prompt_bound | :payment_bound | :unproven

  @typedoc """
  Failure reasons returned by `choice_bounds/3` when the query cannot run against
  the supplied state, actor, active prompt, or bounds options.
  """
  @type choice_bounds_error ::
          :game_finished
          | {:unknown_player, Player.id()}
          | :player_lost
          | :no_pending_prompt
          | :wrong_prompt_player
          | :prompt_id_mismatch
          | :invalid_prompt_id
          | :unsupported_prompt_kind
          | :invalid_options
          | {:unknown_option, atom()}
          | :invalid_bounds
          | :invalid_source_policy
          | :invalid_budget

  @typedoc """
  Plain-data bounded reachability summary returned by `choice_bounds/3` for an
  active `:choose_x` or `:choose_squad` prompt before payment.

  Contains strictly plain data (no `%Preme.GameState{}`, `%Preme.Prompt{}`,
  continuations, or hidden object identities).

  ## Key distinctions

    * `highest_witnessed` is the highest value constructively verified `:reachable`
      within `examined_min..examined_max` (`nil` when none were witnessed). It is
      **not** an exact maximum unless `exact_max?` is `true`.
    * `exact_max` (`exact_max?: true`) is set only when `highest_witnessed` is
      non-nil, `unexamined_above?` is `false`, and no value above
      `highest_witnessed` has an `{:unknown, reason}` verdict.
    * `proven_unique?` (`unique_value`) is `true` only when `complete?` is `true`
      (`unknown_values == []`, `not unexamined_below?`, and `not unexamined_above?`)
      and `reachable_values` contains exactly one value.
    * `proven_impossible?` is `true` only when `complete?` is `true` and
      `reachable_values == []`, distinguishing an empty partial search
      (`reachable_values == []`, `unexamined_above?: true`, `proven_impossible?: false`)
      from proven impossibility.
    * `upper_bound` (`upper_bound_proof`) is a sound ceiling such that no integer
      greater than `upper_bound` can reach `:commit` under `:sources` (it may exceed
      `exact_max` when colors, spending restrictions, or target predicates exclude
      intermediate values, and may be `-1` when even `0` cannot be paid).
  """
  @type choice_bounds :: %{
          prompt_id: pos_integer(),
          kind: :choose_x | :choose_squad,
          stage: :commit,
          sources: PaymentPlanner.source_policy(),
          prompt_min: non_neg_integer(),
          prompt_max: non_neg_integer() | nil,
          window_min: non_neg_integer(),
          window_max: non_neg_integer() | nil,
          examined_min: non_neg_integer() | nil,
          examined_max: non_neg_integer() | nil,
          verdicts: %{optional(non_neg_integer()) => reachability_result()},
          reachable_values: [non_neg_integer()],
          unreachable_values: [non_neg_integer()],
          unknown_values: [non_neg_integer()],
          unknown_reasons: [term()],
          upper_bound: integer() | nil,
          upper_bound_proof: upper_bound_proof(),
          highest_witnessed: non_neg_integer() | nil,
          exact_max: non_neg_integer() | nil,
          exact_max?: boolean(),
          proven_unique?: boolean(),
          unique_value: non_neg_integer() | nil,
          proven_impossible?: boolean(),
          unexamined_below?: boolean(),
          unexamined_above?: boolean(),
          complete?: boolean(),
          budget_exhausted?: boolean(),
          work_used: non_neg_integer()
        }

  @doc """
  Computes bounded three-valued `:commit` reachability for the active `:choose_x`
  or `:choose_squad` prompt owned by `player_id` in `state` before payment opens.

  Drives real engine transitions (`Preme.Engine.handle_action/4`) and payment
  planning (`Preme.PaymentPlanner`) for each candidate integer in the examined
  window, reusing mana-source probes across candidate values without mutating
  `state` or returning raw game state or private information.

  ## Certified stage and source policy

    * **Stage:** always certifies `:commit` reachability (through targeting,
      hybrid selection, mana payment under `:sources`, and non-mana costs to
      commit or handoff to an enclosing prompt).
    * **`:sources`** (`t:Preme.PaymentPlanner.source_policy/0`, default
      `:all_sources`):
      * `:all_sources` — full rules-legal reachability using floating mana, any
        controlled mana ability, and convoke/improvise/delve helpers.
      * `:auto` — floating mana plus side-effect-free battlefield `[:tap]` mana
        abilities eligible for automatic payment (no painlands, sacrifices, or
        helper payments).
      * `:lands_only` — subset of `:auto` restricted to lands (still includes
        floating mana already in the pool).

  ## Bounds and work options

    * `:min` — inclusive lower bound of the search window (integer `>= prompt_min`;
      defaults to `prompt.options[:min] || 0`). Setting `:min > prompt_min` leaves
      lower values unexamined (`unexamined_below?: true` unless proven impossible).
    * `:max` — inclusive upper bound of the search window (clamped down to
      `prompt.options[:max]` when finite; defaults to `window_min + 12` for
      `:choose_x` and `window_min + 8` for `:choose_squad`).
    * `:prompt_id` — optional active prompt ID assertion (`{:error, :prompt_id_mismatch}`
      on mismatch).
    * `:budget` — positive integer cap on total engine transition and payment-search
      work across the query (default `1024`, with a per-value cap of `96`).
    * `:card_store` / `:valid_card_names` — optional card-name validation options
      forwarded to `Preme.Engine.handle_action/4`.

  ## Range closure soundness

  A range above `examined_max` is closed (`unexamined_above?: false`) **only**
  when an explicit finite prompt bound (`:prompt_bound`) or a sound engine
  payment-capacity proof (`:payment_bound`) rules out every higher integer. A
  failed next value (such as an unreachable `13` when `2` and `14` are legal) or
  a projected mana-source estimate never closes a range. Unsupported continuations,
  dynamic `X` reductions, and unresolved/optional mana sources preserve
  uncertainty (`upper_bound_proof: :unproven`, `unexamined_above?: true`).

  ## Failure reasons

  Returns `{:error, reason}` (`t:choice_bounds_error/0`) when `state` is finished
  (`:game_finished`), `player_id` is unknown (`{:unknown_player, player_id}`) or has lost
  (`:player_lost`), no prompt is pending (`:no_pending_prompt`), another player
  owns the prompt (`:wrong_prompt_player`), `:prompt_id` does not match
  (`:prompt_id_mismatch`) or is malformed (`:invalid_prompt_id`), the prompt is
  not `:choose_x` or `:choose_squad` (`:unsupported_prompt_kind`), or options /
  bounds / source policy / budget are invalid.
  """
  @spec choice_bounds(GameState.t(), Player.id(), keyword()) ::
          {:ok, choice_bounds()} | {:error, choice_bounds_error()}
  def choice_bounds(%GameState{} = state, player_id, opts \\ []) do
    ChoiceBounds.query(state, player_id, opts)
  end

  # Internal bridge used by `Preme.LegalActions.ChoiceBounds` to evaluate a single
  # candidate prompt transition with caller-specified `sources`, shared `probes`,
  # and a bounded work budget.
  @doc false
  def probe_choice_transition(
        result,
        player_id,
        outer_id,
        cancel_target,
        sources,
        probes,
        budget,
        handle_opts \\ []
      ) do
    acc =
      Map.merge(init_acc(), %{
        probes: probes,
        remaining: budget,
        stage: :commit,
        cancel_target: cancel_target,
        sources: sources,
        handle_opts: handle_opts
      })

    {answer, next} = drive_to_commit(result, player_id, outer_id, 0, acc)

    verdict =
      case answer do
        {:yes, _} -> :reachable
        {:unknown, reason} -> {:unknown, reason}
        {:no, _, _} -> :unreachable
      end

    {verdict, next.probes, max(budget - next.remaining, 0)}
  end

  @doc """
  Tests whether an in-progress engine transition `result` for `player_id` can
  reach the requested `stage` (`:payment` or `:commit`), preserving inconclusive
  verdicts.

  Returns `:reachable` when constructively verified, `{:unknown, reason}` when
  bounded exploration or payment planning was inconclusive, or `:unreachable`
  when every continuation fails with an error or a matching CR 734.1
  cancellation.
  """
  @spec reachability(Engine.result(), Player.id(), :payment | :commit) :: reachability_result()
  def reachability(result, player_id, stage) when stage in [:payment, :commit] do
    {outer_id, target} =
      case result do
        {:awaiting_input, _, %Prompt{id: id} = prompt, _, _} ->
          {id - 1, StackContext.action_id(prompt)}

        _ ->
          {nil, nil}
      end

    acc = Map.merge(init_acc(), %{stage: stage, cancel_target: target})

    case drive_to_commit(result, player_id, outer_id, 0, acc) do
      {{:yes, _}, _} -> :reachable
      {{:unknown, reason}, _} -> {:unknown, reason}
      {{:no, _, _}, _} -> :unreachable
    end
  end

  @doc """
  Tests whether an in-progress engine transition `result` for `player_id` can reach the
  requested `stage` (`:payment` or `:commit`).

  Used by `Preme.Stack`, `Preme.Prompt.Announcement`, and `Preme.Playtest.Runner` to filter
  mid-announcement branches. Stops with `true` upon reaching `:pay_mana` when `stage` is
  `:payment`, or drives through payment to commit/handoff when `stage` is `:commit`.

  Fails open on inconclusive exploration (returning `true` for `{:unknown, _}` verdicts)
  and returns `false` only when every continuation fails with an error or a matching
  CR 734.1 cancellation. Use `reachability/3` when callers must distinguish verified
  reachability from `{:unknown, reason}`.
  """
  @spec can_reach?(Engine.result(), Player.id(), :payment | :commit) :: boolean()
  def can_reach?(result, player_id, stage) when stage in [:payment, :commit] do
    reachability(result, player_id, stage) != :unreachable
  end

  defp completable_action?(state, player_id, action, outer_prompt_id, acc) do
    target =
      case action do
        {:activate_mana_ability, oid, ab_id} -> {:mana_ability, oid, ab_id}
        _ -> nil
      end

    {answer, next} =
      state
      |> Engine.handle_action(player_id, action)
      |> drive_to_commit(player_id, outer_prompt_id, 0, %{
        acc
        | remaining: @answer_budget,
          cancel_target: target
      })

    case answer do
      {:yes, _} ->
        {true, next}

      {:no, _, _} ->
        {false, next}

      {:unknown, _} ->
        {true,
         %{
           next
           | unsure_count: next.unsure_count + 1,
             unsure_actions: [action | next.unsure_actions]
         }}
    end
  end

  defp drive_to_commit(_res, _player_id, _outer_id, depth, acc) when depth > @max_drive_depth,
    do: {{:unknown, :depth}, acc}

  defp drive_to_commit({:ok, _state, events}, _player_id, _outer_id, _depth, acc),
    do: {if(Events.cancelled?(events, acc.cancel_target), do: @rejected, else: @accepted), acc}

  defp drive_to_commit({:error, _reason}, _player_id, _outer_id, _depth, acc),
    do: {@rejected, acc}

  # Check CR 734.1 cancellation before prompt handoff: a cancelled nested activation
  # restores an earlier outer prompt (prompt.id <= outer_id) alongside an ActionCancelled
  # event, whereas a completed nested activation restores the outer prompt cleanly.
  defp drive_to_commit({:awaiting_input, owner, prompt, state, events}, pid, outer_id, depth, acc) do
    cond do
      Events.cancelled?(events, acc.cancel_target) -> {@rejected, acc}
      owner != pid or (outer_id != nil and prompt.id <= outer_id) -> {@accepted, acc}
      true -> drive_prompt(state, pid, prompt, outer_id, depth + 1, acc)
    end
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :choose_modes, options: %{source_kind: sk} = opts},
         outer_id,
         depth,
         acc
       )
       when sk in [:spell, :activated_ability] do
    answers =
      enumerate_mode_answers(
        opts.legal_modes,
        opts.min,
        opts.max,
        Map.get(opts, :allow_repeat?, false)
      )

    try_prompt_answers(state, pid, answers, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :choose_cast_plan, options: %{plans: plans}},
         outer_id,
         depth,
         acc
       ) do
    answers = Enum.map(plans, & &1.id)
    try_prompt_answers(state, pid, answers, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :choose_additional_cost, options: %{choices: choices}},
         outer_id,
         depth,
         acc
       ) do
    answers = Enum.map(choices, & &1.index)
    try_prompt_answers(state, pid, answers, outer_id, depth, acc)
  end

  # Squad only adds mana. Zero witnesses castability without expanding
  # an unbounded set of optional payments.
  defp drive_prompt(state, pid, %Prompt{kind: :choose_squad}, outer_id, depth, acc) do
    try_prompt_answers(state, pid, [0], outer_id, depth, acc)
  end

  defp drive_prompt(state, pid, %Prompt{kind: :choose_kicker}, outer_id, depth, acc) do
    try_prompt_answers(state, pid, [false, true], outer_id, depth, acc)
  end

  defp drive_prompt(state, pid, %Prompt{kind: :choose_buyback}, outer_id, depth, acc) do
    try_prompt_answers(state, pid, [false, true], outer_id, depth, acc)
  end

  defp drive_prompt(state, pid, %Prompt{kind: :choose_x} = prompt, outer_id, depth, acc) do
    drive_choose_x(state, pid, prompt, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :choose_hybrid, options: %{alternatives: alts}},
         outer_id,
         depth,
         acc
       ) do
    try_prompt_answers(state, pid, alts, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :choose_targets, options: %{source_kind: sk} = opts} = prompt,
         outer_id,
         depth,
         acc
       )
       when sk in [:spell, :activated_ability] do
    answers = build_target_candidates(state, pid, prompt, opts)
    try_prompt_answers(state, pid, answers, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :divide_among_targets, options: %{targets: targets, total: total}},
         outer_id,
         depth,
         acc
       ) do
    case build_division_answer(targets, total) do
      {:ok, div_map} -> try_prompt_answers(state, pid, [div_map], outer_id, depth, acc)
      :error -> {@rejected, acc}
    end
  end

  defp drive_prompt(_, _, %Prompt{kind: :pay_mana}, _, _, %{stage: :payment} = acc),
    do: {@accepted, acc}

  defp drive_prompt(state, pid, %Prompt{kind: :pay_mana} = prompt, outer_id, depth, acc) do
    drive_pay_mana(state, pid, prompt, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :pay_cost_objects} = prompt,
         outer_id,
         depth,
         acc
       ) do
    answers = Choices.objects(state, prompt)
    try_prompt_answers(state, pid, answers, outer_id, depth, acc)
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :remove_counters} = prompt,
         outer_id,
         depth,
         acc
       ) do
    case Stack.solve_pending_cost_prompt(state, prompt) do
      {:ok, alloc} -> try_prompt_answers(state, pid, [alloc], outer_id, depth, acc)
      :error -> {@rejected, acc}
    end
  end

  defp drive_prompt(
         state,
         pid,
         %Prompt{kind: :choose_mana, options: %{allowed: [first | _]} = opts},
         outer_id,
         depth,
         acc
       ) do
    ans =
      if Map.get(opts, :any_combination?, false) do
        List.duplicate(first, Map.get(opts, :count, Map.get(opts, :amount, 1)))
      else
        first
      end

    try_prompt_answers(state, pid, [ans], outer_id, depth, acc)
  end

  defp drive_prompt(_state, _pid, %Prompt{}, _outer_id, _depth, acc) do
    # Any other prompt kind is post-commit (triggers, ETB replacements, resolution).
    {@accepted, acc}
  end

  # A witness wins. Keep an unknown branch while checking later alternatives.
  # A proof about targets propagates through target and mode prompts only.
  defp try_prompt_answers(state, pid, answers, outer_id, depth, acc) do
    Enum.reduce_while(answers, {@rejected, acc}, fn
      _, {_, %{remaining: 0} = prev} ->
        {:halt, {{:unknown, :budget}, prev}}

      ans, {prior, prev} ->
        result = Engine.handle_action(state, pid, {:respond, ans}, prev.handle_opts)

        {answer, next} =
          drive_to_commit(result, pid, outer_id, depth, %{prev | remaining: prev.remaining - 1})

        combine(prior, answer, next, state.pending_prompt.kind)
    end)
  end

  defp combine(_, {:yes, _} = success, next, _), do: {:halt, {success, next}}

  defp combine(prior, {:no, _, :targets} = no, next, kind)
       when kind in [:choose_targets, :choose_modes, :divide_among_targets],
       do: {:halt, {Result.merge(prior, no), next}}

  defp combine(prior, {:no, _, _}, next, _), do: {:cont, {prior, next}}
  defp combine(prior, answer, next, _), do: {:cont, {Result.merge(prior, answer), next}}

  # --- Mana payment and shortage-scope pruning ---

  defp drive_pay_mana(state, pid, prompt, outer_id, depth, acc) do
    snapshot = Layers.evaluate_snapshot(state)

    continuation = fn result, remaining ->
      {verdict, next} =
        drive_to_commit(result, pid, outer_id, depth, %{acc | remaining: remaining})

      {elem(verdict, 0), next.remaining}
    end

    opts = [
      sources: acc.sources,
      probes: acc.probes,
      snapshot: snapshot,
      mode: :witness,
      search_budget: acc.remaining,
      continue: continuation
    ]

    {result, probes, remaining} = PaymentPlanner.feasibility_with_budget(state, pid, opts)

    next = %{
      acc
      | remaining: remaining,
        probes: probes,
        payment_attempts: acc.payment_attempts + 1
    }

    case result do
      :ok ->
        {@accepted, next}

      {:error, {:unsure, reason}} ->
        {{:unknown, reason}, next}

      {:error, :cannot_pay} ->
        {{:no, :cannot_pay, shortage_scope(state, prompt, snapshot, probes)}, next}

      {:error, _} ->
        {@rejected, next}
    end
  end

  # Only escalate a :cannot_pay verdict to ActionFacts.shortage_scope/2 (which may prune
  # sibling target/mode branches with :targets) when no remaining non-mana costs compete
  # with battlefield-only mana sources, or Helpers.shortage?/4 proves an unconditional
  # upper-bound capacity deficit.
  defp shortage_scope(state, prompt, snapshot, %{entries: entries}) do
    pid = prompt.player_id
    {:ok, spec} = PaymentSpec.from_state(state, pid, snapshot: snapshot)

    if (spec.remaining_costs == [] and
          Enum.all?(entries, fn {_, entry} -> entry.scope == :battlefield end)) or
         Helpers.shortage?(state, pid, spec, entries),
       do: ActionFacts.shortage_scope(prompt, snapshot),
       else: :branch
  end

  defp shortage_scope(_, _, _, _), do: :branch

  # --- X-value boundary enumeration ---

  # CR 601.2b–f: Let the real announcement choose and lock each cost. When X has no prompt
  # upper bound, test the minimum first and then sample boundaries around every threshold
  # where :x-filtered target predicates (mana value), division minimums, cost modifiers,
  # restricted floating mana, or mana-ability production restrictions can change behavior.
  defp drive_choose_x(state, pid, prompt, outer_id, depth, acc) do
    first = Map.get(prompt.options, :min, 0)
    last = prompt.options[:max]

    if is_integer(last) do
      try_prompt_answers(state, pid, first..last//1, outer_id, depth, acc)
    else
      try_unbounded_x(state, pid, prompt, first, outer_id, depth, acc)
    end
  end

  defp try_unbounded_x(state, pid, prompt, first, outer_id, depth, acc) do
    case try_prompt_answers(state, pid, [first], outer_id, depth, acc) do
      {{:yes, _}, _} = success ->
        success

      {prior, next} ->
        {values, incomplete?} = x_boundaries(state, pid, prompt, first)
        {answer, next} = try_prompt_answers(state, pid, values, outer_id, depth, next)

        evidence =
          if incomplete? or ActionFacts.dynamic_x_cost?(prompt),
            do: {:unknown, :dynamic_x_cost},
            else: prior

        {Result.merge(evidence, answer), next}
    end
  end

  defp x_boundaries(state, pid, prompt, first) do
    snapshot = Layers.evaluate_snapshot(state)
    specs = ActionFacts.x_targets(prompt)

    values =
      if Enum.any?(specs, &ActionFacts.x_filter?/1) do
        for {id, chars} <- snapshot.chars,
            Zones.visible_to?(state.objects[id].zone, pid),
            do: chars.mana_value || 0
      else
        []
      end

    division =
      for %TargetSpec{divide: :x} = spec <- specs, do: elem(TargetSpec.count_bounds(spec), 0)

    {thresholds, incomplete?} = cost_thresholds(prompt, snapshot, state, pid)

    boundaries =
      ([first] ++ values ++ division ++ thresholds)
      |> Enum.flat_map(&[&1 - 1, &1, &1 + 1])
      |> Enum.filter(&(&1 > first))
      |> Enum.uniq()
      |> Enum.sort()

    {boundaries, incomplete?}
  end

  defp cost_thresholds(prompt, snapshot, state, pid) do
    case ActionFacts.x_payment(prompt) do
      {:spell, facts, _} ->
        cost = snapshot.chars[facts.spell_id].mana_cost || facts.base_cost || %{}
        base = ManaCost.mana_value(cost, x_value: 0)
        mult = max(Map.get(cost, :X, 1), 1)

        modifiers = Enum.map(snapshot.rules.cost_modifiers, & &1[:filter])
        pool = state.players[pid].mana_pool
        floating = for {{_, restriction}, _} <- ManaPool.restriction_counts(pool), do: restriction

        production =
          for {obj, chars} <- controlled_ability_objects(state, pid, snapshot.chars),
              ab <- chars.abilities,
              Characteristics.mana_ability?(ab),
              Characteristics.functions_in_zone?(ab, Zones.zone_kind(obj.zone)),
              op <- Op.reachable_ops(ab.effect),
              do: op

        thresholds =
          (modifiers ++ floating ++ production)
          |> Enum.flat_map(&extract_filter_mv_thresholds/1)

        {for(n <- thresholds, is_integer(n), do: div(n - base, mult)),
         :unknown in thresholds or not Enum.all?(production, &known_production_op?/1)}

      _ ->
        {[], false}
    end
  end

  defp known_production_op?({op, _, _}),
    do: op in [:add_mana, :add_mana_choice, :deal_damage, :gain_life]

  defp known_production_op?({op, _, _, _}),
    do: op in [:add_mana, :add_mana_choice, :add_mana_tracked, :change_life]

  defp known_production_op?(_), do: false

  defp extract_filter_mv_thresholds({:mana_value_eq, n}) when is_integer(n), do: [n]
  defp extract_filter_mv_thresholds({:mana_value_cmp, _, n}) when is_integer(n), do: [n]

  defp extract_filter_mv_thresholds({op, preds}) when op in [:and, :or] and is_list(preds),
    do: Enum.flat_map(preds, &extract_filter_mv_thresholds/1)

  defp extract_filter_mv_thresholds({:mana_value_eq, _}), do: [:unknown]
  defp extract_filter_mv_thresholds({:mana_value_cmp, _, _}), do: [:unknown]

  defp extract_filter_mv_thresholds({op, _, _, %{only_for: restriction}})
       when op in [:add_mana, :add_mana_choice], do: extract_filter_mv_thresholds(restriction)

  defp extract_filter_mv_thresholds(%{spell: pred}), do: extract_filter_mv_thresholds(pred)
  defp extract_filter_mv_thresholds({:forbid_spell, pred}), do: extract_filter_mv_thresholds(pred)
  defp extract_filter_mv_thresholds({:not, inner}), do: extract_filter_mv_thresholds(inner)
  defp extract_filter_mv_thresholds(_), do: []

  # --- Target combination ordering and division helpers ---

  defp enumerate_mode_answers(modes, minimum, maximum, repeat) do
    upper = if repeat, do: maximum, else: min(maximum, length(modes))
    Choices.subsets(modes, minimum, upper, repeat)
  end

  defp build_target_candidates(state, pid, prompt, opts) do
    legal = prioritize_cost_reducing_targets(state, pid, prompt, opts.legal_targets)
    {low, high} = TargetSpec.count_bounds(opts.spec)
    minimum = Map.get(opts, :min_targets, low)
    maximum = min(length(legal), Map.get(opts, :max_targets, high))
    chars = if opts.spec.constraint == :different_controllers, do: Characteristics.all(state)

    Stream.flat_map(
      minimum..maximum//1,
      &Targeting.valid_combinations(state, opts.spec, legal, &1, chars)
    )
  end

  # Heuristic ordering: try untaxed targets and targets matching self-cost-reduction
  # predicates first so a payable witness is found within the per-action answer budget.
  defp prioritize_cost_reducing_targets(state, pid, prompt, legal) do
    taxed_oids = targeting_cost_increase_oids(state, pid)

    after_tax =
      if MapSet.size(taxed_oids) == 0 do
        legal
      else
        {untaxed, taxed} =
          Enum.split_with(legal, fn
            {:object, oid} -> not MapSet.member?(taxed_oids, oid)
            _ -> true
          end)

        untaxed ++ taxed
      end

    case ActionFacts.target_reductions(prompt) do
      [] ->
        after_tax

      preds ->
        chars_map = Characteristics.all(state)

        {preferred, rest} =
          Enum.split_with(after_tax, fn
            {:object, oid} ->
              target_matches_any_pred?(state, chars_map, pid, oid, preds)

            _ ->
              false
          end)

        preferred ++ rest
    end
  end

  defp targeting_cost_increase_oids(state, pid) do
    rules = Characteristics.rule_effects(state)

    Enum.reduce(rules.cost_modifiers, MapSet.new(), fn
      %{kind: :increase, filter: {:targets_object, :self}, source_object_id: oid} = mod, acc
      when is_integer(oid) ->
        players = Map.get(mod, :players, :all)

        if players == :all or (is_struct(players, MapSet) and MapSet.member?(players, pid)) do
          MapSet.put(acc, oid)
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  defp target_matches_any_pred?(state, chars_map, pid, oid, preds) do
    with %GameObject{} = obj <- Map.get(state.objects, oid),
         %Characteristics{} = chars <- Map.get(chars_map, oid) do
      ctx =
        state
        |> Facts.live(chars_map: chars_map, controller_id: pid, source_power: :unavailable)
        |> Facts.object_context(obj)

      Enum.any?(preds, &Predicate.matches_object?(chars, Predicate.normalize(&1), ctx))
    else
      _ -> false
    end
  end

  defp build_division_answer([], 0), do: {:ok, %{}}
  defp build_division_answer([], _total), do: :error

  defp build_division_answer([first | rest], total) when total >= length(rest) + 1 do
    base = Map.new(rest, &{&1, 1})
    {:ok, Map.put(base, first, total - length(rest))}
  end

  defp build_division_answer(_targets, _total), do: :error
end
