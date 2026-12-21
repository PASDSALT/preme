defmodule Preme.Test.Branch do
  @moduledoc """
  Fork an immutable game by reusing the same branch in two pipelines.
  Every action goes through the engine and the transition invariants.
  Trace entries are newest first and retain private state for local tests.
  """
  import ExUnit.Assertions
  alias Preme.{GameState, Projection}
  alias Preme.Test.Vintage

  defstruct [:state, steps: []]

  def start(%GameState{} = state), do: %__MODULE__{state: state}

  def act(%__MODULE__{state: before, steps: steps}, player, action) do
    index = length(steps) + 1

    {state, events} =
      case Vintage.checked_action(before, player, action, index) do
        {:ok, state, events} ->
          {state, events}

        {:awaiting_input, pid, prompt, state, events} ->
          assert state.pending_prompt == prompt
          assert prompt.player_id == pid
          {state, events}

        {:error, reason} ->
          flunk("Step #{index} rejected #{inspect({player, action})} with #{inspect(reason)}")
      end

    step = %{before: before, player: player, action: action, events: events, after: state}
    %__MODULE__{state: state, steps: [step | steps]}
  end

  def reply(branch, answer) do
    assert %{id: id, player_id: pid} = branch.state.pending_prompt
    act(branch, pid, {:respond, id, answer})
  end

  def visible_events(%{before: before, after: state, events: events}, viewer),
    do: Projection.filter_events(events, before, state, viewer)

  @doc "Compare explicit observations when two legal paths intentionally differ."
  def assert_same(left, right, observe) do
    actual = observe.(left.state)
    expected = observe.(right.state)
    assert actual == expected
  end

  @doc "Replay the exact actions from a saved checkpoint, including prompt IDs."
  def assert_replay(checkpoint, branch) do
    count = length(branch.steps) - length(checkpoint.steps)
    assert count > 0
    {suffix, prefix} = Enum.split(branch.steps, count)
    assert prefix == checkpoint.steps
    assert List.last(suffix).before == checkpoint.state
    assert hd(suffix).after == branch.state

    assert {:ok, loaded} = GameState.from_binary(GameState.to_binary(checkpoint.state))

    Enum.reduce(Enum.reverse(suffix), start(loaded), fn step, replay ->
      next = act(replay, step.player, step.action)
      [actual | _] = next.steps
      assert actual.events == step.events
      assert actual.after == step.after
      next
    end)
  end
end
