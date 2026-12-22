defmodule Preme.Playtest.Session do
  @moduledoc """
  Private, immutable driver state. Thread through every policy and automatic
  attempt. The synchronous sink receives :started before execution and a
  second record with the same index after execution. Persist both in order.
  """
  alias Preme.{Events, GameState, Player, Prompt}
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
    result = Attempt.run(state, pid, action, opts)
    {record, frames, cancelled_action} = complete(session.frames, start, prompt, result)
    emit(session, record)

    {result, record,
     %{
       session
       | last: record,
         cancelled: cancelled(session, record, result, cancelled_action),
         index: record.attempt_index,
         step: record.step_after,
         frames: frames
     }}
  end

  defp cancelled(_, %{outcome: {:cancelled, _}}, {:ok, %{pending_prompt: nil}, _}, nil),
    do: MapSet.new()

  defp cancelled(session, %{outcome: {:cancelled, _}}, _, action) when not is_nil(action),
    do: MapSet.put(session.cancelled, action)

  defp cancelled(_, _, {:ok, %{pending_prompt: nil}, _}, _), do: MapSet.new()
  defp cancelled(session, _, _, _), do: session.cancelled

  defp emit(%{sink: nil}, _), do: :ok
  defp emit(%{sink: sink}, record), do: sink.(record)

  defp complete(frames, r, before_prompt, {:ok, next, events}) do
    r = %{r | step_after: r.step_before + 1, outcome: :ok}
    prompt = next.pending_prompt
    open = prompt && Prompt.cancellable?(prompt)

    {r, frames, cancelled_action} =
      case Enum.find(events, &match?(%Events.ActionCancelled{}, &1)) do
        nil -> {r, track(frames, r, prompt), nil}
        event -> cancel(frames, r, before_prompt, event)
      end

    {r, if(open, do: frames, else: []), cancelled_action}
  end

  defp complete(frames, r, _before_prompt, result),
    do: {%{r | outcome: Attempt.outcome(result)}, frames, nil}

  # Keep completed mana sub-actions separate until the enclosing payment
  # is committed. Only the reversals reported by the engine belong to its undo.
  defp track(frames, %{action: :concede}, _), do: frames

  defp track(frames, r, prompt) do
    mana =
      case r.action do
        {:activate_mana_ability, oid, aid} -> {oid, aid}
        _ -> nil
      end

    action_id = StackContext.action_id(prompt)

    frames =
      if frames == [] or mana != nil do
        [
          %{
            root: r.attempt_index,
            action: r.action,
            action_id: action_id,
            return_to: r.prompt_id,
            mana: mana,
            ids: [],
            children: []
          }
          | frames
        ]
      else
        case frames do
          [top | rest] when is_nil(top.action_id) and not is_nil(action_id) ->
            [%{top | action_id: action_id} | rest]

          _ ->
            frames
        end
      end

    [f | rest] = frames
    f = %{f | ids: [r.attempt_index | f.ids]}

    case rest do
      [outer | tail] when prompt != nil and f.return_to == prompt.id ->
        [%{outer | children: [f | outer.children]} | tail]

      _ ->
        [f | rest]
    end
  end

  defp cancel(frames, r, before_prompt, event) do
    active_action_id = StackContext.action_id(before_prompt)

    enclosing_cancel? =
      not is_nil(active_action_id) and not is_nil(event.action) and
        event.action != active_action_id

    if enclosing_cancel? do
      # The active nested announcement committed; an enclosing announcement cancelled on resume.
      case pop_matching_frame(frames, event.action) do
        {f, rest} ->
          reversed = Enum.map(event.reversed_mana_abilities, &{&1.object_id, &1.ability_id})
          {ids, _, kept} = undo(f.children, reversed, f.ids, [])

          rest =
            case rest do
              [parent | tail] -> [%{parent | children: kept ++ parent.children} | tail]
              [] -> []
            end

          {%{
             r
             | outcome:
                 {:cancelled, %{root_attempt: f.root, rolled_back_attempts: Enum.sort(ids)}}
           }, rest, f.action}

        :none ->
          {r, [], nil}
      end
    else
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

      reversed = Enum.map(event.reversed_mana_abilities, &{&1.object_id, &1.ability_id})
      {ids, _, kept} = undo(f.children, reversed, f.ids, [])

      rest =
        case rest do
          [parent | tail] -> [%{parent | children: kept ++ parent.children} | tail]
          [] -> []
        end

      ids = if f.root == r.attempt_index, do: [r.attempt_index], else: Enum.sort(ids)

      {%{r | outcome: {:cancelled, %{root_attempt: f.root, rolled_back_attempts: ids}}}, rest,
       f.action}
    end
  end

  defp pop_matching_frame([], _action_id), do: :none

  defp pop_matching_frame([%{action_id: action_id} = f | rest], action_id), do: {f, rest}

  defp pop_matching_frame([_inner | rest], action_id), do: pop_matching_frame(rest, action_id)

  defp undo([], rev, ids, kept), do: {ids, rev, Enum.reverse(kept)}

  defp undo([f | rest], rev, ids, kept) do
    if f.mana in rev do
      undo(f.children ++ rest, List.delete(rev, f.mana), f.ids ++ ids, kept)
    else
      undo(rest, rev, ids, [f | kept])
    end
  end
end
