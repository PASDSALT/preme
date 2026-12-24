defmodule Preme.Oracle.StepExecutor do
  @moduledoc """
  Executes the `steps` list of a parsed oracle scenario against `Preme.Engine`.

  This module is the main step-level coordinator for oracle scenarios (invoked by
  `Preme.Oracle.Runner`). It translates each YAML step action (`play_land`, `cast`,
  `activate`, `special`, `pass`, `concede`, `attack`, `block`, `pass_until`, `expect`,
  and `illegal`) into `Preme.Engine.handle_action/3` and `Preme.Engine.begin_game/1`
  calls, drives interactive action and resolution prompts from step `choices`, and runs
  post-transition invariants.

  ## Contracts and invariants

    * **Opaque state & engine-owned rollback:** Reads engine state through
      `Preme.Projection.omniscient/1` and never performs ad-hoc adapter rollbacks;
      action cancellation unwinds inside `Preme.Engine` via `{:respond, :cancel}`
      (CR 734.1).
    * **Strict answer accounting:** Every choice in `Preme.Oracle.ChoicePool` and every
      tracked action key (`mode`, `x`, `targets`, `divide`, `pay`, `kicked`, `squad`,
      `convoke`, `improvise`, `delve`, `mana`, `sacrifice`, `tap`) must be consumed
      during the step unless the step is an `illegal` step refused before prompting, or
      an unused `replacement_order` / `may` is settled by an engine-emitted
      `ReplacementsOrdered` or `OptionalActionDeclined` event.
    * **No guessing on ambiguous choices:** Outside `illegal` steps, prompts are
      auto-answered only when a unique legal answer exists or all candidates are strictly
      interchangeable unlabeled objects or triggers. Under `illegal`, unanswered prompts
      are exhaustively branched across legal candidate answers to confirm every branch
      is rejected.
    * **Per-transition verification (`Preme.Oracle.Checks`):** Every engine transition
      checks per-viewer event leaks across `:alice`, `:bob`, and `:spectator`; normal
      and bare-illegal `play_land`, `cast`, `activate`, and `special` steps are verified
      against `Preme.Engine.legal_actions/2`; omitted-`pay` steps verify lands-only
      auto-payment.
    * **Cross-step metadata:** Maintains live label bindings (`Preme.Oracle.LiveLabels`),
      inter-`expect` card visibility (`shown_to` and `entered_public_face_up`),
      `ceased_tokens` for illegal reference tests, `auto_ordered_batches` for
      stack-order-insensitive trigger expectations, and `cast_mode_orders` /
      `trigger_mode_orders` for mode-ordered retargeting.
  """

  import Preme.Oracle.LiveLabels, only: [resolve_label: 3, translate_label_list: 3]

  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Engine
  alias Preme.Events
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.CardOrder
  alias Preme.Oracle.Checks
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.ManaPlanning
  alias Preme.Oracle.NewTargets
  alias Preme.Oracle.TargetDivision
  alias Preme.Oracle.TargetRefs
  alias Preme.Oracle.TargetSlots
  alias Preme.Oracle.TriggerAnswers
  alias Preme.Oracle.TriggerModes
  alias Preme.Oracle.TriggerOrder
  alias Preme.PaymentPlanner
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TargetSpec

  @player_map %{"alice" => :alice, "bob" => :bob}
  @mana_str_map %{"W" => :W, "U" => :U, "B" => :B, "R" => :R, "G" => :G, "C" => :C}
  @color_str_map %{
    "white" => :white,
    "blue" => :blue,
    "black" => :black,
    "red" => :red,
    "green" => :green
  }
  @permanent_type_map %{
    "artifact" => :artifact,
    "battle" => :battle,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "land" => :land,
    "planeswalker" => :planeswalker
  }

  @step_target_map %{
    "upkeep" => {:beginning, :upkeep},
    "draw" => {:beginning, :draw},
    "precombat_main" => {:precombat_main, nil},
    "beginning_of_combat" => {:combat, :beginning_of_combat},
    "declare_attackers" => {:combat, :declare_attackers},
    "declare_blockers" => {:combat, :declare_blockers},
    "combat_damage" => {:combat, :combat_damage},
    "end_of_combat" => {:combat, :end_of_combat},
    "postcombat_main" => {:postcombat_main, nil},
    "end" => {:ending, :end_step}
  }

  @max_pass_iterations 250

  @doc """
  Runs a sequence of oracle scenario `steps` against an opaque engine `state`.

  `labels` maps scenario label strings to entity IDs (`Preme.Oracle.LiveLabels`).
  Supported `opts` include `:card_store` or `:valid_card_names`, forwarded through
  `Preme.CardStore.valid_names_from_options/1` when answering `:choose_card_name`
  prompts.

  Returns `:ok` if every action, `illegal` check, choice constraint, per-transition
  visibility check, and `expect` assertion succeeds; otherwise returns `{:fail, reason}`
  at the first failing step.
  """
  @spec run_steps(term(), [map()], map(), keyword()) :: :ok | {:fail, String.t()}
  def run_steps(state, steps, labels, opts \\ []) do
    ctx = initial_context(state, labels, opts)

    Enum.reduce_while(steps, {:ok, ctx}, fn step, {:ok, acc} ->
      case run_step(acc, step) do
        {:ok, next_ctx} -> {:cont, {:ok, next_ctx}}
        {:fail, reason} -> {:halt, {:fail, reason}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:fail, reason} -> {:fail, reason}
    end
  end

  defp initial_context(state, labels, opts) do
    %{
      state: state,
      labels: labels,
      shown_to: %{},
      entered_public_face_up: MapSet.new(),
      ceased_tokens: MapSet.new(),
      auto_ordered_batches: [],
      pending_auto_batches: [],
      self_ordered: [],
      auto_declined_mays: MapSet.new(),
      cast_mode_orders: %{},
      trigger_mode_orders: %{},
      step_choices: nil,
      step_asked: nil,
      asked_players: [],
      event_leak_error: nil,
      valid_card_names: CardStore.valid_names_from_options(opts)
    }
  end

  defp engine_opts(%{valid_card_names: %MapSet{} = names}), do: [valid_card_names: names]
  defp engine_opts(_), do: []

  # Internal test helper for driving an already-paused engine prompt to completion
  # using a raw `choices_map` without running a full scenario step list. Assumes
  # `Projection.omniscient(state).pending_prompt` is non-nil; settles auto-ordered
  # replacements and auto-declined optional actions before checking unused choices.
  @doc false
  def resolve_pending_prompt(state, labels, choices_map, opts \\ []) do
    view = Projection.omniscient(state)
    prompt = view.pending_prompt

    ctx = initial_context(state, labels, opts)

    pool = ChoicePool.new(choices_map)

    case resolve_prompts(ctx, prompt.player_id, prompt, pool, false, :normal) do
      {:ok, %{event_leak_error: msg}, _final_pool} when is_binary(msg) ->
        {:fail, msg}

      {:ok, next_ctx, final_pool} ->
        final_pool =
          final_pool
          |> then(&settle_replacement_order(next_ctx, &1))
          |> then(&settle_auto_declined_mays(next_ctx, &1))

        case ChoicePool.check_all_used(final_pool) do
          :ok -> {:ok, next_ctx.state}
          {:error, msg} -> {:fail, msg}
        end

      {:fail, reason} ->
        {:fail, reason}
    end
  end

  defp run_step(ctx, step) do
    [action] = Map.keys(step) -- ["choices", "asked"]
    val = step[action]
    pool = ChoicePool.new(step["choices"])
    view = Projection.omniscient(ctx.state)
    ctx = %{ctx | step_choices: step["choices"], step_asked: step["asked"], asked_players: []}

    if view.status == :finished and action != "expect" do
      {:fail, "action #{action} attempted after game finished"}
    else
      dispatch_step(ctx, action, val, pool)
    end
  end

  defp dispatch_step(ctx, "expect", val, pool) do
    with :ok <- ChoicePool.check_all_used(pool),
         {:ok, next_labels} <-
           Expectations.check(
             ctx.state,
             val,
             ctx.labels,
             ctx.shown_to,
             ctx.auto_ordered_batches
           ) do
      {:ok, %{ctx | labels: next_labels, shown_to: %{}, entered_public_face_up: MapSet.new()}}
    else
      {:error, msg} -> {:fail, msg}
      {:fail, msg} -> {:fail, msg}
    end
  end

  defp dispatch_step(ctx, "illegal", val, pool), do: run_illegal_step(ctx, val, pool)

  defp dispatch_step(ctx, action, val, pool) do
    case execute_action(
           %{ctx | self_ordered: [], auto_declined_mays: MapSet.new()},
           action,
           val,
           pool,
           :normal
         ) do
      {:ok, next_ctx, next_pool} ->
        finalize_normal_step(next_ctx, next_pool)

      {:rejected, _reason, %{event_leak_error: msg}} when is_binary(msg) ->
        {:fail, msg}

      {:rejected, reason, _next_ctx} ->
        {:fail, "step #{action} rejected by engine: #{inspect(reason)}"}

      {:fail, reason} ->
        {:fail, reason}
    end
  end

  defp finalize_normal_step(%{event_leak_error: msg}, _next_pool) when is_binary(msg) do
    {:fail, msg}
  end

  defp finalize_normal_step(next_ctx, next_pool) do
    settled_pool =
      next_pool
      |> then(&settle_replacement_order(next_ctx, &1))
      |> then(&settle_auto_declined_mays(next_ctx, &1))

    with :ok <- ChoicePool.check_all_used(settled_pool),
         :ok <- check_asked_order(next_ctx) do
      {:ok, next_ctx}
    else
      {:error, msg} -> {:fail, msg}
    end
  end

  defp check_asked_order(%{step_asked: nil}), do: :ok

  defp check_asked_order(%{step_asked: expected_names, asked_players: asked_rev}) do
    actual_names = asked_rev |> Enum.reverse() |> Enum.map(&Atom.to_string/1)

    if actual_names == expected_names do
      :ok
    else
      {:error,
       "asked order mismatch: expected #{inspect(expected_names)}, got #{inspect(actual_names)}"}
    end
  end

  defp record_asked(%{asked_players: asked} = ctx, pid) do
    if pid in asked, do: ctx, else: %{ctx | asked_players: [pid | asked]}
  end

  # --- Illegal step handling ---

  defp run_illegal_step(ctx, inner_map, pool) do
    [{action, val}] = Map.to_list(inner_map)

    case execute_action(ctx, action, val, pool, :illegal) do
      {:rejected, _reason, next_ctx} ->
        finalize_rejected_illegal_step(ctx, next_ctx, action, inner_map)

      {:ok, _next_ctx, _next_pool} ->
        {:fail, "illegal step was accepted by engine: #{inspect(inner_map)}"}

      {:fail, reason} ->
        {:fail, reason}
    end
  end

  defp finalize_rejected_illegal_step(ctx, next_ctx, action, inner_map) do
    # An illegal step must be rejected with no state change. Compare the opaque engine
    # state directly rather than only its projected view so mutations to unprojected
    # internal fields (PRNG, counters, triggers, etc.) cannot escape detection.
    # For `attack` and `block`, passing to reach the declaration step still happens;
    # a rejected declaration leaves that declaration-step state untouched.
    cond do
      is_binary(next_ctx[:event_leak_error]) ->
        {:fail, next_ctx.event_leak_error}

      action in ["attack", "block"] ->
        {:ok, next_ctx}

      next_ctx.state != ctx.state ->
        {:fail, "illegal step modified game state before rejection: #{inspect(inner_map)}"}

      true ->
        # Choices never asked because the engine refused first do not count as unused.
        # Return the baseline `ctx` untouched so a rejected illegal step never leaks
        # `shown_to`, `ceased_tokens`, or other adapter metadata into later steps.
        {:ok, ctx}
    end
  end

  # --- Action dispatch ---

  defp execute_action(ctx, "play_land", label, pool, mode) when is_binary(label) do
    execute_action(ctx, "play_land", %{"card" => label}, pool, mode)
  end

  defp execute_action(ctx, "play_land", %{"card" => label} = spec, pool, mode) do
    view = Projection.omniscient(ctx.state)
    face = Map.get(spec, "face", 1)

    with :ok <- check_allowed_spec_keys(spec, ~w(card face), "play_land"),
         {:ok, pid} <- require_priority(view),
         {:ok, oid} <- resolve_label(view, ctx.labels, label) do
      action = if face == 1, do: {:play_land, oid}, else: {:play_land, oid, %{face: face}}

      outcome =
        case Engine.handle_action(ctx.state, pid, action) do
          {:ok, st, evs} ->
            {:ok, update_ctx(ctx, st, evs), pool}

          {:awaiting_input, p, %Prompt{kind: :choose_play_permission} = pr, st, evs} ->
            resolve_prompts(update_ctx(ctx, st, evs), p, pr, pool, false, mode)

          {:awaiting_input, _p, pr, _st, _evs} when mode == :illegal ->
            {:fail,
             "illegal step was accepted by engine: play_land reached post-commit prompt #{inspect(pr.kind)}"}

          {:awaiting_input, p, pr, st, evs} ->
            resolve_prompts(update_ctx(ctx, st, evs), p, pr, pool, false, mode)

          {:error, reason} ->
            {:rejected, reason, ctx}
        end

      verify_step_legal_actions(
        outcome,
        ctx,
        pid,
        "play_land",
        %{oid: oid, face: face},
        spec,
        mode
      )
    end
  end

  defp execute_action(
         ctx,
         "special",
         %{"card" => label, "action" => action_str} = spec,
         pool,
         mode
       ) do
    view = Projection.omniscient(ctx.state)

    with :ok <- check_allowed_spec_keys(spec, ~w(card action using pay x), "special"),
         {:ok, pid} <- require_priority(view),
         {:ok, oid} <- resolve_label(view, ctx.labels, label),
         {:ok, action_atom} <- parse_special_action(action_str),
         {:ok, using_atom} <- parse_special_using(action_atom, Map.get(spec, "using")) do
      act = new_action_tracker("special", spec, ["pay", "x"])
      special_opts = if is_nil(using_atom), do: %{}, else: %{using: using_atom}

      res =
        Engine.handle_action(ctx.state, pid, {:special_action, oid, action_atom, special_opts})

      outcome = handle_action_result(res, ctx, pid, act, pool, mode)

      verify_step_legal_actions(
        outcome,
        ctx,
        pid,
        "special",
        %{oid: oid, action: action_atom, using: using_atom},
        spec,
        mode
      )
    end
  end

  defp execute_action(ctx, "pass", player_str, pool, mode) do
    pid = Map.fetch!(@player_map, player_str)

    # Forward directly to Engine.handle_action/3 so the engine itself enforces priority (CR 117.1).
    case Engine.handle_action(ctx.state, pid, :pass_priority) do
      {:ok, st, evs} ->
        {:ok, update_ctx(ctx, st, evs), pool}

      {:awaiting_input, _p, pr, _st, _evs} when mode == :illegal ->
        {:fail,
         "illegal step was accepted by engine: pass reached post-commit prompt #{inspect(pr.kind)}"}

      {:awaiting_input, p, pr, st, evs} ->
        resolve_prompts(update_ctx(ctx, st, evs), p, pr, pool, false, mode)

      {:error, reason} ->
        {:rejected, reason, ctx}
    end
  end

  defp execute_action(ctx, "concede", player_str, pool, _mode) do
    pid = Map.fetch!(@player_map, player_str)

    case Engine.handle_action(ctx.state, pid, :concede) do
      {:ok, st, evs} -> {:ok, update_ctx(ctx, st, evs), pool}
      {:error, reason} -> {:rejected, reason, ctx}
    end
  end

  defp execute_action(ctx, "activate", %{"card" => label, "line" => line} = spec, pool, mode) do
    view = action_view(ctx.state, mode)

    with :ok <-
           check_allowed_spec_keys(
             spec,
             ~w(card line ability from mode x targets divide mana pay sacrifice tap),
             "activate"
           ),
         {:ok, pid} <- require_priority(view),
         {:ok, from_eid} <- resolve_from_entity(ctx.labels, spec["from"]) do
      case resolve_label(view, ctx.labels, label) do
        {:ok, oid} ->
          activate_resolved_object(ctx, view, pid, oid, from_eid, spec, pool, mode)

        {:fail, _} = err ->
          handle_missing_activate_label(ctx, view, pid, label, line, mode, err)
      end
    end
  end

  defp execute_action(ctx, "cast", spec, pool, mode) do
    view = Projection.omniscient(ctx.state)

    with :ok <-
           check_allowed_spec_keys(
             spec,
             ~w(card using as with face extra convoke improvise delve mode kicked squad x targets divide pay),
             "cast"
           ),
         {:ok, pid} <- require_priority(view),
         {:ok, oid} <- resolve_label(view, ctx.labels, spec["card"]),
         {:ok, using_method} <- parse_cast_using(spec["using"]),
         {:ok, as_type} <- parse_cast_as(spec["as"]),
         {:ok, extra_list} <- parse_cast_extra(Map.get(spec, "extra", [])),
         {:ok, with_oid} <- resolve_optional_with(view, ctx.labels, spec["with"]) do
      face = Map.get(spec, "face", 1)

      act =
        new_action_tracker("cast", spec, [
          "using",
          "as",
          "with",
          "face",
          "extra",
          "convoke",
          "improvise",
          "delve",
          "mode",
          "kicked",
          "squad",
          "x",
          "targets",
          "divide",
          "pay"
        ])
        |> maybe_mark_consumed("using")
        |> maybe_mark_consumed("as")
        |> maybe_mark_consumed("with")
        |> maybe_mark_consumed("face")
        |> maybe_mark_consumed("extra")

      # Omitting `using` requires `:normal` mana-cost casting rather than matching alternative
      # costs; `with` passes the live public `object_id` of the permission source (never `entity_id`).
      cast_opts =
        %{using: using_method, face: face, extra: extra_list}
        |> maybe_put(:as, as_type)
        |> maybe_put(:with, with_oid)
        |> maybe_put_targets_provided(spec)
        |> maybe_put_requested_helpers(spec)

      res = Engine.handle_action(ctx.state, pid, {:cast_spell, oid, cast_opts})
      outcome = handle_action_result(res, ctx, pid, act, pool, mode)

      verify_step_legal_actions(
        outcome,
        ctx,
        pid,
        "cast",
        %{oid: oid, using: using_method, with: with_oid, as: as_type, face: face},
        spec,
        mode
      )
    end
  end

  defp execute_action(ctx, "attack", attack_spec, pool, mode) do
    # Passing to reach the declare attackers step (CR 508.1) still happens under `illegal`.
    with {:ok, ctx_at_prompt, pool} <- pass_until_prompt(ctx, :declare_attackers, pool),
         view = action_view(ctx_at_prompt.state, mode),
         prompt = view.pending_prompt,
         {:ok, answer_map} <-
           build_attacker_answer(view, ctx_at_prompt.labels, prompt.player_id, attack_spec) do
      submit_declaration_response(
        ctx_at_prompt,
        prompt.player_id,
        answer_map,
        pool,
        mode,
        "attack"
      )
    end
  end

  defp execute_action(ctx, "block", block_spec, pool, mode) do
    with {:ok, ctx_at_prompt, pool} <- pass_until_prompt(ctx, :declare_blockers, pool),
         view = action_view(ctx_at_prompt.state, mode),
         prompt = view.pending_prompt,
         {:ok, answer_map} <- build_blocker_answer(view, ctx_at_prompt.labels, block_spec) do
      submit_declaration_response(
        ctx_at_prompt,
        prompt.player_id,
        answer_map,
        pool,
        mode,
        "block"
      )
    end
  end

  defp execute_action(ctx, "pass_until", "stack_empty", pool, mode) do
    case maybe_begin_game(ctx, pool, mode) do
      {:ok, next_ctx, next_pool} -> pass_until_stack_empty(next_ctx, next_pool, mode, 0)
      other -> other
    end
  end

  defp execute_action(ctx, "pass_until", step_str, pool, mode) do
    target = Map.fetch!(@step_target_map, step_str)
    view = Projection.omniscient(ctx.state)

    if view.status == :pregame do
      begin_game_for_step(ctx, target, pool, mode)
    else
      pass_until_step(ctx, target, pool, false, mode, 0)
    end
  end

  defp action_view(state, :illegal) do
    view = Projection.omniscient(state)
    %{view | entity_to_object: Map.merge(Projection.phased_out_ids(state), view.entity_to_object)}
  end

  defp action_view(state, _mode), do: Projection.omniscient(state)

  defp activate_resolved_object(
         ctx,
         view,
         pid,
         oid,
         from_eid,
         %{"line" => line} = spec,
         pool,
         mode
       ) do
    ab_id = find_ability_id_for_line(view, oid, line, from_eid, Map.get(spec, "ability", 1))

    act =
      new_action_tracker("activate", spec, [
        "mode",
        "x",
        "targets",
        "divide",
        "mana",
        "pay",
        "sacrifice",
        "tap"
      ])

    res = Engine.handle_action(ctx.state, pid, {:activate_ability, oid, ab_id})

    outcome =
      case res do
        {:error, {:unknown_ability, _}} when mode == :illegal ->
          # Losing printed abilities is a valid negative probe. A grant must resolve
          # against its named source, even when the recipient has a line of its own.
          index = Map.get(spec, "ability", 1)

          cond do
            Enum.any?(
              Map.get(Map.get(view.objects, oid, %{}), :abilities, []),
              &Map.get(&1, :copy_added?, false)
            ) ->
              {:fail, "unresolved copy ability at line #{line}"}

            is_nil(from_eid) and Projection.printed_activation?(ctx.state, oid, line, index) ->
              handle_action_result(res, ctx, pid, act, pool, mode)

            true ->
              {:fail,
               "unresolved activation #{inspect(Map.take(spec, ~w(card line from ability)))}"}
          end

        _ ->
          handle_action_result(res, ctx, pid, act, pool, mode)
      end

    verify_step_legal_actions(
      outcome,
      ctx,
      pid,
      "activate",
      %{oid: oid, ab_id: ab_id},
      spec,
      mode
    )
  end

  defp verify_step_legal_actions({:ok, _, _} = ok, ctx, pid, kind, match_info, _raw_spec, :normal) do
    case Checks.assert_legal_listed(ctx.state, pid, kind, match_info) do
      :ok -> ok
      {:fail, _} = fail -> fail
    end
  end

  defp verify_step_legal_actions(
         {:rejected, _, _} = rejected,
         ctx,
         pid,
         kind,
         match_info,
         raw_spec,
         :illegal
       ) do
    case Checks.assert_bare_illegal_unlisted(
           ctx.state,
           pid,
           kind,
           match_info,
           raw_spec,
           ctx[:step_choices]
         ) do
      :ok -> rejected
      {:fail, _} = fail -> fail
    end
  end

  defp verify_step_legal_actions(other, _ctx, _pid, _kind, _match_info, _raw_spec, _mode),
    do: other

  # CR 111.7 / CR 704.5d: Under `illegal`, allow referencing a token that already ceased
  # to exist by sending a guaranteed-absent object ID so the engine itself rejects it.
  defp handle_missing_activate_label(ctx, view, pid, label, line, :illegal, err) do
    if ceased_token_label?(ctx, view, label) do
      missing_oid = (view.objects |> Map.keys() |> Enum.max(fn -> 0 end)) + 1

      case Engine.handle_action(ctx.state, pid, {:activate_ability, missing_oid, {:line, line}}) do
        {:error, reason} -> {:rejected, reason, ctx}
        _ -> err
      end
    else
      err
    end
  end

  defp handle_missing_activate_label(_ctx, _view, _pid, _label, _line, _mode, err), do: err

  defp ceased_token_label?(ctx, view, label) do
    case Map.fetch(ctx.labels, label) do
      {:ok, eid} ->
        MapSet.member?(Map.get(ctx, :ceased_tokens, MapSet.new()), eid) or
          MapSet.member?(Map.get(view, :ceased_token_entities, MapSet.new()), eid)

      :error ->
        false
    end
  end

  defp submit_declaration_response(ctx_at_prompt, pid, answer_map, pool, mode, step_name) do
    case Engine.handle_action(ctx_at_prompt.state, pid, {:respond, answer_map}) do
      {:ok, st, evs} ->
        {:ok, update_ctx(ctx_at_prompt, st, evs), pool}

      {:awaiting_input, _p, pr, _st, _evs} when mode == :illegal ->
        {:fail,
         "illegal step was accepted by engine: #{step_name} reached post-commit prompt #{inspect(pr.kind)}"}

      {:awaiting_input, p, pr, st, evs} ->
        resolve_prompts(update_ctx(ctx_at_prompt, st, evs), p, pr, pool, false, mode)

      {:error, reason} ->
        # Return ctx_at_prompt because pre-declaration priority passes still took effect.
        {:rejected, reason, ctx_at_prompt}
    end
  end

  defp begin_game_for_step(ctx, target, pool, mode) do
    case Projection.omniscient(ctx.state).pending_prompt do
      %Prompt{} = prompt ->
        resolve_pregame_prompt_for_step(ctx, prompt.player_id, prompt, target, pool, mode)

      nil ->
        begin_game_without_prompt(ctx, target, pool, mode)
    end
  end

  defp begin_game_without_prompt(ctx, target, pool, mode) do
    case Engine.begin_game(ctx.state) do
      {:ok, st, evs} ->
        continue_to_target_step(update_ctx(ctx, st, evs), target, pool, mode)

      {:awaiting_input, p, pr, st, evs} ->
        resolve_pregame_prompt_for_step(update_ctx(ctx, st, evs), p, pr, target, pool, mode)

      {:error, reason} ->
        {:rejected, reason, ctx}
    end
  end

  defp resolve_pregame_prompt_for_step(ctx, pid, prompt, target, pool, mode) do
    case resolve_prompts(ctx, pid, prompt, pool, true, mode) do
      {:ok, next_ctx, next_pool} -> continue_to_target_step(next_ctx, target, next_pool, mode)
      other -> other
    end
  end

  defp continue_to_target_step(next_ctx, target, next_pool, mode) do
    if reached_step?(Projection.omniscient(next_ctx.state), target) do
      {:ok, next_ctx, next_pool}
    else
      pass_until_step(next_ctx, target, next_pool, true, mode, 0)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp maybe_mark_consumed(act, key) do
    if Map.has_key?(act.spec, key), do: mark_consumed(act, key), else: act
  end

  defp new_action_tracker(name, spec, tracked_keys, nested? \\ false) do
    %{
      name: name,
      spec: spec,
      tracked_keys: tracked_keys,
      consumed: %{},
      target_cursor: 0,
      mode_target_queues: nil,
      nested?: nested?
    }
  end

  defp mark_consumed(act, key) do
    %{act | consumed: Map.put(act.consumed, key, true)}
  end

  defp check_unused_action_keys(%{
         name: name,
         spec: spec,
         tracked_keys: keys,
         consumed: consumed,
         target_cursor: cursor,
         mode_target_queues: mode_queues
       }) do
    unused =
      Enum.filter(keys, fn k ->
        Map.has_key?(spec, k) and not Map.has_key?(consumed, k) and
          not (k == "pay" and spec[k] == []) and
          not (k == "targets" and empty_fused_targets?(spec))
      end)

    unused =
      if extra_targets_remaining?(spec, consumed, cursor, mode_queues),
        do: unused ++ ["targets (extra entries)"],
        else: unused

    if unused == [] do
      :ok
    else
      {:fail, "unused answer(s) on #{name}: #{Enum.join(unused, ", ")}"}
    end
  end

  defp extra_targets_remaining?(_spec, _consumed, _cursor, mode_queues) when is_list(mode_queues),
    do: mode_queues != []

  defp extra_targets_remaining?(%{"targets" => targets}, %{"targets" => _}, cursor, nil)
       when is_list(targets),
       do: cursor < length(targets)

  defp extra_targets_remaining?(_spec, _consumed, _cursor, _mode_queues), do: false

  # --- Action-level prompt loop (CR 601.2b/c/g, CR 602.2, CR 734.1) ---

  defp respond_action(ctx, pid, answer, act, pool, mode) do
    case Engine.handle_action(ctx.state, pid, {:respond, answer}) do
      {:error, reason} -> cancel_action_in_engine(ctx, pid, reason)
      res -> handle_action_result(res, ctx, pid, act, pool, mode)
    end
  end

  defp verify_action_keys(_act, :illegal), do: :ok
  defp verify_action_keys(act, _mode), do: check_unused_action_keys(act)

  defp handle_action_result({:ok, st, evs}, ctx, _pid, act, pool, mode) do
    next_ctx = update_ctx(ctx, st, evs)

    target =
      if act.nested?,
        do: Preme.Prompt.StackContext.action_id(ctx.state.pending_prompt),
        else: nil

    with false <- Events.cancelled?(evs, target),
         :ok <- verify_action_keys(act, mode) do
      if act.nested?, do: {:nested_done_ok, next_ctx, pool}, else: {:ok, next_ctx, pool}
    else
      true -> finish_cancel_outcome(next_ctx, :action_cancelled)
      {:fail, _} = f -> f
    end
  end

  defp handle_action_result({:error, reason}, ctx, _pid, _act, _pool, _mode) do
    {:rejected, reason, ctx}
  end

  defp handle_action_result(
         {:awaiting_input, p, %Prompt{kind: :choose_cast_from_exile} = pr, st, evs},
         ctx,
         _pid,
         %{nested?: true} = act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)

    case verify_action_keys(act, mode) do
      :ok -> {:nested_next, next_ctx, p, pr, pool}
      {:fail, _} = f -> f
    end
  end

  defp handle_action_result(
         {:awaiting_input, pid,
          %Prompt{kind: :choose_modes, options: %{source_kind: sk}} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       )
       when sk in [:spell, :activated_ability] do
    handle_action_choose_modes(update_ctx(ctx, st, evs), pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_cast_plan} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    handle_action_choose_cast_plan(update_ctx(ctx, st, evs), pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_additional_cost} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    handle_action_choose_additional_cost(next_ctx, pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_squad}, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    answer = Map.get(act.spec, "squad", 0)
    next = maybe_mark_consumed(act, "squad")
    respond_action(update_ctx(ctx, st, evs), pid, answer, next, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_kicker}, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    answer = Map.get(act.spec, "kicked", false)
    next_act = if Map.has_key?(act.spec, "kicked"), do: mark_consumed(act, "kicked"), else: act

    case Engine.handle_action(next_ctx.state, pid, {:respond, answer}) do
      {:error, reason} -> cancel_action_in_engine(next_ctx, pid, reason)
      res -> handle_action_result(res, next_ctx, pid, next_act, pool, mode)
    end
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_buyback}, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    extra = Map.get(act.spec, "extra", [])
    answer = is_list(extra) and "buyback" in extra
    next_act = maybe_mark_consumed(act, "extra")

    case Engine.handle_action(next_ctx.state, pid, {:respond, answer}) do
      {:error, reason} -> cancel_action_in_engine(next_ctx, pid, reason)
      res -> handle_action_result(res, next_ctx, pid, next_act, pool, mode)
    end
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_x} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    handle_action_choose_x(next_ctx, pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_hybrid} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    alternatives = prompt.options.alternatives

    if mode == :illegal do
      branch_illegal_action_prompt(next_ctx, pid, alternatives, act, pool)
    else
      # CR 601.2b / CR 107.4e: Prefer non-hybrid equivalents that spend mana already in
      # the player's mana pool first, breaking ties by smallest remaining deficit.
      view = Projection.omniscient(next_ctx.state)
      pool_map = view.players |> Map.fetch!(pid) |> Map.get(:mana_pool, %{})
      ordered = sort_hybrid_alternatives_for_pool(alternatives, pool_map)

      try_action_prompt_answers(
        next_ctx,
        pid,
        ordered,
        act,
        pool,
        mode,
        :no_payable_hybrid_choice
      )
    end
  end

  defp handle_action_result(
         {:awaiting_input, pid,
          %Prompt{kind: :choose_targets, options: %{source_kind: sk}} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       )
       when sk in [:spell, :activated_ability] do
    next_ctx = update_ctx(ctx, st, evs)
    handle_action_choose_targets(next_ctx, pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid,
          %Prompt{kind: :divide_among_targets, options: %{source_kind: sk}} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       )
       when sk in [:spell, :activated_ability] do
    next_ctx = update_ctx(ctx, st, evs)
    handle_action_divide_among_targets(next_ctx, pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :pay_mana} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    next_act = if Map.has_key?(act.spec, "pay"), do: mark_consumed(act, "pay"), else: act
    handle_mana_payment(next_ctx, pid, prompt, next_act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :pay_cost_objects} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    handle_action_pay_cost_objects(next_ctx, pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :remove_counters} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    handle_action_remove_counters(next_ctx, pid, prompt, act, pool, mode)
  end

  defp handle_action_result(
         {:awaiting_input, pid, %Prompt{kind: :choose_mana} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)
    next_act = if Map.has_key?(act.spec, "mana"), do: mark_consumed(act, "mana"), else: act
    handle_activate_choose_mana(next_ctx, pid, prompt, next_act, pool, mode)
  end

  # CR 404.3: A mana ability's cost can put two or more cards into a graveyard at the
  # same time, so this prompt can arrive while an action is still open. The cards belong
  # to their owner (who may not be the acting player), and the open action tracker `act`
  # must remain live so its own answers (`mana`, `targets`, etc.) are still checked.
  defp handle_action_result(
         {:awaiting_input, prompt_pid, %Prompt{kind: :order_graveyard_cards} = prompt, st, evs},
         ctx,
         pid,
         act,
         pool,
         mode
       ) do
    next_ctx = update_ctx(ctx, st, evs)

    with {:ok, next_pool, answer} <-
           CardOrder.answer(next_ctx, prompt_pid, prompt, pool) do
      case Engine.handle_action(next_ctx.state, prompt_pid, {:respond, answer}) do
        {:ok, st2, evs2} ->
          handle_action_result({:ok, st2, evs2}, next_ctx, pid, act, next_pool, mode)

        {:awaiting_input, next_pid, next_pr, st2, evs2} ->
          handle_action_result(
            {:awaiting_input, next_pid, next_pr, st2, evs2},
            next_ctx,
            pid,
            act,
            next_pool,
            mode
          )

        {:error, reason} ->
          {:fail, "prompt response rejected: #{inspect(reason)}"}
      end
    end
  end

  defp handle_action_result({:awaiting_input, p, pr, st, evs}, ctx, _pid, act, pool, mode) do
    next_ctx = update_ctx(ctx, st, evs)

    if mode == :illegal do
      {:fail,
       "illegal step was accepted by engine: #{act.name} reached post-commit prompt #{inspect(pr.kind)}"}
    else
      with :ok <- check_unused_action_keys(act) do
        finish_action_to_prompt(next_ctx, p, pr, act, pool, mode)
      end
    end
  end

  defp finish_action_to_prompt(next_ctx, p, pr, %{nested?: true}, pool, _mode),
    do: {:nested_done_prompt, next_ctx, p, pr, pool}

  defp finish_action_to_prompt(next_ctx, p, pr, _act, pool, mode),
    do: resolve_prompts(next_ctx, p, pr, pool, false, mode)

  defp handle_action_choose_modes(next_ctx, pid, prompt, act, pool, mode) do
    if Map.has_key?(act.spec, "mode") do
      respond_explicit_modes(next_ctx, pid, prompt, act, pool, mode)
    else
      choose_modes_default(next_ctx, pid, prompt.options, act, pool, mode)
    end
  end

  defp respond_explicit_modes(next_ctx, pid, prompt, act, pool, mode) do
    raw_mode = act.spec["mode"]
    consumed_act = mark_consumed(act, "mode")

    if is_list(raw_mode) do
      respond_explicit_mode_list(next_ctx, pid, prompt, raw_mode, consumed_act, pool, mode)
    else
      respond_action(next_ctx, pid, raw_mode, consumed_act, pool, mode)
    end
  end

  defp respond_explicit_mode_list(next_ctx, pid, prompt, mode_list, act, pool, mode) do
    tracked_ctx = record_cast_mode_order(next_ctx, prompt.options, mode_list)

    case Engine.handle_action(tracked_ctx.state, pid, {:respond, mode_list}) do
      {:error, reason} ->
        cancel_action_in_engine(tracked_ctx, pid, reason)

      res ->
        continue_after_mode_list(res, tracked_ctx, pid, prompt, mode_list, act, pool, mode)
    end
  end

  defp record_cast_mode_order(ctx, opts, mode_list) do
    case Map.get(opts, :spell_id) || Map.get(opts, :ability_stack_id) do
      oid when is_integer(oid) ->
        %{ctx | cast_mode_orders: Map.put(ctx.cast_mode_orders, oid, mode_list)}

      _ ->
        ctx
    end
  end

  defp continue_after_mode_list(res, ctx, pid, prompt, mode_list, act, pool, mode) do
    case Map.fetch(act.spec, "targets") do
      :error ->
        handle_action_result(res, ctx, pid, act, pool, mode)

      {:ok, raw_targets} ->
        apply_mode_list_targets(res, ctx, pid, {prompt, mode_list, raw_targets}, act, pool, mode)
    end
  end

  defp apply_mode_list_targets(res, ctx, pid, {prompt, mode_list, raw_targets}, act, pool, mode) do
    case TargetSlots.mode_queues(prompt.options.modes, mode_list, raw_targets) do
      {:ok, []} ->
        next_act = %{mark_consumed(act, "targets") | mode_target_queues: []}
        handle_action_result(res, ctx, pid, next_act, pool, mode)

      {:ok, queues} ->
        next_act = %{act | mode_target_queues: queues}
        handle_action_result(res, ctx, pid, next_act, pool, mode)

      {:error, {:targets_for_targetless_mode, msg}} ->
        reject_or_fail_mode_targets(mode, msg, ctx, pid)

      {:error, {:malformed, msg}} ->
        {:fail, msg}
    end
  end

  defp reject_or_fail_mode_targets(:illegal, _msg, ctx, pid),
    do: cancel_action_in_engine(ctx, pid, :targets_for_targetless_mode)

  defp reject_or_fail_mode_targets(_mode, msg, _ctx, _pid), do: {:fail, msg}

  defp choose_modes_default(next_ctx, pid, opts, act, pool, mode) do
    legal = opts.legal_modes
    min_m = opts.min
    max_m = opts.max
    allow_rep? = Map.get(opts, :allow_repeat?, false)

    cond do
      min_m == max_m and not allow_rep? and length(legal) == min_m ->
        respond_action(next_ctx, pid, legal, act, pool, mode)

      mode == :illegal ->
        branch_illegal_action_prompt(
          next_ctx,
          pid,
          enumerate_mode_answers(legal, min_m, max_m, allow_rep?),
          act,
          pool
        )

      true ->
        {:fail, "unanswered choose_modes prompt on #{act.name}: missing mode"}
    end
  end

  defp enumerate_mode_answers(legal, min_m, max_m, true) do
    if min_m <= max_m do
      for k <- min_m..max_m, combo <- combinations_with_replacement(legal, k), do: combo
    else
      []
    end
  end

  defp enumerate_mode_answers(legal, min_m, max_m, false) do
    upper = min(max_m, length(legal))

    if min_m <= upper do
      for k <- min_m..upper, combo <- combinations(legal, k), do: combo
    else
      []
    end
  end

  defp combinations_with_replacement(_list, 0), do: [[]]
  defp combinations_with_replacement([], _k), do: []

  defp combinations_with_replacement([h | t] = list, k) when k > 0 do
    with_h = for rest <- combinations_with_replacement(list, k - 1), do: [h | rest]
    with_h ++ combinations_with_replacement(t, k)
  end

  defp handle_action_choose_cast_plan(next_ctx, pid, prompt, act, pool, mode) do
    view = Projection.omniscient(next_ctx.state)

    with {:ok, using_method} <- parse_cast_using(act.spec["using"]),
         {:ok, as_type} <- parse_cast_as(act.spec["as"]),
         {:ok, with_oid} <- resolve_optional_with(view, next_ctx.labels, act.spec["with"]) do
      next_act =
        act
        |> maybe_mark_consumed("using")
        |> maybe_mark_consumed("as")
        |> maybe_mark_consumed("with")

      filter_using? = Map.has_key?(act.spec, "using") or not act.nested?

      filtered =
        filter_cast_plans(prompt.options.plans, filter_using?, using_method, as_type, with_oid)

      select_cast_plan(next_ctx, pid, filtered, next_act, pool, mode)
    end
  end

  defp filter_cast_plans(plans, filter_using?, using_method, as_type, with_oid) do
    plans
    |> filter_plans_by_using(filter_using?, using_method)
    |> filter_plans_by_as_type(as_type)
    |> filter_plans_by_with_oid(with_oid)
  end

  defp filter_plans_by_using(plans, true, using_method),
    do: Enum.filter(plans, &(&1.using == using_method))

  defp filter_plans_by_using(plans, false, _using_method), do: plans

  defp filter_plans_by_as_type(plans, nil), do: plans

  defp filter_plans_by_as_type(plans, as_type),
    do: Enum.filter(plans, &(get_in(&1, [:permission_source, :as_type]) == as_type))

  defp filter_plans_by_with_oid(plans, nil), do: plans

  defp filter_plans_by_with_oid(plans, with_oid) do
    Enum.filter(plans, fn plan ->
      match?(%{permission_source: %{object_id: ^with_oid}}, plan) or
        match?(%{flash_source: %{object_id: ^with_oid}}, plan)
    end)
  end

  defp select_cast_plan(_next_ctx, _pid, [], act, _pool, _mode) do
    {:fail,
     "engine offered choose_cast_plan with no plan matching requested using/as/with on #{act.name}"}
  end

  defp select_cast_plan(next_ctx, pid, filtered, next_act, pool, :illegal) do
    branch_illegal_action_prompt(next_ctx, pid, Enum.map(filtered, & &1.id), next_act, pool)
  end

  defp select_cast_plan(next_ctx, pid, [single], next_act, pool, mode) do
    respond_action(next_ctx, pid, single.id, next_act, pool, mode)
  end

  defp select_cast_plan(next_ctx, pid, filtered, next_act, pool, mode) do
    distinct_perm =
      filtered
      |> Enum.map(&{get_in(&1, [:permission_source, :as_type]), Map.get(&1, :permission_source)})
      |> Enum.uniq()

    distinct_flash = filtered |> Enum.map(&Map.get(&1, :flash_source)) |> Enum.uniq()
    distinct_costs = filtered |> Enum.map(&cast_plan_cost_key/1) |> Enum.uniq()

    cond do
      length(distinct_perm) > 1 ->
        # Outside `illegal`, never guess among distinct `as_type` or `permission_source`
        # cast plans — the scenario must disambiguate them via `as` or `with`.
        {:fail,
         "ambiguous choose_cast_plan prompt on #{next_act.name}: #{length(distinct_perm)} distinct permission/type plans match"}

      length(distinct_costs) > 1 ->
        try_distinct_cost_cast_plans(next_ctx, pid, filtered, next_act, pool, mode)

      length(distinct_flash) > 1 ->
        # Two equal-cost flash sources (e.g. the card's own flash and a permanent that grants it)
        # must be disambiguated via `with`.
        {:fail,
         "ambiguous choose_cast_plan prompt on #{next_act.name}: #{length(distinct_flash)} distinct flash plans match"}

      true ->
        select_same_source_cast_plan(next_ctx, pid, filtered, next_act, pool, mode)
    end
  end

  defp select_same_source_cast_plan(next_ctx, pid, filtered, next_act, pool, mode) do
    matching_ids = Enum.map(filtered, & &1.id)

    try_action_prompt_answers(
      next_ctx,
      pid,
      matching_ids,
      next_act,
      pool,
      mode,
      :invalid_cast_plan
    )
  end

  defp cast_plan_cost_key(p) do
    {Map.get(p, :base_mana), Map.get(p, :additional_mana), Map.get(p, :non_mana),
     Map.get(p, :mana_of_any_type?, false)}
  end

  defp cast_plan_disambiguation_key(p) do
    {cast_plan_cost_key(p), Map.get(p, :flash_source),
     Map.get(p, :cast_with_self_flash_sac?, false), Map.get(p, :using)}
  end

  defp try_distinct_cost_cast_plans(next_ctx, pid, filtered, next_act, pool, mode) do
    # When multiple distinct-cost plans share a casting method (such as two flashback
    # costs on one card), probe each plan: only `{:rejected, _, _}` counts as unpayable,
    # while any `{:fail, _}` (unanswered question, unused choice, leak) propagates immediately.
    results =
      Enum.map(filtered, fn p ->
        {p, respond_action(next_ctx, pid, p.id, next_act, pool, mode)}
      end)

    case Enum.find_value(results, &extract_plan_fail/1) do
      {:fail, _} = fail -> fail
      nil -> resolve_distinct_cost_successes(next_ctx, pid, results, next_act)
    end
  end

  defp extract_plan_fail({_p, {:fail, _} = f}), do: f

  defp extract_plan_fail({_p, {:rejected, _reason, %{event_leak_error: msg}}})
       when is_binary(msg),
       do: {:fail, msg}

  defp extract_plan_fail(_), do: nil

  defp resolve_distinct_cost_successes(next_ctx, pid, results, act) do
    successes = Enum.filter(results, &cast_plan_succeeded?(&1, act.nested?))

    unique_identities =
      successes |> Enum.map(fn {p, _} -> cast_plan_disambiguation_key(p) end) |> Enum.uniq()

    same_explicit_using? =
      Map.has_key?(act.spec, "using") and all_same_explicit_using?(successes)

    cond do
      length(unique_identities) == 1 or same_explicit_using? ->
        [{_p, ok_res} | _] = successes
        ok_res

      length(unique_identities) > 1 ->
        {:fail,
         "ambiguous choose_cast_plan prompt on #{act.name}: #{length(unique_identities)} distinct plans are payable"}

      true ->
        fallback_cast_plan_error(next_ctx, pid, List.last(results))
    end
  end

  defp all_same_explicit_using?([]), do: false

  defp all_same_explicit_using?([{first, _} | _] = successes) do
    first_using = Map.get(first, :using)
    first_flash = Map.get(first, :flash_source)
    first_sac? = Map.get(first, :cast_with_self_flash_sac?, false)

    first_using in [:flashback, :retrace, :jump_start, :without_paying, :alternative, :bestow] and
      Enum.all?(successes, fn {p, _} ->
        Map.get(p, :using) == first_using and
          Map.get(p, :flash_source) == first_flash and
          Map.get(p, :cast_with_self_flash_sac?, false) == first_sac?
      end)
  end

  defp cast_plan_succeeded?({_p, {:ok, _, _}}, _nested?), do: true
  defp cast_plan_succeeded?({_p, {:nested_done_ok, _, _}}, true), do: true
  defp cast_plan_succeeded?({_p, {:nested_next, _, _, _, _}}, true), do: true
  defp cast_plan_succeeded?({_p, {:nested_done_prompt, _, _, _, _}}, true), do: true
  defp cast_plan_succeeded?(_, _nested?), do: false

  defp fallback_cast_plan_error(_next_ctx, _pid, {_p, err}), do: err

  defp fallback_cast_plan_error(next_ctx, pid, nil),
    do: cancel_action_in_engine(next_ctx, pid, :invalid_cast_plan)

  defp try_action_prompt_answers(ctx, pid, answers, act, pool, mode, empty_reason) do
    Enum.reduce_while(answers, {:rejected, empty_reason, ctx}, fn ans, _acc ->
      case respond_action(ctx, pid, ans, act, pool, mode) do
        {:rejected, _reason, %{event_leak_error: msg}} when is_binary(msg) ->
          {:halt, {:fail, msg}}

        {:rejected, reason, rej_ctx} ->
          {:cont, {:rejected, reason, rej_ctx}}

        other ->
          {:halt, other}
      end
    end)
  end

  defp sort_hybrid_alternatives_for_pool(alternatives, pool_map) when map_size(pool_map) == 0,
    do: alternatives

  defp sort_hybrid_alternatives_for_pool(alternatives, pool_map) do
    pool_total = pool_map |> Map.values() |> Enum.sum()

    Enum.sort_by(alternatives, fn alt ->
      used_specific =
        Enum.reduce([:W, :U, :B, :R, :G, :C], 0, fn mt, acc ->
          acc + min(Map.get(alt, mt, 0), Map.get(pool_map, mt, 0))
        end)

      rem_pool = max(pool_total - used_specific, 0)
      used_generic = min(Map.get(alt, :generic, 0), rem_pool)
      pool_used = used_specific + used_generic
      deficit = max(ManaCost.mana_value(alt) - pool_used, 0)
      {-pool_used, deficit}
    end)
  end

  defp branch_illegal_action_prompt(_ctx, _pid, [], act, _pool) do
    {:fail,
     "illegal action prompt on #{act.name} produced zero candidate answers to test against engine"}
  end

  defp branch_illegal_action_prompt(ctx, pid, answers, act, pool) do
    Enum.reduce_while(answers, {:rejected, :all_branches_rejected, ctx}, fn ans, _acc ->
      test_illegal_action_answer(ctx, pid, ans, act, pool)
    end)
    |> case do
      {:rejected, reason, rej_ctx} -> cancel_action_in_engine(rej_ctx, pid, reason)
      other -> other
    end
  end

  defp test_illegal_action_answer(ctx, pid, ans, act, pool) do
    case Engine.handle_action(ctx.state, pid, {:respond, ans}) do
      {:error, reason} ->
        {:cont, {:rejected, reason, ctx}}

      res ->
        classify_illegal_branch_result(
          handle_action_result(res, ctx, pid, act, pool, :illegal),
          ctx
        )
    end
  end

  defp classify_illegal_branch_result({:rejected, _reason, %{event_leak_error: msg}}, _ctx)
       when is_binary(msg),
       do: {:halt, {:fail, msg}}

  defp classify_illegal_branch_result({:rejected, reason, _}, ctx),
    do: {:cont, {:rejected, reason, ctx}}

  defp classify_illegal_branch_result({:fail, msg}, _ctx), do: {:halt, {:fail, msg}}
  defp classify_illegal_branch_result(accepted, _ctx), do: {:halt, accepted}

  defp handle_action_choose_additional_cost(ctx, pid, prompt, act, pool, mode) do
    with {:ok, pool} <-
           maybe_test_illegal_choice(ctx, pid, pool, "option", &translate_additional_cost_opt/1) do
      case ChoicePool.pop_legal(pool, pid, "option") do
        {:ok, raw_opt, next_pool} ->
          respond_additional_cost_opt(ctx, pid, raw_opt, act, next_pool, mode)

        :none ->
          choose_additional_cost_default(ctx, pid, prompt, act, pool, mode)
      end
    end
  end

  defp respond_additional_cost_opt(ctx, pid, raw_opt, act, next_pool, mode) do
    with {:ok, opt_atom} <- translate_additional_cost_opt(raw_opt) do
      respond_action(ctx, pid, opt_atom, act, next_pool, mode)
    end
  end

  defp translate_additional_cost_opt("offspring"), do: {:ok, :offspring}
  defp translate_additional_cost_opt("conspire"), do: {:ok, :conspire}
  defp translate_additional_cost_opt("casualty"), do: {:ok, :casualty}
  defp translate_additional_cost_opt("decline"), do: {:ok, :decline}
  defp translate_additional_cost_opt("sacrifice"), do: {:ok, :sacrifice}
  defp translate_additional_cost_opt("pay"), do: {:ok, :pay}
  defp translate_additional_cost_opt("discard"), do: {:ok, :discard}
  defp translate_additional_cost_opt("pay_life"), do: {:ok, :pay_life}
  defp translate_additional_cost_opt("exile"), do: {:ok, :exile}
  defp translate_additional_cost_opt("reveal"), do: {:ok, :reveal}
  defp translate_additional_cost_opt("return"), do: {:ok, :return}
  defp translate_additional_cost_opt("put_counter"), do: {:ok, :put_counter}

  defp translate_additional_cost_opt(other),
    do: {:fail, "unsupported option choice: #{inspect(other)}"}

  defp choose_additional_cost_default(ctx, pid, prompt, act, pool, mode) do
    choice_ids = Enum.map(prompt.options.choices, & &1.id)

    cond do
      mode == :illegal ->
        branch_illegal_action_prompt(ctx, pid, choice_ids, act, pool)

      match?([_only], choice_ids) ->
        respond_action(ctx, pid, hd(choice_ids), act, pool, mode)

      true ->
        {:fail, "unanswered choose_additional_cost prompt on #{act.name}: missing option"}
    end
  end

  defp handle_action_choose_x(ctx, pid, prompt, act, pool, mode) do
    if Map.has_key?(act.spec, "x") do
      respond_action(ctx, pid, act.spec["x"], mark_consumed(act, "x"), pool, mode)
    else
      choose_x_default(ctx, pid, prompt.options, act, pool, mode)
    end
  end

  defp choose_x_default(ctx, pid, opts, act, pool, mode) do
    min_x = Map.get(opts, :min, 0)
    max_x = Map.get(opts, :max)

    cond do
      min_x == 0 and max_x == 0 ->
        respond_action(ctx, pid, 0, act, pool, mode)

      mode == :illegal ->
        branch_illegal_x(ctx, pid, opts, min_x, max_x, act, pool)

      true ->
        {:fail, "unanswered choose_x prompt on #{act.name}: missing x"}
    end
  end

  defp branch_illegal_x(ctx, pid, _opts, min_x, max_x, act, pool) when is_integer(max_x) do
    values = if min_x <= max_x, do: Enum.to_list(min_x..max_x), else: []
    branch_illegal_action_prompt(ctx, pid, values, act, pool)
  end

  defp branch_illegal_x(ctx, pid, opts, min_x, _max_x, act, pool) do
    case illegal_x_ceiling(ctx, pid, opts) do
      {:ok, ceiling} ->
        branch_illegal_action_prompt(
          ctx,
          pid,
          Enum.to_list(min_x..max(min_x, ceiling)),
          act,
          pool
        )

      :unbounded ->
        {:fail, "unbounded choose_x prompt under illegal on #{act.name}: specify x explicitly"}
    end
  end

  defp handle_action_pay_cost_objects(
         ctx,
         pid,
         %Prompt{options: %{mode: :min_total_power} = opts},
         act,
         pool,
         mode
       ) do
    view = Projection.omniscient(ctx.state)
    cost_key = Atom.to_string(opts.cost_kind)

    with {:ok, pool} <-
           maybe_test_illegal_choice(
             ctx,
             pid,
             pool,
             cost_key,
             &translate_label_list(view, ctx.labels, &1)
           ) do
      case take_cost_object_labels(act, pool, pid, cost_key) do
        {:ok, labels_list, next_act, next_pool} ->
          respond_cost_object_labels(ctx, view, pid, labels_list, next_act, next_pool, mode)

        :none ->
          pay_cost_objects_min_power_default(ctx, pid, opts, cost_key, act, pool, mode)
      end
    end
  end

  defp handle_action_pay_cost_objects(ctx, pid, prompt, act, pool, mode) do
    view = Projection.omniscient(ctx.state)
    opts = prompt.options
    cost_key = pay_cost_objects_choice_key(opts)
    cands = Map.get(opts, :candidates, [])

    translator =
      if cost_key == "choose",
        do: &translate_choose_entries(ctx, view, &1, cands),
        else: &translate_label_list(view, ctx.labels, &1)

    with {:ok, pool} <-
           maybe_test_illegal_choice(ctx, pid, pool, cost_key, translator) do
      case take_cost_object_labels(act, pool, pid, cost_key) do
        {:ok, labels_list, next_act, next_pool} ->
          respond_cost_object_choice(
            ctx,
            view,
            pid,
            {cost_key, cands},
            labels_list,
            {next_act, next_pool, mode}
          )

        {:fail, _} = err ->
          err

        :none ->
          pay_cost_objects_default(ctx, view, pid, opts, cost_key, act, pool, mode)
      end
    end
  end

  defp respond_cost_object_choice(
         ctx,
         view,
         pid,
         {"choose", cands},
         labels_list,
         {act, pool, mode}
       ) do
    with {:ok, oids} <- translate_cost_choose_entries(ctx, view, labels_list, cands, mode) do
      respond_action(ctx, pid, oids, act, pool, mode)
    end
  end

  defp respond_cost_object_choice(ctx, view, pid, {_key, _cands}, labels_list, {act, pool, mode}) do
    respond_cost_object_labels(ctx, view, pid, labels_list, act, pool, mode)
  end

  defp translate_cost_choose_entries(ctx, view, labels_list, cands, :illegal)
       when is_list(labels_list) do
    missing_base = (view.objects |> Map.keys() |> Enum.max(fn -> 0 end)) + 1
    all_oids = Map.keys(view.objects)

    labels_list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, idx}, {:ok, acc} ->
      translate_illegal_choose_entry(ctx, view, entry, {cands, all_oids, missing_base + idx}, acc)
    end)
  end

  defp translate_cost_choose_entries(ctx, view, labels_list, cands, _mode) do
    translate_choose_entries(ctx, view, labels_list, cands)
  end

  defp translate_illegal_choose_entry(ctx, view, entry, {cands, all_oids, _fallback}, acc)
       when is_map(entry) do
    case translate_choose_entry(ctx, view, entry, cands -- acc) do
      {:ok, oid} ->
        {:cont, {:ok, acc ++ [oid]}}

      {:fail, _} ->
        case translate_choose_entry(ctx, view, entry, all_oids -- acc) do
          {:ok, oid} -> {:cont, {:ok, acc ++ [oid]}}
          {:fail, _} = err -> {:halt, err}
        end
    end
  end

  defp translate_illegal_choose_entry(ctx, view, label, {_cands, _all_oids, fallback}, acc) do
    translate_illegal_cost_label(ctx, view, label, fallback, acc)
  end

  # Spell tap-cost helpers read from step `choices` (`choose`), whereas activated
  # abilities use the dedicated `activate.tap` key (or `tap` choice).
  defp pay_cost_objects_choice_key(%{source_kind: :spell, cost_kind: :tap}), do: "choose"

  defp pay_cost_objects_choice_key(%{cost_kind: kind})
       when kind in [
              :exile_from_graveyard,
              :exile_permanent,
              :add_counters_other,
              :reveal_from_hand
            ],
       do: "choose"

  defp pay_cost_objects_choice_key(%{cost_kind: kind}), do: Atom.to_string(kind)

  defp take_cost_object_labels(act, pool, pid, "choose") do
    if Map.has_key?(act.spec, "choose") do
      {:ok, act.spec["choose"], mark_consumed(act, "choose"), pool}
    else
      case ChoicePool.pop_legal_choose(pool, pid) do
        {:ok, labels_list, next_pool} -> {:ok, labels_list, act, next_pool}
        :exhausted -> {:fail, "choose list exhausted for #{pid}"}
        :none -> :none
      end
    end
  end

  defp take_cost_object_labels(act, pool, pid, cost_key) do
    if Map.has_key?(act.spec, cost_key) do
      {:ok, act.spec[cost_key], mark_consumed(act, cost_key), pool}
    else
      case ChoicePool.pop_legal(pool, pid, cost_key) do
        {:ok, labels_list, next_pool} -> {:ok, labels_list, act, next_pool}
        :none -> :none
      end
    end
  end

  defp respond_cost_object_labels(ctx, view, pid, labels_list, act, pool, mode) do
    with {:ok, oids} <- translate_cost_object_labels(ctx, view, labels_list, mode) do
      respond_action(ctx, pid, oids, act, pool, mode)
    end
  end

  defp translate_cost_object_labels(ctx, view, labels_list, :illegal) when is_list(labels_list) do
    missing_base = (view.objects |> Map.keys() |> Enum.max(fn -> 0 end)) + 1

    labels_list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {label, idx}, {:ok, acc} ->
      translate_illegal_cost_label(ctx, view, label, missing_base + idx, acc)
    end)
  end

  defp translate_cost_object_labels(ctx, view, labels_list, _mode) do
    translate_label_list(view, ctx.labels, labels_list)
  end

  defp translate_illegal_cost_label(ctx, view, label, fallback_oid, acc) do
    case resolve_label(view, ctx.labels, label) do
      {:ok, oid} ->
        {:cont, {:ok, acc ++ [oid]}}

      {:fail, _} = err ->
        if ceased_token_label?(ctx, view, label) do
          {:cont, {:ok, acc ++ [fallback_oid]}}
        else
          {:halt, err}
        end
    end
  end

  defp pay_cost_objects_min_power_default(ctx, pid, opts, cost_key, act, pool, mode) do
    # CR 702.122a: Auto-answer minimum-total-power costs (such as crew) only when a
    # single legal subset meets `min_power`; never guess among multiple legal subsets.
    legal_subsets = legal_power_subsets(opts.candidates, opts.candidate_powers, opts.min_power)

    cond do
      match?([_only], legal_subsets) ->
        respond_action(ctx, pid, hd(legal_subsets), act, pool, mode)

      mode == :illegal and legal_subsets != [] ->
        branch_illegal_action_prompt(ctx, pid, legal_subsets, act, pool)

      true ->
        {:fail, "unanswered pay_cost_objects (#{cost_key}) prompt on #{act.name}"}
    end
  end

  defp pay_cost_objects_default(ctx, view, pid, opts, cost_key, act, pool, mode) do
    cands = opts.candidates
    min_c = opts.min
    max_c = opts.max

    cond do
      mode == :illegal ->
        answers = ranged_combinations(cands, min_c, min(max_c, length(cands)))
        branch_illegal_action_prompt(ctx, pid, answers, act, pool)

      min_c == max_c and length(cands) == min_c ->
        respond_action(ctx, pid, cands, act, pool, mode)

      min_c == max_c and interchangeable_unlabeled?(view, ctx.labels, cands, ctx.shown_to) ->
        respond_action(ctx, pid, Enum.take(cands, min_c), act, pool, mode)

      true ->
        {:fail, "unanswered pay_cost_objects (#{cost_key}) prompt on #{act.name}"}
    end
  end

  defp ranged_combinations(_cands, min_c, upper) when min_c > upper, do: []

  defp ranged_combinations(cands, min_c, upper) do
    for k <- min_c..upper, combo <- combinations(cands, k), do: combo
  end

  defp handle_action_remove_counters(ctx, pid, prompt, act, pool, mode) do
    view = Projection.omniscient(ctx.state)
    translate = &translate_remove_counters_spec(view, ctx.labels, &1)

    with {:ok, pool} <- maybe_test_illegal_choice(ctx, pid, pool, "remove_counters", translate) do
      case ChoicePool.pop_legal(pool, pid, "remove_counters") do
        {:ok, raw_spec, next_pool} ->
          respond_remove_counters_spec(ctx, pid, raw_spec, translate, act, next_pool, mode)

        :none ->
          remove_counters_default(ctx, pid, prompt.options, act, pool, mode)
      end
    end
  end

  defp respond_remove_counters_spec(ctx, pid, raw_spec, translate, act, next_pool, mode) do
    with {:ok, removal_map} <- translate.(raw_spec) do
      respond_action(ctx, pid, removal_map, act, next_pool, mode)
    end
  end

  defp remove_counters_default(ctx, pid, %{candidates: cands, total: total}, act, pool, mode) do
    total_avail = Enum.reduce(cands, 0, fn c, acc -> acc + c.available end)

    cond do
      total_avail == total ->
        # Unique legal answer: remove every available counter from every candidate.
        unique_answer =
          cands
          |> Enum.filter(&(&1.available > 0))
          |> Map.new(fn c -> {c.object_id, c.counters} end)

        respond_action(ctx, pid, unique_answer, act, pool, mode)

      mode == :illegal ->
        branch_illegal_action_prompt(
          ctx,
          pid,
          enumerate_counter_removals(cands, total),
          act,
          pool
        )

      true ->
        {:fail, "unanswered remove_counters prompt on #{act.name}"}
    end
  end

  defp translate_remove_counters_spec(view, labels, spec) when is_map(spec) do
    Enum.reduce_while(spec, {:ok, %{}}, fn {lbl, val}, {:ok, acc} ->
      case translate_remove_counters_entry(view, labels, lbl, val) do
        {:ok, oid, kinds} -> {:cont, {:ok, Map.put(acc, oid, kinds)}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp translate_remove_counters_spec(_view, _labels, other),
    do: {:fail, "invalid remove_counters choice: #{inspect(other)}"}

  defp translate_remove_counters_entry(view, labels, lbl, val) when is_map(val) do
    with {:ok, oid} <- resolve_label(view, labels, lbl) do
      {:ok, oid, Map.new(val, fn {k, n} -> {to_string(k), n} end)}
    end
  end

  defp translate_remove_counters_entry(view, labels, lbl, val) do
    with {:ok, _oid} <- resolve_label(view, labels, lbl) do
      {:fail, "invalid remove_counters entry for #{inspect(lbl)}: #{inspect(val)}"}
    end
  end

  defp enumerate_counter_removals(cands, total) do
    slots =
      Enum.flat_map(cands, fn c ->
        for {kind, avail} <- c.counters, avail > 0, do: {c.object_id, kind, avail}
      end)

    slots
    |> do_enum_counter_removals(total)
    |> Enum.map(&pairs_to_removal_map/1)
  end

  defp pairs_to_removal_map(pairs) do
    Enum.reduce(pairs, %{}, fn
      {oid, kind, amt}, acc when amt > 0 ->
        Map.update(acc, oid, %{kind => amt}, &Map.put(&1, kind, amt))

      _, acc ->
        acc
    end)
  end

  defp do_enum_counter_removals(_slots, 0), do: [[]]
  defp do_enum_counter_removals([], _rem), do: []

  defp do_enum_counter_removals([{oid, kind, avail} | rest], rem) do
    max_take = min(avail, rem)

    for take <- max_take..0//-1,
        tail <- do_enum_counter_removals(rest, rem - take) do
      [{oid, kind, take} | tail]
    end
  end

  defp handle_action_choose_targets(ctx, pid, prompt, act, pool, mode) do
    view = action_view(ctx.state, mode)
    opts = prompt.options
    {min, max} = TargetSpec.count_bounds(opts.spec)

    if Map.has_key?(act.spec, "targets") do
      respond_explicit_targets(ctx, view, pid, opts, max, act, pool, mode)
    else
      choose_targets_default(ctx, pid, opts.legal_targets, {min, max}, act, pool, mode)
    end
  end

  defp respond_explicit_targets(ctx, view, pid, opts, max, act, pool, mode) do
    case act.mode_target_queues do
      queues when is_list(queues) ->
        with {:ok, slot_labels, next_queues} <-
               TargetSlots.pop_mode_slot(queues, max, opts, act.name, Map.get(act.spec, "divide")),
             {:ok, refs} <-
               TargetRefs.list(view, ctx.labels, slot_labels,
                 allow_missing_stack?: mode == :illegal
               ) do
          next_act = %{mark_consumed(act, "targets") | mode_target_queues: next_queues}
          respond_action(ctx, pid, refs, next_act, pool, mode)
        else
          {:not_on_stack, _msg} -> cancel_action_in_engine(ctx, pid, :target_not_on_stack)
          {:fail, _} = f -> f
        end

      nil ->
        respond_uninitialized_explicit_targets(ctx, view, pid, opts, max, act, pool, mode)
    end
  end

  defp respond_uninitialized_explicit_targets(ctx, view, pid, opts, max, act, pool, mode) do
    case Map.get(opts, :face_slots) do
      face_slots when is_list(face_slots) ->
        respond_fused_explicit_targets(ctx, view, pid, opts, max, act, pool, mode)

      _ ->
        respond_flat_explicit_targets(ctx, view, pid, opts, max, act, pool, mode)
    end
  end

  defp respond_fused_explicit_targets(ctx, view, pid, opts, max, act, pool, mode) do
    with {:ok, queues} <- TargetSlots.face_queues(opts.face_slots, act.spec["targets"], act.name),
         {:ok, slot_labels, next_queues} <-
           TargetSlots.pop_mode_slot(queues, max, opts, act.name, Map.get(act.spec, "divide")),
         {:ok, refs} <-
           TargetRefs.list(view, ctx.labels, slot_labels, allow_missing_stack?: mode == :illegal) do
      next_act = %{mark_consumed(act, "targets") | mode_target_queues: next_queues}
      respond_action(ctx, pid, refs, next_act, pool, mode)
    else
      {:not_on_stack, _msg} -> cancel_action_in_engine(ctx, pid, :target_not_on_stack)
      {:fail, _} = f -> f
    end
  end

  defp respond_flat_explicit_targets(ctx, view, pid, opts, max, act, pool, mode) do
    with {:ok, slot_labels} <- TargetSlots.partition(act, opts, max),
         {:ok, refs} <-
           TargetRefs.list(view, ctx.labels, slot_labels, allow_missing_stack?: mode == :illegal) do
      next_act = %{
        mark_consumed(act, "targets")
        | target_cursor: act.target_cursor + length(slot_labels)
      }

      respond_action(ctx, pid, refs, next_act, pool, mode)
    else
      {:not_on_stack, _msg} -> cancel_action_in_engine(ctx, pid, :target_not_on_stack)
      {:fail, _} = f -> f
    end
  end

  defp choose_targets_default(ctx, pid, legal, {min, max}, act, pool, :illegal) do
    case enumerate_target_subsets(legal, min, max) do
      {:ok, branches} ->
        branch_illegal_action_prompt(ctx, pid, branches, act, pool)

      :unsupported ->
        {:fail,
         "cannot exhaustively enumerate choose_targets prompt on #{act.name} under illegal"}
    end
  end

  defp choose_targets_default(ctx, pid, legal, {min, max}, act, pool, mode) do
    cond do
      min > 0 and length(legal) == min and (max == :infinity or min <= max) ->
        respond_action(ctx, pid, legal, act, pool, mode)

      min == 0 and (max == 0 or legal == []) ->
        respond_action(ctx, pid, [], act, pool, mode)

      true ->
        {:fail, "unanswered choose_targets prompt on #{act.name}: missing targets"}
    end
  end

  # CR 601.2d: Translates action-level `divide: %{label => amount}` allocations.
  defp handle_action_divide_among_targets(ctx, pid, prompt, act, pool, mode) do
    view = Projection.omniscient(ctx.state)

    if Map.has_key?(act.spec, "divide") do
      next_act = mark_consumed(act, "divide")

      with {:ok, div_map} <- TargetDivision.translate(view, ctx.labels, act.spec["divide"]) do
        respond_action(ctx, pid, div_map, next_act, pool, mode)
      end
    else
      divide_among_targets_default(ctx, pid, prompt.options, act, pool, mode)
    end
  end

  # CR 601.2d: Each target must receive at least 1, so a unique legal division exists
  # only when there is 1 target or `length(targets) == total` (`TargetDivision.single/2`).
  defp divide_among_targets_default(ctx, pid, opts, act, pool, mode) do
    targets = Map.get(opts, :targets)
    total = Map.get(opts, :total)

    case TargetDivision.single(targets, total) do
      {:ok, div_map} ->
        respond_action(ctx, pid, div_map, act, pool, mode)

      :ambiguous when mode == :illegal ->
        divide_among_targets_illegal(ctx, pid, targets, total, act, pool)

      :ambiguous ->
        {:fail, "unanswered divide_among_targets prompt on #{act.name}: missing divide"}
    end
  end

  defp divide_among_targets_illegal(ctx, pid, targets, total, act, pool) do
    case TargetDivision.enumerate(targets, total) do
      {:ok, maps} ->
        branch_illegal_action_prompt(ctx, pid, maps, act, pool)

      :unsupported ->
        {:fail, "cannot exhaustively enumerate divide_among_targets prompt under illegal"}
    end
  end

  # Enumerates candidate subsets whose summed power satisfies `min_power` (CR 702.122a).
  defp legal_power_subsets(cands, cand_powers, min_power) do
    cands
    |> all_subsets()
    |> Enum.filter(fn sub ->
      (min_power == 0 or sub != []) and
        Enum.reduce(sub, 0, fn oid, acc -> acc + Map.get(cand_powers, oid, 0) end) >= min_power
    end)
  end

  defp all_subsets([]), do: [[]]

  defp all_subsets([h | t]) do
    rest = all_subsets(t)
    rest ++ Enum.map(rest, &[h | &1])
  end

  # --- Mana choice and payment (CR 601.2g, CR 734.1) ---

  defp handle_activate_choose_mana(ctx, pid, prompt, act, pool, mode) do
    case Map.get(act.spec, "mana") do
      raw when is_binary(raw) or is_list(raw) ->
        respond_activate_mana_choice(ctx, pid, raw, act, pool, mode)

      nil when mode == :illegal ->
        branches = choose_mana_branches(prompt.options)
        branch_illegal_action_prompt(ctx, pid, branches, act, pool)

      nil ->
        {:fail, "unanswered choose_mana prompt: activate missing mana key"}
    end
  end

  defp respond_activate_mana_choice(ctx, pid, raw, act, pool, mode) do
    {:ok, answer} = translate_mana_choice(raw)
    respond_action(ctx, pid, answer, act, pool, mode)
  end

  defp translate_mana_choice(mana_str) when is_binary(mana_str) do
    # Valid mana symbols map to atoms; unknown tokens pass straight to the engine so
    # engine validation rejects them (mirroring `translate_color_choice/1`).
    {:ok, Map.get(@mana_str_map, mana_str, mana_str)}
  end

  defp translate_mana_choice(list) when is_list(list) do
    {:ok,
     Enum.map(list, fn entry ->
       if is_binary(entry), do: Map.get(@mana_str_map, entry, entry), else: entry
     end)}
  end

  defp translate_mana_choice(other), do: {:ok, other}

  defp choose_mana_branches(%{allowed: allowed} = opts) when is_list(allowed) do
    if Map.get(opts, :any_combination?, false) do
      ManaPool.type_combinations(allowed, Map.get(opts, :count, Map.get(opts, :amount, 1)))
    else
      allowed
    end
  end

  defp choose_mana_branches(_opts), do: []

  defp default_pay_mana_choice(%{allowed: allowed} = opts, chosen_mana) do
    if Map.get(opts, :any_combination?, false) do
      count = Map.get(opts, :count, Map.get(opts, :amount, 1))

      cond do
        is_list(chosen_mana) -> chosen_mana
        is_atom(chosen_mana) and not is_nil(chosen_mana) -> List.duplicate(chosen_mana, count)
        true -> List.duplicate(List.first(allowed), count)
      end
    else
      chosen_mana || List.first(allowed)
    end
  end

  defp handle_mana_payment(ctx, pid, prompt, act, pool, mode) do
    cost = prompt.options.cost
    any_type? = Map.get(prompt.options, :mana_of_any_type?, false)
    solver_cost = solver_cost_for_any_type(cost, any_type?)
    initial_pool = Map.get(prompt.options, :usable_pool, prompt.options.pool)
    initial_snow = Map.get(prompt.options, :usable_snow_pool, %{})
    explicit_pay = Map.get(act.spec, "pay")
    convoke_lbls = Map.get(act.spec, "convoke", [])
    improvise_lbls = Map.get(act.spec, "improvise", [])
    delve_lbls = Map.get(act.spec, "delve", [])
    has_helpers? = convoke_lbls != [] or improvise_lbls != [] or delve_lbls != []

    if has_helpers? do
      pay_req = %{
        initial_pool: initial_pool,
        cost: cost,
        any_type?: any_type?,
        explicit_pay: explicit_pay,
        helper_labels: {convoke_lbls, improvise_lbls, delve_lbls}
      }

      handle_mana_payment_with_helpers(ctx, pid, pay_req, act, pool, mode)
    else
      finish = fn paid_ctx, current_prompt, next_pool ->
        finish_mana_payment(
          paid_ctx,
          pid,
          current_prompt,
          {initial_pool, initial_snow},
          solver_cost,
          act,
          next_pool,
          mode
        )
      end

      if is_list(explicit_pay) do
        activate_explicit_pay(ctx, pid, explicit_pay, solver_cost, pool, mode, finish)
      else
        run_auto_lands_only_mana_payment(
          ctx,
          pid,
          prompt,
          {initial_pool, initial_snow},
          solver_cost,
          act,
          pool,
          mode
        )
      end
    end
  end

  defp handle_mana_payment_with_helpers(ctx, pid, pay_req, act, pool, mode) do
    {convoke_lbls, improvise_lbls, delve_lbls} = pay_req.helper_labels

    act =
      act
      |> maybe_mark_consumed("convoke")
      |> maybe_mark_consumed("improvise")
      |> maybe_mark_consumed("delve")

    view = Projection.omniscient(ctx.state)

    with {:ok, convoke_oids} <- translate_label_list(view, ctx.labels, convoke_lbls),
         {:ok, improvise_oids} <- translate_label_list(view, ctx.labels, improvise_lbls),
         {:ok, delve_oids} <- translate_label_list(view, ctx.labels, delve_lbls) do
      helpers = %{convoke: convoke_oids, improvise: improvise_oids, delve: delve_oids}
      req = Map.put(pay_req, :helpers, helpers)

      finish = fn paid_ctx, current_prompt, next_pool ->
        finish_mana_payment_with_helpers(paid_ctx, pid, current_prompt, req, act, next_pool, mode)
      end

      if is_list(pay_req.explicit_pay) do
        plan_opts = %{
          helpers: helpers,
          convoke_colors: convoke_color_lists_from_view(view, helpers.convoke),
          any_type?: pay_req.any_type?
        }

        activate_explicit_pay(
          ctx,
          pid,
          pay_req.explicit_pay,
          pay_req.cost,
          pool,
          mode,
          finish,
          plan_opts
        )
      else
        pay_with_named_helpers(ctx, pid, req, act, pool, mode)
      end
    end
  end

  defp pay_with_named_helpers(ctx, pid, req, act, pool, mode) do
    fixed = for {kind, ids} <- req.helpers, id <- ids, do: {kind, id}

    opts = [
      fixed_helpers: fixed,
      prefer_pool: req.initial_pool,
      source_filter: land_filter(fixed)
    ]

    result = plan_land_payment(ctx.state, pid, :lands_only, opts)

    case finish_omitted_payment(ctx.state, pid, result, opts) do
      {:fail, _} = fail -> fail
      {:error, reason} -> cancel_action_in_engine(ctx, pid, reason)
      result -> handle_action_result(result, ctx, pid, act, pool, mode)
    end
  end

  # CR 601.2g: Try conservative lands-only auto-payment first, then fall back to the
  # full planner over land mana abilities (including lands with activation costs or
  # side effects) if conservative payment cannot cover the cost.
  defp omitted_payment(ctx, pid, answer, x) do
    result = Engine.handle_action(ctx.state, pid, {:respond, answer}, engine_opts(ctx))

    finish_omitted_payment(ctx.state, pid, result,
      fixed_helpers: [],
      x_value: x,
      source_filter: land_filter([])
    )
  end

  defp finish_omitted_payment(state, pid, {:error, _}, opts) do
    case plan_land_payment(state, pid, :all_sources, opts) do
      {:error, {:unsure, reason}} -> {:fail, "inconclusive land payment: #{inspect(reason)}"}
      result -> result
    end
  end

  defp finish_omitted_payment(state, pid, result, _) do
    with :ok <- Checks.verify_lands_only_payment_events(state, pid, result), do: result
  end

  defp land_filter(fixed) do
    reserved = MapSet.new(fixed, &elem(&1, 1))

    fn obj, chars, ability ->
      obj.zone == :battlefield and not obj.tapped? and :land in chars.types and
        :tap in ability.cost and not MapSet.member?(reserved, obj.object_id)
    end
  end

  defp plan_land_payment(state, pid, policy, opts) do
    PaymentPlanner.auto_pay(state, pid, Keyword.put(opts, :sources, policy))
  end

  defp finish_mana_payment_with_helpers(
         paid_ctx,
         pid,
         current_prompt,
         %{initial_pool: initial_pool, cost: cost, any_type?: any_type?, helpers: helpers},
         act,
         pool,
         mode
       ) do
    view = Projection.omniscient(paid_ctx.state)
    usable_map = Map.get(current_prompt.options, :usable_pool, current_prompt.options.pool)
    usable_snow = Map.get(current_prompt.options, :usable_snow_pool, %{})
    convoke_colors = convoke_color_lists_from_view(view, helpers.convoke)

    allocation_to_try =
      case CostSolver.solve_pool_with_helpers(
             cost,
             convoke_colors,
             length(helpers.improvise),
             length(helpers.delve),
             usable_map,
             any_type?: any_type?,
             prefer_pool: initial_pool,
             snow_pool: usable_snow
           ) do
        {:ok, alloc} -> alloc
        :error -> %{}
      end

    answer = %{
      pay: allocation_to_try,
      convoke: helpers.convoke,
      improvise: helpers.improvise,
      delve: helpers.delve
    }

    case Engine.handle_action(paid_ctx.state, pid, {:respond, answer}) do
      {:error, reason} -> cancel_action_in_engine(paid_ctx, pid, reason)
      res -> handle_action_result(res, paid_ctx, pid, act, pool, mode)
    end
  end

  defp convoke_color_lists_from_view(view, oids) do
    Enum.map(oids, fn oid ->
      case Map.get(view.objects, oid) do
        %{colors: colors} when is_list(colors) -> colors
        _ -> []
      end
    end)
  end

  defp run_auto_lands_only_mana_payment(
         ctx,
         pid,
         prompt,
         initial_pool,
         solver_cost,
         act,
         pool,
         mode
       ) do
    case omitted_payment(ctx, pid, {:auto_pay, :lands_only}, nil) do
      {:fail, _} = fail ->
        fail

      {:error, reason} ->
        verify_illegal_pool_rejection_and_cancel(
          ctx,
          pid,
          prompt,
          initial_pool,
          solver_cost,
          mode,
          reason
        )

      res ->
        handle_action_result(res, ctx, pid, act, pool, mode)
    end
  end

  defp verify_illegal_pool_rejection_and_cancel(
         ctx,
         pid,
         prompt,
         initial_pool,
         solver_cost,
         :illegal,
         :insufficient_mana
       ) do
    usable_map = Map.get(prompt.options, :usable_pool, prompt.options.pool)
    usable_snow = Map.get(prompt.options, :usable_snow_pool, %{})

    alloc =
      choose_payment_allocation(
        initial_pool,
        {usable_map, usable_snow},
        prompt.options.pool,
        solver_cost
      )

    case Engine.handle_action(ctx.state, pid, {:respond, %{pay: alloc}}) do
      {:error, _pool_reason} ->
        cancel_action_in_engine(ctx, pid, :insufficient_mana)

      _accepted ->
        {:fail,
         "illegal omitted-pay step rejected by {:auto_pay, :lands_only} but accepted by %{pay: #{inspect(alloc)}}"}
    end
  end

  defp verify_illegal_pool_rejection_and_cancel(
         ctx,
         pid,
         _prompt,
         _initial_pool,
         _solver_cost,
         _mode,
         reason
       ) do
    cancel_action_in_engine(ctx, pid, reason)
  end

  defp finish_mana_payment(
         paid_ctx,
         pid,
         current_prompt,
         initial_pool,
         solver_cost,
         act,
         pool,
         mode
       ) do
    usable_map = Map.get(current_prompt.options, :usable_pool, current_prompt.options.pool)
    usable_snow = Map.get(current_prompt.options, :usable_snow_pool, %{})

    # Always submit a payment attempt to Engine.handle_action/3 so the engine itself
    # validates color, restriction, snow, and amount rules (CR 106.6, CR 107.4h, CR 601.2h).
    # Mana already in the player's mana pool is spent before newly produced mana, and
    # cancellation only runs after the engine explicitly rejects payment with `{:error, _}`.
    allocation_to_try =
      choose_payment_allocation(
        initial_pool,
        {usable_map, usable_snow},
        current_prompt.options.pool,
        solver_cost
      )

    case Engine.handle_action(paid_ctx.state, pid, {:respond, %{pay: allocation_to_try}}) do
      {:error, reason} -> cancel_action_in_engine(paid_ctx, pid, reason)
      res -> handle_action_result(res, paid_ctx, pid, act, pool, mode)
    end
  end

  defp cancel_action_in_engine(ctx, pid, reason) do
    # CR 734.1: Delegate rollback to the engine, unwinding nested action prompts until
    # control returns to priority (or an enclosing `:choose_cast_from_exile` prompt).
    case Engine.handle_action(ctx.state, pid, {:respond, :cancel}) do
      {:ok, rolled_back_state, evs} ->
        finish_cancel_outcome(update_ctx(ctx, rolled_back_state, evs), reason)

      {:awaiting_input, _next_pid, %Prompt{kind: :choose_cast_from_exile}, rolled_back_state, evs} ->
        finish_cancel_outcome(update_ctx(ctx, rolled_back_state, evs), reason)

      {:awaiting_input, next_pid, %Prompt{kind: kind}, next_state, evs}
      when kind in [
             :choose_modes,
             :choose_cast_plan,
             :choose_play_permission,
             :choose_additional_cost,
             :choose_squad,
             :choose_kicker,
             :choose_buyback,
             :choose_x,
             :choose_hybrid,
             :choose_targets,
             :divide_among_targets,
             :pay_mana,
             :pay_cost_objects,
             :remove_counters,
             :choose_mana
           ] ->
        next_ctx = update_ctx(ctx, next_state, evs)

        if is_binary(next_ctx[:event_leak_error]) do
          {:fail, next_ctx.event_leak_error}
        else
          cancel_action_in_engine(next_ctx, next_pid, reason)
        end

      {:awaiting_input, _next_pid, other_prompt, _next_state, _evs} ->
        {:fail, "unexpected prompt after cancel: #{inspect(other_prompt.kind)}"}

      {:error, cancel_err} ->
        {:fail, "engine failed to cancel action: #{inspect(cancel_err)}"}
    end
  end

  defp finish_cancel_outcome(%{event_leak_error: msg}, _reason) when is_binary(msg),
    do: {:fail, msg}

  defp finish_cancel_outcome(updated_ctx, reason), do: {:rejected, reason, updated_ctx}

  defp activate_explicit_pay(ctx, pid, pay_entries, cost, pool, mode, finish_fn, plan_opts \\ %{}) do
    view = Projection.omniscient(ctx.state)
    initial_prompt = view.pending_prompt
    pool_map = Map.get(initial_prompt.options, :usable_pool, initial_prompt.options.pool)
    snow_pool = Map.get(initial_prompt.options, :usable_snow_pool, %{})

    # Resolve all entries up front so multi-color choice lands and multi-ability mana
    # sources (such as restricted or life-cost lands) receive exact backtracking
    # assignments from `Preme.Oracle.ManaPlanning` against the remaining cost.
    with {:ok, items} <- resolve_pay_entries(view, ctx.labels, pay_entries) do
      candidate_plans =
        ManaPlanning.plans(
          items,
          pool_map,
          cost,
          Map.put(plan_opts, :snow_pool, snow_pool)
        )

      pay_ctx = %{
        pid: pid,
        outer_id: initial_prompt.id,
        mode: mode,
        finish_fn: finish_fn
      }

      try_explicit_pay_plans(candidate_plans, items, ctx, initial_prompt, pool, pay_ctx)
    end
  end

  defp try_explicit_pay_plans([plan], items, ctx, initial_prompt, pool, pay_ctx) do
    items
    |> Enum.zip(plan)
    |> activate_explicit_pay_items(ctx, initial_prompt, pool, pay_ctx)
  end

  defp try_explicit_pay_plans([plan | rest], items, ctx, initial_prompt, pool, pay_ctx) do
    case items
         |> Enum.zip(plan)
         |> activate_explicit_pay_items(ctx, initial_prompt, pool, pay_ctx) do
      {:rejected, _reason, %{event_leak_error: msg} = rej_ctx} when is_binary(msg) ->
        {:rejected, :event_leak, rej_ctx}

      {:rejected, _reason, _rej_ctx} ->
        try_explicit_pay_plans(rest, items, ctx, initial_prompt, pool, pay_ctx)

      other ->
        other
    end
  end

  defp resolve_pay_entries(view, labels, pay_entries) do
    Enum.reduce_while(pay_entries, {:ok, []}, fn entry, {:ok, acc} ->
      case resolve_pay_entry(view, labels, entry) do
        {:ok, item} -> {:cont, {:ok, acc ++ [item]}}
        {:fail, msg} -> {:halt, {:fail, msg}}
      end
    end)
  end

  defp activate_explicit_pay_items([], acc_ctx, current_pr, pool, %{finish_fn: finish_fn}) do
    finish_fn.(acc_ctx, current_pr, pool)
  end

  defp activate_explicit_pay_items(
         [{%{oid: oid}, {ab_id, chosen_mana}} | rest],
         acc_ctx,
         _current_pr,
         pool,
         %{pid: pid} = pay_ctx
       ) do
    acc_ctx.state
    |> Engine.handle_action(pid, {:activate_ability, oid, ab_id})
    |> continue_explicit_mana_source(
      acc_ctx,
      chosen_mana,
      rest,
      pool,
      Map.put(pay_ctx, :current_mana_action, {:mana_ability, oid, ab_id})
    )
  end

  defp continue_explicit_mana_source(
         {:awaiting_input, pid, %Prompt{id: outer_id, kind: kind} = next_pr, next_st, evs},
         acc_ctx,
         _chosen_mana,
         rest,
         pool,
         %{pid: pid, outer_id: outer_id} = pay_ctx
       )
       when kind in [:pay_mana, :pay_optional_cost] do
    next_ctx = update_ctx(acc_ctx, next_st, evs)

    if Events.cancelled?(evs, Map.get(pay_ctx, :current_mana_action)),
      do: cancel_action_in_engine(next_ctx, pid, :action_cancelled),
      else: activate_explicit_pay_items(rest, next_ctx, next_pr, pool, pay_ctx)
  end

  defp continue_explicit_mana_source(
         {:awaiting_input, pid, %Prompt{kind: :pay_mana} = inner_pr, mid_st, mid_evs},
         acc_ctx,
         chosen_mana,
         rest,
         pool,
         %{pid: pid} = pay_ctx
       ) do
    mid_ctx = update_ctx(acc_ctx, mid_st, mid_evs)
    usable = Map.get(inner_pr.options, :usable_pool, inner_pr.options.pool)
    usable_snow = Map.get(inner_pr.options, :usable_snow_pool, %{})

    alloc =
      choose_payment_allocation(
        {usable, usable_snow},
        {usable, usable_snow},
        inner_pr.options.pool,
        inner_pr.options.cost
      )

    mid_ctx.state
    |> Engine.handle_action(pid, {:respond, %{pay: alloc}})
    |> continue_explicit_mana_source(mid_ctx, chosen_mana, rest, pool, pay_ctx)
  end

  defp continue_explicit_mana_source(
         {:awaiting_input, pid, %Prompt{kind: :choose_mana} = choose_pr, mid_st, mid_evs},
         acc_ctx,
         chosen_mana,
         rest,
         pool,
         %{pid: pid} = pay_ctx
       ) do
    choice = default_pay_mana_choice(choose_pr.options, chosen_mana)
    mid_ctx = update_ctx(acc_ctx, mid_st, mid_evs)

    mid_ctx.state
    |> Engine.handle_action(pid, {:respond, choice})
    |> continue_explicit_mana_source(mid_ctx, chosen_mana, rest, pool, pay_ctx)
  end

  defp continue_explicit_mana_source(
         {:awaiting_input, pid, %Prompt{kind: :pay_cost_objects} = pco_pr, mid_st, mid_evs},
         acc_ctx,
         chosen_mana,
         rest,
         pool,
         %{pid: pid} = pay_ctx
       ) do
    mid_ctx = update_ctx(acc_ctx, mid_st, mid_evs)

    continue_explicit_mana_pay_cost_objects(
      mid_ctx,
      pco_pr.options,
      chosen_mana,
      rest,
      pool,
      pay_ctx
    )
  end

  # CR 404.3: a mana ability whose cost discards or sacrifices two or more cards raises the
  # arrangement question between the cost and the mana it adds, so the source loop answers it
  # and keeps going. The cards belong to their owner, who need not be the one paying (CR 404.3,
  # and a cost that sacrifices an opponent's permanents).
  defp continue_explicit_mana_source(
         {:awaiting_input, prompt_pid, %Prompt{kind: :order_graveyard_cards} = og_pr, mid_st,
          mid_evs},
         acc_ctx,
         chosen_mana,
         rest,
         pool,
         pay_ctx
       ) do
    mid_ctx = update_ctx(acc_ctx, mid_st, mid_evs)

    with {:ok, next_pool, order} <- CardOrder.answer(mid_ctx, prompt_pid, og_pr, pool) do
      case Engine.handle_action(mid_ctx.state, prompt_pid, {:respond, order}) do
        # This prompt is not cancellable (CR 734.1 / CR 404.3), so a rejection is a plain failure.
        {:error, reason} ->
          {:fail, "prompt response rejected: #{inspect(reason)}"}

        res ->
          continue_explicit_mana_source(res, mid_ctx, chosen_mana, rest, next_pool, pay_ctx)
      end
    end
  end

  defp continue_explicit_mana_source(
         {:awaiting_input, _other_pid, %Prompt{kind: other_kind}, _mid_st, _mid_evs},
         _acc_ctx,
         _chosen_mana,
         _rest,
         _pool,
         _pay_ctx
       ) do
    {:fail, "unexpected prompt while activating mana source: #{inspect(other_kind)}"}
  end

  defp continue_explicit_mana_source(
         {:error, reason},
         acc_ctx,
         _chosen_mana,
         _rest,
         _pool,
         %{pid: pid}
       ) do
    cancel_action_in_engine(acc_ctx, pid, reason)
  end

  defp continue_explicit_mana_pay_cost_objects(mid_ctx, opts, chosen_mana, rest, pool, pay_ctx) do
    view = Projection.omniscient(mid_ctx.state)
    choice_key = pay_cost_choice_key(opts.cost_kind)
    candidates = Map.get(opts, :candidates, [])

    translate =
      if choice_key == "choose" do
        &translate_choose_entries(mid_ctx, view, &1, candidates)
      else
        &translate_label_list(view, mid_ctx.labels, &1)
      end

    with {:ok, pool} <-
           maybe_test_illegal_choice(mid_ctx, pay_ctx.pid, pool, choice_key, translate) do
      popped =
        if choice_key == "choose",
          do: ChoicePool.pop_legal_choose(pool, pay_ctx.pid),
          else: ChoicePool.pop_legal(pool, pay_ctx.pid, choice_key)

      case popped do
        {:ok, raw_entries, next_pool} ->
          respond_explicit_mana_cost_entries(
            mid_ctx,
            translate,
            raw_entries,
            chosen_mana,
            rest,
            next_pool,
            pay_ctx
          )

        :exhausted ->
          {:fail, "choose list exhausted for #{pay_ctx.pid}"}

        :none ->
          explicit_mana_pay_cost_default(
            mid_ctx,
            view,
            opts,
            choice_key,
            chosen_mana,
            rest,
            pool,
            pay_ctx
          )
      end
    end
  end

  defp respond_explicit_mana_cost_entries(
         mid_ctx,
         translate,
         raw_entries,
         chosen_mana,
         rest,
         next_pool,
         pay_ctx
       ) do
    with {:ok, oids} <- translate.(raw_entries) do
      mid_ctx.state
      |> Engine.handle_action(pay_ctx.pid, {:respond, oids})
      |> continue_explicit_mana_source(mid_ctx, chosen_mana, rest, next_pool, pay_ctx)
    end
  end

  defp explicit_mana_pay_cost_default(
         mid_ctx,
         view,
         %{candidates: cands, min: min_c, max: max_c},
         choice_key,
         chosen_mana,
         rest,
         pool,
         pay_ctx
       ) do
    cond do
      min_c == max_c and length(cands) == min_c ->
        mid_ctx.state
        |> Engine.handle_action(pay_ctx.pid, {:respond, cands})
        |> continue_explicit_mana_source(mid_ctx, chosen_mana, rest, pool, pay_ctx)

      pay_ctx.mode == :illegal and min_c == max_c ->
        branch_illegal_explicit_mana_cost(
          mid_ctx,
          combinations(cands, min_c),
          choice_key,
          chosen_mana,
          rest,
          pool,
          pay_ctx
        )

      min_c == max_c and interchangeable_unlabeled?(view, mid_ctx.labels, cands, mid_ctx.shown_to) ->
        mid_ctx.state
        |> Engine.handle_action(pay_ctx.pid, {:respond, Enum.take(cands, min_c)})
        |> continue_explicit_mana_source(mid_ctx, chosen_mana, rest, pool, pay_ctx)

      true ->
        {:fail, "unanswered pay_cost_objects (#{choice_key}) prompt while activating mana source"}
    end
  end

  defp branch_illegal_explicit_mana_cost(
         _mid_ctx,
         [],
         choice_key,
         _chosen_mana,
         _rest,
         _pool,
         _pay_ctx
       ) do
    {:fail,
     "illegal pay_cost_objects (#{choice_key}) prompt while activating mana source produced zero candidate answers"}
  end

  defp branch_illegal_explicit_mana_cost(
         mid_ctx,
         combos,
         _choice_key,
         chosen_mana,
         rest,
         pool,
         pay_ctx
       ) do
    illegal_pay_ctx = %{pay_ctx | mode: :illegal}

    Enum.reduce_while(combos, {:rejected, :all_branches_rejected, mid_ctx}, fn ans, _acc ->
      res =
        mid_ctx.state
        |> Engine.handle_action(pay_ctx.pid, {:respond, ans})
        |> continue_explicit_mana_source(mid_ctx, chosen_mana, rest, pool, illegal_pay_ctx)

      classify_illegal_branch_result(res, mid_ctx)
    end)
    |> case do
      {:rejected, reason, rej_ctx} -> cancel_action_in_engine(rej_ctx, pay_ctx.pid, reason)
      other -> other
    end
  end

  defp pay_cost_choice_key(:sacrifice), do: "sacrifice"
  defp pay_cost_choice_key(:discard), do: "discard"
  defp pay_cost_choice_key(:return), do: "return"
  defp pay_cost_choice_key(_other), do: "choose"

  defp resolve_pay_entry(view, labels, label) when is_binary(label) do
    with {:ok, oid} <- resolve_label(view, labels, label) do
      obj = Map.fetch!(view.objects, oid)
      {:ok, %{oid: oid, obj: obj, candidates: select_tap_mana_candidates(obj)}}
    end
  end

  defp resolve_pay_entry(view, labels, %{"ability" => label, "line" => line})
       when is_binary(label) and is_integer(line) do
    with {:ok, oid} <- resolve_label(view, labels, label) do
      obj = Map.fetch!(view.objects, oid)
      ab_id = find_ability_id_for_line(view, oid, line)
      ab = Enum.find(obj.abilities, &(&1.id == ab_id))
      {:ok, %{oid: oid, obj: obj, candidates: [%{ab_id: ab_id, ability: ab}]}}
    end
  end

  defp select_tap_mana_candidates(obj) do
    tap_mana_abs =
      obj.abilities
      |> Enum.filter(fn ab ->
        Characteristics.mana_ability?(ab) and :tap in Map.get(ab, :cost, [])
      end)
      |> Enum.with_index()
      |> Enum.sort_by(fn {ab, idx} ->
        {tap_mana_cost_rank(ab), tap_mana_restriction_rank(ab), idx}
      end)
      |> Enum.map(&elem(&1, 0))

    case tap_mana_abs do
      [_ | _] -> Enum.map(tap_mana_abs, fn ab -> %{ab_id: ab.id, ability: ab} end)
      [] -> [%{ab_id: :no_tap_mana_ability, ability: nil}]
    end
  end

  defp tap_mana_cost_rank(ab) do
    cond do
      Map.get(ab, :cost, []) == [:tap] -> 0
      no_mana_cost_part?(ab) -> 1
      true -> 2
    end
  end

  defp tap_mana_restriction_rank(ab) do
    if mana_ability_has_restriction?(Map.get(ab, :effect)), do: 1, else: 0
  end

  defp mana_ability_has_restriction?({:add_mana, _, _, opts}) when is_map(opts),
    do: Map.has_key?(opts, :restriction)

  defp mana_ability_has_restriction?({:add_mana_choice, _, _, opts}) when is_map(opts),
    do: Map.has_key?(opts, :restriction)

  defp mana_ability_has_restriction?({:seq, ops}) when is_list(ops),
    do: Enum.any?(ops, &mana_ability_has_restriction?/1)

  defp mana_ability_has_restriction?(_), do: false

  defp no_mana_cost_part?(ab) do
    not Enum.any?(Map.get(ab, :cost, []), &match?({:mana, _}, &1))
  end

  defp solver_cost_for_any_type(cost, false), do: cost

  defp solver_cost_for_any_type(cost, true) do
    # CR 107.4h / CR 118.14: "spend mana as though it were mana of any type" still
    # requires snow-source mana for {S} symbols.
    snow = Map.get(cost, :S, 0)
    rem_gen = max(ManaCost.mana_value(cost) - snow, 0)

    %{}
    |> then(&if(rem_gen > 0, do: Map.put(&1, :generic, rem_gen), else: &1))
    |> then(&if(snow > 0, do: Map.put(&1, :S, snow), else: &1))
  end

  defp choose_pool_allocation_prioritizing_initial(
         {initial_pool, initial_snow},
         {final_pool, final_snow},
         cost
       ) do
    ManaPlanning.expand_hybrid_costs(cost)
    |> Enum.find_value(:cannot_pay, fn concrete_cost ->
      case choose_concrete_pool_allocation_prioritizing_initial(
             {initial_pool, initial_snow},
             {final_pool, final_snow},
             concrete_cost
           ) do
        {:ok, _} = ok -> ok
        :cannot_pay -> nil
      end
    end)
  end

  defp choose_concrete_pool_allocation_prioritizing_initial(
         {initial_pool, initial_snow},
         {final_pool, final_snow},
         cost
       ) do
    mana_types = ManaPool.mana_types()

    effective_initial =
      Map.new(mana_types, fn mt ->
        {mt, min(Map.get(initial_pool, mt, 0), Map.get(final_pool, mt, 0))}
      end)

    added_pool =
      Map.new(mana_types, fn mt ->
        {mt, max(Map.get(final_pool, mt, 0) - Map.fetch!(effective_initial, mt), 0)}
      end)

    effective_initial_snow =
      Map.new(mana_types, fn mt ->
        {mt,
         min(
           Map.get(initial_snow, mt, 0),
           min(Map.fetch!(effective_initial, mt), Map.get(final_snow, mt, 0))
         )}
      end)

    added_snow =
      Map.new(mana_types, fn mt ->
        {mt,
         min(
           Map.fetch!(added_pool, mt),
           max(Map.get(final_snow, mt, 0) - Map.fetch!(effective_initial_snow, mt), 0)
         )}
      end)

    # 1. Satisfy specific colored/colorless requirements from initial pool first.
    {init_alloc, rem_init, rem_init_snow, rem_spec} =
      Enum.reduce(
        mana_types,
        {%{}, effective_initial, effective_initial_snow, %{}},
        fn mt, {alloc, init_rem, snow_rem, spec_rem} ->
          need = Map.get(cost, mt, 0)
          have = Map.fetch!(init_rem, mt)
          take = min(need, have)
          snow_have = Map.fetch!(snow_rem, mt)
          # Prefer spending non-snow units for colored/colorless so snow stays free for {S}.
          non_snow_have = max(have - snow_have, 0)
          snow_used = max(take - non_snow_have, 0)

          next_alloc = if take > 0, do: Map.put(alloc, mt, take), else: alloc
          next_init = Map.put(init_rem, mt, have - take)
          next_snow = Map.put(snow_rem, mt, snow_have - snow_used)
          next_spec = if need - take > 0, do: Map.put(spec_rem, mt, need - take), else: spec_rem
          {next_alloc, next_init, next_snow, next_spec}
        end
      )

    # 2. Satisfy {S} requirement from remaining initial snow pool next.
    {init_alloc, rem_init, rem_snow} =
      Enum.reduce(
        mana_types,
        {init_alloc, rem_init, Map.get(cost, :S, 0)},
        fn mt, {alloc, init_rem, s_need} ->
          snow_avail = min(Map.fetch!(rem_init_snow, mt), Map.fetch!(init_rem, mt))
          take = min(s_need, snow_avail)

          if take > 0 do
            {
              Map.update(alloc, mt, take, &(&1 + take)),
              Map.update!(init_rem, mt, &(&1 - take)),
              s_need - take
            }
          else
            {alloc, init_rem, s_need}
          end
        end
      )

    # 3. Satisfy generic requirement from remaining initial pool next.
    {init_alloc, rem_generic} =
      Enum.reduce(mana_types, {init_alloc, Map.get(cost, :generic, 0)}, fn mt, {alloc, gen} ->
        have = Map.fetch!(rem_init, mt)
        take = min(gen, have)

        if take > 0 do
          {Map.update(alloc, mt, take, &(&1 + take)), gen - take}
        else
          {alloc, gen}
        end
      end)

    rem_cost =
      rem_spec
      |> then(&if(rem_snow > 0, do: Map.put(&1, :S, rem_snow), else: &1))
      |> then(&if(rem_generic > 0, do: Map.put(&1, :generic, rem_generic), else: &1))

    if map_size(rem_cost) == 0 do
      {:ok, init_alloc}
    else
      finish_prioritized_allocation(
        init_alloc,
        {added_pool, added_snow},
        {final_pool, final_snow},
        rem_cost,
        cost
      )
    end
  end

  defp finish_prioritized_allocation(
         init_alloc,
         {added_pool, added_snow},
         {final_pool, final_snow},
         rem_cost,
         cost
       ) do
    case choose_pool_allocation(pool_struct_with_snow(added_pool, added_snow), rem_cost) do
      {:ok, added_alloc} ->
        merged =
          Map.merge(init_alloc, added_alloc, fn _k, v1, v2 -> v1 + v2 end)
          |> Enum.filter(fn {_k, v} -> v > 0 end)
          |> Map.new()

        {:ok, merged}

      :cannot_pay ->
        choose_pool_allocation(pool_struct_with_snow(final_pool, final_snow), cost)
    end
  end

  defp choose_payment_allocation(initial_usable, current_usable, raw_pool, solver_cost) do
    case choose_pool_allocation_prioritizing_initial(initial_usable, current_usable, solver_cost) do
      {:ok, alloc} ->
        alloc

      :cannot_pay ->
        # Fall back to a cost-sized allocation from the raw mana pool (which may include
        # restricted or non-snow mana) so the engine itself exercises CR 106.6 and
        # CR 107.4h validation rather than rejecting early on a total-amount mismatch.
        relaxed_cost = fold_snow_into_generic(solver_cost)

        case choose_pool_allocation(ManaPool.from_map(raw_pool), relaxed_cost) do
          {:ok, alloc} -> alloc
          :cannot_pay -> raw_pool
        end
    end
  end

  defp pool_struct_with_snow(total_map, snow_map) do
    Enum.reduce(ManaPool.mana_types(), ManaPool.new(), fn mt, pool ->
      total = Map.get(total_map, mt, 0)
      snow = min(Map.get(snow_map, mt, 0), total)
      plain = total - snow

      pool
      |> then(&if(plain > 0, do: ManaPool.add(&1, mt, plain), else: &1))
      |> then(&if(snow > 0, do: ManaPool.add_special(&1, mt, snow, snow_source?: true), else: &1))
    end)
  end

  defp fold_snow_into_generic(cost) when is_map(cost) do
    case Map.pop(cost, :S, 0) do
      {0, _} -> cost
      {s, rest} -> Map.update(rest, :generic, s, &(&1 + s))
    end
  end

  defp choose_pool_allocation(pool_struct, cost) do
    case ManaPool.unambiguous_payment(pool_struct, cost) do
      {:ok, alloc} ->
        {:ok, alloc}

      :ambiguous ->
        case ManaPool.payment_choices(pool_struct, cost, 1) do
          [first | _] -> {:ok, first}
          [] -> :cannot_pay
        end

      {:error, _} ->
        :cannot_pay
    end
  end

  # --- Pass loops and prompt resolution ---

  defp maybe_begin_game(ctx, pool, mode) do
    view = Projection.omniscient(ctx.state)

    cond do
      view.status != :pregame ->
        {:ok, ctx, pool}

      not is_nil(view.pending_prompt) ->
        resolve_prompts(ctx, view.pending_prompt.player_id, view.pending_prompt, pool, true, mode)

      true ->
        case Engine.begin_game(ctx.state) do
          {:ok, st, evs} ->
            {:ok, update_ctx(ctx, st, evs), pool}

          {:awaiting_input, p, pr, st, evs} ->
            resolve_prompts(update_ctx(ctx, st, evs), p, pr, pool, true, mode)

          {:error, reason} ->
            {:rejected, reason, ctx}
        end
    end
  end

  defp pass_until_stack_empty(_ctx, _pool, _mode, iter) when iter >= @max_pass_iterations do
    {:fail, "pass_until: stack_empty exceeded #{@max_pass_iterations} transitions"}
  end

  defp pass_until_stack_empty(ctx, pool, mode, iter) do
    view = Projection.omniscient(ctx.state)

    cond do
      view.status == :finished ->
        {:ok, ctx, pool}

      view.stack == [] and not is_nil(view.priority_player_id) ->
        {:ok, ctx, pool}

      not is_nil(view.pending_prompt) ->
        resolve_and_continue_stack_empty(ctx, view.pending_prompt, pool, mode, iter)

      not is_nil(view.priority_player_id) ->
        pass_and_continue_stack_empty(ctx, view.priority_player_id, pool, mode, iter)

      true ->
        {:fail, "pass_until stack_empty stuck with no priority and no prompt"}
    end
  end

  defp resolve_and_continue_stack_empty(ctx, prompt, pool, mode, iter) do
    with {:ok, next_ctx, next_pool} <-
           resolve_prompts(ctx, prompt.player_id, prompt, pool, true, mode) do
      pass_until_stack_empty(next_ctx, next_pool, mode, iter + 1)
    end
  end

  defp pass_and_continue_stack_empty(ctx, pid, pool, mode, iter) do
    case Engine.handle_action(ctx.state, pid, :pass_priority) do
      {:ok, st, evs} ->
        pass_until_stack_empty(update_ctx(ctx, st, evs), pool, mode, iter + 1)

      {:awaiting_input, p, pr, st, evs} ->
        resolve_and_continue_stack_empty(
          update_ctx(ctx, st, evs),
          %{pr | player_id: p},
          pool,
          mode,
          iter
        )

      {:error, reason} ->
        {:fail, "pass_until stack_empty error: #{inspect(reason)}"}
    end
  end

  # `moved?` ensures `pass_until` advances to the next occurrence when already at `target`;
  # callers transitioning out of `:pregame` pass `moved? = true` once the game has begun.
  defp pass_until_step(_ctx, target, _pool, _moved?, _mode, iter)
       when iter >= @max_pass_iterations do
    {:fail, "pass_until #{inspect(target)} exceeded #{@max_pass_iterations} transitions"}
  end

  defp pass_until_step(ctx, target, pool, moved?, mode, iter) do
    view = Projection.omniscient(ctx.state)

    cond do
      moved? and reached_step?(view, target) ->
        {:ok, ctx, pool}

      view.status == :finished ->
        {:fail,
         "game ended in #{inspect({view.phase, view.step})} before reaching #{inspect(target)}"}

      not is_nil(view.pending_prompt) ->
        resolve_and_continue_step(
          ctx,
          view.pending_prompt,
          step_position(view),
          target,
          pool,
          moved?,
          mode,
          iter
        )

      not is_nil(view.priority_player_id) ->
        pass_and_continue_step(
          ctx,
          view.priority_player_id,
          step_position(view),
          target,
          pool,
          moved?,
          mode,
          iter
        )

      true ->
        {:fail, "pass_until #{inspect(target)} stuck"}
    end
  end

  defp resolve_and_continue_step(ctx, prompt, prev_pos, target, pool, moved?, mode, iter) do
    with {:ok, next_ctx, next_pool} <-
           resolve_prompts(ctx, prompt.player_id, prompt, pool, true, mode) do
      now_moved? = moved? or step_position(Projection.omniscient(next_ctx.state)) != prev_pos
      pass_until_step(next_ctx, target, next_pool, now_moved?, mode, iter + 1)
    end
  end

  defp pass_and_continue_step(ctx, pid, prev_pos, target, pool, moved?, mode, iter) do
    case Engine.handle_action(ctx.state, pid, :pass_priority) do
      {:ok, st, evs} ->
        next_ctx = update_ctx(ctx, st, evs)
        now_moved? = moved? or step_position(Projection.omniscient(next_ctx.state)) != prev_pos
        pass_until_step(next_ctx, target, pool, now_moved?, mode, iter + 1)

      {:awaiting_input, p, pr, st, evs} ->
        resolve_and_continue_step(
          update_ctx(ctx, st, evs),
          %{pr | player_id: p},
          prev_pos,
          target,
          pool,
          moved?,
          mode,
          iter
        )

      {:error, reason} ->
        {:fail, "pass_until #{inspect(target)} error: #{inspect(reason)}"}
    end
  end

  defp reached_step?(view, target_phase_step) do
    {view.phase, view.step} == target_phase_step and
      (not is_nil(view.priority_player_id) or view.status == :finished)
  end

  defp pass_until_prompt(ctx, target_kind, pool, iter \\ 0)

  defp pass_until_prompt(_ctx, target_kind, _pool, iter) when iter >= @max_pass_iterations do
    {:fail, "timed out waiting for #{target_kind} prompt"}
  end

  defp pass_until_prompt(ctx, target_kind, pool, iter) do
    view = Projection.omniscient(ctx.state)

    cond do
      match?(%Prompt{kind: ^target_kind}, view.pending_prompt) ->
        {:ok, ctx, pool}

      view.status == :finished ->
        {:fail, "game finished before #{target_kind}"}

      not is_nil(view.pending_prompt) ->
        resolve_and_continue_prompt(ctx, view.pending_prompt, target_kind, pool, iter)

      not is_nil(view.priority_player_id) ->
        pass_and_continue_prompt(ctx, view.priority_player_id, target_kind, pool, iter)

      true ->
        {:fail, "stuck waiting for #{target_kind}"}
    end
  end

  defp resolve_and_continue_prompt(ctx, prompt, target_kind, pool, iter) do
    with {:ok, next_ctx, next_pool} <-
           resolve_prompts(ctx, prompt.player_id, prompt, pool, true, :normal) do
      pass_until_prompt(next_ctx, target_kind, next_pool, iter + 1)
    end
  end

  defp pass_and_continue_prompt(ctx, pid, target_kind, pool, iter) do
    case Engine.handle_action(ctx.state, pid, :pass_priority) do
      {:ok, st, evs} ->
        pass_until_prompt(update_ctx(ctx, st, evs), target_kind, pool, iter + 1)

      {:awaiting_input, _p, %Prompt{kind: ^target_kind}, st, evs} ->
        {:ok, update_ctx(ctx, st, evs), pool}

      {:awaiting_input, p, pr, st, evs} ->
        resolve_and_continue_prompt(
          update_ctx(ctx, st, evs),
          %{pr | player_id: p},
          target_kind,
          pool,
          iter
        )

      {:error, reason} ->
        {:fail, "error advancing to #{target_kind}: #{inspect(reason)}"}
    end
  end

  defp resolve_prompts(ctx, pid, %Prompt{kind: kind}, pool, true, mode)
       when kind in [:declare_attackers, :declare_blockers],
       do: submit_prompt_answer(ctx, pid, %{}, pool, true, mode)

  defp resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: kind, options: %{candidates: []}},
         pool,
         false,
         :normal
       )
       when kind in [:declare_attackers, :declare_blockers],
       do: submit_prompt_answer(ctx, pid, %{}, pool, false, :normal)

  defp resolve_prompts(ctx, pid, prompt, pool, auto_empty_combat?, mode),
    do:
      do_resolve_prompts(
        record_asked(ctx, pid),
        pid,
        prompt,
        pool,
        auto_empty_combat?,
        mode
      )

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: kind} = prompt, pool, auto_empty_combat?, mode)
       when kind in [:cleanup_discard, :discard],
       do: answer_cleanup_discard(ctx, pid, prompt, pool, auto_empty_combat?, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :assign_combat_damage} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_combat_damage(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :scry} = prompt, pool, auto, mode),
    do: answer_scry(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :surveil} = prompt, pool, auto, mode),
    do: answer_surveil(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :search_library} = prompt, pool, auto, mode),
    do: answer_search_library(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :confirm_may} = prompt, pool, auto, mode),
    do: answer_confirm_may(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :order_triggers} = prompt, pool, auto, mode),
    do: answer_order_triggers(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_modes} = prompt, pool, auto, mode),
    do: answer_trigger_modes(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_targets} = prompt, pool, auto, mode),
    do: answer_trigger_targets(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :divide_among_targets} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_divide_among_targets(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :pay_optional_cost} = prompt, pool, auto, mode),
    do: answer_pay_optional_cost(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :proliferate} = prompt, pool, auto, mode) do
    answer_choice_prompt(ctx, pid, prompt, pool, auto, mode, %{
      key: "choose",
      translate: &translate_proliferate(ctx, &1, prompt.options.candidates),
      on_none:
        &answer_choose_objects_default(
          ctx,
          pid,
          prompt,
          prompt.options.candidates,
          "choose",
          &1,
          auto,
          mode
        )
    })
  end

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_objects} = prompt, pool, auto, mode),
    do: answer_choose_objects(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :legend_rule} = prompt, pool, auto, mode),
    do: answer_legend_rule(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_replacement} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_replacement_order(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_creature_type} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_creature_type(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_card_name} = prompt, pool, auto, mode),
    do: answer_card_name(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_color} = prompt, pool, auto, mode),
    do: answer_choose_color(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_mana} = prompt, pool, auto, mode),
    do: answer_choose_mana(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_new_targets} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_new_targets(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :retarget_stack_object} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_new_targets(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :sacrifice_objects} = prompt, pool, auto, mode),
    do: answer_sacrifice_objects(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_cast_from_exile} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_cast_from_exile(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_attach} = prompt, pool, auto, mode),
    do: answer_choose_attach(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_play_permission} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_choose_play_permission(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_keep_per_type} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_choose_keep_per_type(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :separate_piles} = prompt, pool, auto, mode),
    do: answer_separate_piles(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_pile} = prompt, pool, auto, mode),
    do: answer_choose_pile(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :choose_option} = prompt, pool, auto, mode),
    do: answer_choose_option(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(
         ctx,
         pid,
         %Prompt{kind: :choose_starting_player} = prompt,
         pool,
         auto,
         mode
       ),
       do: answer_starting_player(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :mulligan_decision} = prompt, pool, auto, mode),
    do: answer_mulligan_decision(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :mulligan_bottom} = prompt, pool, auto, mode),
    do: answer_mulligan_bottom(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: :opening_hand} = prompt, pool, auto, mode),
    do: answer_opening_hand(ctx, pid, prompt, pool, auto, mode)

  defp do_resolve_prompts(ctx, pid, %Prompt{kind: kind} = prompt, pool, auto, mode)
       when kind in [:order_library_cards, :order_graveyard_cards] do
    case CardOrder.answer(ctx, pid, prompt, pool) do
      {:ok, next_pool, answer} ->
        submit_prompt_answer(ctx, pid, answer, next_pool, auto, mode)

      {:unanswered, checked_pool} ->
        unanswered_or_illegal(ctx, pid, prompt, checked_pool, auto, mode, "library_order")

      {:fail, _} = failure ->
        failure
    end
  end

  defp do_resolve_prompts(_ctx, pid, %Prompt{kind: :choose_player}, _pool, _auto, _mode) do
    {:fail,
     "unanswered prompt :choose_player for #{pid} (multiplayer prompt has no SCENARIOS.md choice key)"}
  end

  defp do_resolve_prompts(ctx, pid, prompt, pool, auto_empty_combat?, :illegal),
    do: try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

  defp do_resolve_prompts(_ctx, pid, %Prompt{kind: other}, _pool, _auto, _mode),
    do: {:fail, "unanswered prompt #{inspect(other)} for #{pid}"}

  defp answer_divide_among_targets(ctx, pid, %Prompt{options: opts} = prompt, pool, auto, mode) do
    # CR 601.2d / CR 603.3d: Consume and validate any explicit `trigger_targets.divide`
    # bound to this trigger instance first, even when only one legal division exists.
    case ChoicePool.pop_trigger_divide(pool, pid, Map.get(opts, :trigger_id)) do
      {:ok, raw_div, next_pool} ->
        answer_bound_trigger_divide(ctx, pid, opts, raw_div, next_pool, auto, mode)

      :none ->
        answer_divide_among_targets_auto(ctx, pid, opts, prompt, pool, auto, mode)
    end
  end

  defp answer_bound_trigger_divide(ctx, pid, opts, raw_div, pool, auto, mode) do
    view = Projection.omniscient(ctx.state)

    with {:ok, div_map} <- TargetDivision.translate(view, ctx.labels, raw_div),
         :ok <-
           TargetDivision.verify_prompt_keys(
             div_map,
             Map.get(opts, :targets),
             raw_div,
             pid
           ) do
      submit_prompt_answer(ctx, pid, div_map, pool, auto, mode)
    end
  end

  defp answer_divide_among_targets_auto(ctx, pid, opts, prompt, pool, auto, mode) do
    targets = Map.get(opts, :targets)
    total = Map.get(opts, :total)

    case TargetDivision.single(targets, total) do
      {:ok, div_map} ->
        submit_prompt_answer(ctx, pid, div_map, pool, auto, mode)

      :ambiguous when mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto)

      :ambiguous ->
        count = if is_list(targets), do: length(targets), else: 0

        {:fail,
         "unanswered prompt :divide_among_targets for #{pid}: multiple legal divisions (#{count} targets, total #{inspect(total)})"}
    end
  end

  defp answer_choose_mana(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "mana",
      translate: &translate_mana_choice/1,
      on_none: fn p ->
        if mode == :illegal do
          try_all_illegal_prompt_answers(ctx, pid, prompt, p, auto_empty_combat?)
        else
          {:fail, "unanswered question: mana for #{pid}"}
        end
      end
    })
  end

  defp answer_choice_prompt(ctx, pid, _prompt, pool, auto, mode, %{
         key: "choose",
         translate: translate,
         on_none: on_none
       }) do
    with {:ok, pool} <- maybe_test_illegal_choice(ctx, pid, pool, "choose", translate) do
      case ChoicePool.pop_legal_choose(pool, pid) do
        {:ok, raw, next_pool} ->
          submit_translated_prompt(ctx, pid, raw, translate, next_pool, auto, mode)

        :exhausted ->
          {:fail, "choose list exhausted for #{pid}"}

        :none ->
          on_none.(pool)
      end
    end
  end

  # CR 701.22 / CR 701.25: `scry` and `surveil` answers are consumed FIFO, one per
  # prompt in resolution order. Each prompt re-projects state fresh (`answer_scry/6`,
  # `answer_surveil/6`) so labels resolve against the current library state.
  defp answer_choice_prompt(ctx, pid, _prompt, pool, auto, mode, %{
         key: key,
         translate: translate,
         on_none: on_none
       })
       when key in ["scry", "surveil"] do
    with {:ok, pool} <- maybe_test_illegal_choice(ctx, pid, pool, key, translate) do
      popped =
        case key do
          "scry" -> ChoicePool.pop_legal_scry(pool, pid)
          "surveil" -> ChoicePool.pop_legal_surveil(pool, pid)
        end

      case popped do
        {:ok, raw, next_pool} ->
          submit_translated_prompt(ctx, pid, raw, translate, next_pool, auto, mode)

        :exhausted ->
          {:fail, "unanswered question: #{key} exhausted for #{pid}"}

        :none ->
          on_none.(pool)
      end
    end
  end

  defp answer_choice_prompt(ctx, pid, _prompt, pool, auto, mode, %{
         key: key,
         translate: translate,
         on_none: on_none
       }) do
    with {:ok, pool} <- maybe_test_illegal_choice(ctx, pid, pool, key, translate) do
      case ChoicePool.pop_legal(pool, pid, key) do
        {:ok, raw, next_pool} ->
          submit_translated_prompt(ctx, pid, raw, translate, next_pool, auto, mode)

        :none ->
          on_none.(pool)
      end
    end
  end

  defp submit_translated_prompt(ctx, pid, raw, translate, next_pool, auto, mode) do
    case translate.(raw) do
      {:ok, answer} ->
        submit_prompt_answer(ctx, pid, answer, next_pool, auto, mode)

      {:invalid_choice, msg} ->
        {:fail, msg}

      {:fail, _} = err ->
        err
    end
  end

  defp unanswered_or_illegal(ctx, pid, prompt, pool, auto, :illegal, _label),
    do: try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto)

  defp unanswered_or_illegal(_ctx, pid, _prompt, _pool, _auto, _mode, label),
    do: {:fail, "unanswered question: #{label} for #{pid}"}

  defp answer_cleanup_discard(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "discard",
      translate: &translate_label_list(view, ctx.labels, &1),
      on_none: fn pool ->
        answer_cleanup_discard_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode)
      end
    })
  end

  defp answer_cleanup_discard_default(ctx, _view, pid, prompt, pool, auto, :illegal),
    do: try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto)

  defp answer_cleanup_discard_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode) do
    hand = prompt.options.hand
    count = prompt.options.count
    optional? = Map.get(prompt.options, :optional?, false)

    cond do
      # Optional discard ("unless they discard a card") always allows declining (`[]`) as
      # a second legal choice whenever `length(hand) >= count`, so never auto-answer it.
      optional? ->
        {:fail, "unanswered question: optional discard for #{pid}"}

      count == length(hand) ->
        submit_prompt_answer(ctx, pid, hand, pool, auto_empty_combat?, mode)

      interchangeable_unlabeled?(view, ctx.labels, hand, ctx.shown_to) ->
        submit_prompt_answer(ctx, pid, Enum.take(hand, count), pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: cleanup_discard for #{pid}"}
    end
  end

  defp answer_combat_damage(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)
    to_assign = prompt.options.attackers

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "damage",
      translate: &translate_damage_spec(view, ctx.labels, &1, to_assign),
      on_none:
        &unanswered_or_illegal(
          ctx,
          pid,
          prompt,
          &1,
          auto_empty_combat?,
          mode,
          "assign_combat_damage"
        )
    })
  end

  defp answer_scry(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "scry",
      translate: &translate_scry_spec(view, ctx.labels, &1),
      on_none: &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "scry")
    })
  end

  defp answer_surveil(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "surveil",
      translate: &translate_surveil_spec(view, ctx.labels, &1),
      on_none: &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "surveil")
    })
  end

  defp answer_separate_piles(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "piles",
      translate: &translate_piles_spec(view, ctx.labels, &1),
      on_none:
        &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "separate_piles")
    })
  end

  defp translate_piles_spec(view, labels, piles_spec) when is_map(piles_spec) do
    bad_keys = Map.keys(piles_spec) -- ["face_down", "face_up"]
    missing_keys = ["face_down", "face_up"] -- Map.keys(piles_spec)

    cond do
      bad_keys != [] ->
        {:fail, "unsupported piles keys: #{inspect(bad_keys)}"}

      missing_keys != [] ->
        {:fail, "missing piles keys: #{inspect(missing_keys)}"}

      true ->
        fd_labels = Map.fetch!(piles_spec, "face_down")
        fu_labels = Map.fetch!(piles_spec, "face_up")

        with {:ok, fd_oids} <- translate_label_list(view, labels, fd_labels),
             {:ok, fu_oids} <- translate_label_list(view, labels, fu_labels) do
          {:ok, %{face_down: fd_oids, face_up: fu_oids}}
        end
    end
  end

  defp translate_piles_spec(_view, _labels, other),
    do: {:fail, "invalid piles choice: #{inspect(other)}"}

  defp answer_choose_pile(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "option",
      translate: &translate_pile_option/1,
      on_none:
        &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "choose_pile")
    })
  end

  defp translate_pile_option("face_up"), do: {:ok, :face_up}
  defp translate_pile_option("face_down"), do: {:ok, :face_down}
  defp translate_pile_option(other), do: {:fail, "unsupported pile option: #{inspect(other)}"}

  defp answer_choose_option(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    case Map.get(prompt.options, :reason) do
      :dredge ->
        answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
          key: "choose",
          translate: &translate_dredge(ctx, prompt.options.options, &1),
          on_none:
            &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "choose")
        })

      :library_position ->
        answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
          key: "option",
          translate: &translate_library_pos_option/1,
          on_none:
            &unanswered_or_illegal(
              ctx,
              pid,
              prompt,
              &1,
              auto_empty_combat?,
              mode,
              "choose_option"
            )
        })

      :unless_action ->
        answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
          key: "option",
          translate: &translate_unless_option/1,
          on_none: &answer_unless_option_default(ctx, pid, prompt, &1, auto_empty_combat?, mode)
        })

      other_reason ->
        {:fail, "unsupported choose_option reason: #{inspect(other_reason)}"}
    end
  end

  defp translate_dredge(_ctx, _options, []), do: {:ok, :draw}

  defp translate_dredge(ctx, options, [label]) when is_binary(label) do
    with {:ok, oid} <- resolve_label(Projection.omniscient(ctx.state), ctx.labels, label) do
      case Enum.find(options, &match?({:dredge, ^oid, _}, &1)) do
        nil -> {:invalid_choice, "ineligible dredge card: #{label}"}
        option -> {:ok, option}
      end
    end
  end

  defp translate_dredge(_, _, _), do: {:invalid_choice, "choose one dredge card or none"}

  defp answer_unless_option_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    case Map.get(prompt.options, :options, []) do
      [only] when mode != :illegal ->
        submit_prompt_answer(ctx, pid, only, pool, auto_empty_combat?, mode)

      _ ->
        unanswered_or_illegal(ctx, pid, prompt, pool, auto_empty_combat?, mode, "choose_option")
    end
  end

  defp translate_unless_option("sacrifice"), do: {:ok, :sacrifice}
  defp translate_unless_option("discard"), do: {:ok, :discard}
  defp translate_unless_option("lose_life"), do: {:ok, :lose_life}

  defp translate_unless_option(other),
    do: {:fail, "unsupported unless option: #{inspect(other)}"}

  defp translate_library_pos_option("top"), do: {:ok, :top}
  defp translate_library_pos_option("bottom"), do: {:ok, :bottom}

  defp translate_library_pos_option(other),
    do: {:fail, "unsupported library position option: #{inspect(other)}"}

  defp answer_starting_player(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "starting_player",
      translate: &translate_player_choice/1,
      on_none:
        &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "starting_player")
    })
  end

  defp translate_player_choice("alice"), do: {:ok, :alice}
  defp translate_player_choice("bob"), do: {:ok, :bob}

  defp translate_player_choice(other),
    do: {:fail, "unsupported starting_player choice: #{inspect(other)}"}

  defp answer_mulligan_decision(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    case ChoicePool.pop_mulligan_decision(pool, pid) do
      {:ok, decision, next_pool} ->
        submit_prompt_answer(ctx, pid, decision, next_pool, auto_empty_combat?, mode)

      :none ->
        unanswered_or_illegal(ctx, pid, prompt, pool, auto_empty_combat?, mode, "mulligans")
    end
  end

  defp answer_mulligan_bottom(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)
    hand = prompt.options.hand
    translator = &translate_hand_entries(ctx, view, &1, hand, "bottom")

    with {:ok, pool} <- maybe_test_illegal_bottom(ctx, pid, pool, translator) do
      case ChoicePool.pop_legal_bottom(pool, pid) do
        {:ok, list, next_pool} ->
          submit_translated_prompt(
            ctx,
            pid,
            list,
            translator,
            next_pool,
            auto_empty_combat?,
            mode
          )

        :exhausted ->
          {:fail, "bottom for #{pid} has fewer rounds than mulligans"}

        :none ->
          answer_mulligan_bottom_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode)
      end
    end
  end

  defp maybe_test_illegal_bottom(ctx, pid, pool, translator) do
    case ChoicePool.pop_illegal_bottom(pool, pid) do
      :none ->
        {:ok, pool}

      :exhausted ->
        {:fail, "illegal.bottom for #{pid} has fewer rounds than mulligans"}

      {:ok, nil, next_pool} ->
        {:ok, next_pool}

      {:ok, ill_list, next_pool} ->
        test_illegal_choice_answer(ctx, pid, "bottom", ill_list, translator, next_pool)
    end
  end

  defp answer_mulligan_bottom_default(ctx, _view, pid, prompt, pool, auto, :illegal),
    do: try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto)

  defp answer_mulligan_bottom_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode) do
    hand = prompt.options.hand
    count = prompt.options.count

    cond do
      length(hand) == 1 and count == 1 ->
        submit_prompt_answer(ctx, pid, hand, pool, auto_empty_combat?, mode)

      interchangeable_unlabeled?(view, ctx.labels, hand, ctx.shown_to) ->
        submit_prompt_answer(ctx, pid, Enum.take(hand, count), pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: mulligan_bottom for #{pid}"}
    end
  end

  defp answer_opening_hand(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    # CR 103.6: The engine prompts every live player for `:opening_hand` so hand contents
    # are not leaked, while scenarios only specify `opening_hand` for players holding a
    # card with an opening-hand action. When `candidates == []`, submit `[]` directly
    # without touching `pool` so spurious `opening_hand` choices still fail as unused.
    if Map.get(prompt.options, :candidates, []) == [] do
      submit_prompt_answer(ctx, pid, [], pool, auto_empty_combat?, mode)
    else
      view = Projection.omniscient(ctx.state)
      hand = Map.get(prompt.options, :hand, prompt.options.candidates)

      answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
        key: "opening_hand",
        translate: &translate_hand_entries(ctx, view, &1, hand, "opening_hand"),
        on_none:
          &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "opening_hand")
      })
    end
  end

  defp translate_hand_entries(ctx, view, entries, hand_oids, key_name) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn entry, {:ok, acc, picked} ->
      case translate_hand_entry(ctx, view, entry, hand_oids, picked, key_name) do
        {:ok, oid} -> {:cont, {:ok, [oid | acc], MapSet.put(picked, oid)}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
    |> case do
      {:ok, rev_oids, _picked} -> {:ok, Enum.reverse(rev_oids)}
      {:fail, _} = f -> f
    end
  end

  defp translate_hand_entries(_ctx, _view, other, _hand_oids, key_name),
    do: {:fail, "invalid #{key_name} list #{inspect(other)}"}

  defp translate_hand_entry(ctx, view, label, _hand_oids, _picked, _key_name)
       when is_binary(label) do
    case translate_label_list(view, ctx.labels, [label]) do
      {:ok, [oid]} -> {:ok, oid}
      other -> other
    end
  end

  defp translate_hand_entry(
         ctx,
         view,
         %{"match" => matcher} = entry,
         hand_oids,
         picked,
         key_name
       )
       when is_map(matcher) and map_size(entry) == 1 do
    remaining = Enum.reject(hand_oids, &MapSet.member?(picked, &1))

    case Expectations.matching_unlabeled(ctx.state, matcher, ctx.labels, remaining, ctx.shown_to) do
      [] ->
        {:fail, "#{key_name} match #{inspect(matcher)} matched no remaining card in hand"}

      [oid] ->
        {:ok, oid}

      [oid | _] = many ->
        if interchangeable_unlabeled?(view, ctx.labels, many, ctx.shown_to) do
          {:ok, oid}
        else
          {:fail, "#{key_name} match #{inspect(matcher)} matched non-interchangeable cards"}
        end
    end
  end

  defp translate_hand_entry(_ctx, _view, other, _hand_oids, _picked, key_name),
    do: {:fail, "invalid #{key_name} entry #{inspect(other)}"}

  defp answer_search_library(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "search",
      translate: &translate_label_list(view, ctx.labels, &1),
      on_none: &answer_search_library_default(ctx, pid, prompt, &1, auto_empty_combat?, mode)
    })
  end

  defp answer_search_library_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      prompt.options.min == 0 and prompt.options.max == 0 ->
        # Unique legal answer: `[]` when no legal search candidates exist.
        submit_prompt_answer(ctx, pid, [], pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: search_library for #{pid}"}
    end
  end

  # CR 616.1: `replacement_order` names every replacement effect competing at the start
  # of the event. On `round == 0`, the offered candidates must match the listed sources
  # exactly (an absent listed source is unused; an unlisted candidate is an unexpected
  # effect). On subsequent rounds of the same event (`round > 0`), pick the first
  # remaining label still offered, skipping effects that stopped applying (CR 616.1f).
  # A fresh event (`round == 0`) clears any leftover continuation from an earlier event.
  defp answer_replacement_order(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    if Map.get(prompt.options, :round, 0) == 0 do
      answer_replacement_round_zero(ctx, pid, prompt, pool, auto_empty_combat?, mode)
    else
      answer_replacement_next_round(ctx, pid, prompt, pool, auto_empty_combat?, mode)
    end
  end

  defp answer_replacement_round_zero(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    pool = ChoicePool.delete_replacement_rest(pool, pid)

    with {:ok, pool} <- maybe_test_illegal_replacement_order(ctx, pid, prompt, pool) do
      case ChoicePool.pop_legal_replacement_order(pool, pid) do
        {:ok, list, next_pool} ->
          validate_and_choose_replacement(
            ctx,
            pid,
            prompt,
            list,
            next_pool,
            auto_empty_combat?,
            mode
          )

        :none ->
          answer_replacement_without_list(ctx, pid, prompt, pool, auto_empty_combat?, mode)

        :exhausted ->
          if mode == :illegal do
            try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)
          else
            {:fail, "unanswered question: replacement_order exhausted for #{pid}"}
          end
      end
    end
  end

  defp validate_and_choose_replacement(
         ctx,
         pid,
         prompt,
         list,
         next_pool,
         auto_empty_combat?,
         mode
       ) do
    cands = prompt.options.candidates

    with {:ok, pairs} <- resolve_replacement_order_labels(ctx.labels, list, pid) do
      cand_eids = MapSet.new(cands, & &1.source_entity_id)
      listed_eids = MapSet.new(pairs, &elem(&1, 1))
      missing = for {label, eid} <- pairs, not MapSet.member?(cand_eids, eid), do: label

      unlisted =
        for c <- cands, not MapSet.member?(listed_eids, c.source_entity_id), do: c.source_name

      case {missing, unlisted} do
        {[], []} ->
          choose_replacement_from(
            ctx,
            pid,
            prompt,
            pairs,
            listed_eids,
            next_pool,
            auto_empty_combat?,
            mode
          )

        {[], _} ->
          {:fail, "replacement_order for #{pid} omits competing effects of: #{inspect(unlisted)}"}

        {_, _} ->
          {:fail, "unused replacement_order labels for #{pid}: #{inspect(missing)}"}
      end
    end
  end

  defp answer_replacement_next_round(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    cands = prompt.options.candidates

    case ChoicePool.replacement_rest(pool, pid) do
      %{rest: rest_pairs, listed_eids: listed_eids} ->
        unlisted =
          for c <- cands, not MapSet.member?(listed_eids, c.source_entity_id), do: c.source_name

        if unlisted == [] do
          choose_replacement_from(
            ctx,
            pid,
            prompt,
            rest_pairs,
            listed_eids,
            pool,
            auto_empty_combat?,
            mode
          )
        else
          {:fail, "replacement_order for #{pid} omits competing effects of: #{inspect(unlisted)}"}
        end

      nil ->
        answer_replacement_without_list(ctx, pid, prompt, pool, auto_empty_combat?, mode)
    end
  end

  defp resolve_replacement_order_labels(labels_map, list, pid) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, [], MapSet.new(), MapSet.new()}, fn label, acc ->
      add_replacement_order_label(labels_map, label, pid, acc)
    end)
    |> case do
      {:ok, pairs, _sl, _se} -> {:ok, pairs}
      {:fail, _} = err -> err
    end
  end

  defp resolve_replacement_order_labels(_labels_map, other, pid) do
    {:fail, "invalid replacement_order for #{pid}: #{inspect(other)}"}
  end

  defp add_replacement_order_label(labels_map, label, pid, {:ok, acc, seen_labels, seen_eids})
       when is_binary(label) do
    if MapSet.member?(seen_labels, label) do
      {:halt, {:fail, "duplicate label #{inspect(label)} in replacement_order for #{pid}"}}
    else
      resolve_unique_replacement_eid(labels_map, label, pid, acc, seen_labels, seen_eids)
    end
  end

  defp add_replacement_order_label(_labels_map, other, pid, _acc) do
    {:halt, {:fail, "invalid replacement_order label for #{pid}: #{inspect(other)}"}}
  end

  defp resolve_unique_replacement_eid(labels_map, label, pid, acc, seen_labels, seen_eids) do
    case Map.fetch(labels_map, label) do
      {:ok, eid} when not is_nil(eid) ->
        if MapSet.member?(seen_eids, eid) do
          {:halt, {:fail, "duplicate source #{inspect(label)} in replacement_order for #{pid}"}}
        else
          {:cont,
           {:ok, acc ++ [{label, eid}], MapSet.put(seen_labels, label),
            MapSet.put(seen_eids, eid)}}
        end

      _ ->
        {:halt, {:fail, "unknown label #{inspect(label)} in replacement_order for #{pid}"}}
    end
  end

  defp maybe_test_illegal_replacement_order(ctx, pid, prompt, pool) do
    case ChoicePool.pop_illegal(pool, pid, "replacement_order") do
      :none ->
        {:ok, pool}

      {:ok, raw_bad, next_pool} ->
        run_illegal_replacement_trial(ctx, pid, prompt, raw_bad, next_pool)
    end
  end

  defp run_illegal_replacement_trial(ctx, pid, prompt, raw_bad, next_pool) do
    with {:ok, pairs} <- resolve_replacement_order_labels(ctx.labels, raw_bad, pid) do
      case trial_illegal_replacement_order(ctx.state, pid, prompt, pairs) do
        :rejected ->
          {:ok, next_pool}

        :accepted ->
          {:fail, "illegal choice #{pid}.illegal.replacement_order was accepted by engine"}
      end
    end
  end

  defp trial_illegal_replacement_order(state, pid, _prompt, []) do
    case Engine.handle_action(state, pid, {:respond, :empty_replacement_order}) do
      {:error, _} -> :rejected
      _ -> :accepted
    end
  end

  defp trial_illegal_replacement_order(state, pid, prompt, [{_label, eid} | rest]) do
    cands = prompt.options.candidates

    answer =
      case Enum.find(cands, &(&1.source_entity_id == eid)) do
        nil -> {:invalid_replacement_source, eid}
        cand -> cand.id
      end

    case Engine.handle_action(state, pid, {:respond, answer}) do
      {:error, _} ->
        :rejected

      {:awaiting_input, ^pid, %Prompt{kind: :choose_replacement} = next_pr, next_st, _evs}
      when rest != [] ->
        if Map.get(next_pr.options, :round, 0) > 0 do
          trial_illegal_replacement_order(next_st, pid, next_pr, rest)
        else
          :accepted
        end

      _accepted ->
        :accepted
    end
  end

  defp choose_replacement_from(
         ctx,
         pid,
         prompt,
         pairs,
         listed_eids,
         pool,
         auto_empty_combat?,
         mode
       ) do
    cands = prompt.options.candidates

    found =
      pairs
      |> Enum.with_index()
      |> Enum.find_value(fn {{_label, eid}, idx} ->
        case Enum.find(cands, &(&1.source_entity_id == eid)) do
          nil -> nil
          cand -> {cand, Enum.drop(pairs, idx + 1)}
        end
      end)

    case found do
      {cand, rest} ->
        next_pool =
          ChoicePool.put_replacement_rest(pool, pid, %{rest: rest, listed_eids: listed_eids})

        submit_prompt_answer(ctx, pid, cand.id, next_pool, auto_empty_combat?, mode)

      nil ->
        {:fail, "replacement_order for #{pid} did not match any pending replacement candidate"}
    end
  end

  # The engine auto-orders genuinely interchangeable replacement effects itself, so any
  # `:choose_replacement` prompt that reaches the adapter is non-interchangeable and
  # requires an explicit `replacement_order` outside `mode == :illegal`.
  defp answer_replacement_without_list(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    if mode == :illegal do
      try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)
    else
      {:fail, "unanswered question: replacement_order for #{pid}"}
    end
  end

  # CR 614.12a / CR 205.3e: Answers a creature-type choice via the `creature_type` key.
  defp answer_creature_type(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    with {:ok, pool} <-
           maybe_test_illegal_choice(ctx, pid, pool, "creature_type", fn bad -> {:ok, bad} end) do
      case ChoicePool.pop_legal(pool, pid, "creature_type") do
        {:ok, type, next_pool} when is_binary(type) ->
          submit_prompt_answer(ctx, pid, type, next_pool, auto_empty_combat?, mode)

        {:ok, other, _} ->
          {:fail, "invalid creature_type for #{pid}: #{inspect(other)}"}

        :none ->
          unanswered_or_illegal(ctx, pid, prompt, pool, auto_empty_combat?, mode, "creature_type")
      end
    end
  end

  defp answer_card_name(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    with {:ok, pool} <-
           maybe_test_illegal_choice(ctx, pid, pool, "card_name", fn bad -> {:ok, bad} end) do
      case ChoicePool.pop_legal(pool, pid, "card_name") do
        {:ok, name, next_pool} when is_binary(name) ->
          submit_prompt_answer(ctx, pid, name, next_pool, auto_empty_combat?, mode)

        {:ok, other, _} ->
          {:fail, "invalid card_name for #{pid}: #{inspect(other)}"}

        :none ->
          unanswered_or_illegal(ctx, pid, prompt, pool, auto_empty_combat?, mode, "card_name")
      end
    end
  end

  # CR 303.4f: Answers an aura-attachment prompt via `attach: %{aura_label => host_label}`.
  defp answer_choose_attach(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)
    aura_eid = prompt.options.aura_entity_id
    aura_label = Enum.find_value(ctx.labels, fn {lbl, eid} -> if eid == aura_eid, do: lbl end)

    with {:ok, pool} <- maybe_test_illegal_attach(ctx, view, pid, aura_label, pool) do
      case pop_attach_choice(pool, pid, aura_label) do
        {:ok, attach_map, next_pool} when is_map(attach_map) ->
          submit_legal_attach(
            ctx,
            view,
            pid,
            aura_label,
            attach_map,
            next_pool,
            auto_empty_combat?,
            mode
          )

        {:ok, other, _next_pool} ->
          {:fail, "invalid attach choice for #{pid}: #{inspect(other)}"}

        :none ->
          answer_attach_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode)
      end
    end
  end

  defp pop_attach_choice(pool, pid, aura_label) do
    case ChoicePool.peek_legal(pool, pid, "attach") do
      {:ok, attach_map} when is_map(attach_map) ->
        if is_binary(aura_label) and Map.has_key?(attach_map, aura_label),
          do: ChoicePool.pop_legal(pool, pid, "attach"),
          else: :none

      {:ok, _other} ->
        ChoicePool.pop_legal(pool, pid, "attach")

      :none ->
        :none
    end
  end

  defp submit_legal_attach(ctx, view, pid, aura_label, attach_map, next_pool, auto, mode) do
    with {:ok, host_ref} <- translate_attach_choice(view, ctx.labels, aura_label, attach_map) do
      remaining =
        if is_binary(aura_label), do: Map.delete(attach_map, aura_label), else: attach_map

      final_pool =
        restore_remaining_choice(next_pool, :legal, :used_legal, {pid, "attach"}, remaining)

      submit_prompt_answer(ctx, pid, host_ref, final_pool, auto, mode)
    end
  end

  defp translate_attach_choice(view, labels, aura_label, attach_map) do
    if is_binary(aura_label) and Map.has_key?(attach_map, aura_label) do
      TargetRefs.one(view, labels, Map.fetch!(attach_map, aura_label))
    else
      {:fail, "attach choice does not name aura #{inspect(aura_label)}"}
    end
  end

  defp restore_remaining_choice(pool, _map_field, _used_field, _key, remaining)
       when map_size(remaining) == 0,
       do: pool

  defp restore_remaining_choice(pool, map_field, used_field, key, remaining) do
    pool
    |> Map.update!(map_field, &Map.put(&1, key, remaining))
    |> Map.update!(used_field, &MapSet.delete(&1, key))
  end

  defp answer_attach_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode) do
    legal_targets = prompt.options.legal_targets
    all_object_oids = extract_all_object_oids(legal_targets)

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      match?([_single], legal_targets) ->
        # Unique legal attachment target.
        submit_prompt_answer(ctx, pid, hd(legal_targets), pool, auto_empty_combat?, mode)

      is_list(all_object_oids) and length(all_object_oids) > 1 and
          interchangeable_unlabeled?(view, ctx.labels, all_object_oids, ctx.shown_to) ->
        # All legal hosts are interchangeable unlabeled objects.
        submit_prompt_answer(ctx, pid, hd(legal_targets), pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: attach for #{pid}"}
    end
  end

  defp extract_all_object_oids(legal_targets) do
    if Enum.all?(legal_targets, &match?({:object, _}, &1)) do
      Enum.map(legal_targets, fn {:object, oid} -> oid end)
    else
      nil
    end
  end

  defp maybe_test_illegal_attach(ctx, view, pid, aura_label, pool) do
    case ChoicePool.pop_illegal(pool, pid, "attach") do
      :none ->
        {:ok, pool}

      {:ok, attach_map, next_pool} when is_map(attach_map) ->
        test_illegal_attach_map(ctx, view, pid, aura_label, attach_map, pool, next_pool)

      {:ok, other, _next_pool} ->
        {:fail, "invalid illegal.attach choice for #{pid}: #{inspect(other)}"}
    end
  end

  defp test_illegal_attach_map(ctx, view, pid, aura_label, attach_map, orig_pool, next_pool) do
    if is_binary(aura_label) and Map.has_key?(attach_map, aura_label) do
      test_illegal_attach_entry(ctx, view, pid, aura_label, attach_map, next_pool)
    else
      # Entry is for a different aura; restore it untouched for its prompt (or unused check).
      {:ok, orig_pool}
    end
  end

  defp test_illegal_attach_entry(ctx, view, pid, aura_label, attach_map, next_pool) do
    with {:ok, bad_ref} <-
           TargetRefs.one(view, ctx.labels, Map.fetch!(attach_map, aura_label)) do
      case Engine.handle_action(ctx.state, pid, {:respond, bad_ref}) do
        {:error, _reason} ->
          remaining = Map.delete(attach_map, aura_label)

          {:ok,
           restore_remaining_choice(
             next_pool,
             :illegal,
             :used_illegal,
             {pid, "attach"},
             remaining
           )}

        _accepted ->
          {:fail, "illegal choice #{pid}.illegal.attach (#{aura_label}) was accepted by engine"}
      end
    end
  end

  defp answer_choose_play_permission(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    perms = prompt.options.permissions

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      length(perms) == 1 ->
        submit_prompt_answer(ctx, pid, hd(perms).id, pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: choose_play_permission for #{pid}"}
    end
  end

  # CR 614.12a / CR 105.4: Answers a color choice via the `color` key.
  defp answer_choose_color(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "color",
      translate: &translate_color_choice/1,
      on_none: &unanswered_or_illegal(ctx, pid, prompt, &1, auto_empty_combat?, mode, "color")
    })
  end

  defp translate_color_choice(str) when is_binary(str) do
    # Valid lowercase color names map to atoms; invalid or wrong-case strings pass
    # through to the engine so CR 105.4 validation rejects them.
    {:ok, Map.get(@color_str_map, str, str)}
  end

  defp translate_color_choice(other), do: {:ok, other}

  # CR 707.10c / CR 115.7: Translates `new_targets` (`"keep"` or replacement target
  # labels ordered like the original's `targets`, with one list per mode for multi-mode
  # spells). Auto-answers `:keep` only when every slot has a single legal target assignment
  # equal to its current targets and no unequal divided shares.
  defp answer_new_targets(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    with {:ok, pool} <-
           maybe_test_illegal_choice(
             ctx,
             pid,
             pool,
             "new_targets",
             &NewTargets.translate(ctx, view, prompt, &1)
           ) do
      case ChoicePool.pop_legal_new_targets(pool, pid) do
        {:ok, raw, next_pool} ->
          submit_translated_new_targets(
            ctx,
            view,
            pid,
            prompt,
            raw,
            next_pool,
            auto_empty_combat?,
            mode
          )

        :exhausted ->
          {:fail, "unanswered question: new_targets exhausted for #{pid}"}

        :none when prompt.kind == :choose_new_targets ->
          answer_new_targets_default(ctx, pid, prompt, pool, auto_empty_combat?, mode)

        :none ->
          # CR 115.7a: Mandatory retargeting cannot keep the original target.
          answer_retarget_default(ctx, pid, prompt, pool, auto_empty_combat?, mode)
      end
    end
  end

  defp submit_translated_new_targets(
         ctx,
         view,
         pid,
         prompt,
         raw,
         next_pool,
         auto_empty_combat?,
         mode
       ) do
    with {:ok, ans} <- NewTargets.translate(ctx, view, prompt, raw) do
      submit_prompt_answer(ctx, pid, ans, next_pool, auto_empty_combat?, mode)
    end
  end

  defp answer_new_targets_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    slots = Map.get(prompt.options, :slots, [])

    if slots != [] and Enum.all?(slots, &new_targets_slot_only_keep?/1) do
      submit_prompt_answer(ctx, pid, :keep, pool, auto_empty_combat?, mode)
    else
      unanswered_or_illegal(ctx, pid, prompt, pool, auto_empty_combat?, mode, "new_targets")
    end
  end

  defp new_targets_slot_only_keep?(%{legal_targets: legal, current: current} = slot)
       when is_list(legal) and is_list(current) do
    too_few_to_retarget? = length(legal) < length(current)
    subset_of_current? = MapSet.subset?(MapSet.new(legal), MapSet.new(current))

    no_unequal_division? =
      case Map.get(slot, :kept_division) do
        nil -> true
        shares when is_list(shares) -> shares |> Enum.uniq() |> length() <= 1
        _ -> false
      end

    current == [] or too_few_to_retarget? or
      (subset_of_current? and (length(current) <= 1 or no_unequal_division?))
  end

  defp new_targets_slot_only_keep?(_), do: false

  defp answer_retarget_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    slots = Map.get(prompt.options, :slots, [])

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      match?([%{current: [_], other_legal_targets: [_only_ref]}], slots) ->
        [%{other_legal_targets: [only_ref]}] = slots
        submit_prompt_answer(ctx, pid, [only_ref], pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: new_targets for #{pid}"}
    end
  end

  defp answer_sacrifice_objects(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "sacrifice",
      translate: &translate_label_list(view, ctx.labels, &1),
      on_none: &answer_sacrifice_default(ctx, view, pid, prompt, &1, auto_empty_combat?, mode)
    })
  end

  defp answer_sacrifice_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode) do
    cands = prompt.options.candidates
    count_fallback = Map.get(prompt.options, :count)
    min_c = Map.get(prompt.options, :min, count_fallback)
    max_c = Map.get(prompt.options, :max, count_fallback)
    optional? = Map.get(prompt.options, :optional?, false)

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      not optional? and min_c == max_c and length(cands) == min_c ->
        submit_prompt_answer(ctx, pid, cands, pool, auto_empty_combat?, mode)

      not optional? and min_c == max_c and
          interchangeable_unlabeled?(view, ctx.labels, cands, ctx.shown_to) ->
        submit_prompt_answer(ctx, pid, Enum.take(cands, min_c), pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: sacrifice for #{pid}"}
    end
  end

  # CR 608.2g: Casts spells from exile (or another permitted zone) during resolution via
  # `casts`. An `illegal.casts` list of length `k` requires entries `1..(k - 1)` to succeed
  # and entry `k` to be rejected; every legal entry checks for unused action keys.
  defp answer_cast_from_exile(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    with {:ok, pool} <- maybe_test_illegal_exile_casts(ctx, pid, prompt, pool) do
      case ChoicePool.pop_legal(pool, pid, "casts") do
        {:ok, casts_list, next_pool} when is_list(casts_list) ->
          execute_legal_exile_casts(
            ctx,
            pid,
            prompt,
            casts_list,
            next_pool,
            auto_empty_combat?,
            mode
          )

        {:ok, other, _} ->
          {:fail, "invalid casts choice for #{pid}: #{inspect(other)}"}

        :none ->
          answer_cast_from_exile_default(ctx, pid, prompt, pool, auto_empty_combat?, mode)
      end
    end
  end

  defp answer_cast_from_exile_default(ctx, pid, prompt, pool, auto_empty_combat?, :illegal) do
    if Map.get(prompt.options, :cards, []) == [] do
      submit_prompt_answer(ctx, pid, :done, pool, auto_empty_combat?, :illegal)
    else
      try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)
    end
  end

  defp answer_cast_from_exile_default(_ctx, pid, _prompt, _pool, _auto, _mode) do
    {:fail, "unanswered question: casts for #{pid}"}
  end

  defp maybe_test_illegal_exile_casts(ctx, pid, prompt, pool) do
    case ChoicePool.pop_illegal(pool, pid, "casts") do
      :none ->
        {:ok, pool}

      {:ok, [], next_pool} ->
        case Engine.handle_action(ctx.state, pid, {:respond, :done}) do
          {:error, _reason} -> {:ok, next_pool}
          _accepted -> {:fail, "illegal choice #{pid}.illegal.casts ([]) was accepted by engine"}
        end

      {:ok, bad_casts, next_pool} when is_list(bad_casts) ->
        case trial_illegal_exile_casts(ctx, pid, prompt, bad_casts, next_pool) do
          :rejected -> {:ok, next_pool}
          {:fail, _} = f -> f
        end

      {:ok, other, _next_pool} ->
        {:fail, "invalid illegal.casts choice for #{pid}: #{inspect(other)}"}
    end
  end

  defp trial_illegal_exile_casts(ctx, pid, _prompt, [last_entry], _trial_pool) do
    case execute_single_exile_cast(ctx, pid, last_entry, ChoicePool.new(nil), :illegal) do
      {:rejected, _reason, %{event_leak_error: msg}} when is_binary(msg) ->
        {:fail, msg}

      {:rejected, _reason, _rej_ctx} ->
        :rejected

      {:fail, msg} ->
        {:fail, msg}

      _accepted ->
        {:fail, "illegal choice #{pid}.illegal.casts was accepted by engine"}
    end
  end

  defp trial_illegal_exile_casts(ctx, pid, _prompt, [entry | rest], trial_pool) do
    case execute_single_exile_cast(ctx, pid, entry, trial_pool, :normal) do
      {:nested_next, next_ctx, next_p, next_pr, next_trial_pool} ->
        trial_illegal_exile_casts(next_ctx, next_p, next_pr, rest, next_trial_pool)

      {:rejected, _reason, %{event_leak_error: msg}} when is_binary(msg) ->
        {:fail, msg}

      {:rejected, reason, _rej_ctx} ->
        {:fail,
         "illegal.casts entry #{inspect(entry)} before the final entry was rejected (#{inspect(reason)})"}

      {:fail, msg} ->
        {:fail, "illegal.casts entry #{inspect(entry)} before the final entry failed: #{msg}"}

      {:nested_done_ok, %{event_leak_error: msg}, _next_pool} when is_binary(msg) ->
        {:fail, msg}

      {:nested_done_prompt, %{event_leak_error: msg}, _next_p, _next_pr, _next_pool}
      when is_binary(msg) ->
        {:fail, msg}

      {:nested_done_ok, _next_ctx, _next_pool} ->
        # The exile/hand cast prompt closed after an earlier legal cast (e.g., max_casts == 1),
        # so the remaining cast(s) in the illegal multi-cast sequence cannot be performed.
        :rejected

      {:nested_done_prompt, _next_ctx, _next_p, _next_pr, _next_pool} ->
        :rejected
    end
  end

  defp execute_legal_exile_casts(ctx, pid, _prompt, [], pool, auto_empty_combat?, mode) do
    submit_prompt_answer(ctx, pid, :done, pool, auto_empty_combat?, mode)
  end

  defp execute_legal_exile_casts(
         ctx,
         pid,
         _prompt,
         [entry | rest],
         pool,
         auto_empty_combat?,
         mode
       ) do
    case execute_single_exile_cast(ctx, pid, entry, pool, mode) do
      {:nested_next, next_ctx, next_p, next_pr, next_pool} ->
        execute_legal_exile_casts(
          next_ctx,
          next_p,
          next_pr,
          rest,
          next_pool,
          auto_empty_combat?,
          mode
        )

      {:nested_done_ok, next_ctx, next_pool} ->
        if rest == [] do
          {:ok, next_ctx, next_pool}
        else
          {:fail, "extra cast entries in casts after exile cast prompt ended: #{inspect(rest)}"}
        end

      {:nested_done_prompt, next_ctx, next_p, next_pr, next_pool} ->
        if rest == [] do
          resolve_prompts(next_ctx, next_p, next_pr, next_pool, auto_empty_combat?, mode)
        else
          {:fail, "extra cast entries in casts after exile cast prompt ended: #{inspect(rest)}"}
        end

      {:rejected, reason, rej_ctx} ->
        if mode == :illegal do
          {:rejected, reason, rej_ctx}
        else
          {:fail, "cast from exile #{inspect(entry)} rejected: #{inspect(reason)}"}
        end

      {:fail, _} = f ->
        f
    end
  end

  defp execute_single_exile_cast(ctx, pid, entry, pool, mode) when is_map(entry) do
    view = Projection.omniscient(ctx.state)

    with {:ok, oid} <- resolve_label(view, ctx.labels, entry["card"]),
         {:ok, cast_opts, act} <- build_exile_cast_opts_and_tracker(entry, mode == :illegal) do
      res = Engine.handle_action(ctx.state, pid, {:respond, {:cast, oid, cast_opts}})
      handle_action_result(res, ctx, pid, act, pool, mode)
    end
  end

  defp execute_single_exile_cast(_ctx, _pid, other, _pool, _mode) do
    {:fail, "invalid casts entry: #{inspect(other)}"}
  end

  defp build_exile_cast_opts_and_tracker(entry, _illegal?) do
    with :ok <-
           check_allowed_spec_keys(
             entry,
             ~w(card using face extra convoke improvise delve pay mode kicked squad x targets divide),
             "casts"
           ),
         {:ok, extra_list} <- parse_cast_extra(Map.get(entry, "extra", [])) do
      face = Map.get(entry, "face", 1)

      act =
        new_action_tracker(
          "casts",
          entry,
          [
            "using",
            "face",
            "extra",
            "convoke",
            "improvise",
            "delve",
            "pay",
            "mode",
            "kicked",
            "squad",
            "x",
            "targets",
            "divide"
          ],
          true
        )
        |> maybe_mark_consumed("face")
        |> maybe_mark_consumed("extra")

      case resolve_exile_cast_using(entry, act) do
        {:ok, cast_opts, next_act} ->
          full_opts =
            cast_opts
            |> Map.put(:face, face)
            |> Map.put(:extra, extra_list)
            |> maybe_put_targets_provided(entry)
            |> maybe_put_requested_helpers(entry)

          {:ok, full_opts, next_act}

        other ->
          other
      end
    end
  end

  defp maybe_put_targets_provided(cast_opts, spec) do
    if explicit_targets_provided?(spec),
      do: Map.put(cast_opts, :targets_provided?, true),
      else: cast_opts
  end

  defp explicit_targets_provided?(%{"targets" => list} = spec)
       when is_list(list) and list != [] do
    if is_list(Map.get(spec, "mode")) or is_list(Map.get(spec, "face")) do
      Enum.any?(list, &(&1 != []))
    else
      true
    end
  end

  defp explicit_targets_provided?(_spec), do: false

  defp empty_fused_targets?(%{"face" => face, "targets" => targets})
       when is_list(face) and is_list(targets) and length(face) == length(targets) do
    Enum.all?(targets, &(&1 == []))
  end

  defp empty_fused_targets?(_spec), do: false

  defp maybe_put_requested_helpers(cast_opts, spec) do
    helpers =
      Enum.flat_map(
        [{"convoke", :convoke}, {"improvise", :improvise}, {"delve", :delve}],
        fn {k, atom} ->
          case Map.get(spec, k) do
            list when is_list(list) and list != [] -> [atom]
            _ -> []
          end
        end
      )

    if helpers == [], do: cast_opts, else: Map.put(cast_opts, :requested_helpers, helpers)
  end

  defp resolve_exile_cast_using(entry, act) do
    if Map.has_key?(entry, "using") do
      with {:ok, using_method} <- parse_cast_using(entry["using"]) do
        {:ok, %{using: using_method}, mark_consumed(act, "using")}
      end
    else
      {:ok, %{}, act}
    end
  end

  defp check_allowed_spec_keys(spec, allowed, where) when is_map(spec) do
    case Map.keys(spec) -- allowed do
      [] -> :ok
      unknown -> {:fail, "unsupported #{where} key(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  # CR 616.1: A scenario may supply `replacement_order` even when the engine auto-ordered
  # interchangeable effects without prompting. Settle an unused list only if an engine
  # `ReplacementsOrdered` event for that player named the exact same source set, proving
  # the ordering question actually arose during the step.
  defp settle_replacement_order(ctx, pool) do
    Enum.reduce(ChoicePool.unused_legal(pool, "replacement_order"), pool, fn {pid, labels}, acc ->
      maybe_settle_player_replacement_order(ctx, pid, labels, acc)
    end)
  end

  defp maybe_settle_player_replacement_order(ctx, pid, %{"each" => lists} = val, acc)
       when is_list(lists) and lists != [] and map_size(val) == 1 do
    player_self_ordered =
      for {p, eids} <- ctx.self_ordered, p == pid, do: eids

    matched? =
      Enum.reduce_while(lists, {:ok, player_self_ordered}, fn labels, {:ok, remaining} ->
        case resolve_replacement_order_labels(ctx.labels, labels, pid) do
          {:ok, pairs} ->
            listed = MapSet.new(pairs, &elem(&1, 1))

            case Enum.find_index(remaining, &MapSet.equal?(&1, listed)) do
              nil -> {:halt, :no_match}
              idx -> {:cont, {:ok, List.delete_at(remaining, idx)}}
            end

          {:fail, _} ->
            {:halt, :no_match}
        end
      end)

    if match?({:ok, _}, matched?),
      do: ChoicePool.mark_used(acc, pid, "replacement_order"),
      else: acc
  end

  defp maybe_settle_player_replacement_order(ctx, pid, labels, acc) do
    case resolve_replacement_order_labels(ctx.labels, labels, pid) do
      {:ok, pairs} ->
        listed = MapSet.new(pairs, &elem(&1, 1))

        if matches_self_ordered?(ctx.self_ordered, pid, listed),
          do: ChoicePool.mark_used(acc, pid, "replacement_order"),
          else: acc

      {:fail, _} ->
        acc
    end
  end

  defp matches_self_ordered?(self_ordered, pid, listed) do
    Enum.any?(self_ordered, fn {p, eids} -> p == pid and MapSet.equal?(eids, listed) end)
  end

  # Settles an unused `may: false` (or `illegal.may: true`) when the engine emitted
  # `OptionalActionDeclined` for that player without prompting. `may: true` and
  # `illegal.may: false` are never settled so invalid expectations still fail loudly.
  defp settle_auto_declined_mays(ctx, pool) do
    declined = Map.get(ctx, :auto_declined_mays, MapSet.new())

    pool =
      Enum.reduce(ChoicePool.unused_legal(pool, "may"), pool, fn
        {pid, false}, acc ->
          if MapSet.member?(declined, pid), do: ChoicePool.mark_used(acc, pid, "may"), else: acc

        _, acc ->
          acc
      end)

    Enum.reduce(ChoicePool.unused_illegal(pool, "may"), pool, fn
      {pid, true}, acc ->
        if MapSet.member?(declined, pid),
          do: ChoicePool.mark_illegal_used(acc, pid, "may"),
          else: acc

      _, acc ->
        acc
    end)
  end

  defp answer_confirm_may(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    with {:ok, pool} <-
           maybe_test_illegal_choice(ctx, pid, pool, "may", fn bad -> {:ok, bad} end) do
      case ChoicePool.pop_legal_may(pool, pid) do
        {:ok, bool_val, next_pool} when is_boolean(bool_val) ->
          submit_prompt_answer(ctx, pid, bool_val, next_pool, auto_empty_combat?, mode)

        :exhausted ->
          {:fail, "unanswered question: may list exhausted for #{pid}"}

        :none ->
          answer_confirm_may_default(ctx, pid, prompt, pool, auto_empty_combat?, mode)
      end
    end
  end

  defp answer_confirm_may_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      prompt.options[:action] == :search_library and
          ChoicePool.has_unused_legal_choice?(pool, pid, "search") ->
        # CR 701.23a: Supplying `search: [...]` or `search: []` implicitly accepts the optional
        # search, whereas `may: false` declines both the search and the resulting shuffle.
        submit_prompt_answer(ctx, pid, true, pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: may for #{pid}"}
    end
  end

  defp answer_order_triggers(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    triggers = prompt.options.triggers

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "trigger_order",
      translate: &TriggerOrder.translate_trigger_order(ctx.labels, triggers, &1),
      on_none: &answer_order_triggers_default(ctx, pid, prompt, &1, auto_empty_combat?, mode)
    })
  end

  defp answer_order_triggers_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    triggers = prompt.options.triggers

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      interchangeable_triggers?(triggers, ctx) ->
        # CR 603.3b: Auto-order strictly interchangeable triggers and track their
        # `trigger_ids` across subsequent `:choose_targets` prompts so their stacked
        # object IDs are promoted into `auto_ordered_batches` once all are stacked.
        ids = prompt.options.trigger_ids
        pending_batch = %{remaining: MapSet.new(ids), stack_oids: MapSet.new()}
        tracked_ctx = %{ctx | pending_auto_batches: [pending_batch | ctx.pending_auto_batches]}
        submit_prompt_answer(tracked_ctx, pid, ids, pool, auto_empty_combat?, mode)

      true ->
        case TriggerOrder.order_from_trigger_targets(triggers, pool, pid, ctx.labels) do
          {:ok, ids} ->
            # CR 603.3b: Multiple instances of one trigger with distinct targets listed
            # top-of-stack first in `trigger_targets` also determine stacking order (using
            # `for` labels when entries carry explicit `for` bindings).
            submit_prompt_answer(ctx, pid, ids, pool, auto_empty_combat?, mode)

          {:fail, msg} ->
            {:fail, msg}

          false ->
            {:fail, "unanswered question: order_triggers for #{pid}"}
        end
    end
  end

  defp answer_trigger_modes(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    opts = prompt.options
    source_eid = opts.source_entity_id
    line = opts.line

    from_opts = [
      from_entity_id: Map.get(opts, :from_entity_id),
      from_line: Map.get(opts, :from_line),
      for_entity_id: Map.get(opts, :for_entity_id)
    ]

    with {:ok, pool} <-
           maybe_test_illegal_choice(ctx, pid, pool, "mode", fn bad -> {:ok, bad} end),
         {:ok, pool} <-
           maybe_test_illegal_trigger_mode(ctx, pid, prompt, source_eid, line, pool, from_opts) do
      case TriggerModes.pop(pool, pid, opts, ctx.labels, from_opts) do
        {:fail, msg} ->
          {:fail, msg}

        {:ok, mode_val, next_pool} ->
          tracked_ctx = TriggerModes.record_order(ctx, opts, mode_val)
          submit_prompt_answer(tracked_ctx, pid, mode_val, next_pool, auto_empty_combat?, mode)

        :none ->
          answer_trigger_modes_default(ctx, pid, prompt, pool, auto_empty_combat?, mode)
      end
    end
  end

  defp answer_trigger_modes_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    opts = prompt.options
    legal = opts.legal_modes
    min_m = opts.min
    max_m = opts.max
    allow_rep? = Map.get(opts, :allow_repeat?, false)

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      min_m == max_m and not allow_rep? and length(legal) == min_m ->
        submit_prompt_answer(ctx, pid, legal, pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: choose_modes for #{pid}'s trigger (#{opts.source_name})"}
    end
  end

  defp maybe_test_illegal_trigger_mode(ctx, pid, prompt, source_eid, line, pool, from_opts) do
    case ChoicePool.pop_illegal_trigger_mode(pool, pid, source_eid, line, ctx.labels, from_opts) do
      :none ->
        {:ok, pool}

      {:ok, bad_entry, next_pool} ->
        with {:ok, bad_divide} <- TargetDivision.check_illegal_entry(bad_entry, pid) do
          verify_illegal_trigger_mode(ctx, pid, prompt, bad_entry, next_pool, bad_divide)
        end
    end
  end

  defp verify_illegal_trigger_mode(ctx, pid, prompt, bad_entry, next_pool, bad_divide) do
    case Engine.handle_action(ctx.state, pid, {:respond, bad_entry["mode"]}) do
      {:error, _reason} ->
        # Mode itself was illegal — entry consumed.
        {:ok, next_pool}

      {:awaiting_input, ^pid, %Prompt{kind: :choose_targets} = trial_prompt, trial_state, _evs} ->
        # The trial prompt must belong to this same trigger instance: a legal targetless mode
        # stacks this trigger and advances to the next trigger's prompt, which must not receive
        # this entry's `targets` or `divide`.
        if same_trigger_instance?(trial_prompt, prompt) do
          verify_illegal_trigger_mode_targets(
            trial_state,
            pid,
            ctx.labels,
            prompt.options.modes,
            trial_prompt,
            bad_entry,
            next_pool,
            bad_divide
          )
        else
          {:fail, "illegal choice #{pid}.illegal.trigger_targets (mode) was accepted by engine"}
        end

      _accepted ->
        {:fail, "illegal choice #{pid}.illegal.trigger_targets (mode) was accepted by engine"}
    end
  end

  defp same_trigger_instance?(%Prompt{options: a}, %Prompt{options: b}),
    do: Map.get(a, :trigger_id) == Map.get(b, :trigger_id)

  defp verify_illegal_trigger_mode_targets(
         trial_state,
         pid,
         labels,
         mode_specs,
         trial_prompt,
         bad_entry,
         next_pool,
         bad_divide
       ) do
    if Map.has_key?(bad_entry, "targets") do
      run_illegal_trigger_mode_targets(
        trial_state,
        pid,
        labels,
        mode_specs,
        trial_prompt,
        bad_entry,
        next_pool,
        bad_divide
      )
    else
      {:fail, "illegal choice #{pid}.illegal.trigger_targets (mode) was accepted by engine"}
    end
  end

  defp run_illegal_trigger_mode_targets(
         trial_state,
         pid,
         labels,
         mode_specs,
         trial_prompt,
         %{"mode" => mode_val, "targets" => targets},
         next_pool,
         bad_divide
       ) do
    msg = "illegal choice #{pid}.illegal.trigger_targets (mode+targets) was accepted by engine"

    if is_list(mode_val) do
      case TargetSlots.mode_queues(mode_specs, mode_val, targets) do
        {:ok, queues} ->
          TriggerAnswers.run_illegal_trigger_targets(
            trial_state,
            pid,
            labels,
            trial_prompt,
            {:mode_queues, queues},
            next_pool,
            msg,
            bad_divide
          )

        {:error, {:targets_for_targetless_mode, _reason}} ->
          {:ok, next_pool}

        {:error, {:malformed, err_msg}} ->
          {:fail, err_msg}
      end
    else
      TriggerAnswers.run_illegal_trigger_targets(
        trial_state,
        pid,
        labels,
        trial_prompt,
        targets,
        next_pool,
        msg,
        bad_divide
      )
    end
  end

  defp answer_pay_optional_cost(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    has_x? = Map.get(prompt.options, :has_x?, false)

    with {:ok, pool} <- maybe_test_illegal_pay_cost(ctx, pid, prompt, pool, has_x?) do
      case ChoicePool.pop_legal(pool, pid, "pay_cost") do
        {:ok, val, next_pool} ->
          dispatch_legal_pay_cost(
            ctx,
            pid,
            prompt,
            val,
            has_x?,
            next_pool,
            auto_empty_combat?,
            mode
          )

        :none ->
          answer_pay_optional_cost_default(
            ctx,
            pid,
            prompt,
            has_x?,
            pool,
            auto_empty_combat?,
            mode
          )
      end
    end
  end

  defp dispatch_legal_pay_cost(ctx, pid, _prompt, false, has_x?, next_pool, auto, mode) do
    ans = if has_x?, do: :decline, else: false
    submit_prompt_answer(ctx, pid, ans, next_pool, auto, mode)
  end

  defp dispatch_legal_pay_cost(_ctx, _pid, _prompt, true, true, _next_pool, _auto, _mode) do
    {:fail, "pay_cost: true is invalid for an {X} optional cost; expected false or integer"}
  end

  defp dispatch_legal_pay_cost(ctx, pid, prompt, true, false, next_pool, auto, mode) do
    execute_pay_optional_cost(ctx, pid, prompt, next_pool, auto, mode)
  end

  defp dispatch_legal_pay_cost(ctx, pid, prompt, x_val, true, next_pool, auto, mode)
       when is_integer(x_val) and x_val >= 0 do
    execute_pay_optional_x_cost(ctx, pid, prompt, x_val, next_pool, auto, mode)
  end

  defp dispatch_legal_pay_cost(_ctx, _pid, _prompt, x_val, false, _next_pool, _auto, _mode)
       when is_integer(x_val) and x_val >= 0 do
    {:fail, "pay_cost: #{x_val} is invalid for a non-X optional cost; expected boolean"}
  end

  defp dispatch_legal_pay_cost(_ctx, pid, _prompt, other, _has_x?, _next_pool, _auto, _mode) do
    {:fail, "invalid pay_cost for #{pid}: #{inspect(other)}"}
  end

  defp answer_pay_optional_cost_default(ctx, pid, prompt, has_x?, pool, auto_empty_combat?, mode) do
    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      has_x? ->
        # CR 118.5: Paying X=0 ({0}) is always legal alongside declining (and can fire
        # reflexive triggers), so an `{X}` optional cost never has a unique legal answer.
        {:fail, "unanswered question: pay_optional_cost (X) for #{pid}"}

      not optional_cost_payable?(ctx, pid, prompt) ->
        # Unique legal answer: `false` when the player cannot pay the optional cost.
        submit_prompt_answer(ctx, pid, false, pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: pay_optional_cost for #{pid}"}
    end
  end

  defp maybe_test_illegal_pay_cost(ctx, pid, prompt, pool, has_x?) do
    case ChoicePool.pop_illegal(pool, pid, "pay_cost") do
      :none ->
        {:ok, pool}

      {:ok, bad_val, next_pool} ->
        test_illegal_pay_cost_val(ctx, pid, prompt, bad_val, has_x?, next_pool)
    end
  end

  defp test_illegal_pay_cost_val(ctx, pid, _prompt, false, has_x?, next_pool) do
    ans = if has_x?, do: :decline, else: false

    check_illegal_pay_cost_trial(
      Engine.handle_action(ctx.state, pid, {:respond, ans}),
      next_pool,
      "illegal choice #{pid}.illegal.pay_cost (false) was accepted by engine"
    )
  end

  defp test_illegal_pay_cost_val(_ctx, _pid, _prompt, true, true, _next_pool) do
    {:fail, "invalid illegal.pay_cost (true) for an {X} optional cost"}
  end

  defp test_illegal_pay_cost_val(ctx, pid, prompt, true, false, next_pool) do
    trial_res = omitted_payment(ctx, pid, {:auto_pay, :lands_only}, nil)

    with {:ok, next_pool} <-
           check_illegal_pay_cost_trial(
             trial_res,
             next_pool,
             "illegal choice #{pid}.illegal.pay_cost was accepted by engine"
           ),
         :ok <-
           verify_optional_pool_rejection(
             ctx,
             pid,
             prompt,
             trial_res,
             nil,
             "illegal choice #{pid}.illegal.pay_cost was accepted by engine via %{pay: ...}"
           ) do
      {:ok, next_pool}
    end
  end

  defp test_illegal_pay_cost_val(ctx, pid, prompt, x_val, true, next_pool)
       when is_integer(x_val) and x_val >= 0 do
    trial_res =
      omitted_payment(ctx, pid, {:auto_pay_x, x_val, :lands_only}, x_val)

    with {:ok, next_pool} <-
           check_illegal_pay_cost_trial(
             trial_res,
             next_pool,
             "illegal choice #{pid}.illegal.pay_cost (#{x_val}) was accepted by engine"
           ),
         :ok <-
           verify_optional_pool_rejection(
             ctx,
             pid,
             prompt,
             trial_res,
             x_val,
             "illegal choice #{pid}.illegal.pay_cost (#{x_val}) was accepted by engine via {:pay_x, ...}"
           ) do
      {:ok, next_pool}
    end
  end

  defp test_illegal_pay_cost_val(_ctx, _pid, _prompt, x_val, false, _next_pool)
       when is_integer(x_val) do
    {:fail, "invalid illegal.pay_cost (#{x_val}) for a non-X optional cost"}
  end

  defp test_illegal_pay_cost_val(_ctx, pid, _prompt, other, _has_x?, _next_pool) do
    {:fail, "invalid illegal.pay_cost for #{pid}: #{inspect(other)}"}
  end

  defp check_illegal_pay_cost_trial({:fail, _} = fail, _, _), do: fail
  defp check_illegal_pay_cost_trial({:error, _reason}, next_pool, _msg), do: {:ok, next_pool}
  defp check_illegal_pay_cost_trial(_accepted, _next_pool, err_msg), do: {:fail, err_msg}

  defp verify_optional_pool_rejection(ctx, pid, prompt, {:error, :insufficient_mana}, x_val, msg) do
    base_cost = prompt.options.mana_cost
    cost = if is_integer(x_val), do: ManaCost.substitute_x(base_cost, x_val), else: base_cost
    usable = Map.get(prompt.options, :usable_pool, prompt.options.pool)
    usable_snow = Map.get(prompt.options, :usable_snow_pool, %{})

    alloc =
      choose_payment_allocation(
        {usable, usable_snow},
        {usable, usable_snow},
        prompt.options.pool,
        cost
      )

    manual_ans = if is_integer(x_val), do: {:pay_x, x_val, alloc}, else: %{pay: alloc}

    case Engine.handle_action(ctx.state, pid, {:respond, manual_ans}) do
      {:error, _reason} -> :ok
      _accepted -> {:fail, msg}
    end
  end

  defp verify_optional_pool_rejection(_ctx, _pid, _prompt, _res, _x_val, _msg), do: :ok

  defp execute_pay_optional_x_cost(ctx, pid, prompt, x_val, pool, auto_empty_combat?, mode) do
    submit_lands_only_prompt_answer(
      ctx,
      pid,
      prompt,
      {:auto_pay_x, x_val, :lands_only},
      x_val,
      pool,
      auto_empty_combat?,
      mode
    )
  end

  defp execute_pay_optional_cost(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    submit_lands_only_prompt_answer(
      ctx,
      pid,
      prompt,
      {:auto_pay, :lands_only},
      nil,
      pool,
      auto_empty_combat?,
      mode
    )
  end

  defp submit_lands_only_prompt_answer(
         ctx,
         pid,
         prompt,
         answer,
         x_val,
         pool,
         auto_empty_combat?,
         mode
       ) do
    case omitted_payment(ctx, pid, answer, x_val) do
      {:fail, _} = fail ->
        fail

      {:ok, st, evs} ->
        {:ok, update_ctx(ctx, st, evs), pool}

      {:awaiting_input, _next_p, next_pr, _st, _evs}
      when mode == :illegal and next_pr.kind != :choose_play_permission ->
        {:fail,
         "illegal step was accepted by engine: reached post-commit prompt #{inspect(next_pr.kind)}"}

      {:awaiting_input, next_p, next_pr, st, evs} ->
        resolve_prompts(update_ctx(ctx, st, evs), next_p, next_pr, pool, auto_empty_combat?, mode)

      {:error, reason} = err ->
        handle_lands_only_prompt_error(ctx, pid, prompt, answer, x_val, mode, reason, err)
    end
  end

  defp handle_lands_only_prompt_error(ctx, pid, prompt, answer, x_val, :illegal, reason, err) do
    with :ok <-
           verify_optional_pool_rejection(
             ctx,
             pid,
             prompt,
             err,
             x_val,
             "illegal optional cost rejected by #{inspect(answer)} but accepted via manual pool payment"
           ) do
      {:rejected, reason, ctx}
    end
  end

  defp handle_lands_only_prompt_error(_ctx, _pid, _prompt, _answer, _x_val, _mode, reason, _err) do
    {:fail, "prompt response rejected: #{inspect(reason)}"}
  end

  defp optional_cost_payable?(ctx, pid, prompt) do
    non_mana_ok? = Map.get(prompt.options, :non_mana_payable?, true)
    mana_cost = prompt.options.mana_cost

    cond do
      prompt.allow_mana_abilities? ->
        PaymentPlanner.can_pay?(ctx.state, pid, sources: :all_sources)

      not non_mana_ok? ->
        false

      ManaCost.zero?(mana_cost) ->
        true

      true ->
        PaymentPlanner.can_pay?(ctx.state, pid, sources: :all_sources)
    end
  end

  defp answer_choose_objects(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)
    choice_key = if Map.get(prompt.options, :reason) == :return, do: "return", else: "choose"
    cands = Map.get(prompt.options, :candidates) || Map.get(prompt.options, :cards, [])

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: choice_key,
      translate: &translate_choose_entries(ctx, view, &1, cands),
      on_none:
        &answer_choose_objects_default(
          ctx,
          pid,
          prompt,
          cands,
          choice_key,
          &1,
          auto_empty_combat?,
          mode
        )
    })
  end

  defp answer_choose_objects_default(ctx, pid, prompt, cands, choice_key, pool, auto, mode) do
    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto)

      auto_empty_choose?(prompt.options, cands) ->
        submit_prompt_answer(ctx, pid, [], pool, auto, mode)

      auto_all_choose?(prompt.options, cands) ->
        submit_prompt_answer(ctx, pid, cands, pool, auto, mode)

      auto_interchangeable_choose?(ctx, prompt.options, cands) ->
        submit_prompt_answer(ctx, pid, [hd(cands)], pool, auto, mode)

      true ->
        {:fail, "unanswered question: #{choice_key} for #{pid}"}
    end
  end

  defp auto_empty_choose?(opts, cands), do: opts.min == 0 and (opts.max == 0 or cands == [])

  defp auto_all_choose?(opts, cands),
    do: opts.min > 0 and length(cands) == opts.min and opts.min <= opts.max

  defp auto_interchangeable_choose?(ctx, opts, cands) do
    opts.min == 1 and opts.max == 1 and length(cands) > 1 and
      interchangeable_unlabeled?(
        Projection.omniscient(ctx.state),
        ctx.labels,
        cands,
        ctx.shown_to
      )
  end

  @keep_type_atoms %{
    "artifact" => :artifact,
    "battle" => :battle,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "land" => :land,
    "planeswalker" => :planeswalker
  }

  # CR 101.4: Answers a choose-one-per-type prompt via `keep: %{type_str => label}`.
  defp answer_choose_keep_per_type(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "keep",
      translate: &translate_keep_map(view, ctx.labels, &1),
      on_none: &answer_choose_keep_default(ctx, pid, prompt, &1, auto_empty_combat?, mode)
    })
  end

  defp answer_choose_keep_default(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    types = prompt.options.types
    candidates_by_type = prompt.options.candidates_by_type
    unique? = Enum.all?(types, &(length(Map.fetch!(candidates_by_type, &1)) == 1))

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      unique? ->
        unique_answer = Map.new(types, fn t -> {t, hd(Map.fetch!(candidates_by_type, t))} end)
        submit_prompt_answer(ctx, pid, unique_answer, pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: keep for #{pid}"}
    end
  end

  defp translate_keep_map(view, labels, keep_map) when is_map(keep_map) do
    Enum.reduce_while(keep_map, {:ok, %{}}, fn {type_str, lbl}, {:ok, acc} ->
      ptype = Map.get(@keep_type_atoms, type_str, {:invalid_type, type_str})

      case resolve_label(view, labels, lbl) do
        {:ok, oid} -> {:cont, {:ok, Map.put(acc, ptype, oid)}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp translate_keep_map(_view, _labels, other),
    do: {:fail, "invalid keep choice: #{inspect(other)}"}

  defp answer_legend_rule(ctx, pid, prompt, pool, auto_empty_combat?, mode) do
    view = Projection.omniscient(ctx.state)

    answer_choice_prompt(ctx, pid, prompt, pool, auto_empty_combat?, mode, %{
      key: "choose",
      translate: &translate_choose_entries(ctx, view, &1, prompt.options.candidates),
      on_none: &answer_legend_rule_default(ctx, view, pid, prompt, &1, auto_empty_combat?, mode)
    })
  end

  defp answer_legend_rule_default(ctx, view, pid, prompt, pool, auto_empty_combat?, mode) do
    cands = prompt.options.candidates

    cond do
      mode == :illegal ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?)

      interchangeable_unlabeled?(view, ctx.labels, cands, ctx.shown_to) ->
        submit_prompt_answer(ctx, pid, [hd(cands)], pool, auto_empty_combat?, mode)

      true ->
        {:fail, "unanswered question: legend_rule for #{pid}"}
    end
  end

  # CR 701.34a: Splits proliferate `choose` entries into player references and object choices.
  defp translate_proliferate(ctx, entries, candidates) when is_list(entries) do
    players = Map.new(ctx.state.turn_order, &{to_string(&1), &1})
    {people, cards} = Enum.split_with(entries, &Map.has_key?(players, &1))
    ids = for {:object, id} <- candidates, do: id

    with {:ok, objects} <-
           translate_choose_entries(ctx, Projection.omniscient(ctx.state), cards, ids) do
      {:ok, Enum.map(objects, &{:object, &1}) ++ Enum.map(people, &{:player, players[&1]})}
    end
  end

  defp translate_proliferate(_, _, _), do: {:fail, "expected a list of proliferate choices"}

  # Translates `choose` entries: either a label string or `%{"match" => matcher}` for an
  # unlabeled object (such as a token copy kept under CR 704.5j). Multiple matches must
  # be strictly interchangeable.
  defp translate_choose_entries(ctx, view, entries, candidates) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case translate_choose_entry(ctx, view, entry, candidates -- acc) do
        {:ok, oid} -> {:cont, {:ok, acc ++ [oid]}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp translate_choose_entries(_ctx, _view, other, _candidates),
    do: {:fail, "invalid choose list #{inspect(other)}"}

  defp translate_choose_entry(ctx, view, label, _remaining) when is_binary(label) do
    case translate_label_list(view, ctx.labels, [label]) do
      {:ok, [oid]} -> {:ok, oid}
      other -> other
    end
  end

  defp translate_choose_entry(ctx, view, %{"match" => matcher} = entry, remaining)
       when is_map(matcher) and map_size(entry) == 1 do
    case Expectations.matching_unlabeled(ctx.state, matcher, ctx.labels, remaining, ctx.shown_to) do
      [] ->
        {:fail, "choose match #{inspect(matcher)} matched no candidate"}

      [oid] ->
        {:ok, oid}

      [oid | _] = many ->
        if interchangeable_unlabeled?(view, ctx.labels, many, ctx.shown_to),
          do: {:ok, oid},
          else: {:fail, "choose match #{inspect(matcher)} matched different objects"}
    end
  end

  defp translate_choose_entry(_ctx, _view, other, _remaining),
    do: {:fail, "invalid choose entry #{inspect(other)}"}

  defp answer_trigger_targets(ctx, pid, prompt, pool, auto, mode) do
    case TriggerAnswers.answer(ctx, pid, prompt, pool, mode) do
      {:submit, refs, next_pool} ->
        submit_prompt_answer(ctx, pid, refs, next_pool, auto, mode)

      {:try_illegal, next_pool} ->
        try_all_illegal_prompt_answers(ctx, pid, prompt, next_pool, auto)

      other ->
        other
    end
  end

  # When an `illegal` step raises a prompt before refusing and no `choices` are supplied,
  # exhaustively test every offered legal answer and verify the engine refuses them all.
  defp try_all_illegal_prompt_answers(ctx, pid, prompt, pool, auto_empty_combat?) do
    result =
      case enumerate_prompt_answers(prompt) do
        {:ok, []} ->
          {:fail, "no legal answers offered for #{inspect(prompt.kind)} under illegal"}

        {:ok, answers} ->
          run_illegal_prompt_branches(ctx, pid, answers, pool, auto_empty_combat?)

        :unsupported ->
          {:fail, "cannot exhaustively enumerate prompt #{inspect(prompt.kind)} under illegal"}
      end

    case result do
      {:rejected, reason, rej_ctx}
      when prompt.kind in [:choose_mana, :pay_mana, :choose_play_permission] ->
        cancel_action_in_engine(rej_ctx, pid, reason)

      other ->
        other
    end
  end

  defp run_illegal_prompt_branches(ctx, pid, answers, pool, auto_empty_combat?) do
    Enum.reduce_while(answers, {:rejected, :all_branches_rejected, ctx}, fn ans, _acc ->
      case submit_prompt_answer(ctx, pid, ans, pool, auto_empty_combat?, :illegal) do
        {:rejected, _reason, %{event_leak_error: msg}} when is_binary(msg) ->
          {:halt, {:fail, msg}}

        {:rejected, reason, _} ->
          {:cont, {:rejected, reason, ctx}}

        {:ok, accepted_ctx, next_pool} ->
          {:halt, {:ok, accepted_ctx, next_pool}}

        {:fail, msg} ->
          {:halt, {:fail, msg}}
      end
    end)
  end

  defp enumerate_prompt_answers(%Prompt{kind: kind, options: %{hand: hand, count: k} = opts})
       when kind in [:cleanup_discard, :discard] do
    combos = combinations(hand, k)
    if Map.get(opts, :optional?, false), do: {:ok, [[] | combos]}, else: {:ok, combos}
  end

  defp enumerate_prompt_answers(%Prompt{kind: :choose_mana, options: %{allowed: _} = opts}) do
    {:ok, choose_mana_branches(opts)}
  end

  defp enumerate_prompt_answers(%Prompt{kind: :choose_color}) do
    {:ok, [:white, :blue, :black, :red, :green]}
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :choose_objects,
         options: %{min: min_c, max: max_c} = opts
       })
       when is_integer(min_c) and is_integer(max_c) do
    cands = Map.get(opts, :candidates) || Map.get(opts, :cards, [])
    upper = min(max_c, length(cands))

    if min_c <= upper do
      answers = for k <- min_c..upper, combo <- combinations(cands, k), do: combo
      {:ok, answers}
    else
      {:ok, []}
    end
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :sacrifice_objects,
         options: %{candidates: cands, count: k, optional?: true}
       }) do
    {:ok, [[]] ++ combinations(cands, k)}
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :sacrifice_objects,
         options: %{candidates: cands, min: min_c, max: max_c}
       })
       when is_integer(min_c) and is_integer(max_c) do
    upper = min(max_c, length(cands))

    if min_c <= upper do
      {:ok, for(k <- min_c..upper, c <- combinations(cands, k), do: c)}
    else
      {:ok, []}
    end
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :sacrifice_objects,
         options: %{candidates: cands, count: k}
       })
       when is_integer(k) and k >= 0 do
    {:ok, combinations(cands, k)}
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :retarget_stack_object,
         options: %{slots: [%{current: [_], other_legal_targets: legal}]}
       }) do
    {:ok, Enum.map(legal, &[&1])}
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :pay_optional_cost,
         options: %{has_x?: true}
       }) do
    :unsupported
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :choose_targets,
         options: %{spec: spec, legal_targets: legal}
       }) do
    {min, max} = TargetSpec.count_bounds(spec)
    enumerate_target_subsets(legal, min, max)
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :divide_among_targets,
         options: %{targets: targets, total: total}
       }) do
    TargetDivision.enumerate(targets, total)
  end

  defp enumerate_prompt_answers(%Prompt{kind: :choose_attach, options: %{legal_targets: legal}})
       when is_list(legal) do
    {:ok, legal}
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :choose_keep_per_type,
         options: %{types: types, candidates_by_type: cands_by_type}
       }) do
    maps =
      Enum.reduce(types, [%{}], fn ptype, acc ->
        for m <- acc, oid <- Map.fetch!(cands_by_type, ptype) do
          Map.put(m, ptype, oid)
        end
      end)

    {:ok, maps}
  end

  defp enumerate_prompt_answers(%Prompt{
         kind: :choose_play_permission,
         options: %{permissions: perms}
       })
       when is_list(perms) do
    {:ok, Enum.map(perms, & &1.id)}
  end

  defp enumerate_prompt_answers(%Prompt{kind: :choose_cast_from_exile, options: %{cards: cards}})
       when is_list(cards) do
    {:ok, [:done | Enum.map(cards, &{:cast, &1})]}
  end

  defp enumerate_prompt_answers(%Prompt{kind: :confirm_may}), do: {:ok, [true, false]}

  defp enumerate_prompt_answers(_prompt), do: :unsupported

  defp enumerate_target_subsets(legal, min, max) do
    upper =
      case max do
        :infinity -> length(legal)
        n when is_integer(n) -> min(n, length(legal))
      end

    cond do
      min > upper ->
        {:ok, []}

      length(legal) > 12 ->
        :unsupported

      true ->
        answers = for k <- min..upper, combo <- combinations(legal, k), do: combo
        {:ok, answers}
    end
  end

  defp combinations(_list, 0), do: [[]]
  defp combinations([], _k), do: []

  defp combinations([h | t], k) do
    Enum.map(combinations(t, k - 1), &[h | &1]) ++ combinations(t, k)
  end

  defp maybe_test_illegal_choice(ctx, pid, pool, key, translator) do
    case ChoicePool.pop_illegal(pool, pid, key) do
      :none ->
        {:ok, pool}

      {:ok, raw_bad, next_pool} ->
        test_illegal_choice_answer(ctx, pid, key, raw_bad, translator, next_pool)
    end
  end

  defp test_illegal_choice_answer(ctx, pid, key, raw_bad, translator, next_pool) do
    case translator.(raw_bad) do
      {:ok, bad_answer} ->
        case Engine.handle_action(ctx.state, pid, {:respond, bad_answer}, engine_opts(ctx)) do
          {:error, :missing_valid_card_names} ->
            {:fail, "choose_card_name prompt requires valid_card_names option"}

          {:error, _reason} ->
            {:ok, next_pool}

          _accepted ->
            {:fail, "illegal choice #{pid}.illegal.#{key} was accepted by engine"}
        end

      {:invalid_choice, _msg} ->
        {:ok, next_pool}

      {:fail, _} = err ->
        err
    end
  end

  defp submit_prompt_answer(ctx, pid, answer, pool, auto_empty_combat?, mode) do
    case Engine.handle_action(ctx.state, pid, {:respond, answer}, engine_opts(ctx)) do
      {:ok, st, evs} ->
        {:ok, update_ctx(ctx, st, evs), pool}

      {:awaiting_input, _next_p, next_pr, _st, _evs}
      when mode == :illegal and next_pr.kind != :choose_play_permission ->
        {:fail,
         "illegal step was accepted by engine: reached post-commit prompt #{inspect(next_pr.kind)}"}

      {:awaiting_input, next_p, next_pr, st, evs} ->
        resolve_prompts(update_ctx(ctx, st, evs), next_p, next_pr, pool, auto_empty_combat?, mode)

      {:error, :missing_valid_card_names} ->
        {:fail, "choose_card_name prompt requires valid_card_names option"}

      {:error, reason} ->
        if mode == :illegal do
          {:rejected, reason, ctx}
        else
          {:fail, "prompt response rejected: #{inspect(reason)}"}
        end
    end
  end

  # --- Action parsing, combat answers, and interchangeability helpers ---

  defp parse_cast_using(nil), do: {:ok, :normal}
  defp parse_cast_using("flashback"), do: {:ok, :flashback}
  defp parse_cast_using("retrace"), do: {:ok, :retrace}
  defp parse_cast_using("jump_start"), do: {:ok, :jump_start}
  defp parse_cast_using("without_paying"), do: {:ok, :without_paying}
  defp parse_cast_using("alternative"), do: {:ok, :alternative}
  defp parse_cast_using("bestow"), do: {:ok, :bestow}
  defp parse_cast_using("madness"), do: {:ok, :madness}
  defp parse_cast_using("dash"), do: {:ok, :dash}
  defp parse_cast_using("foretell"), do: {:ok, :foretell}
  defp parse_cast_using("plot"), do: {:ok, :plot}
  defp parse_cast_using("morph"), do: {:ok, :morph}
  defp parse_cast_using("megamorph"), do: {:ok, :megamorph}
  defp parse_cast_using("disguise"), do: {:ok, :disguise}
  defp parse_cast_using(other), do: {:fail, "unsupported cast.using value: #{inspect(other)}"}

  defp parse_cast_extra([]), do: {:ok, []}

  defp parse_cast_extra(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      "buyback", {:ok, acc} -> {:cont, {:ok, acc ++ [:buyback]}}
      other, _ -> {:halt, {:fail, "unsupported cast.extra value: #{inspect(other)}"}}
    end)
  end

  defp parse_cast_extra(other), do: {:fail, "unsupported cast.extra value: #{inspect(other)}"}

  defp parse_special_action("suspend"), do: {:ok, :suspend}
  defp parse_special_action("foretell"), do: {:ok, :foretell}
  defp parse_special_action("plot"), do: {:ok, :plot}
  defp parse_special_action("turn_face_up"), do: {:ok, :turn_face_up}
  defp parse_special_action(other), do: {:fail, "unsupported special.action: #{inspect(other)}"}

  defp parse_special_using(_action, nil), do: {:ok, nil}
  defp parse_special_using(:turn_face_up, "mana_cost"), do: {:ok, :mana_cost}
  defp parse_special_using(:turn_face_up, "morph"), do: {:ok, :morph}
  defp parse_special_using(:turn_face_up, "megamorph"), do: {:ok, :megamorph}
  defp parse_special_using(:turn_face_up, "disguise"), do: {:ok, :disguise}

  defp parse_special_using(action, other),
    do: {:fail, "unsupported special.using #{inspect(other)} for action #{inspect(action)}"}

  defp parse_cast_as(nil), do: {:ok, nil}

  defp parse_cast_as(str) when is_binary(str) do
    case Map.fetch(@permanent_type_map, str) do
      {:ok, t} -> {:ok, t}
      :error -> {:fail, "unsupported cast.as value: #{inspect(str)}"}
    end
  end

  defp resolve_optional_with(_view, _labels, nil), do: {:ok, nil}

  defp resolve_optional_with(view, labels, label) when is_binary(label) do
    resolve_label(view, labels, label)
  end

  defp build_attacker_answer(view, labels, active_pid, list) when is_list(list) do
    opponent = Enum.find(view.turn_order, &(&1 != active_pid))

    Enum.reduce_while(list, {:ok, %{}}, fn lbl, {:ok, acc} ->
      add_attacker_entry(view, labels, opponent, lbl, acc)
    end)
  end

  defp build_attacker_answer(view, labels, _active_pid, map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {lbl, target_str}, {:ok, acc} ->
      with {:ok, oid} <- resolve_label(view, labels, lbl),
           {:ok, target_ref} <- translate_attack_target(view, labels, target_str) do
        {:cont, {:ok, Map.put(acc, oid, target_ref)}}
      else
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp add_attacker_entry(view, labels, opponent, lbl, acc) do
    case resolve_label(view, labels, lbl) do
      {:ok, oid} ->
        if Map.has_key?(acc, oid),
          do: {:halt, {:fail, "duplicate attacker in attack list: #{inspect(lbl)}"}},
          else: {:cont, {:ok, Map.put(acc, oid, {:player, opponent})}}

      {:fail, _} = f ->
        {:halt, f}
    end
  end

  defp translate_attack_target(_view, _labels, target_str)
       when target_str in ["alice", "bob"] do
    {:ok, {:player, Map.fetch!(@player_map, target_str)}}
  end

  defp translate_attack_target(view, labels, target_str) when is_binary(target_str) do
    case resolve_label(view, labels, target_str) do
      {:ok, oid} -> {:ok, {:object, oid}}
      {:fail, _} = f -> f
    end
  end

  defp build_blocker_answer(view, labels, map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {b_lbl, a_val}, {:ok, acc} ->
      with {:ok, b_oid} <- resolve_label(view, labels, b_lbl),
           {:ok, a_oids} <- resolve_blocker_targets(view, labels, a_val) do
        {:cont, {:ok, Map.put(acc, b_oid, a_oids)}}
      else
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp resolve_blocker_targets(view, labels, a_lbl) when is_binary(a_lbl) do
    with {:ok, a_oid} <- resolve_label(view, labels, a_lbl), do: {:ok, [a_oid]}
  end

  defp resolve_blocker_targets(view, labels, a_lbls) when is_list(a_lbls) do
    translate_label_list(view, labels, a_lbls)
  end

  defp translate_scry_spec(view, labels, spec),
    do: translate_look_spec(view, labels, spec, "scry", "bottom", :bottom)

  defp translate_surveil_spec(view, labels, spec),
    do: translate_look_spec(view, labels, spec, "surveil", "graveyard", :graveyard)

  # CR 701.22 / CR 701.25: Resolves `scry` and `surveil` partition labels to live object
  # IDs and forwards them to the engine, which rejects cards not among the looked-at set.
  # `Preme.Oracle.Preflight` validates shape up front; the `is_list` guard ensures direct
  # calls with malformed input return `{:fail, _}` cleanly instead of raising.
  defp translate_look_spec(view, labels, spec, kind, bottom_key, bottom_atom) when is_map(spec) do
    bad_keys = Map.keys(spec) -- ["top", bottom_key]
    top_labels = Map.get(spec, "top", [])
    bottom_labels = Map.get(spec, bottom_key, [])

    cond do
      bad_keys != [] ->
        {:fail, "unknown #{kind} choice key(s): #{Enum.join(bad_keys, ", ")}"}

      not (is_list(top_labels) and is_list(bottom_labels)) ->
        {:fail, "invalid #{kind} choice: #{inspect(spec)}"}

      true ->
        with {:ok, top_oids} <- translate_label_list(view, labels, top_labels),
             {:ok, bottom_oids} <- translate_label_list(view, labels, bottom_labels) do
          {:ok, Map.put(%{top: top_oids}, bottom_atom, bottom_oids)}
        end
    end
  end

  defp translate_look_spec(_view, _labels, other, kind, _bottom_key, _bottom_atom),
    do: {:fail, "invalid #{kind} choice: #{inspect(other)}"}

  # CR 603.3b: Simultaneous triggers are interchangeable iff they share the same
  # normalized text and compiled trigger spec, every target chosen on stacking has at
  # most one legal answer (`unambiguous_targets?`), and — when the text refers to the
  # triggering object — they either reference the same object or distinct live
  # interchangeable unlabeled non-stack objects.
  defp interchangeable_triggers?([first | rest] = triggers, ctx) when rest != [] do
    sig = trigger_interchange_signature(first)

    same_base? =
      Map.get(first, :unambiguous_targets?, first.targets == []) and
        Enum.all?(rest, fn t ->
          Map.get(t, :unambiguous_targets?, t.targets == []) and
            trigger_interchange_signature(t) == sig
        end)

    same_base? and interchangeable_trigger_event_objects?(triggers, ctx)
  end

  defp interchangeable_triggers?(_, _ctx), do: false

  defp interchangeable_trigger_event_objects?([first | _] = triggers, ctx) do
    if Map.get(first, :refers_to_event_object?, false) do
      interchangeable_referring_event_objects?(triggers, ctx)
    else
      true
    end
  end

  defp interchangeable_referring_event_objects?(triggers, ctx) do
    oids = Enum.map(triggers, &Map.get(&1, :triggering_object_id))
    uniq_oids = Enum.uniq(oids)

    cond do
      length(uniq_oids) == 1 ->
        true

      length(uniq_oids) == length(oids) ->
        interchangeable_live_event_objects?(oids, ctx)

      true ->
        false
    end
  end

  defp interchangeable_live_event_objects?(oids, ctx) do
    view = Projection.omniscient(ctx.state)

    Enum.all?(oids, &live_non_stack_object?(view, &1)) and
      interchangeable_unlabeled?(view, ctx.labels, oids, ctx.shown_to)
  end

  defp live_non_stack_object?(view, oid) when is_integer(oid) do
    case Map.fetch(view.objects, oid) do
      {:ok, obj} -> obj.zone_key != :stack and not is_nil(obj.entity_id)
      :error -> false
    end
  end

  defp live_non_stack_object?(_view, _oid), do: false

  defp trigger_interchange_signature(t) do
    event_sig =
      case t.event do
        {:mana_spent, _tag} -> :mana_spent
        other -> other
      end

    {t.text, event_sig, t.filter, t.condition, Map.get(t, :modes, []), t.targets, t.effect,
     Map.get(t, :refers_to_event_object?, false)}
  end

  defp translate_damage_spec(view, labels, spec, to_assign) when is_map(spec) do
    Enum.reduce_while(spec, {:ok, %{}}, fn {attacker_lbl, rec_map}, {:ok, acc} ->
      with {:ok, a_oid} <- resolve_label(view, labels, attacker_lbl),
           attack_target = get_in(to_assign, [a_oid, :attack_target]),
           {:ok, translated_recs} <-
             translate_damage_recipients(view, labels, rec_map, attack_target) do
        {:cont, {:ok, Map.put(acc, a_oid, translated_recs)}}
      else
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp translate_damage_recipients(view, labels, rec_map, attack_target) when is_map(rec_map) do
    Enum.reduce_while(rec_map, {:ok, %{}}, fn {rec_lbl, amt}, {:ok, acc} ->
      case resolve_damage_recipient_key(view, labels, rec_lbl, attack_target) do
        {:ok, key} -> {:cont, {:ok, Map.put(acc, key, amt)}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp resolve_damage_recipient_key(view, labels, rec_lbl, attack_target) do
    case Map.fetch(@player_map, rec_lbl) do
      {:ok, pid} ->
        {:ok, {:player, pid}}

      :error ->
        with {:ok, oid} <- resolve_label(view, labels, rec_lbl) do
          {:ok, if(attack_target == {:object, oid}, do: {:object, oid}, else: oid)}
        end
    end
  end

  # Objects are interchangeable iff every candidate is unlabeled and all candidates share
  # an identical signature across characteristics, counters, damage, outgoing/incoming
  # attachments, stack references, rule effects, summoning sickness, combat state,
  # visibility, and activation/trigger/damage history.
  defp interchangeable_unlabeled?(view, labels, oids, shown_to) do
    labeled_eids = MapSet.new(Map.values(labels))
    objs = Enum.map(oids, &Map.fetch!(view.objects, &1))

    all_unlabeled? = Enum.all?(objs, &(not MapSet.member?(labeled_eids, &1.entity_id)))

    if all_unlabeled? and objs != [] do
      [first | rest] = objs
      sig = interchangeable_signature(view, labeled_eids, first, %{}, nil, shown_to)

      Enum.all?(
        rest,
        &(interchangeable_signature(view, labeled_eids, &1, %{}, nil, shown_to) == sig)
      )
    else
      false
    end
  end

  defp interchangeable_signature(view, labeled_eids, obj, visited, parent_oid, shown_to) do
    oid = obj.object_id
    next_visited = Map.put(visited, oid, true)

    incoming_attachment_entries =
      collect_incoming_attachments(view, labeled_eids, obj, next_visited, shown_to)

    incoming_attachments = Enum.map(incoming_attachment_entries, &elem(&1, 0))
    oid_aliases = build_signature_oid_aliases(oid, parent_oid, incoming_attachment_entries)
    normalized_abilities = normalize_abilities_for_signature(obj.abilities, oid_aliases)

    attached_to_sig =
      if not is_nil(parent_oid) and obj.attached_to == parent_oid,
        do: :parent,
        else: obj.attached_to

    combat_sig =
      case view.combat do
        nil ->
          nil

        combat ->
          {
            Map.get(combat.attackers, oid),
            Map.get(combat.blockers, oid, []) |> Enum.sort(),
            Map.get(combat.blocked_by, oid, []) |> Enum.sort(),
            MapSet.member?(combat.blocked_attackers, oid),
            MapSet.member?(combat.had_first_strike_at_start, oid)
          }
      end

    {
      obj.kind,
      obj.zone_key,
      obj.name,
      obj.supertypes,
      obj.types,
      obj.subtypes,
      obj.colors,
      obj.power,
      obj.toughness,
      obj.loyalty,
      Enum.sort(obj.keywords),
      obj.mana_cost,
      obj.mana_value,
      normalized_abilities,
      obj.counters,
      obj.damage_marked,
      Map.get(obj, :damaged_by_deathtouch?, false),
      attached_to_sig,
      incoming_attachments,
      obj.tapped?,
      obj.summoning_sick?,
      obj.can_attack?,
      obj.can_block?,
      Map.get(obj, :can_untap_in_untap_step?, true),
      Map.get(obj, :must_attack?, false),
      Map.get(obj, :max_one_blocker?, false),
      Map.get(obj, :must_be_blocked_count, 0),
      obj
      |> Map.get(:cant_be_blocked_by, [])
      |> Enum.map(fn %{pred: p, controller_id: c, source_object_id: s} ->
        {p, c, if(s == oid, do: :self, else: s)}
      end)
      |> Enum.sort(),
      obj |> Map.get(:linked_exiled_ids, []) |> Enum.sort(),
      obj |> Map.get(:exile_linked_ids, []) |> Enum.sort(),
      obj |> Map.get(:exile_linked_from_ids, []) |> Enum.sort(),
      obj
      |> Map.get(:chosen_modes, %{})
      |> Enum.map(fn {ab_id, set} -> {ab_id, set |> MapSet.to_list() |> Enum.sort()} end)
      |> Enum.sort(),
      obj |> Map.get(:tracking_delayed_triggers, []) |> Enum.sort(),
      obj |> Map.get(:sourced_delayed_triggers, []) |> Enum.sort(),
      obj |> Map.get(:pending_trigger_refs, []) |> Enum.sort(),
      obj |> Map.get(:locked_replacement_effects, []) |> Enum.sort(),
      obj |> Map.get(:locked_continuous_effects, []) |> Enum.sort(),
      stack_references_sig(view, oid),
      combat_sig,
      obj.loyalty_activated_this_turn?,
      obj.ability_activations_this_turn |> Map.to_list() |> Enum.sort(),
      obj |> Map.get(:ability_triggers_this_turn, %{}) |> Map.to_list() |> Enum.sort(),
      obj |> Map.get(:ability_resolutions_this_turn, %{}) |> Map.to_list() |> Enum.sort(),
      obj |> Map.get(:permission_uses_this_turn, %{}) |> Map.to_list() |> Enum.sort(),
      Map.get(obj, :attack_count_this_turn, 0),
      obj |> Map.get(:damage_dealt_to_this_turn, []) |> Enum.sort(),
      obj |> Map.get(:damage_received_from_this_turn, []) |> Enum.sort(),
      obj |> Map.get(:combat_damage_to_players_this_turn, []) |> Enum.sort(),
      Map.get(obj, :put_in_graveyard_this_turn?, false),
      Map.get(obj, :ability_activations, %{}) |> Map.to_list() |> Enum.sort(),
      Map.get(obj, :choices, %{}) |> Map.to_list() |> Enum.sort(),
      obj |> Map.get(:visible_to, []) |> Enum.sort(),
      shown_to |> Map.get(obj.entity_id, MapSet.new()) |> MapSet.to_list() |> Enum.sort(),
      obj.token?,
      obj.owner_id,
      obj.controller_id
    }
  end

  defp collect_incoming_attachments(view, labeled_eids, obj, next_visited, shown_to) do
    oid = obj.object_id
    first_idx_by_oid = ability_source_first_index(obj.abilities)

    view.objects
    |> Map.values()
    |> Enum.filter(&(&1.attached_to == oid and not Map.has_key?(next_visited, &1.object_id)))
    |> Enum.map(fn att ->
      label_tag =
        if MapSet.member?(labeled_eids, att.entity_id),
          do: {:labeled, att.entity_id},
          else: :unlabeled

      sig = interchangeable_signature(view, labeled_eids, att, next_visited, oid, shown_to)
      {{label_tag, sig}, att.object_id}
    end)
    |> Enum.sort_by(fn {tag_sig, att_oid} ->
      {tag_sig, attachment_ability_sort_key(first_idx_by_oid, att_oid)}
    end)
  end

  defp attachment_ability_sort_key(first_idx_by_oid, att_oid) do
    case Map.fetch(first_idx_by_oid, att_oid) do
      {:ok, idx} -> {0, idx}
      :error -> {1, att_oid}
    end
  end

  defp ability_source_first_index(abilities) when is_list(abilities) do
    abilities
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {ab, idx}, acc ->
      ab
      |> ability_referenced_oids()
      |> Enum.reduce(acc, &Map.put_new(&2, &1, idx))
    end)
  end

  defp ability_source_first_index(_), do: %{}

  defp ability_referenced_oids(ab) when is_map(ab) do
    id_oids = ability_id_referenced_oids(Map.get(ab, :id))

    case Map.get(ab, :from_object_id) do
      from_oid when is_integer(from_oid) -> [from_oid | id_oids]
      _ -> id_oids
    end
  end

  defp ability_referenced_oids(_), do: []

  defp ability_id_referenced_oids({:static, src_oid, sub}) when is_integer(src_oid) do
    [src_oid | ability_id_referenced_oids(sub)]
  end

  defp ability_id_referenced_oids({:static, src_oid, ab_id, _idx}) when is_integer(src_oid) do
    [src_oid | ability_id_referenced_oids(ab_id)]
  end

  defp ability_id_referenced_oids({:kw_counter, src_oid, _ckind}) when is_integer(src_oid) do
    [src_oid]
  end

  defp ability_id_referenced_oids({:carryover, src_oid, ab_id}) when is_integer(src_oid) do
    [src_oid | ability_id_referenced_oids(ab_id)]
  end

  defp ability_id_referenced_oids({:carryover, inner}) do
    ability_id_referenced_oids(inner)
  end

  defp ability_id_referenced_oids({tag, inner, _idx})
       when tag in [
              :granted_keyword,
              :granted_keyword_trigger,
              :granted_ability,
              :granted_ability_keyword_trigger,
              :keyword_trigger,
              :keyword_entry,
              :reflexive
            ] do
    ability_id_referenced_oids(inner)
  end

  defp ability_id_referenced_oids({a, b}) do
    ability_id_referenced_oids(a) ++ ability_id_referenced_oids(b)
  end

  defp ability_id_referenced_oids(_), do: []

  defp build_signature_oid_aliases(oid, parent_oid, incoming_attachment_entries) do
    base =
      if is_nil(parent_oid), do: %{oid => :self}, else: %{oid => :self, parent_oid => :parent}

    incoming_attachment_entries
    |> Enum.with_index()
    |> Enum.reduce(base, fn
      {{{:unlabeled, _sig}, att_oid}, idx}, acc -> Map.put(acc, att_oid, {:attached, idx})
      _, acc -> acc
    end)
  end

  defp normalize_abilities_for_signature(abilities, oid_aliases) when is_list(abilities) do
    Enum.map(abilities, &normalize_one_ability_for_signature(&1, oid_aliases))
  end

  defp normalize_abilities_for_signature(other, _oid_aliases), do: other

  defp normalize_one_ability_for_signature(ab, oid_aliases) when is_map(ab) do
    ab
    |> normalize_ability_id_field(oid_aliases)
    |> normalize_ability_grantor(oid_aliases)
  end

  defp normalize_ability_id_field(%{id: id} = ab, oid_aliases) do
    Map.put(ab, :id, normalize_ability_id_oids(id, oid_aliases))
  end

  defp normalize_ability_id_field(ab, _oid_aliases), do: ab

  defp normalize_ability_grantor(%{from_object_id: from_oid} = ab, oid_aliases)
       when is_integer(from_oid) do
    case Map.fetch(oid_aliases, from_oid) do
      {:ok, tag} ->
        ab
        |> Map.put(:from_object_id, tag)
        |> Map.put(:from_entity_id, tag)
        |> Map.delete(:granted_timestamp)

      :error ->
        ab
    end
  end

  defp normalize_ability_grantor(ab, _oid_aliases), do: ab

  defp normalize_ability_id_oids({:static, src_oid, sub}, oid_aliases) when is_integer(src_oid) do
    {:static, Map.get(oid_aliases, src_oid, src_oid), normalize_ability_id_oids(sub, oid_aliases)}
  end

  defp normalize_ability_id_oids({:static, src_oid, ab_id, idx}, oid_aliases)
       when is_integer(src_oid) do
    {:static, Map.get(oid_aliases, src_oid, src_oid),
     normalize_ability_id_oids(ab_id, oid_aliases), idx}
  end

  defp normalize_ability_id_oids({:kw_counter, src_oid, ckind}, oid_aliases)
       when is_integer(src_oid) do
    {:kw_counter, Map.get(oid_aliases, src_oid, src_oid), ckind}
  end

  defp normalize_ability_id_oids({:carryover, src_oid, ab_id}, oid_aliases)
       when is_integer(src_oid) do
    {:carryover, Map.get(oid_aliases, src_oid, src_oid),
     normalize_ability_id_oids(ab_id, oid_aliases)}
  end

  defp normalize_ability_id_oids({:carryover, inner}, oid_aliases) do
    {:carryover, normalize_ability_id_oids(inner, oid_aliases)}
  end

  defp normalize_ability_id_oids({tag, inner, idx}, oid_aliases)
       when tag in [
              :granted_keyword,
              :granted_keyword_trigger,
              :granted_ability,
              :granted_ability_keyword_trigger,
              :keyword_trigger,
              :keyword_entry,
              :reflexive
            ] do
    {tag, normalize_ability_id_oids(inner, oid_aliases), idx}
  end

  defp normalize_ability_id_oids({a, b}, oid_aliases) do
    {normalize_ability_id_oids(a, oid_aliases), normalize_ability_id_oids(b, oid_aliases)}
  end

  defp normalize_ability_id_oids(other, _oid_aliases), do: other

  # CR 608.2b / CR 113.7a / CR 400.7: Objects referenced on the stack (as targets or as the
  # source of an ability) are not interchangeable with unreferenced copies.
  defp stack_references_sig(view, oid) do
    view.stack
    |> Enum.with_index()
    |> Enum.flat_map(fn {soid, pos} -> stack_object_refs_for(view, soid, pos, oid) end)
  end

  defp stack_object_refs_for(view, soid, pos, oid) do
    case Map.get(view.objects, soid) do
      %{stack_data: %{} = sd} ->
        src_ref = if Map.get(sd, :source_object_id) == oid, do: [{:source, pos}], else: []
        from_ref = if Map.get(sd, :from_object_id) == oid, do: [{:from_object, pos}], else: []

        trig_ref =
          if Map.get(sd, :triggering_subject) == {:object, oid},
            do: [{:triggering_subject, pos}],
            else: []

        tracked_ref =
          if oid in Map.get(sd, :tracked_object_ids, []),
            do: [{:tracked, pos}],
            else: []

        src_ref ++
          from_ref ++
          trig_ref ++
          tracked_ref ++
          stack_target_slots_for(Map.get(sd, :targets), pos, oid) ++
          stack_division_shares_for(Map.get(sd, :divisions), pos, oid)

      _ ->
        []
    end
  end

  defp stack_division_shares_for(divisions, pos, oid) when is_map(divisions) do
    divisions
    |> Enum.flat_map(fn
      {slot_id, div_map} when is_map(div_map) ->
        case Map.fetch(div_map, {:object, oid}) do
          {:ok, share} -> [{:division, pos, slot_id, share}]
          :error -> []
        end

      _ ->
        []
    end)
    |> Enum.sort()
  end

  defp stack_division_shares_for(_divisions, _pos, _oid), do: []

  defp stack_target_slots_for(targets, pos, oid) when is_map(targets) do
    targets
    |> Enum.flat_map(fn
      {slot_id, refs} when is_list(refs) ->
        if {:object, oid} in refs, do: [{:target, pos, slot_id}], else: []

      _ ->
        []
    end)
    |> Enum.sort()
  end

  defp stack_target_slots_for(_targets, _pos, _oid), do: []

  # Computes a conservative finite upper bound on payable X values when exhaustively
  # testing an unbounded `:choose_x` prompt under `illegal`, returning `:unbounded` if
  # any mana ability or cost reduction cannot be safely bounded.
  defp illegal_x_ceiling(ctx, pid, prompt_opts) do
    view = Projection.omniscient(ctx.state)
    player = Map.fetch!(view.players, pid)

    pool_total =
      player
      |> Map.get(:mana_pool, %{})
      |> Map.values()
      |> Enum.sum()

    with {:ok, source_mana} <- max_producible_mana(view, pid, player),
         {:ok, external_red} <- max_external_cost_reduction(view, pid),
         {:ok, self_red} <- max_self_cost_reduction(view, prompt_opts) do
      {:ok, max(pool_total + source_mana + external_red + self_red, 1)}
    end
  end

  defp max_producible_mana(view, pid, player) do
    view.battlefield
    |> Enum.map(&Map.fetch!(view.objects, &1))
    |> Enum.filter(&(&1.controller_id == pid))
    |> Enum.reduce_while({:ok, 0}, fn obj, {:ok, acc} ->
      mana_abs = Enum.filter(obj.abilities, &Characteristics.mana_ability?/1)

      case permanent_max_mana(obj, mana_abs, view, player) do
        {:ok, n} -> {:cont, {:ok, acc + n}}
        :unbounded -> {:halt, :unbounded}
      end
    end)
  end

  defp permanent_max_mana(_obj, [], _view, _player), do: {:ok, 0}

  defp permanent_max_mana(obj, mana_abs, view, player) do
    all_tap? = Enum.all?(mana_abs, &(:tap in Map.get(&1, :cost, [])))

    res =
      Enum.reduce_while(mana_abs, {:ok, []}, fn ab, {:ok, vals} ->
        case mana_ability_max_contribution(obj, ab, view, player) do
          {:ok, n} -> {:cont, {:ok, [n | vals]}}
          :unbounded -> {:halt, :unbounded}
        end
      end)

    case res do
      {:ok, vals} ->
        {:ok, if(all_tap?, do: Enum.max(vals, fn -> 0 end), else: Enum.sum(vals))}

      :unbounded ->
        :unbounded
    end
  end

  defp mana_ability_max_contribution(obj, ab, view, player) do
    with {:ok, per_act} <- mana_ability_max_output(ab) do
      cost = Map.get(ab, :cost, [])
      mana_in = cost_mana_value(cost)
      limits = mana_ability_activation_limits(obj, ab, cost, view, player)

      cond do
        limits != [] -> {:ok, Enum.min(limits) * per_act}
        mana_in > 0 and per_act <= mana_in -> {:ok, 0}
        true -> :unbounded
      end
    end
  end

  defp mana_ability_activation_limits(obj, ab, cost, view, player) do
    []
    |> prepend_tap_limit(obj, cost)
    |> prepend_self_sacrifice_limit(cost)
    |> prepend_optional_activation_limit(ab, :max_per_turn, obj.ability_activations_this_turn)
    |> prepend_optional_activation_limit(
      ab,
      :max_per_object,
      Map.get(obj, :ability_activations, %{})
    )
    |> prepend_cost_resource_limits(cost, view, player)
  end

  defp prepend_tap_limit(ls, obj, cost) do
    if :tap in cost, do: [if(obj.tapped?, do: 0, else: 1) | ls], else: ls
  end

  defp prepend_self_sacrifice_limit(ls, cost) do
    if {:sacrifice, :self} in cost, do: [1 | ls], else: ls
  end

  defp prepend_optional_activation_limit(ls, ab, key, counts) do
    case Map.get(ab, key) do
      limit when is_integer(limit) and limit > 0 ->
        [max(limit - Map.get(counts, ab.id, 0), 0) | ls]

      _ ->
        ls
    end
  end

  defp prepend_cost_resource_limits(ls, cost, view, player) do
    Enum.reduce(cost, ls, fn
      {:pay_life, n}, acc when is_integer(n) and n > 0 ->
        [div(max(player.life, 0), n) | acc]

      {:discard, _pred, n}, acc when is_integer(n) and n > 0 ->
        [div(length(player.hand), n) | acc]

      {:sacrifice, _pred, n}, acc when is_integer(n) and n > 0 ->
        [div(length(view.battlefield), n) | acc]

      _, acc ->
        acc
    end)
  end

  defp mana_ability_max_output(%{effect: {:add_mana, {:chosen, :color}, amt}})
       when is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(%{effect: {:add_mana, {:chosen, :color}, amt, _opts}})
       when is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(%{effect: {:add_mana, mt, amt}})
       when is_atom(mt) and is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(%{effect: {:add_mana, mt, amt, _opts}})
       when is_atom(mt) and is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(%{effect: {:add_mana, map, mult}})
       when is_map(map) and is_integer(mult) and mult > 0 do
    {:ok, (map |> Map.values() |> Enum.sum()) * mult}
  end

  defp mana_ability_max_output(%{effect: {:add_mana, map, mult, _opts}})
       when is_map(map) and is_integer(mult) and mult > 0 do
    {:ok, (map |> Map.values() |> Enum.sum()) * mult}
  end

  defp mana_ability_max_output(%{effect: {:add_mana_tracked, mt, amt, _spec}})
       when is_atom(mt) and is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(%{effect: {:add_mana_tracked, map, mult, _spec}})
       when is_map(map) and is_integer(mult) and mult > 0 do
    {:ok, (map |> Map.values() |> Enum.sum()) * mult}
  end

  defp mana_ability_max_output(%{effect: {:add_mana_choice, allowed, amt}})
       when is_list(allowed) and allowed != [] and is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(%{effect: {:add_mana_choice, allowed, amt, _opts}})
       when is_list(allowed) and allowed != [] and is_integer(amt) and amt > 0,
       do: {:ok, amt}

  defp mana_ability_max_output(_), do: :unbounded

  defp cost_mana_value(cost) when is_list(cost) do
    Enum.reduce(cost, 0, fn
      {:mana, m}, acc when is_map(m) -> acc + ManaCost.mana_value(m)
      _, acc -> acc
    end)
  end

  defp cost_mana_value(_), do: 0

  defp max_external_cost_reduction(view, pid) do
    view
    |> Map.get(:cost_modifiers, [])
    |> Enum.filter(fn mod ->
      mod.kind == :reduce and
        (mod.players == :all or
           (is_struct(mod.players, MapSet) and MapSet.member?(mod.players, pid)))
    end)
    |> sum_cost_reductions()
  end

  defp max_self_cost_reduction(view, prompt_opts) do
    oid = Map.get(prompt_opts, :spell_id) || Map.get(prompt_opts, :source_object_id)

    case oid && Map.get(view.objects, oid) do
      %{abilities: abilities} when is_list(abilities) ->
        abilities
        |> Enum.filter(&(Map.get(&1, :kind) == :cost_reduction))
        |> sum_cost_reductions()

      _ ->
        {:ok, 0}
    end
  end

  defp sum_cost_reductions(items) do
    Enum.reduce_while(items, {:ok, 0}, fn item, {:ok, acc} ->
      cond do
        is_map(Map.get(item, :mana)) ->
          sum = item.mana |> Map.values() |> Enum.filter(&is_integer/1) |> Enum.sum()
          {:cont, {:ok, acc + max(sum, 0)}}

        is_integer(Map.get(item, :amount)) and item.amount > 0 ->
          {:cont, {:ok, acc + item.amount}}

        true ->
          {:halt, :unbounded}
      end
    end)
  end

  defp step_position(view) do
    {view.turn_number, view.phase, view.step, view.combat_damage_step}
  end

  # For `activate`, `line` without `from` matches only the object's own (printed or
  # intrinsic) activated abilities; with `from`, it matches an ability granted by that
  # labeled source at the granting object's text line.
  defp resolve_from_entity(_labels, nil), do: {:ok, nil}

  defp resolve_from_entity(labels, from_label) when is_binary(from_label) do
    case Map.fetch(labels, from_label) do
      {:ok, eid} -> {:ok, eid}
      :error -> {:fail, "activate.from label #{inspect(from_label)} not found"}
    end
  end

  defp find_ability_id_for_line(view, oid, line, from_eid \\ nil, ability_idx \\ 1) do
    case Map.fetch(view.objects, oid) do
      {:ok, obj} -> find_object_ability_id(obj, line, from_eid, ability_idx)
      :error -> {:line, line}
    end
  end

  defp find_object_ability_id(obj, line, from_eid, ability_idx) do
    matching =
      Enum.filter(
        scenario_abilities(obj.abilities, from_eid),
        &(&1.kind == :activated and ability_matches_line?(&1, line, from_eid))
      )

    case Enum.at(matching, ability_idx - 1) do
      %{id: ab_id} -> ab_id
      nil -> fallback_ability_id(obj, line, from_eid, ability_idx)
    end
  end

  # CR 707.9a: copy exceptions are part of the copiable text. Number in
  # order so copying a copy preserves the earlier additions.
  # A source-qualified reference uses the original grant line.
  defp scenario_abilities(abilities, eid) when not is_nil(eid), do: abilities

  defp scenario_abilities(abilities, nil) do
    {numbered, _} =
      Enum.map_reduce(abilities, 0, fn ab, last ->
        cond do
          Map.get(ab, :copy_added?, false) ->
            {ab |> Map.delete(:from_entity_id) |> Map.put(:line, last + 1), last + 1}

          is_nil(Map.get(ab, :from_entity_id)) ->
            {ab, max(last, Map.get(ab, :line) || 0)}

          true ->
            {ab, last}
        end
      end)

    numbered
  end

  defp ability_matches_line?(ab, line, nil) do
    is_nil(Map.get(ab, :from_entity_id)) and Map.get(ab, :line) == line
  end

  defp ability_matches_line?(ab, line, from_eid) do
    Map.get(ab, :from_entity_id) == from_eid and
      Map.get(ab, :from_line, Map.get(ab, :line)) == line
  end

  defp fallback_ability_id(_obj, line, from_eid, _idx) when not is_nil(from_eid),
    do: {:missing_granted_ability, from_eid, line}

  defp fallback_ability_id(_obj, line, nil, idx) when idx > 1,
    do: {:missing_ability_index, line, idx}

  defp fallback_ability_id(obj, 1, nil, 1) do
    case Enum.find(obj.abilities, &match?(%{source: :intrinsic}, &1)) do
      %{id: ab_id} -> ab_id
      nil -> {:line, 1}
    end
  end

  defp fallback_ability_id(_obj, line, nil, _idx), do: {:line, line}

  defp require_priority(%{priority_player_id: nil}), do: {:fail, "no player holds priority"}
  defp require_priority(%{priority_player_id: pid}), do: {:ok, pid}

  # --- Engine transition bookkeeping ---

  defp update_ctx(ctx, new_state, events) do
    after_omni = Projection.omniscient(new_state)
    all_players_set = MapSet.new(after_omni.turn_order)

    # CR 400.2: A card that entered a public zone face up and later moved to a hidden
    # zone since the previous `expect` counts as shown to every player.
    {shown_to, entered_public_face_up} =
      fold_shown_to_events(
        events,
        {ctx.shown_to, Map.get(ctx, :entered_public_face_up, MapSet.new())},
        after_omni,
        all_players_set
      )

    ceased_tokens =
      Enum.reduce(events, Map.get(ctx, :ceased_tokens, MapSet.new()), fn
        %Events.CeaseToExist{lki_snapshot: %{kind: :token, entity_id: eid}}, acc
        when not is_nil(eid) ->
          MapSet.put(acc, eid)

        _, acc ->
          acc
      end)

    # Track players whose optional actions the engine auto-declined without prompting
    # so an explicit `may: false` or `illegal.may: true` can be settled at step end.
    auto_declined_mays =
      Enum.reduce(events, Map.get(ctx, :auto_declined_mays, MapSet.new()), fn
        %Events.OptionalActionDeclined{player_id: pid}, acc -> MapSet.put(acc, pid)
        _, acc -> acc
      end)

    # CR 616.1: Record interchangeable replacement batches the engine ordered itself,
    # keyed by affected player and source entity set, to settle explicit `replacement_order`.
    self_ordered =
      ctx.self_ordered ++
        for %Events.ReplacementsOrdered{player_id: pid, candidates: cands} <- events do
          {pid, MapSet.new(cands, & &1.source_entity_id)}
        end

    live_stack_set = MapSet.new(after_omni.stack)

    {next_pending, promoted_batches} =
      advance_pending_auto_batches(ctx.pending_auto_batches, events)

    live_batches =
      (promoted_batches ++ ctx.auto_ordered_batches)
      |> Enum.map(&MapSet.intersection(&1, live_stack_set))
      |> Enum.filter(&(MapSet.size(&1) >= 2))

    leak_error =
      if is_nil(ctx[:event_leak_error]) do
        case Checks.check_transition(ctx.state, new_state, events, after_omni) do
          :ok -> nil
          {:fail, msg} -> msg
        end
      else
        ctx[:event_leak_error]
      end

    {cast_mode_orders, trigger_mode_orders} =
      propagate_mode_orders(
        Map.get(ctx, :cast_mode_orders, %{}),
        Map.get(ctx, :trigger_mode_orders, %{}),
        events
      )

    %{
      ctx
      | state: new_state,
        shown_to: shown_to,
        entered_public_face_up: entered_public_face_up,
        ceased_tokens: ceased_tokens,
        auto_ordered_batches: live_batches,
        pending_auto_batches: next_pending,
        self_ordered: self_ordered,
        auto_declined_mays: auto_declined_mays,
        cast_mode_orders: cast_mode_orders,
        trigger_mode_orders: trigger_mode_orders,
        event_leak_error: leak_error
    }
  end

  defp move_event_entity_id(%Events.MoveZone{entity_id: eid}, _new_oid, _omni)
       when not is_nil(eid),
       do: eid

  defp move_event_entity_id(%Events.MoveZone{lki_snapshot: %{entity_id: eid}}, _new_oid, _omni)
       when not is_nil(eid),
       do: eid

  defp move_event_entity_id(_ev, new_oid, omni) when is_integer(new_oid) do
    case Map.get(omni.objects, new_oid) do
      %{entity_id: eid} when not is_nil(eid) -> eid
      _ -> nil
    end
  end

  defp move_event_entity_id(_ev, _new_oid, _omni), do: nil

  defp public_zone_key?(:battlefield), do: true
  defp public_zone_key?(:stack), do: true
  defp public_zone_key?(:exile), do: true
  defp public_zone_key?(:command), do: true
  defp public_zone_key?({:graveyard, _}), do: true
  defp public_zone_key?(_), do: false

  defp hidden_zone_key?({:hand, _}), do: true
  defp hidden_zone_key?({:library, _}), do: true
  defp hidden_zone_key?(_), do: false

  defp propagate_mode_orders(cast_orders, trig_orders, events) do
    Enum.reduce(events, {cast_orders, trig_orders}, &propagate_mode_order_event/2)
  end

  defp propagate_mode_order_event(
         %Events.CreateSpellCopy{
           object: %{object_id: copy_oid, stack_data: %{copied_from_object_id: orig_oid}}
         },
         {c_acc, t_acc}
       )
       when is_integer(copy_oid) and is_integer(orig_oid) do
    case Map.fetch(c_acc, orig_oid) do
      {:ok, order} -> {Map.put(c_acc, copy_oid, order), t_acc}
      :error -> {c_acc, t_acc}
    end
  end

  defp propagate_mode_order_event(
         %Events.TriggerStacked{trigger_id: tid, stack_object_id: stack_oid},
         {c_acc, t_acc}
       )
       when is_integer(stack_oid) do
    case Map.pop(t_acc, tid) do
      {nil, next_t} -> {c_acc, next_t}
      {order, next_t} -> {Map.put(c_acc, stack_oid, order), next_t}
    end
  end

  defp propagate_mode_order_event(_ev, acc), do: acc

  defp advance_pending_auto_batches([], _events), do: {[], []}

  defp advance_pending_auto_batches(pending, events) do
    updated = Enum.map(pending, &apply_events_to_auto_batch(&1, events))
    {done, still_pending} = Enum.split_with(updated, &(MapSet.size(&1.remaining) == 0))

    promoted =
      done
      |> Enum.map(& &1.stack_oids)
      |> Enum.filter(&(MapSet.size(&1) >= 2))

    {still_pending, promoted}
  end

  defp apply_events_to_auto_batch(batch, events) do
    Enum.reduce(events, batch, &apply_event_to_auto_batch/2)
  end

  defp apply_event_to_auto_batch(
         %Events.TriggerStacked{trigger_id: tid, stack_object_id: soid},
         acc
       ) do
    if MapSet.member?(acc.remaining, tid) do
      %{
        acc
        | remaining: MapSet.delete(acc.remaining, tid),
          stack_oids: MapSet.put(acc.stack_oids, soid)
      }
    else
      acc
    end
  end

  defp apply_event_to_auto_batch(%Events.TriggerRemoved{trigger_id: tid}, acc) do
    if MapSet.member?(acc.remaining, tid),
      do: %{acc | remaining: MapSet.delete(acc.remaining, tid)},
      else: acc
  end

  defp apply_event_to_auto_batch(_ev, acc), do: acc

  defp fold_shown_to_events(events, init_acc, after_omni, all_players_set) do
    Enum.reduce(events, init_acc, fn ev, acc ->
      fold_single_shown_to_event(ev, acc, after_omni, all_players_set)
    end)
  end

  defp fold_single_shown_to_event(
         %Events.CardsShown{entity_ids: eids, viewers: viewers},
         {shown_acc, entered_acc},
         _after_omni,
         _all_players_set
       ) do
    viewer_set = MapSet.new(viewers)

    next_shown =
      Enum.reduce(eids, shown_acc, fn eid, a ->
        Map.update(a, eid, viewer_set, &MapSet.union(&1, viewer_set))
      end)

    {next_shown, entered_acc}
  end

  defp fold_single_shown_to_event(
         %Events.MoveZone{from: from_zone, to: to_zone, new_object_id: new_oid} = ev,
         {shown_acc, entered_acc},
         after_omni,
         all_players_set
       ) do
    case move_event_entity_id(ev, new_oid, after_omni) do
      nil ->
        {shown_acc, entered_acc}

      eid ->
        next_entered =
          maybe_record_public_face_up_entry(entered_acc, eid, to_zone, ev)

        next_shown =
          maybe_record_public_to_hidden_shown(
            shown_acc,
            next_entered,
            eid,
            from_zone,
            to_zone,
            all_players_set
          )

        {next_shown, next_entered}
    end
  end

  defp fold_single_shown_to_event(_ev, acc, _after_omni, _all_players_set), do: acc

  defp maybe_record_public_face_up_entry(entered_acc, eid, to_zone, ev) do
    if public_zone_key?(to_zone) and not Events.MoveZone.meta(ev, :face_down?, false) do
      MapSet.put(entered_acc, eid)
    else
      entered_acc
    end
  end

  defp maybe_record_public_to_hidden_shown(
         shown_acc,
         entered_acc,
         eid,
         from_zone,
         to_zone,
         all_players_set
       ) do
    if public_zone_key?(from_zone) and hidden_zone_key?(to_zone) and
         MapSet.member?(entered_acc, eid) do
      Map.update(shown_acc, eid, all_players_set, &MapSet.union(&1, all_players_set))
    else
      shown_acc
    end
  end
end
