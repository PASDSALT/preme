defmodule Preme.Playtest.Session do
  @moduledoc """
  Private, immutable driver state. Thread through every policy and automatic
  attempt. The synchronous sink receives :started before execution and a
  second record with the same index after execution. Persist both in order.
  """
  alias Preme.{Events, GameState, Player}
  alias Preme.Playtest.Attempt
  alias Preme.Prompt.StackContext

  @type t :: %__MODULE__{
          index: non_neg_integer(),
          step: non_neg_integer(),
          frames: [map()],
          cancelled: MapSet.t(),
          sink: (Attempt.t() -> term()) | nil,
          last: Attempt.t() | nil
        }

  defstruct index: 0, step: 0, frames: [], cancelled: MapSet.new(), sink: nil, last: nil

  @spec new(keyword()) :: t()
  def new(opts \\ []), do: %__MODULE__{sink: opts[:on_attempt]}

  @spec run(t(), GameState.t(), Player.id(), term(), keyword()) ::
          {term(), Attempt.t(), t()}
  def run(session, state, pid, action, opts \\ []) do
    prompt = state.pending_prompt
    prev = session.last
    recovery = if match?(%{outcome: {:error, _}}, prev), do: prev.attempt_index

    start = %{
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

    emit(session, start)
    {result, activations} = Attempt.run_with_activations(state, pid, action, opts)
    frames = track_payment_sources(session.frames, activations)
    {record, frames, cancelled_actions} = complete(frames, start, result)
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

  # Each automatic activation occupies a position in ManaRollback, but
  # has no attempt of its own. The payment attempt stays with its parent.
  defp track_payment_sources([], _), do: []
  defp track_payment_sources(frames, []), do: frames

  defp track_payment_sources([top | rest], activations) do
    children =
      Enum.reduce(activations, top.children, fn {oid, aid, _}, acc ->
        [%{mana: {oid, aid}, ids: [], children: []} | acc]
      end)

    [%{top | children: children} | rest]
  end

  defp complete(frames, r, {:ok, next, events}) do
    r = %{r | step_after: r.step_before + 1, outcome: :ok}
    prompt = next.pending_prompt
    open = StackContext.announcement_open?(prompt)
    cancels = Enum.filter(events, &match?(%Events.ActionCancelled{}, &1))

    {r, frames, cancelled_actions} =
      case cancels do
        [] -> {r, track(frames, r, prompt), []}
        [_ | _] -> apply_cancellations(frames, r, cancels)
      end

    {r, if(open, do: frames, else: []), cancelled_actions}
  end

  defp complete(frames, r, result),
    do: {%{r | outcome: Attempt.outcome(result)}, frames, []}

  # Keep completed mana sub-actions separate until the enclosing payment
  # is committed. Only the reversals reported by the engine belong to its undo.
  defp track(frames, %{action: :concede}, _), do: frames

  defp track(frames, r, prompt) do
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
          [new_frame(r, frame_action_id, mana) | frames]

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
      children: []
    }
  end

  # Assumes an announcement keeps a stable `action_id` across its own steps
  # (e.g., `:choose_play_permission` is land-play-only and never transitions to `{:spell, id}`).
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

  # A committed non-mana announcement (e.g., a spell cast inside a mana ability's
  # resolution) and its mana children were consumed into the parent's atomic undo
  # diff rather than propagated separately in `mana_abilities_activated`.
  defp fold_into_parent(%{mana: nil} = f, outer),
    do: %{outer | ids: all_frame_ids(f) ++ outer.ids}

  defp fold_into_parent(f, outer),
    do: %{outer | children: [f | outer.children]}

  defp all_frame_ids(%{ids: ids, children: children}) do
    Enum.reduce(children, ids, fn child, acc -> all_frame_ids(child) ++ acc end)
  end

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
             children: []
           }, []}

        [f | rest] ->
          {f, rest}
      end

    unwind_frame(f, rest, r, event)
  end

  defp unwind_frame(f, rest, r, event) do
    reversed =
      Enum.group_by(
        Enum.reverse(event.reversed_mana_abilities),
        &{&1.object_id, &1.ability_id},
        &Map.get(&1, :skip_newer, 0)
      )

    {ids, _, kept} = undo(f.children, reversed, f.ids, [])

    rest =
      case rest do
        [parent | tail] -> [%{parent | children: kept ++ parent.children} | tail]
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

  defp undo([], rev, ids, kept), do: {ids, rev, Enum.reverse(kept)}

  defp undo([f | rest], rev, ids, kept) do
    # Consume one countdown per reversal, visiting completed activations
    # newest first, even inside a retained payment.
    {reversed?, rev} =
      case Map.get(rev, f.mana, []) do
        [] -> {false, rev}
        [0 | tail] -> {true, Map.put(rev, f.mana, tail)}
        [n | tail] -> {false, Map.put(rev, f.mana, [n - 1 | tail])}
      end

    if reversed? do
      undo(f.children ++ rest, rev, f.ids ++ ids, kept)
    else
      {ids2, rev2, kept_children} = undo(f.children, rev, ids, [])
      undo(rest, rev2, ids2, [%{f | children: kept_children} | kept])
    end
  end
end
