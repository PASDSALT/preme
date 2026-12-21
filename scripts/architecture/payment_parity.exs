Code.require_file("../../test/support/payment_helper.exs", __DIR__)
Code.require_file("checkpoint_replay.exs", __DIR__)

defmodule PaymentReplay do
  alias Preme.{Engine, Test.Payment}

  def checkpoints do
    activations =
      for tap <- [true, false],
          owner <- [:source, :mana, :neither],
          cost <- [1, 2],
          do: Payment.start(tap, owner, cost)

    for {outer, inner} <- activations ++ [Payment.from_hand(:spell), Payment.from_hand(:foretell)],
        state <- [outer, inner, choose(inner, :C), choose(inner, :U)],
        question <- [state, depart(state)],
        question != nil do
      :erlang.term_to_binary(question, [:deterministic])
    end
  end

  defp choose(state, color) do
    {:awaiting_input, :a, _, updated, _} =
      Engine.handle_action(state, :a, {:respond, state.pending_prompt.id, color})

    updated
  end

  defp depart(state) do
    case Engine.handle_action(state, :b, :concede) do
      {:ok, _, _} -> nil
      {:awaiting_input, :a, _, updated, _} -> updated
    end
  end

  def actions(%{pending_prompt: prompt} = state) do
    answers =
      case prompt.kind do
        :choose_mana -> [:C, :U]
        :pay_mana -> [%{pay: %{C: 1}}, %{pay: %{U: 1}}]
      end

    responses =
      for answer <- [:cancel, {:cancel, keep: :all} | answers],
          do: {:a, {:respond, prompt.id, answer}}

    responses ++ for pid <- state.turn_order, not state.players[pid].lost?, do: {pid, :concede}
  end
end

CheckpointReplay.compare(
  "dd865a16b5256fecd3d1c09882e509eca4fa746f",
  [
    {Preme.PaymentConstraints, "payment_constraints"},
    {Preme.Stack.ActivationCost, "stack/activation_cost"},
    {Preme.Stack.ManaRollback, "stack/mana_rollback"},
    {Preme.Prompt.Announcement, "prompt/announcement"},
    {Preme.SpecialActions, "special_actions"},
    {Preme.Stack, "stack"}
  ],
  PaymentReplay
)
