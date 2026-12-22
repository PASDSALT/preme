defmodule Preme.EventPipeline.Batch do
  @moduledoc """
  Serializable state of an in-flight simultaneous event batch while derived
  sub-events (damage counters, lifelink life gain) pause for CR 616.1 choices.

  Captures `before_state`, pre-batch `pre_lki`, already-executed `emitted`
  events, and ordered `pending_sub_batches` so Stage 3 finalization runs once
  after every derived sub-batch completes.
  """

  @type t :: %__MODULE__{
          before_state: term(),
          pre_lki: map(),
          emitted: list(),
          pending_sub_batches: [list()]
        }

  @enforce_keys [:before_state, :pre_lki, :emitted]
  defstruct [:before_state, :pre_lki, :emitted, pending_sub_batches: []]

  @spec new(term(), map(), list(), [list()]) :: t()
  def new(before_state, pre_lki, emitted, sub_batches)
      when is_map(pre_lki) and is_list(emitted) and is_list(sub_batches) do
    %__MODULE__{
      before_state: before_state,
      pre_lki: pre_lki,
      emitted: emitted,
      pending_sub_batches: Enum.reject(sub_batches, &(&1 == []))
    }
  end

  @spec pop_next(t()) :: {:next, list(), t()} | :done
  def pop_next(%__MODULE__{pending_sub_batches: []}), do: :done

  def pop_next(%__MODULE__{pending_sub_batches: [next | rest]} = batch) do
    {:next, next, %{batch | pending_sub_batches: rest}}
  end

  @spec append_emitted(t(), list()) :: t()
  def append_emitted(%__MODULE__{emitted: emitted} = batch, more) when is_list(more) do
    %{batch | emitted: emitted ++ more}
  end
end
