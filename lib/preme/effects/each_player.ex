defmodule Preme.Effects.EachPlayer do
  @moduledoc """
  Shared multi-player choice loop for effects that ask players in sequence,
  remember their answers, and then carry all results out together (CR 101.4).

  ## Question contract

  Each question module implements `@behaviour Preme.Effects.EachPlayer` and
  defines all six required callbacks (there are no optional callbacks and no
  silent defaults):

    * `ask/5` — given the live state, answering `player_id`, per-item `subject`,
      effect `params`, and `run_ctx` (`%{ctx, env, answers}`), returns `:skip`,
      `{:skip, events}`, `{:auto, value}`, `{:replace, new_subject}`, or
      `{:ask, %{kind, message, options}}`.
    * `accept/6` — validates a player's submitted `answer`, returning
      `{:ok, value}` to record the choice, `{:more, next_subject}` to ask a
      follow-up question to the same player (such as the object pick after
      choosing an alternative in "unless"), or `{:error, reason}`.
    * `finish/4` — consumes the surviving live players' answers in asking order
      and returns `:noop`, `{:events, batch}`, `{:effect, op}`, or
      `{:pipeline, pre_events, batch, {mod, fun, extra}}`.
    * `public?/2` — reports whether a recorded answer value (or `:pending` for
      waiting choices) is public under CR 101.4b (`true`) or hidden under
      CR 101.4a (`false`).
    * `pinned_hidden_ids/2` — returns hidden-zone card IDs publicly revealed by
      the effect across current, waiting, answered, or skipped seats so
      `Preme.Determinize.sample/4` keeps them intact and in position before
      assigning exchangeable hidden slots. Return `[]` when no extra public
      reveals need pinning (never pin private per-seat looks such as scry or
      surveil for other seats).
    * `map_hidden_ids/4` — validates and transforms any saved hidden card IDs
      when `Preme.Determinize.sample/4` permutes hidden zones, returning
      `:none`, `{:ok, updated_prompt, updated_each}`, or
      `{:error, :incompatible_checkpoint}`.

  ## Shared guarantees

    * **Order:** APNAP order (turn order starting with the active player) by
      default, or `:given` when the caller supplies an explicit order (such as
      printed order under CR 608.2c).
    * **Asked player leaves:** drops their unanswered item(s) and continues to
      the next live item (CR 800.4a, CR 800.4f).
    * **Another player leaves:** prunes departed players from `waiting`, then
      re-asks `current` against the new board reusing the same prompt ID; if
      nothing remains to choose, advances automatically.
    * **Earlier player leaves:** their recorded answer is filtered out before
      `finish/4` runs.
    * **Events:** prior events and automatic skip events (such as
      `%Preme.Events.OptionalActionDeclined{}`) are kept once, in order.
    * **Earlier public choices (CR 101.4b):** every prompt carries
      `options.earlier_choices`, a list of `%{player_id: pid, choice: value}`
      entries for live earlier players whose recorded answers satisfy
      `public?(value, params) == true`. Hidden choices (CR 101.4a) are omitted.
    * **Determinization:** allows simulation across public choices and remapped
      hidden slots (`map_hidden_ids/4`), while failing closed on unknown shapes,
      hidden answers, and unresampled waiting hidden choices.
  """

  alias Preme.Effects.VM
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Prompt

  @typedoc "One recorded answer in asking order."
  @type answer_entry :: %{
          player_id: Player.id(),
          subject: term(),
          value: term(),
          auto?: boolean()
        }

  @typedoc "Execution context passed to question callbacks."
  @type run_ctx :: %{
          ctx: map(),
          env: map(),
          answers: [answer_entry()]
        }

  @typedoc "Prompt fields returned by `ask/5`."
  @type prompt_spec :: %{
          kind: Prompt.kind(),
          message: String.t(),
          options: map()
        }

  @typedoc "Result of `ask/5` for one live player item."
  @type ask_result ::
          :skip
          | {:skip, [Events.event()]}
          | {:auto, term()}
          | {:replace, term()}
          | {:ask, prompt_spec()}

  @typedoc "Result of `accept/6` for a submitted prompt response."
  @type accept_result ::
          {:ok, term()}
          | {:more, term()}
          | {:error, term()}

  @typedoc "Result of `finish/4` once all items have been answered or skipped."
  @type finish_result ::
          :noop
          | {:events, [Events.event()]}
          | {:effect, term()}
          | {:pipeline, [Events.event()], [Events.event()], {module(), atom(), map()}}

  @typedoc "In-flight loop fields exposed to `pinned_hidden_ids/2` and `map_hidden_ids/4`."
  @type each_state :: %{
          current: {Player.id(), term()},
          waiting: [{Player.id(), term()}],
          answers: [answer_entry()],
          params: map()
        }

  @callback ask(GameState.t(), Player.id(), subject :: term(), params :: map(), run_ctx()) ::
              ask_result()

  @callback accept(
              GameState.t(),
              Prompt.t(),
              answer :: term(),
              subject :: term(),
              params :: map(),
              run_ctx()
            ) :: accept_result()

  @callback finish(GameState.t(), [answer_entry()], params :: map(), run_ctx()) ::
              finish_result()

  @callback public?(answer_or_pending :: :pending | term(), params :: map()) :: boolean()

  @callback pinned_hidden_ids(GameState.t(), each_state()) :: [GameObject.object_id()]

  @callback map_hidden_ids(
              GameState.t(),
              Prompt.t(),
              each_state(),
              swap_id :: (GameObject.object_id() -> GameObject.object_id())
            ) ::
              :none
              | {:ok, Prompt.t(), each_state()}
              | {:error, :incompatible_checkpoint}

  @required_callbacks [
    {:ask, 5},
    {:accept, 6},
    {:finish, 4},
    {:public?, 2},
    {:pinned_hidden_ids, 2},
    {:map_hidden_ids, 4}
  ]

  @doc """
  Starts a multi-player question loop over `pids` (wrapping each player as
  `{pid, nil}`).

  ## Options

    * `:order` — `:apnap` (default, turn order starting with the active player)
      or `:given` (preserve caller order, e.g. CR 608.2c printed order).
  """
  @spec start(
          GameState.t(),
          module(),
          [Player.id()],
          map(),
          [Events.event()],
          map(),
          keyword()
        ) :: term()
  def start(state, question, pids, params, events, cont, opts \\ []) when is_list(pids) do
    items = Enum.map(pids, &{&1, nil})
    start_items(state, question, items, params, events, cont, opts)
  end

  @doc """
  Starts a multi-player question loop over explicit `{player_id, subject}` items.

  ## Options

    * `:order` — `:apnap` (default, stable-sorted by active-player-first turn
      order) or `:given` (preserve caller order).
  """
  @spec start_items(
          GameState.t(),
          module(),
          [{Player.id(), term()}],
          map(),
          [Events.event()],
          map(),
          keyword()
        ) :: term()
  def start_items(state, question, items, params, events, cont, opts \\ [])
      when is_atom(question) and is_list(items) and is_map(params) and is_list(events) and
             is_map(cont) do
    order = Keyword.get(opts, :order, :apnap)
    ordered = order_items(state, items, order)
    next(state, question, ordered, [], params, events, cont, nil)
  end

  @doc """
  Returns the list of `{function, arity}` callbacks every question module must
  export.
  """
  @spec required_callbacks() :: [{atom(), non_neg_integer()}]
  def required_callbacks, do: @required_callbacks

  # Serialized prompt continuation shared by every `EachPlayer` question.
  @doc false
  @spec handle_answer(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_answer(
        %GameState{} = state,
        %Prompt{player_id: pid} = prompt,
        answer,
        %{
          question: question,
          current: {pid, subject},
          waiting: rest,
          answers: answers,
          params: params,
          frames: _,
          ctx: ctx,
          env: env,
          on_complete: _
        } = meta
      ) do
    run_ctx = %{ctx: ctx, env: env, answers: answers}

    case question.accept(state, prompt, answer, subject, params, run_ctx) do
      {:ok, value} ->
        cleared = %{state | pending_prompt: nil}
        entry = %{player_id: pid, subject: subject, value: value, auto?: false}
        next(cleared, question, rest, answers ++ [entry], params, [], resume_cont(meta), nil)

      {:more, next_subject} ->
        cleared = %{state | pending_prompt: nil}

        next(
          cleared,
          question,
          [{pid, next_subject} | rest],
          answers,
          params,
          [],
          resume_cont(meta),
          nil
        )

      {:error, _reason} = err ->
        err
    end
  end

  # CR 800.4a / CR 800.4f: Asked player left the game; drop them and continue.
  @doc false
  @spec handle_player_departed(GameState.t(), Prompt.t(), atom(), map(), [Events.event()]) ::
          term()
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{player_id: departed_pid},
        :handle_answer,
        %{question: question, waiting: rest, answers: answers, params: params} = meta,
        events
      ) do
    live_waiting = filter_live_waiting(state, rest, departed_pid)
    next(state, question, live_waiting, answers, params, events, resume_cont(meta), nil)
  end

  # CR 800.4a: Another player left the game; prune waiting seats and re-ask the
  # current player against the updated board under the same prompt ID.
  @doc false
  @spec handle_other_player_departed(
          GameState.t(),
          Prompt.t(),
          atom(),
          {Player.id(), map()},
          [Events.event()]
        ) :: term()
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{id: prompt_id},
        :handle_answer,
        {departed_pid,
         %{question: question, current: current, waiting: rest, answers: answers, params: params} =
           meta},
        events
      ) do
    cleared = %{state | pending_prompt: nil}
    live_waiting = filter_live_waiting(cleared, rest, departed_pid)

    next(
      cleared,
      question,
      [current | live_waiting],
      answers,
      params,
      events,
      resume_cont(meta),
      prompt_id
    )
  end

  # `Preme.Determinize` pre-sampling hook returning hidden-zone card IDs that were
  # publicly revealed across earlier, waiting, or skipped seats and must remain
  # fixed before hidden slots are assigned. Malformed checkpoints return `[]` here
  # and fail closed in `determinize_prompt/3`.
  @doc false
  @spec determinize_pinned_ids(GameState.t(), Prompt.t()) :: [GameObject.object_id()]
  def determinize_pinned_ids(
        %GameState{} = state,
        %Prompt{
          player_id: pid,
          continuation:
            {__MODULE__, :handle_answer,
             %{
               question: question,
               current: {pid, _subject} = current,
               waiting: waiting,
               answers: answers,
               params: params,
               frames: _,
               ctx: _,
               env: _,
               on_complete: _
             } = meta}
        }
      )
      when map_size(meta) == 9 and is_atom(question) and is_list(waiting) and is_list(answers) and
             is_map(params) do
    if valid_continuation_shape?(question, waiting, answers) do
      each = %{current: current, waiting: waiting, answers: answers, params: params}
      question.pinned_hidden_ids(state, each)
    else
      []
    end
  end

  def determinize_pinned_ids(_state, _prompt), do: []

  # `Preme.Determinize` hook shared by every `EachPlayer` question.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :batched_private_choices | :incompatible_checkpoint}
  def determinize_prompt(
        %GameState{} = state,
        %Prompt{
          player_id: pid,
          continuation:
            {__MODULE__, :handle_answer,
             %{
               question: question,
               current: {pid, _subject} = current,
               waiting: waiting,
               answers: answers,
               params: params,
               frames: _,
               ctx: _,
               env: _,
               on_complete: _
             } = meta}
        } = prompt,
        moves
      )
      when map_size(meta) == 9 and is_atom(question) and is_list(waiting) and is_list(answers) and
             is_map(params) do
    if valid_continuation_shape?(question, waiting, answers) do
      do_determinize(state, prompt, meta, current, waiting, answers, question, params, moves)
    else
      {:error, :incompatible_checkpoint}
    end
  end

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}

  # --- Loop engine ---

  defp next(state, question, [], answers, params, events, cont, _reuse_id) do
    live_answers = Enum.filter(answers, &Player.live?(state.players, &1.player_id))
    run_ctx = %{ctx: cont.ctx, env: cont.env, answers: live_answers}

    case question.finish(state, live_answers, params, run_ctx) do
      :noop ->
        VM.resume(state, cont.frames, cont.ctx, cont.env, events, cont.on_complete)

      {:events, batch} ->
        VM.apply_and_resume(
          state,
          batch,
          cont.frames,
          cont.ctx,
          cont.env,
          events,
          cont.on_complete
        )

      {:effect, op} ->
        VM.resume(state, [op | cont.frames], cont.ctx, cont.env, events, cont.on_complete)

      {:pipeline, pre_events, batch, {mod, fun, extra}} ->
        {s1, pre_emitted} = EventPipeline.apply_all(state, pre_events)
        k_meta = Map.merge(extra, cont)

        EventPipeline.apply_all_with_batch_events(
          s1,
          batch,
          {mod, fun, k_meta},
          events ++ pre_emitted
        )
    end
  end

  defp next(state, question, [{pid, subject} | rest], answers, params, events, cont, reuse_id) do
    if Player.live?(state.players, pid) do
      run_ctx = %{ctx: cont.ctx, env: cont.env, answers: answers}

      case question.ask(state, pid, subject, params, run_ctx) do
        :skip ->
          next(state, question, rest, answers, params, events, cont, nil)

        {:skip, extra_events} when is_list(extra_events) ->
          next(state, question, rest, answers, params, events ++ extra_events, cont, nil)

        {:auto, value} ->
          entry = %{player_id: pid, subject: subject, value: value, auto?: true}
          next(state, question, rest, answers ++ [entry], params, events, cont, nil)

        {:replace, new_subject} ->
          next(
            state,
            question,
            [{pid, new_subject} | rest],
            answers,
            params,
            events,
            cont,
            reuse_id
          )

        {:ask, %{kind: kind, message: message, options: options}} ->
          {id, state} =
            if reuse_id, do: {reuse_id, state}, else: GameState.allocate_prompt_id(state)

          earlier = earlier_public_choices(state, question, answers, params)
          prompt_options = Map.put(options, :earlier_choices, earlier)

          meta = %{
            question: question,
            current: {pid, subject},
            waiting: rest,
            answers: answers,
            params: params,
            frames: cont.frames,
            ctx: cont.ctx,
            env: cont.env,
            on_complete: cont.on_complete
          }

          prompt = %Prompt{
            id: id,
            player_id: pid,
            kind: kind,
            message: message,
            options: prompt_options,
            allow_mana_abilities?: false,
            continuation: {__MODULE__, :handle_answer, meta}
          }

          {:awaiting_input, pid, prompt,
           %{state | priority_player_id: nil, pending_prompt: prompt}, events}
      end
    else
      next(state, question, rest, answers, params, events, cont, nil)
    end
  end

  # --- Helpers ---

  defp order_items(state, items, :apnap) do
    rank =
      state
      |> GameState.apnap_order(include_lost?: false)
      |> Enum.with_index()
      |> Map.new()

    items
    |> Enum.filter(fn {pid, _subject} -> Map.has_key?(rank, pid) end)
    |> Enum.sort_by(fn {pid, _subject} -> Map.fetch!(rank, pid) end)
  end

  defp order_items(_state, items, :given), do: items

  defp order_items(_state, _items, other) do
    raise ArgumentError, "unsupported EachPlayer order: #{inspect(other)}"
  end

  defp filter_live_waiting(state, waiting, departed_pid) do
    Enum.filter(waiting, fn {pid, _subject} ->
      pid != departed_pid and Player.live?(state.players, pid)
    end)
  end

  defp resume_cont(%{frames: frames, ctx: ctx, env: env, on_complete: on_complete}) do
    %{frames: frames, ctx: ctx, env: env, on_complete: on_complete}
  end

  defp valid_continuation_shape?(question, waiting, answers) do
    Code.ensure_loaded?(question) and
      Enum.all?(@required_callbacks, fn {fun, arity} ->
        function_exported?(question, fun, arity)
      end) and
      not List.improper?(waiting) and
      not List.improper?(answers) and
      Enum.all?(waiting, &match?({_pid, _subject}, &1)) and
      Enum.all?(answers, &valid_answer_entry?/1)
  end

  defp valid_answer_entry?(%{player_id: _, subject: _, value: _, auto?: auto?} = entry)
       when is_boolean(auto?) and map_size(entry) == 4,
       do: true

  defp valid_answer_entry?(_), do: false

  defp earlier_public_choices(state, question, answers, params) do
    for %{player_id: pid, value: value, auto?: false} <- answers,
        Player.live?(state.players, pid),
        question.public?(value, params) do
      %{player_id: pid, choice: value}
    end
  end

  defp do_determinize(state, prompt, meta, current, waiting, answers, question, params, moves) do
    each = %{current: current, waiting: waiting, answers: answers, params: params}
    swap_id = fn oid -> Map.get(moves, oid, oid) end
    pinned_ids = question.pinned_hidden_ids(state, each)

    hidden_answer? =
      Enum.any?(answers, fn entry ->
        not entry.auto? and not question.public?(entry.value, params)
      end)

    cond do
      hidden_answer? ->
        {:error, :batched_private_choices}

      Enum.any?(pinned_ids, &Map.has_key?(moves, &1)) ->
        {:error, :incompatible_checkpoint}

      true ->
        case question.map_hidden_ids(state, prompt, each, swap_id) do
          {:error, :incompatible_checkpoint} ->
            {:error, :incompatible_checkpoint}

          {:ok, %Prompt{} = updated_prompt, %{current: c, waiting: w, answers: a, params: p}} ->
            updated_meta = %{meta | current: c, waiting: w, answers: a, params: p}
            {:ok, %{updated_prompt | continuation: {__MODULE__, :handle_answer, updated_meta}}}

          :none ->
            check_unremapped_simulation(prompt, waiting, answers, question, params)
        end
    end
  end

  defp check_unremapped_simulation(prompt, waiting, answers, question, params) do
    other_waiting? = Enum.any?(waiting, fn {p, _} -> p != prompt.player_id end)
    hidden_waiting? = other_waiting? and not question.public?(:pending, params)

    auto_hidden_answer? =
      Enum.any?(answers, fn entry ->
        entry.auto? and not question.public?(entry.value, params)
      end)

    if hidden_waiting? or auto_hidden_answer? do
      {:error, :batched_private_choices}
    else
      {:ok, prompt}
    end
  end
end
