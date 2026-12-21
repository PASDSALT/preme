# Run explicitly. The shadowed binding case remains open after cycle 38.
defmodule Preme.OpenInteractionsTest do
  use ExUnit.Case, async: true
  alias Preme.{Effects.VM, Engine, IR.Validator}

  test "the next instruction sees the outer binding again" do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{}, b: %{}}
      })

    gain = {:change_life, :gain, :controller, {:var_int, :n}}
    effect = {:let_int, :n, 2, {:seq, [{:let_int, :n, 3, gain}, gain]}}
    assert :ok = Validator.validate_effect(effect)
    assert {:ok, out, _} = VM.run(s, effect, %{controller_id: :a})
    assert out.players.a.life - s.players.a.life == 5
  end
end
