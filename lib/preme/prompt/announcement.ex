defmodule Preme.Prompt.Announcement do
  @moduledoc """
  CR 800.4a and 734.1. Rebuild the current announcement step on the live
  board, preserving the question ID and choices already made. A builder
  only supplies the question, never a second application of game events.
  """

  alias Preme.Engine
  alias Preme.LegalActions
  alias Preme.Prompt
  alias Preme.Prompt.PaymentResume
  alias Preme.SpecialActions
  alias Preme.Stack
  alias Preme.Stack.PaymentRecovery
  alias Preme.Stack.TargetAnnouncement

  def announcement?(%Prompt{continuation: {module, _, _}} = prompt)
      when module in [Stack, SpecialActions, Engine], do: Prompt.cancellable?(prompt)

  def announcement?(_), do: false

  def refresh(state, %Prompt{continuation: {mod, fun, ctx}} = prompt, before, events) do
    pid = prompt.player_id

    with true <- valid_choices?(state, prompt, ctx),
         {:awaiting_input, ^pid, rebuilt, _, _} <- rebuild(state, prompt, mod, fun, ctx),
         updated = %{rebuilt | id: prompt.id},
         live = %{state | pending_prompt: updated},
         true <- completable?(live, before) do
      {:awaiting_input, pid, updated, live, events}
    else
      _ -> cancel(state, prompt, events)
    end
  end

  defp rebuild(state, %Prompt{kind: :pay_mana} = prompt, Stack, _, _),
    do: PaymentResume.refresh(state, prompt, [])

  defp rebuild(state, prompt, mod, fun, ctx),
    do: mod.rebuild_announcement(state, prompt, fun, ctx)

  defp completable?(state, before) do
    PaymentRecovery.completable?(fn
      :now, stage -> reachable?(state, stage)
      :before, stage -> reachable?(before, stage)
    end)
  end

  defp reachable?(%{pending_prompt: %Prompt{player_id: pid} = prompt} = state, stage),
    do: LegalActions.can_reach?({:awaiting_input, pid, prompt, state, []}, pid, stage)

  defp reachable?(_, _), do: true

  defp valid_choices?(state, prompt, ctx) do
    action = Prompt.StackContext.action(ctx)
    stack_id = action[:spell_id] || action[:stack_oid]

    (is_nil(stack_id) or Map.has_key?(state.objects, stack_id)) and
      payment_source_available?(state, prompt, action) and
      Enum.all?(Map.get(action, :selected_cost_events, []), &live_event?(state, &1)) and
      TargetAnnouncement.valid_after_departure?(state, prompt, action)
  end

  # A pre-existing mana shortage cannot excuse a newly missing source on any
  # Stack announcement prompt (including :choose_x / :choose_hybrid / :pay_mana).
  defp payment_source_available?(
         state,
         %Prompt{player_id: pid, continuation: {Stack, _, _}},
         action
       ),
       do: Stack.payment_source_available?(state, pid, action)

  defp payment_source_available?(_, _, _), do: true

  defp live_event?(state, %{object_id: id}), do: Map.has_key?(state.objects, id)
  defp live_event?(_state, _event), do: true

  defp cancel(state, %Prompt{continuation: {mod, fun, ctx}} = prompt, events) do
    case apply(mod, fun, [state, prompt, :cancel, ctx]) do
      {:ok, restored, emitted} ->
        {:ok, restored, events ++ emitted}

      {:awaiting_input, pid, outer, restored, emitted} ->
        {:awaiting_input, pid, outer, restored, events ++ emitted}
    end
  end
end
