defmodule Preme.Playtest.Session do
  @moduledoc """
  Immutable per-game driver session threaded across every policy and automatic
  attempt (`Preme.Playtest.Attempt.run/4`).

  ## Responsibilities

    * **Sequential numbering** — assigns 1-based `:attempt_index` values and
      advances `:step` only on completed transitions (`:ok` or
      `{:cancelled, _}`), leaving `:step` unchanged on errors and crashes.
    * **Two-phase attempt sink** — invokes the optional `:on_attempt` callback
      synchronously with `outcome: :started` before execution and again with
      the completed `t:Preme.Playtest.Attempt.t/0` (same `:attempt_index`)
      after execution. Callers persisting the stream should write both records
      in order so crashes remain attributable even if the process terminates.
    * **Error recovery linkage** — automatically sets `:recovery_of` to the
      previous `:attempt_index` when retrying right after an `{:error, _}`
      attempt.
    * **CR 734.1 rollback attribution** — tracks open announcement and
      mana-ability frames via `Preme.Prompt.StackContext` so
      `Preme.Events.ActionCancelled` events map to
      `{:cancelled, %{root_attempt: ..., rolled_back_attempts: [...]}}`,
      including only manual mana activations reported as reversed by the engine.
    * **Loop suppression** — remembers recently cancelled root actions in
      `:cancelled` so drivers skip immediately re-announcing a failed action in
      the same priority window.
  """
  alias Preme.{Events, GameState, Player}
  alias Preme.Playtest.Attempt
  alias Preme.Prompt.StackContext

  @typedoc """
  Driver session state threaded across `run/5` calls.

    * `:index` — latest assigned `attempt_index` (`0` before the first attempt).
    * `:step` — number of completed transitions so far.
    * `:frames` — internal stack of open announcement and mana-ability frames
      used for CR 734.1 cancellation attribution.
    * `:cancelled` — `MapSet` of recently cancelled root actions suppressed
      until priority advances cleanly.
    * `:sink` — optional synchronous observer `(Attempt.t() -> term())` set via
      `new/1` option `:on_attempt`.
    * `:last` — most recent completed `t:Preme.Playtest.Attempt.t/0`, or `nil`.
  """
  @type t :: %__MODULE__{
          index: non_neg_integer(),
          step: non_neg_integer(),
          frames: [map()],
          cancelled: MapSet.t(),
          sink: (Attempt.t() -> term()) | nil,
          last: Attempt.t() | nil
        }

  defstruct index: 0, step: 0, frames: [], cancelled: MapSet.new(), sink: nil, last: nil

  @doc """
  Creates a fresh playtest session.

  ## Options

    * `:on_attempt` — optional 1-arity callback invoked synchronously before
      each attempt (`outcome: :started`) and immediately after completion.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []), do: %__MODULE__{sink: opts[:on_attempt]}

  @doc """
  Executes `action` for `pid` on `state` through `Preme.Playtest.Attempt.run/4`,
  emitting `:started` and completed attempt records to `session.sink` and
  updating frame tracking and cancellation state.

  Returns `{raw_result, attempt_record, updated_session}`.

  ## Options

    * `:source` — origin tag stored on the attempt record (defaults to
      `:policy`).
    * `:decision_ref` — optional caller-defined correlation token.
    * `:recovery_of` — overrides automatic linkage to a prior failed attempt.
    * `:confirmed_legal?` — records whether `Preme.Playtest.Attempt.confirmed?/3`
      verified the action as legal.
    * `:manland_exclude_oid` — recorded on the attempt and forwarded to
      `Preme.Playtest.Attempt.run/4`.
    * `:prompt_id` / `:prompt_kind` — optional caller guard assertions; when
      non-nil, recorded separately under `:expected_prompt_id` /
      `:expected_prompt_kind` (distinct from observed `:prompt_id` /
      `:prompt_kind`) and restored by `Preme.Playtest.Attempt.replay_opts/2`.
    * Non-replayable `:source_filter` functions are rejected before recording
      (`ArgumentError`); use `:manland_exclude_oid` on recorded paths.
    * Remaining options are forwarded to `Preme.Playtest.Attempt.run/4`.
  """
  @spec run(t(), GameState.t(), Player.id(), term(), keyword()) ::
          {term(), Attempt.t(), t()}
  def run(session, state, pid, action, opts \\ []) do
    if is_list(opts) and not is_nil(Keyword.get(opts, :source_filter)) do
      raise ArgumentError,
            "Preme.Playtest.Session.run/5 does not accept non-replayable :source_filter; use :manland_exclude_oid"
    end

    prompt = state.pending_prompt
    prev = session.last
    recovery = if match?(%{outcome: {:error, _}}, prev), do: prev.attempt_index

    start =
      %{
        attempt_index: session.index + 1,
        step_before: session.step,
        step_after: session.step,
        player_id: pid,
        action: action,
        manland_exclude_oid: opts[:manland_exclude_oid],
        prompt_id: prompt && prompt.id,
        prompt_kind: prompt && prompt.kind,
        decision_ref: opts[:decision_ref],
        source: Keyword.get(opts, :source, :policy),
        recovery_of: Keyword.get(opts, :recovery_of, recovery),
        confirmed_legal?: opts[:confirmed_legal?],
        outcome: :started
      }
      |> maybe_put(:expected_prompt_id, opts[:prompt_id])
      |> maybe_put(:expected_prompt_kind, opts[:prompt_kind])

    emit(session, start)
    result = Attempt.run(state, pid, action, opts)
    serial = StackContext.next_activation_id(prompt)
    {record, frames, cancelled_actions} = complete(session.frames, start, result, serial)
    emit(session, record)

    {result, record,
     %{
       session
       | last: record,
         cancelled: cancelled(session, record, result, cancelled_actions),
         index: record.attempt_index,
         step: record.step_after,
         frames: frames
     }}
  end

  defp cancelled(_, %{outcome: {:cancelled, _}}, {:ok, %{pending_prompt: nil}, _}, []),
    do: MapSet.new()

  defp cancelled(session, %{outcome: {:cancelled, _}}, _, actions) when actions != [],
    do: Enum.reduce(actions, session.cancelled, &MapSet.put(&2, &1))

  defp cancelled(_, _, {:ok, %{pending_prompt: nil}, _}, _), do: MapSet.new()
  defp cancelled(session, _, _, _), do: session.cancelled

  defp emit(%{sink: nil}, _), do: :ok
  defp emit(%{sink: sink}, record), do: sink.(record)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp complete(frames, r, {:ok, next, events}, serial) do
    r = %{r | step_after: r.step_before + 1, outcome: :ok}
    prompt = next.pending_prompt
    open = StackContext.announcement_open?(prompt)
    cancels = Enum.filter(events, &match?(%Events.ActionCancelled{}, &1))

    {r, frames, cancelled_actions} =
      case cancels do
        [] -> {r, track(frames, r, prompt, serial), []}
        [_ | _] -> apply_cancellations(frames, r, cancels)
      end

    {r, if(open, do: frames, else: []), cancelled_actions}
  end

  defp complete(frames, r, result, _),
    do: {%{r | outcome: Attempt.outcome(result)}, frames, []}

  # Keep completed mana sub-actions separate in parent.children until the
  # enclosing payment commits; only reversals reported by the engine belong to
  # its undo set. Concessions (CR 104.3a) bypass open announcement frames.
  defp track(frames, %{action: :concede}, _, _), do: frames

  defp track(frames, r, prompt, serial) do
    mana =
      case r.action do
        {:activate_mana_ability, oid, aid} -> {oid, aid}
        _ -> nil
      end

    after_action_id = StackContext.action_id(prompt)

    frame_action_id =
      case mana do
        {oid, aid} -> {:mana_ability, oid, aid}
        nil -> after_action_id
      end

    frames =
      cond do
        frames == [] or mana != nil ->
          [new_frame(r, frame_action_id, mana && serial) | frames]

        opens_nested_announcement?(frames, after_action_id) ->
          [new_frame(r, after_action_id, nil) | frames]

        true ->
          attach_to_top_frame(frames, r, after_action_id)
      end

    close_completed_frames(frames, prompt, after_action_id)
  end

  defp new_frame(r, action_id, mana) do
    %{
      root: r.attempt_index,
      action: r.action,
      action_id: action_id,
      return_to: r.prompt_id,
      mana: mana,
      ids: [r.attempt_index],
      children: %{}
    }
  end

  # Assumes an announcement keeps a stable `action_id` across its own steps
  # (for example, `:choose_play_permission` is land-play-only and never
  # transitions into `{:spell, id}`).
  defp opens_nested_announcement?([top | _] = frames, after_action_id) do
    not is_nil(after_action_id) and after_action_id != :none and not is_nil(top.action_id) and
      not Enum.any?(frames, &(&1.action_id == after_action_id))
  end

  defp attach_to_top_frame([top | rest], r, after_action_id) do
    top =
      if is_nil(top.action_id) and not is_nil(after_action_id) and after_action_id != :none,
        do: %{top | action_id: after_action_id},
        else: top

    [%{top | ids: [r.attempt_index | top.ids]} | rest]
  end

  defp close_completed_frames(frames, nil, _after_action_id), do: frames

  defp close_completed_frames([f, outer | tail] = frames, prompt, after_action_id) do
    returned_to_prompt? = f.return_to == prompt.id

    returned_to_ancestor? =
      not is_nil(after_action_id) and after_action_id != :none and f.action_id != after_action_id and
        Enum.any?([outer | tail], &(&1.action_id == after_action_id))

    if returned_to_prompt? or returned_to_ancestor? do
      close_completed_frames([fold_into_parent(f, outer) | tail], prompt, after_action_id)
    else
      frames
    end
  end

  defp close_completed_frames(frames, _prompt, _after_action_id), do: frames

  # A committed non-mana announcement (such as a spell cast inside a mana
  # ability's resolution) and its mana children were consumed into the parent's
  # atomic undo diff rather than propagated separately in
  # `mana_abilities_activated`.
  defp fold_into_parent(%{mana: nil} = f, outer),
    do: %{outer | ids: all_frame_ids(f) ++ outer.ids}

  defp fold_into_parent(f, outer) do
    completed = Map.put(f.children, f.mana, f.ids)
    %{outer | children: Map.merge(outer.children, completed)}
  end

  defp all_frame_ids(f), do: f.ids ++ List.flatten(Map.values(f.children))

  defp apply_cancellations(frames, r, cancels) do
    {record, remaining_frames, actions} =
      Enum.reduce(cancels, {r, frames, []}, fn event, {acc_r, acc_frames, acc_actions} ->
        {next_r, next_frames, cancelled_action} =
          case acc_frames do
            [top | rest]
            when not is_nil(event.action) and top.action_id != event.action and rest != [] ->
              case fold_to_matching_frame(acc_frames, event.action, acc_r.attempt_index) do
                {:ok, f, remaining} -> unwind_frame(f, remaining, acc_r, event)
                :none -> cancel_top(acc_frames, acc_r, event)
              end

            _ ->
              cancel_top(acc_frames, acc_r, event)
          end

        next_actions =
          if is_nil(cancelled_action), do: acc_actions, else: [cancelled_action | acc_actions]

        {next_r, next_frames, next_actions}
      end)

    {record, remaining_frames, Enum.reverse(actions)}
  end

  defp cancel_top(frames, r, event) do
    {f, rest} =
      case frames do
        [] ->
          {%{
             root: if(r.prompt_id == nil, do: r.attempt_index),
             action: r.action,
             ids: [],
             children: %{}
           }, []}

        [f | rest] ->
          {f, rest}
      end

    unwind_frame(f, rest, r, event)
  end

  defp unwind_frame(f, rest, r, event) do
    # Automatic payments belong to the enclosing attempt; only manual mana
    # activations have independent child attempt IDs to roll back or keep.
    keys = Enum.map(event.reversed_mana_abilities, & &1.activation_id)
    {undone, kept} = Map.split(f.children, keys)
    ids = f.ids ++ List.flatten(Map.values(undone))

    rest =
      case rest do
        [parent | tail] -> [%{parent | children: Map.merge(parent.children, kept)} | tail]
        [] -> []
      end

    ids = if f.root == r.attempt_index, do: [r.attempt_index], else: Enum.sort(Enum.uniq(ids))

    outcome =
      case r.outcome do
        {:cancelled, %{rolled_back_attempts: prior_ids}} ->
          {:cancelled,
           %{root_attempt: f.root, rolled_back_attempts: Enum.sort(Enum.uniq(prior_ids ++ ids))}}

        _ ->
          {:cancelled, %{root_attempt: f.root, rolled_back_attempts: ids}}
      end

    {%{r | outcome: outcome}, rest, f.action}
  end

  defp fold_to_matching_frame([top | rest], action_id, attempt_index) do
    top = %{top | ids: [attempt_index | top.ids]}
    do_fold_to_matching_frame(top, rest, action_id)
  end

  defp do_fold_to_matching_frame(current, [%{action_id: action_id} = target | rest], action_id) do
    {:ok, fold_into_parent(current, target), rest}
  end

  defp do_fold_to_matching_frame(current, [parent | rest], action_id) do
    do_fold_to_matching_frame(fold_into_parent(current, parent), rest, action_id)
  end

  defp do_fold_to_matching_frame(_current, [], _action_id), do: :none
end
