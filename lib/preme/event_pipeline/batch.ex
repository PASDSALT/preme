defmodule Preme.EventPipeline.Batch do
  @moduledoc """
  Serializable continuation state for an in-flight simultaneous event batch
  managed by `Preme.EventPipeline` while derived sub-batches (deferred draws,
  damage-result counters, and aggregated lifelink life gain) pause for CR 616.1
  replacement or entry choices.

  Captures `before_state`, pre-batch LKI/execution context (`pre_lki`),
  already-emitted events (`emitted`), ordered `pending_sub_batches`, and the
  shared `batch_id` so Stage 3 control reconciliation, combat reconciliation, and
  trigger collection run once after every derived sub-batch completes.
  """

  @typedoc """
  A queued derived sub-batch: a list of derived events to plan through Stage 1
  replacements, a deferred `{:draw, draw_event}` entry, or a
  `{:draw_move, draw_event, move_event}` tuple.
  """
  @type sub_batch :: list() | {:draw, term()} | {:draw_move, term(), term()}

  @typedoc "In-flight simultaneous batch state stored inside paused replacement prompts."
  @type t :: %__MODULE__{
          before_state: term(),
          pre_lki: map(),
          emitted: list(),
          pending_sub_batches: [sub_batch()],
          batch_id: pos_integer() | nil
        }

  @enforce_keys [:before_state, :pre_lki, :emitted]
  defstruct [:before_state, :pre_lki, :emitted, pending_sub_batches: [], batch_id: nil]

  @doc """
  Creates a new in-flight batch state from `before_state`, `pre_lki`, primary
  `emitted` events, ordered `sub_batches`, and an optional shared `batch_id`.

  Empty sub-batch lists (`[]`) are dropped up front.
  """
  @spec new(term(), map(), list(), [sub_batch()], pos_integer() | nil) :: t()
  def new(before_state, pre_lki, emitted, sub_batches, batch_id \\ nil)
      when is_map(pre_lki) and is_list(emitted) and is_list(sub_batches) do
    %__MODULE__{
      before_state: before_state,
      pre_lki: pre_lki,
      emitted: emitted,
      pending_sub_batches: Enum.reject(sub_batches, &(&1 == [])),
      batch_id: batch_id
    }
  end

  @doc """
  Pops the next pending sub-batch in order, returning
  `{:next, sub_batch, remaining_batch}` or `:done` when all sub-batches have
  completed.
  """
  @spec pop_next(t()) :: {:next, sub_batch(), t()} | :done
  def pop_next(%__MODULE__{pending_sub_batches: []}), do: :done

  def pop_next(%__MODULE__{pending_sub_batches: [next | rest]} = batch) do
    {:next, next, %{batch | pending_sub_batches: rest}}
  end

  @doc """
  Appends events produced by a completed sub-batch onto `batch.emitted` in
  execution order.
  """
  @spec append_emitted(t(), list()) :: t()
  def append_emitted(%__MODULE__{emitted: emitted} = batch, more) when is_list(more) do
    %{batch | emitted: emitted ++ more}
  end
end
