defmodule Preme.Playtest.Runner do
  @moduledoc """
  Drives full 2-player Magic games on `Preme.Engine` with pluggable policies,
  `AutoPass` + `PaymentPlanner` pruning, per-step invariant checking, replay
  capture, and optional Gemini Decision 2 silent-rules-bug screening.
  """

  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameState
  alias Preme.PaymentPlanner
  alias Preme.Playtest.Invariants
  alias Preme.Playtest.Policy
  alias Preme.Playtest.Policy.GeminiDecision
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.Policy.LocalQwen
  alias Preme.Playtest.StateFormatter
  alias Preme.Projection
  alias Preme.Prompt

  @default_max_steps 900
  @default_max_turns 30

  @type game_result :: %{
          seed: integer(),
          status: :finished | :step_limit | :turn_limit | :crashed | :stalled,
          outcome: term(),
          turns: non_neg_integer(),
          steps: non_neg_integer(),
          auto_passes: non_neg_integer(),
          auto_pays: non_neg_integer(),
          policy_decisions: non_neg_integer(),
          prompt_retries: non_neg_integer(),
          unsure_legal_actions: non_neg_integer(),
          cards_cast: [String.t()],
          prompt_kinds_seen: [atom()],
          findings: [Invariants.finding()],
          audit_flags: [map()],
          transcript: [String.t()],
          action_log: [{term(), term()}],
          policy_stats: map(),
          wall_ms: non_neg_integer(),
          deck_meta: map()
        }

  @spec play_game(map(), map(), keyword()) :: game_result()
  def play_game(deck_ctx, decks_by_player, opts \\ []) do
    t0 = System.monotonic_time(:millisecond)
    seed = Keyword.get(opts, :seed, 1)
    max_steps = Keyword.get(opts, :max_steps, @default_max_steps)
    max_turns = Keyword.get(opts, :max_turns, @default_max_turns)
    turn_order = Keyword.get(opts, :turn_order) || Enum.sort(Map.keys(decks_by_player))
    policy_mod = Keyword.get(opts, :policy_mod, Heuristic)
    policy_ctx = Keyword.get(opts, :policy_ctx, %{})

    policies =
      Keyword.get_lazy(opts, :policies, fn ->
        Map.new(turn_order, fn pid -> {pid, {policy_mod, policy_ctx}} end)
      end)
      |> Map.new(fn {pid, {mod, pctx}} ->
        {pid, {mod, Map.put_new(pctx, :card_store, deck_ctx.store)}}
      end)

    check_invariants? = Keyword.get(opts, :check_invariants?, true)
    rollback_probe_every = Keyword.get(opts, :rollback_probe_every, 5)
    shadow_legal_every = Keyword.get(opts, :shadow_legal_every, 12)
    concede_prob = Keyword.get(opts, :concede_prob, 0.0)
    concede_min_turn = Keyword.get(opts, :concede_min_turn, 4)
    smart_pass? = Keyword.get(opts, :smart_pass?, false)
    live_turns? = Keyword.get(opts, :live_turns?, false)
    audit_turns? = Keyword.get(opts, :audit_turns?, false)
    audit_ctx = Keyword.get(opts, :audit_ctx)
    record_transcript? = Keyword.get(opts, :record_transcript?, false)
    deck_meta = Keyword.get(opts, :deck_meta, %{})

    store = deck_ctx.store
    engine_opts = [card_store: store]

    player_names =
      Map.new(turn_order, fn pid -> {pid, pid |> Atom.to_string() |> String.upcase()} end)

    spec = %{
      turn_order: turn_order,
      decks: decks_by_player,
      seed: seed,
      player_names: player_names,
      predefined_tokens: CardStore.predefined_tokens(store)
    }

    acc = %{
      seed: seed,
      turn_order: turn_order,
      max_steps: max_steps,
      max_turns: max_turns,
      policies: policies,
      card_store: store,
      engine_opts: engine_opts,
      check_invariants?: check_invariants?,
      rollback_probe_every: rollback_probe_every,
      shadow_legal_every: shadow_legal_every,
      priority_steps_seen: 0,
      concede_prob: concede_prob,
      concede_min_turn: concede_min_turn,
      concede_rng: :rand.seed_s(:exsss, seed * 31_337 + 91),
      concessions_injected: 0,
      max_engine_call_ms: 0,
      slow_steps: [],
      cancellable_prompts_seen: 0,
      smart_pass?: smart_pass?,
      live_turns?: live_turns?,
      audit_turns?: audit_turns?,
      audit_ctx: audit_ctx,
      record_transcript?: record_transcript?,
      deck_meta: deck_meta,
      steps: 0,
      auto_passes: 0,
      auto_pays: 0,
      policy_decisions: 0,
      prompt_retries: 0,
      unsure_legal_actions: 0,
      cards_cast: MapSet.new(),
      turn_casts: [],
      prompt_kinds: MapSet.new(),
      findings: [],
      audit_flags: [],
      transcript: [],
      action_log: [],
      recent_events_by_player: Map.new(turn_order, &{&1, []}),
      last_turn_number: 0,
      last_turn_snapshot_text: nil,
      turn_events_buf: [],
      steps_this_turn: 0,
      cancelled_actions: MapSet.new(),
      last_chosen_action: nil,
      t0: t0
    }

    case Engine.new_game(spec) do
      {:awaiting_input, _pid, _prompt, state, events} ->
        acc = record_step_events(acc, nil, state, events, nil, nil)
        loop(state, acc)

      {:ok, state, events} ->
        acc = record_step_events(acc, nil, state, events, nil, nil)
        loop(state, acc)

      {:error, reason} ->
        finalize(nil, :crashed, {:new_game_error, reason}, acc)
    end
  end

  defp loop(%GameState{status: :finished, outcome: outcome} = state, acc) do
    finalize(state, :finished, outcome, acc)
  end

  defp loop(%GameState{turn_number: turn} = state, %{max_turns: max_t} = acc)
       when turn > max_t do
    finalize(state, :turn_limit, nil, acc)
  end

  defp loop(%GameState{} = state, %{steps: steps, max_steps: max_s} = acc)
       when steps >= max_s do
    finalize(state, :step_limit, nil, acc)
  end

  defp loop(%GameState{pending_prompt: %Prompt{} = prompt} = state, acc) do
    case maybe_inject_live_concession(state, acc) do
      {:concede, leaver, acc2} ->
        submit_step(state, leaver, :concede, acc2)

      {:continue, acc2} ->
        acc = %{acc2 | prompt_kinds: MapSet.put(acc2.prompt_kinds, prompt.kind)}
        pid = prompt.player_id

        cond do
          prompt.kind == :pay_mana ->
            handle_pay_mana(state, prompt, acc)

          auto_empty_combat?(prompt) ->
            submit_step(state, pid, {:respond, prompt.id, %{}}, acc, auto_pass?: true)

          match?(%Prompt{kind: :opening_hand, options: %{candidates: []}}, prompt) ->
            submit_step(state, pid, {:respond, prompt.id, []}, acc, auto_pass?: true)

          match?({:ok, _}, trivial_prompt_answer(prompt)) ->
            {:ok, ans} = trivial_prompt_answer(prompt)
            submit_step(state, pid, {:respond, prompt.id, ans}, acc, auto_pass?: true)

          true ->
            handle_policy_prompt(state, prompt, acc)
        end
    end
  end

  defp loop(%GameState{status: :in_progress, priority_player_id: pid} = state, acc)
       when not is_nil(pid) do
    case maybe_inject_live_concession(state, acc) do
      {:concede, leaver, acc2} ->
        submit_step(state, leaver, :concede, acc2)

      {:continue, acc} ->
        step_priority(state, pid, acc)
    end
  end

  defp loop(%GameState{} = state, acc) do
    finalize(state, :stalled, {:unexpected_state, state.status, state.priority_player_id}, acc)
  end

  defp step_priority(state, pid, acc) do
    t_la = System.monotonic_time(:millisecond)
    {legal, stats} = Engine.legal_actions_with_stats(state, pid)
    la_ms = System.monotonic_time(:millisecond) - t_la
    psteps = acc.priority_steps_seen + 1
    acc = %{acc | priority_steps_seen: psteps}
    acc = record_engine_timing(acc, :legal_actions, la_ms, state, pid, nil, stats.unsure_count)

    acc =
      if acc.check_invariants? and acc.shadow_legal_every > 0 and
           rem(psteps, acc.shadow_legal_every) == 0 do
        shadow_findings =
          Invariants.check_shadow_legal_actions(
            state,
            pid,
            legal,
            stats.unsure_actions,
            acc.steps,
            acc.engine_opts
          )

        if shadow_findings != [] do
          %{acc | findings: Enum.reverse(shadow_findings) ++ acc.findings}
        else
          acc
        end
      else
        acc
      end

    acc =
      if stats.unsure_count > 0 do
        %{acc | unsure_legal_actions: acc.unsure_legal_actions + stats.unsure_count}
      else
        acc
      end

    filtered_legal =
      Enum.reject(legal, &MapSet.member?(acc.cancelled_actions, &1))

    if should_auto_pass?(filtered_legal) or should_smart_pass?(state, pid, filtered_legal, acc) do
      submit_step(state, pid, :pass_priority, acc, auto_pass?: true)
    else
      proj = Projection.for_player(state, pid)
      recent = Map.get(acc.recent_events_by_player, pid, [])
      {pmod, pctx0} = Map.fetch!(acc.policies, pid)
      pctx = Map.put(pctx0, :steps_this_turn, acc.steps_this_turn)
      {action, next_pctx} = pmod.choose_action(proj, filtered_legal, recent, pctx)

      acc = %{
        acc
        | policies: Map.put(acc.policies, pid, {pmod, next_pctx}),
          policy_decisions: acc.policy_decisions + 1,
          last_chosen_action: action
      }

      unsure_set = MapSet.new(stats.unsure_actions)
      confirmed_legal? = not MapSet.member?(unsure_set, action)

      case apply_engine_action(state, pid, action, acc.engine_opts) do
        {:ok, next_state, events} ->
          acc =
            if confirmed_legal? and Events.cancelled?(events) do
              add_finding(
                acc,
                :confirmed_legal_action_cancelled,
                state,
                "LegalActions confirmed #{inspect(action)} (not unsure) but Engine returned ActionCancelled",
                %{player: pid, action: action}
              )
            else
              acc
            end

          acc = maybe_record_cast(acc, action, proj)
          acc = post_transition(acc, state, next_state, events, pid, action, proj)
          loop(next_state, acc)

        {:awaiting_input, _next_pid, _next_prompt, next_state, events} ->
          acc = maybe_record_cast(acc, action, proj)
          acc = post_transition(acc, state, next_state, events, pid, action, proj)
          loop(next_state, acc)

        {:error, reason} ->
          acc =
            if confirmed_legal? do
              add_finding(
                acc,
                :confirmed_legal_action_rejected,
                state,
                "LegalActions confirmed #{inspect(action)} (not unsure) but Engine returned {:error, #{inspect(reason)}}",
                %{player: pid, action: action, reason: reason}
              )
            else
              acc
            end

          if action != :pass_priority and :pass_priority in legal do
            submit_step(state, pid, :pass_priority, acc, auto_pass?: true)
          else
            finalize(state, :stalled, {:action_rejected, action, reason}, acc)
          end

        {:crash, ex, stack} ->
          acc =
            add_finding(
              acc,
              :engine_crash,
              state,
              "Engine.handle_action crashed on #{inspect(action)}: #{Exception.message(ex)}",
              %{
                player: pid,
                action: action,
                exception: inspect(ex.__struct__),
                stack: Exception.format_stacktrace(Enum.take(stack, 6))
              }
            )

          finalize(state, :crashed, {:engine_crash, ex}, acc)
      end
    end
  end

  # --- Payment & Prompt Handling ---

  defp handle_pay_mana(state, %Prompt{id: prompt_id, player_id: pid} = prompt, acc) do
    auto_res =
      try do
        case PaymentPlanner.auto_pay(state, pid, sources: :auto) do
          {:error, _} ->
            case PaymentPlanner.auto_pay(state, pid, sources: :all_sources) do
              {:ok, ns, evs} -> {:ok_all, ns, evs}
              {:awaiting_input, np, npr, ns, evs} -> {:awaiting_all, np, npr, ns, evs}
              other -> other
            end

          other ->
            other
        end
      rescue
        e -> {:planner_crash, e, __STACKTRACE__}
      end

    case auto_res do
      {:ok, next_state, events} ->
        acc = %{acc | auto_pays: acc.auto_pays + 1}
        acc = post_transition(acc, state, next_state, events, pid, :auto_pay_mana, nil)
        loop(next_state, acc)

      {:awaiting_input, _np, _npr, next_state, events} ->
        acc = %{acc | auto_pays: acc.auto_pays + 1}
        acc = post_transition(acc, state, next_state, events, pid, :auto_pay_mana, nil)
        loop(next_state, acc)

      {:ok_all, next_state, events} ->
        acc = %{acc | auto_pays: acc.auto_pays + 1}
        acc = post_transition(acc, state, next_state, events, pid, :auto_pay_all_sources, nil)
        loop(next_state, acc)

      {:awaiting_all, _np, _npr, next_state, events} ->
        acc = %{acc | auto_pays: acc.auto_pays + 1}
        acc = post_transition(acc, state, next_state, events, pid, :auto_pay_all_sources, nil)
        loop(next_state, acc)

      {:error, _reason} ->
        if Prompt.cancellable?(prompt) do
          acc =
            if acc.last_chosen_action do
              %{
                acc
                | cancelled_actions: MapSet.put(acc.cancelled_actions, acc.last_chosen_action)
              }
            else
              acc
            end

          submit_step(state, pid, {:respond, prompt_id, :cancel}, acc)
        else
          finalize(state, :stalled, :unpayable_noncancellable_mana, acc)
        end

      {:planner_crash, e, trace} ->
        stack = Exception.format_stacktrace(Enum.take(trace, 10))
        acc = %{acc | action_log: [{pid, :auto_pay_mana} | acc.action_log]}

        acc =
          add_finding(
            acc,
            :payment_planner_crash,
            state,
            "PaymentPlanner.auto_pay crashed: #{Exception.message(e)}",
            %{exception: inspect(e.__struct__), stack: stack}
          )

        finalize(state, :crashed, {:payment_planner_crash, e}, acc)
    end
  end

  defp handle_policy_prompt(state, %Prompt{id: _prompt_id, player_id: pid} = prompt, acc) do
    proj = Projection.for_player(state, pid)
    proj_prompt = proj.pending_prompt
    recent = Map.get(acc.recent_events_by_player, pid, [])

    {pmod, pctx} = Map.fetch!(acc.policies, pid)
    {answer, next_pctx} = pmod.answer_prompt(proj, proj_prompt, recent, pctx)

    answer =
      if pmod == Heuristic, do: affordable_entry_answer(state, prompt, answer), else: answer

    acc = %{
      acc
      | policies: Map.put(acc.policies, pid, {pmod, next_pctx}),
        policy_decisions: acc.policy_decisions + 1
    }

    # Special case: :pay_optional_cost with true -> try PaymentPlanner.auto_pay if mana cost > 0
    if prompt.kind == :pay_optional_cost and answer == true do
      case PaymentPlanner.auto_pay(state, pid, sources: :all_sources) do
        {:ok, next_state, events} ->
          acc = %{acc | auto_pays: acc.auto_pays + 1}
          acc = post_transition(acc, state, next_state, events, pid, :auto_pay_optional, proj)
          loop(next_state, acc)

        {:awaiting_input, _np, _npr, next_state, events} ->
          acc = %{acc | auto_pays: acc.auto_pays + 1}
          acc = post_transition(acc, state, next_state, events, pid, :auto_pay_optional, proj)
          loop(next_state, acc)

        {:error, _} ->
          # Fall back to declining optional cost (or sending true if non-mana only)
          try_prompt_answers(state, prompt, proj, [true, false], acc)
      end
    else
      fallback_candidates = build_fallback_answers(proj, proj_prompt, answer, acc)
      try_prompt_answers(state, prompt, proj, [answer | fallback_candidates], acc)
    end
  end

  # The heuristic estimates spare mana from the public board. Check its
  # chosen count against actual colors before recording a game action.
  @doc false
  def affordable_entry_answer(state, %Prompt{kind: :choose_squad, player_id: pid}, n)
      when is_integer(n) and n > 0 do
    Enum.find(n..1//-1, 0, &payable_entry?(state, pid, &1))
  end

  def affordable_entry_answer(
        state,
        %Prompt{
          kind: :choose_additional_cost,
          player_id: pid,
          options: %{choices: [%{id: :offspring, index: index}, %{id: :decline}]}
        },
        answer
      )
      when answer == index or answer == :offspring do
    if payable_entry?(state, pid, answer), do: answer, else: :decline
  end

  def affordable_entry_answer(_, _, answer), do: answer

  defp payable_entry?(state, pid, answer) do
    state
    |> Engine.handle_action(pid, {:respond, answer})
    |> Preme.LegalActions.can_reach?(pid, :commit)
  end

  defp try_prompt_answers(
         state,
         %Prompt{id: prompt_id, player_id: pid} = prompt,
         proj,
         answers,
         acc
       ) do
    candidates =
      answers
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(acc.cancelled_actions, {:prompt_answer, prompt_id, &1}))

    do_try_prompt_answers(state, prompt_id, pid, prompt, proj, candidates, acc, 0)
  end

  defp do_try_prompt_answers(state, _prompt_id, _pid, prompt, _proj, [], acc, _tries) do
    finalize(state, :stalled, {:all_prompt_answers_rejected, prompt.kind}, acc)
  end

  defp do_try_prompt_answers(state, prompt_id, pid, prompt, proj, [ans | rest], acc, tries) do
    action = {:respond, prompt_id, ans}

    acc =
      if prompt.kind == :choose_cast_from_exile and ans != :done,
        do: %{acc | last_chosen_action: {:prompt_answer, prompt_id, ans}},
        else: acc

    case apply_engine_action(state, pid, action, acc.engine_opts) do
      {:ok, next_state, events} ->
        acc = if tries > 0, do: %{acc | prompt_retries: acc.prompt_retries + 1}, else: acc
        acc = post_transition(acc, state, next_state, events, pid, action, proj)
        loop(next_state, acc)

      {:awaiting_input, _np, _npr, next_state, events} ->
        acc = if tries > 0, do: %{acc | prompt_retries: acc.prompt_retries + 1}, else: acc
        acc = post_transition(acc, state, next_state, events, pid, action, proj)
        loop(next_state, acc)

      {:error, _reason} ->
        do_try_prompt_answers(state, prompt_id, pid, prompt, proj, rest, acc, tries + 1)

      {:crash, ex, stack} ->
        acc =
          add_finding(
            acc,
            :engine_crash,
            state,
            "Engine crashed answering prompt #{prompt.kind} with #{inspect(ans)}: #{Exception.message(ex)}",
            %{
              prompt_kind: prompt.kind,
              answer: ans,
              exception: inspect(ex.__struct__),
              stack: Exception.format_stacktrace(Enum.take(stack, 6))
            }
          )

        finalize(state, :crashed, {:engine_crash, ex}, acc)
    end
  end

  defp build_fallback_answers(_, %{kind: :choose_squad}, _, _), do: [0]

  defp build_fallback_answers(proj, proj_prompt, _first_answer, acc) do
    {_pmod, pctx} = Map.fetch!(acc.policies, proj.viewer_id)
    {heur_ans, _} = Heuristic.default_prompt_answer(proj, proj_prompt, pctx)

    extras =
      case proj_prompt.kind do
        :declare_attackers ->
          cands = Map.get(proj_prompt.options, :candidates, [])
          all_atk = Policy.default_attacks(cands, proj_prompt.options)
          [Policy.default_attacks([], proj_prompt.options), all_atk]

        :declare_blockers ->
          [
            %{},
            build_single_blocker_fallback(proj_prompt.options),
            build_all_block_first_fallback(proj_prompt.options)
          ]

        :choose_targets ->
          legal = Map.get(proj_prompt.options, :legal_targets, [])
          min_t = Map.get(proj_prompt.options, :min_targets) || 0
          [Enum.take(legal, min_t), []]

        :pay_optional_cost ->
          [false]

        :choose_cast_from_exile ->
          [:done]

        :confirm_may ->
          [false]

        :choose_new_targets ->
          [:keep]

        :choose_kicker ->
          [false, []]

        _ ->
          []
      end

    cancel = if Map.get(proj_prompt, :cancellable?, false), do: [:cancel], else: []
    [heur_ans] ++ extras ++ cancel
  end

  defp build_single_blocker_fallback(%{candidates: [b | _], attackers: [a | _]}), do: %{b => [a]}
  defp build_single_blocker_fallback(_), do: %{}

  defp build_all_block_first_fallback(%{candidates: [_ | _] = cands, attackers: [a | _]}) do
    Map.new(cands, &{&1, [a]})
  end

  defp build_all_block_first_fallback(_), do: %{}

  # --- Helpers ---

  defp submit_step(state, pid, action, acc, opts \\ []) do
    auto_pass? = Keyword.get(opts, :auto_pass?, false)

    case apply_engine_action(state, pid, action, acc.engine_opts) do
      {:ok, next_state, events} ->
        acc = if auto_pass?, do: %{acc | auto_passes: acc.auto_passes + 1}, else: acc
        acc = post_transition(acc, state, next_state, events, pid, action, nil)
        loop(next_state, acc)

      {:awaiting_input, _np, _npr, next_state, events} ->
        acc = if auto_pass?, do: %{acc | auto_passes: acc.auto_passes + 1}, else: acc
        acc = post_transition(acc, state, next_state, events, pid, action, nil)
        loop(next_state, acc)

      {:error, reason} ->
        finalize(state, :stalled, {:step_error, action, reason}, acc)

      {:crash, ex, stack} ->
        acc =
          add_finding(
            acc,
            :engine_crash,
            state,
            "Engine crashed on #{inspect(action)}: #{Exception.message(ex)}",
            %{
              action: action,
              exception: inspect(ex.__struct__),
              stack: Exception.format_stacktrace(Enum.take(stack, 6))
            }
          )

        finalize(state, :crashed, {:engine_crash, ex}, acc)
    end
  end

  defp apply_engine_action(state, pid, action, engine_opts) do
    Engine.handle_action(state, pid, action, engine_opts)
  rescue
    e -> {:crash, e, __STACKTRACE__}
  end

  defp should_auto_pass?(legal) do
    :pass_priority in legal and
      Enum.all?(legal, fn
        :pass_priority -> true
        :concede -> true
        {:activate_mana_ability, _, _} -> true
        _ -> false
      end)
  end

  # MTG Arena-style default priority stops: when the stack is empty, auto-pass
  # dead windows (upkeep, draw, beginning_of_combat, combat_damage, end_of_combat,
  # and your own end_step) instead of burning API calls while holding instants.
  defp should_smart_pass?(%GameState{} = state, pid, legal, %{smart_pass?: true}) do
    stack_empty? = Preme.Zones.ids(state, :stack) == []

    if stack_empty? and :pass_priority in legal do
      state.step in [:upkeep, :draw, :beginning_of_combat, :combat_damage, :end_of_combat] or
        (state.step == :end_step and state.active_player_id == pid)
    else
      false
    end
  end

  defp should_smart_pass?(_state, _pid, _legal, _acc), do: false

  defp trivial_prompt_answer(%Prompt{
         kind: :choose_targets,
         options: %{legal_targets: [only], min_targets: 1, max_targets: 1}
       }),
       do: {:ok, [only]}

  defp trivial_prompt_answer(%Prompt{
         kind: :choose_mana,
         options: %{allowed: [only], any_combination?: true, amount: n}
       }),
       do: {:ok, List.duplicate(only, n)}

  defp trivial_prompt_answer(%Prompt{kind: :choose_mana, options: %{allowed: [only]}}),
    do: {:ok, only}

  defp trivial_prompt_answer(%Prompt{
         kind: :choose_modes,
         options: %{legal_modes: legal, min: m, max: m}
       })
       when is_list(legal) and length(legal) == m,
       do: {:ok, legal}

  defp trivial_prompt_answer(%Prompt{kind: :choose_starting_player, options: %{players: [only]}}),
    do: {:ok, only}

  defp trivial_prompt_answer(%Prompt{kind: :order_triggers, options: %{trigger_ids: [only]}}),
    do: {:ok, [only]}

  defp trivial_prompt_answer(%Prompt{
         kind: :choose_replacement,
         options: %{candidates: [%{id: id}]}
       }),
       do: {:ok, id}

  defp trivial_prompt_answer(_), do: :none

  defp auto_empty_combat?(%Prompt{kind: kind, options: %{candidates: []}})
       when kind in [:declare_attackers, :declare_blockers],
       do: true

  defp auto_empty_combat?(_), do: false

  defp post_transition(acc, before_state, after_state, events, pid, action, proj) do
    step = acc.steps + 1

    cancellable_now? =
      match?(%Prompt{}, after_state.pending_prompt) and
        Prompt.cancellable?(after_state.pending_prompt)

    cancellable_seen =
      if cancellable_now?,
        do: acc.cancellable_prompts_seen + 1,
        else: acc.cancellable_prompts_seen

    live_count =
      Enum.count(after_state.turn_order, fn p ->
        case Map.get(after_state.players, p) do
          %{lost?: false} -> true
          _ -> false
        end
      end)

    mp_interesting? =
      live_count >= 3 and
        (not is_nil(after_state.pending_prompt) or Preme.Zones.ids(after_state, :stack) != []) and
        rem(step, 12) == 0

    probe_rollback? =
      (cancellable_now? and acc.rollback_probe_every > 0 and
         rem(cancellable_seen, acc.rollback_probe_every) == 0) or
        mp_interesting?

    new_findings =
      if acc.check_invariants? do
        Invariants.check_transition(before_state, after_state, events, step,
          probe_rollback?: probe_rollback?,
          engine_opts: acc.engine_opts
        )
      else
        []
      end

    cancelled_next =
      cond do
        Events.cancelled?(events) ->
          if acc.last_chosen_action do
            MapSet.put(acc.cancelled_actions, acc.last_chosen_action)
          else
            acc.cancelled_actions
          end

        after_state.pending_prompt == nil ->
          MapSet.new()

        true ->
          acc.cancelled_actions
      end

    acc = %{
      acc
      | steps: step,
        cancellable_prompts_seen: cancellable_seen,
        findings: Enum.reverse(new_findings) ++ acc.findings,
        action_log: [{pid, action} | acc.action_log],
        cancelled_actions: cancelled_next
    }

    acc =
      if acc.record_transcript? and action != :pass_priority do
        line = format_transcript_line(before_state, pid, action, proj)
        %{acc | transcript: [line | acc.transcript]}
      else
        acc
      end

    acc = record_step_events(acc, before_state, after_state, events, pid, action)
    acc = maybe_print_live_turn(acc, after_state)
    maybe_audit_turn_boundary(acc, after_state)
  end

  defp maybe_print_live_turn(%{live_turns?: false} = acc, _after_state), do: acc

  defp maybe_print_live_turn(acc, after_state) do
    if after_state.turn_number > acc.last_turn_number and after_state.turn_number >= 1 do
      proj = Projection.for_player(after_state, :spectator)

      p_summary =
        Enum.map_join(after_state.turn_order, " vs ", fn pid ->
          p = Map.fetch!(proj.players, pid)
          bf = Enum.filter(proj.battlefield, &(&1.controller_id == pid))
          cr = Enum.count(bf, &(:creature in &1.types))
          lands = Enum.count(bf, &(:land in &1.types))
          h = Map.get(p.hand, :count, 0)
          lost = if Map.get(p, :lost?, false), do: "[LOST]", else: ""
          "#{pid} #{p.life}hp#{lost} [#{cr}cr #{lands}L #{h}h]"
        end)

      plays =
        case Enum.reverse(acc.turn_casts) do
          [] -> "-"
          list -> list |> Enum.take(5) |> Enum.join(", ")
        end

      calls_summary =
        Enum.map_join(after_state.turn_order, " ", fn pid ->
          {_mod, pctx} = Map.fetch!(acc.policies, pid)
          c = get_in(pctx, [:stats, :api_calls]) || 0
          tok = get_in(pctx, [:stats, :input_tokens]) || 0
          if c > 0, do: "#{pid}=#{c}(#{div(tok, 1000)}k)", else: "#{pid}=0"
        end)

      IO.puts(
        "  [seed=#{acc.seed}] T#{after_state.turn_number} (#{after_state.active_player_id}) | #{p_summary} | prev: #{plays} | api: #{calls_summary} | findings=#{length(acc.findings)}"
      )

      %{acc | turn_casts: []}
    else
      acc
    end
  end

  defp record_step_events(acc, nil, _after_state, _events, _pid, _action), do: acc

  defp record_step_events(acc, before_state, after_state, events, _pid, _action) do
    filter = Projection.event_filter(events, before_state, after_state)

    updated_recent =
      Map.new(after_state.turn_order, fn viewer ->
        filtered = safe_filter_events(filter, viewer)
        prev = Map.get(acc.recent_events_by_player, viewer, [])
        {viewer, Enum.take(prev ++ filtered, -12)}
      end)

    spec_events =
      if acc.audit_turns? do
        safe_filter_events(filter, :spectator)
      else
        []
      end

    same_turn? = after_state.turn_number == acc.last_turn_number
    steps_this_turn = if same_turn?, do: acc.steps_this_turn + 1, else: 0

    %{
      acc
      | recent_events_by_player: updated_recent,
        turn_events_buf: if(acc.audit_turns?, do: acc.turn_events_buf ++ spec_events, else: []),
        steps_this_turn: steps_this_turn
    }
  end

  defp maybe_audit_turn_boundary(%{audit_turns?: false} = acc, after_state) do
    %{acc | last_turn_number: after_state.turn_number}
  end

  defp maybe_audit_turn_boundary(%{audit_turns?: true, audit_ctx: audit_ctx} = acc, after_state)
       when not is_nil(audit_ctx) do
    cur_turn = after_state.turn_number

    cond do
      cur_turn == acc.last_turn_number ->
        acc

      is_nil(acc.last_turn_snapshot_text) ->
        viewer = audit_viewer(after_state)
        snap = StateFormatter.format_view(Projection.for_player(after_state, viewer), [])
        %{acc | last_turn_number: cur_turn, last_turn_snapshot_text: snap, turn_events_buf: []}

      true ->
        viewer = audit_viewer(after_state)
        after_text = StateFormatter.format_view(Projection.for_player(after_state, viewer), [])

        interesting_evs =
          Enum.reject(acc.turn_events_buf, &(&1.type in [:step_changed, :phase_changed]))

        complex_turn? =
          Enum.any?(interesting_evs, fn ev ->
            ev.type in [
              :cast_spell,
              :activate_ability,
              :trigger_stacked,
              :resolve_ability,
              :deal_damage,
              :destroy_permanent,
              :counter_stack_object
            ]
          end)

        {flags, next_audit_ctx} =
          if complex_turn? do
            glossary = build_turn_oracle_glossary(interesting_evs, acc.card_store)

            ev_lines =
              Enum.map_join(Enum.take(interesting_evs, 120), "\n", &inspect(&1, limit: 12))

            ev_text =
              if(glossary == "",
                do: ev_lines,
                else: "CARDS INVOLVED:\n#{glossary}\n\nEVENTS:\n#{ev_lines}"
              )

            case GeminiDecision.audit_turn(
                   acc.last_turn_snapshot_text,
                   after_text,
                   ev_text,
                   audit_ctx
                 ) do
              {:ok, scores, ctx2} ->
                high =
                  scores
                  |> Enum.filter(fn {_k, p} -> p >= 0.90 end)
                  |> Map.new()

                if map_size(high) > 0 do
                  if acc.live_turns? do
                    IO.puts(
                      "  [seed=#{acc.seed}] [AUDIT FLAG] T#{acc.last_turn_number} #{inspect(high)}"
                    )
                  end

                  {[
                     %{
                       turn: acc.last_turn_number,
                       scores: high,
                       events_count: length(interesting_evs),
                       snippet: String.slice(ev_text, 0, 800)
                     }
                   ], ctx2}
                else
                  {[], ctx2}
                end

              {:error, ctx2} ->
                {[], ctx2}
            end
          else
            {[], audit_ctx}
          end

        %{
          acc
          | last_turn_number: cur_turn,
            last_turn_snapshot_text: after_text,
            turn_events_buf: [],
            audit_ctx: next_audit_ctx,
            audit_flags: flags ++ acc.audit_flags
        }
    end
  end

  defp maybe_audit_turn_boundary(acc, after_state),
    do: %{acc | last_turn_number: after_state.turn_number}

  defp audit_viewer(state) do
    Enum.find(state.turn_order, fn pid ->
      case Map.get(state.players, pid) do
        %{lost?: false} -> true
        _ -> false
      end
    end) || hd(state.turn_order)
  end

  # In N>=3 live-player games, occasionally inject a real mid-game `:concede`
  # once boards/stacks have developed (turn >= 4) so the engine actually plays
  # many turns AFTER a non-game-ending player departure (CR 800.4a/800.4d/800.4i).
  defp maybe_inject_live_concession(
         %GameState{status: :in_progress, turn_number: turn} = state,
         %{concede_prob: prob, concede_min_turn: min_turn} = acc
       )
       when is_float(prob) and prob > 0.0 and turn >= min_turn do
    live_players =
      Enum.filter(state.turn_order, fn pid ->
        case Map.get(state.players, pid) do
          %{lost?: false} -> true
          _ -> false
        end
      end)

    if length(live_players) >= 3 do
      interesting? = not is_nil(state.pending_prompt) or Preme.Zones.ids(state, :stack) != []
      eff_prob = if interesting?, do: min(prob * 2.5, 0.25), else: prob
      {u, rng2} = :rand.uniform_s(acc.concede_rng)

      if u < eff_prob do
        {idx, rng3} = :rand.uniform_s(length(live_players), rng2)
        leaver = Enum.at(live_players, idx - 1)
        acc2 = %{acc | concede_rng: rng3, concessions_injected: acc.concessions_injected + 1}

        if acc.live_turns? do
          IO.puts(
            "  [seed=#{acc.seed}] [INJECT CONCEDE] T#{turn} #{leaver} concedes (live=#{length(live_players)}, prompt=#{inspect(state.pending_prompt && state.pending_prompt.kind)}, stack=#{length(Preme.Zones.ids(state, :stack))})"
          )
        end

        {:concede, leaver, acc2}
      else
        {:continue, %{acc | concede_rng: rng2}}
      end
    else
      {:continue, acc}
    end
  end

  defp maybe_inject_live_concession(_state, acc), do: {:continue, acc}

  defp build_turn_oracle_glossary(events, store) do
    events
    |> Enum.flat_map(fn ev ->
      [
        get_in(ev, [:card, :name]),
        get_in(ev, [:source, :name]),
        get_in(ev, [:target, :name])
      ]
    end)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.reject(&(&1 in ["Plains", "Island", "Swamp", "Mountain", "Forest"]))
    |> Enum.take(15)
    |> Enum.flat_map(fn name ->
      case CardStore.fetch_by_name(store, name) do
        {:ok, defn} ->
          txt = (defn.oracle_text || "") |> String.replace("\n", " / ") |> String.slice(0, 220)

          pt =
            if not is_nil(defn.power) and not is_nil(defn.toughness),
              do: " #{format_stat(defn.power)}/#{format_stat(defn.toughness)}",
              else: ""

          ["  - #{name}#{pt}: #{txt}"]

        _ ->
          []
      end
    end)
    |> Enum.join("\n")
  end

  defp format_stat({:dynamic, s}), do: s
  defp format_stat(v), do: to_string(v)

  defp safe_filter_events(filter, viewer) do
    filter.(viewer)
  rescue
    _ -> []
  end

  defp maybe_record_cast(acc, action, proj) do
    case action do
      {:cast_spell, oid, _} -> record_card_name(acc, proj, oid)
      {:cast_spell, oid} -> record_card_name(acc, proj, oid)
      {:play_land, oid} -> record_card_name(acc, proj, oid)
      {:play_land, oid, _} -> record_card_name(acc, proj, oid)
      _ -> acc
    end
  end

  defp record_card_name(acc, proj, oid) do
    case StateFormatter.find_object(proj, oid) do
      %{name: name} when is_binary(name) ->
        %{acc | cards_cast: MapSet.put(acc.cards_cast, name), turn_casts: [name | acc.turn_casts]}

      _ ->
        acc
    end
  end

  defp format_transcript_line(state, pid, action, proj) do
    desc =
      if is_map(proj) and not match?({:respond, _, _}, action) do
        StateFormatter.describe_legal_action(action, proj)
      else
        inspect(action)
      end

    "T#{state.turn_number} #{state.phase}/#{state.step} [#{pid}] #{desc}"
  end

  defp add_finding(acc, kind, state, detail, meta) do
    f = %{kind: kind, step: acc.steps, turn: state.turn_number, detail: detail, meta: meta}
    %{acc | findings: [f | acc.findings]}
  end

  defp record_engine_timing(acc, call_kind, ms, state, pid, action, unsure_count) do
    max_ms = max(acc.max_engine_call_ms, ms)

    if ms >= 2_500 do
      entry = %{
        kind: call_kind,
        ms: ms,
        step: acc.steps,
        turn: state.turn_number,
        player: pid,
        action: action,
        unsure_count: unsure_count
      }

      %{acc | max_engine_call_ms: max_ms, slow_steps: [entry | Enum.take(acc.slow_steps, 9)]}
    else
      %{acc | max_engine_call_ms: max_ms}
    end
  end

  defp finalize(state, status, outcome, acc) do
    player_stats =
      Map.new(acc.policies, fn {pid, {pmod, pctx}} ->
        stats =
          cond do
            pmod == GeminiDecision -> GeminiDecision.summarize_stats(pctx)
            pmod == LocalQwen -> LocalQwen.summarize_stats(pctx)
            true -> %{}
          end

        {pid, Map.put(stats, :policy, pmod)}
      end)

    p_stats = merge_policy_stats(player_stats)

    audit_stats =
      if is_map(acc.audit_ctx) and Map.has_key?(acc.audit_ctx, :stats) do
        GeminiDecision.summarize_stats(acc.audit_ctx)
      else
        nil
      end

    %{
      seed: acc.seed,
      status: status,
      outcome: outcome,
      turns: if(state, do: state.turn_number, else: 0),
      steps: acc.steps,
      auto_passes: acc.auto_passes,
      auto_pays: acc.auto_pays,
      policy_decisions: acc.policy_decisions,
      prompt_retries: acc.prompt_retries,
      unsure_legal_actions: acc.unsure_legal_actions,
      cards_cast: acc.cards_cast |> MapSet.to_list() |> Enum.sort(),
      prompt_kinds_seen: acc.prompt_kinds |> MapSet.to_list() |> Enum.sort(),
      concessions_injected: acc.concessions_injected,
      max_engine_call_ms: acc.max_engine_call_ms,
      slow_steps: Enum.reverse(acc.slow_steps),
      turn_order: acc.turn_order,
      findings: Enum.reverse(acc.findings),
      audit_flags: Enum.reverse(acc.audit_flags),
      audit_stats: audit_stats,
      transcript: Enum.reverse(acc.transcript),
      action_log: Enum.reverse(acc.action_log),
      policy_stats: p_stats,
      player_stats: player_stats,
      wall_ms: System.monotonic_time(:millisecond) - acc.t0,
      deck_meta: acc.deck_meta
    }
  end

  defp merge_policy_stats(player_stats) do
    entries =
      player_stats
      |> Map.values()
      |> Enum.filter(&(Map.get(&1, :api_calls, 0) > 0))

    case entries do
      [] ->
        %{}

      [only] ->
        only

      many ->
        calls = Enum.sum(Enum.map(many, & &1.api_calls))
        toks = Enum.sum(Enum.map(many, & &1.input_tokens))
        errs = Enum.sum(Enum.map(many, &Map.get(&1, :api_errors, 0)))
        rets = Enum.sum(Enum.map(many, &Map.get(&1, :http_retries, 0)))
        cost = Float.round(Enum.sum(Enum.map(many, &Map.get(&1, :est_cost_usd, 0.0))), 6)
        p50 = div(Enum.sum(Enum.map(many, & &1.p50_latency_ms)), length(many))
        p95 = Enum.max(Enum.map(many, & &1.p95_latency_ms))

        %{
          api_calls: calls,
          input_tokens: toks,
          p50_latency_ms: p50,
          p95_latency_ms: p95,
          api_errors: errs,
          http_retries: rets,
          last_error: Enum.find_value(many, &Map.get(&1, :last_error)),
          est_cost_usd: cost
        }
    end
  end
end
