# Diagnostic for the cycle 48 audit. Report behavior without blessing either order.
Code.require_file("../../test/support/prevention_helper.exs", __DIR__)

for text? <- [false, :equal, true], order <- [[1, 2], [2, 1]] do
  result =
    case PreventionProbe.apply_batch(text?, order) do
      {:awaiting_input, _, prompt, _, _} -> prompt.kind
      {:ok, after_damage, _} -> Enum.map(after_damage.pending_triggers, & &1.effect)
    end

  IO.inspect(text?: text?, order: order, result: result)
end
