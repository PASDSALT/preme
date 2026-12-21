# Run in a fresh process. Save the old questions, then answer those exact
# checkpoints with the compiled checkout, keeping all callback names intact.
Code.require_file("../../test/support/target_announcement_helper.exs", __DIR__)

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

  def responses(saved) do
    for {bin, index} <- Enum.with_index(saved), into: %{} do
      state = :erlang.binary_to_term(bin, [:safe])
      prompt = state.pending_prompt

      actions =
        for answer <- [:cancel, :invalid | answers(prompt)],
            do: {:a, {:respond, prompt.id, answer}}

      replies =
        for {pid, action} <- actions ++ [a: :concede, b: :concede, c: :concede] do
          result = Engine.handle_action(state, pid, action)
          :crypto.hash(:sha256, :erlang.term_to_binary(result, [:deterministic]))
        end

      {{index, prompt.kind}, replies}
    end
  end
end

revision = "fbfe2ce8690f3060aac028c0c3e544b6a34b7bdd"
Code.put_compiler_option(:ignore_module_conflict, true)

compiled =
  for {mod, path} <- [
        {Preme.Targeting, "targeting"},
        {Preme.Stack, "stack"},
        {Preme.Prompt.Announcement, "prompt/announcement"}
      ] do
    {^mod, _, _} = current = :code.get_object_code(mod)
    {source, 0} = System.cmd("git", ["show", revision <> ":lib/preme/" <> path <> ".ex"])
    [{^mod, _}] = Code.compile_string(source)
    current
  end

saved = TargetReplay.checkpoints()
expected = TargetReplay.responses(saved)

for {mod, beam, path} <- compiled do
  {:module, ^mod} = :code.load_binary(mod, path, beam)
end

unless TargetReplay.checkpoints() == saved, do: raise("Announcement checkpoints changed")

for {key, replies} <- TargetReplay.responses(saved), replies != Map.fetch!(expected, key) do
  raise "Response mismatch at #{inspect(key)}"
end

count = Enum.sum(Enum.map(Map.values(expected), &length/1))
IO.puts("Matched #{length(saved)} saved announcements and #{count} responses")
