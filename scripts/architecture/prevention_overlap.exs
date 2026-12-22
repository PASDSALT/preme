# Check the public answer format without inspecting the saved replacement plan.
Code.require_file("../../test/support/prevention_helper.exs", __DIR__)

for text <- [false, :equal, true], order <- [[1, 2], [2, 1]] do
  {:awaiting_input, :alice, _, state, _} = PreventionProbe.apply_batch(text, order)
  nil = Preme.Projection.describe_prompt(state, :bob)

  %{
    id: id,
    choice_spec:
      {:custom,
       %{kind: :choose_prevention_split, options: %{total_to_prevent: 3, entries: [a, b]}}}
  } = Preme.Projection.describe_prompt(state, :alice)

  false = Map.has_key?(a, :item_idx) or Map.has_key?(b, :item_idx)

  for {x, y} <- [{1, 2}, {2, 1}] do
    {:ok, after_damage, _} =
      Preme.Engine.handle_action(state, :alice, {:respond, id, %{a.index => x, b.index => y}})

    [%{effect: {:change_life, :gain, :controller, gain}}] = after_damage.pending_triggers
    ^gain = Enum.at(order, x - 1)
  end
end

IO.puts("12 projected replies accepted")
