defmodule Preme.BatchUndoTest do
  use ExUnit.Case, async: true
  alias Preme.Effects.ExecutionContext
  alias Preme.Events.ShuffleLibrary

  test "batch capture cannot bypass the undo check" do
    events = [%ShuffleLibrary{player_id: :alice}]

    for {prior, batch} <- [{events, []}, {[], events}] do
      assert {%{effect_non_reversible?: true}, %{}} =
               ExecutionContext.after_batch(%{}, %{}, prior, batch)
    end

    refute function_exported?(ExecutionContext, :record_batch_events, 2)
  end
end
