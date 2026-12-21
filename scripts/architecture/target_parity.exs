# Run in a fresh process. Save the old questions, then answer those exact
# checkpoints with the compiled checkout, keeping all callback names intact.
Code.require_file("../../test/support/target_announcement_helper.exs", __DIR__)

Code.require_file("checkpoint_replay.exs", __DIR__)

defmodule TargetReplay do
  alias Preme.Engine
  alias Preme.Test.TargetAnnouncement

  def checkpoints do
    for kind <- [:spell, :activated], state <- walk(TargetAnnouncement.start(kind)) do
      :erlang.term_to_binary(state, [:deterministic])
    end
  end

  defp walk(%{pending_prompt: p} = state) do
    next =
      for answer <- answers(p) do
        {:awaiting_input, :a, _, child, []} =
          Engine.handle_action(state, :a, {:respond, p.id, answer})

        walk(child)
      end

    [state | Enum.concat(next)]
  end

  @refs [player: :a, player: :b, player: :c]
  defp answers(%{kind: :choose_targets, options: %{slot_index: 1}}), do: Enum.map(@refs, &[&1])

  defp answers(%{kind: :choose_targets}) do
    for a <- @refs, b <- @refs, do: if(a == b, do: [a], else: [a, b])
  end

  defp answers(%{kind: :divide_among_targets, options: %{targets: [a]}}), do: [%{a => 3}]

  defp answers(%{kind: :divide_among_targets, options: %{targets: [a, b]}}),
    do: [%{a => 1, b => 2}, %{a => 2, b => 1}]

  defp answers(%{kind: :pay_mana}), do: []

  def actions(%{pending_prompt: prompt}) do
    actions =
      for answer <- [:cancel, :invalid | answers(prompt)], do: {:a, {:respond, prompt.id, answer}}

    actions ++ [a: :concede, b: :concede, c: :concede]
  end
end

CheckpointReplay.compare(
  "fbfe2ce8690f3060aac028c0c3e544b6a34b7bdd",
  [
    {Preme.Targeting, "targeting"},
    {Preme.Stack, "stack"},
    {Preme.Prompt.Announcement, "prompt/announcement"}
  ],
  TargetReplay
)
