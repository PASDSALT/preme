defmodule Preme.Prompt.Announcement do
  @moduledoc """
  Rebuilds or cancels an in-progress action announcement after another player leaves
  the game (CR 800.4a, CR 734.1).

  Called by `Preme.Engine` and `Preme.Prompt.PaymentResume` when a surviving announcement
  prompt resumes on a post-departure board.

  ## Invariants

    * Rebuilding preserves `prompt.id` and choices already locked in during prior steps.
    * Builder callbacks (`mod.rebuild_announcement/4`, or `Preme.Prompt.PaymentResume.refresh/3`
      for stack `:pay_mana`) supply only the updated `%Preme.Prompt{}`; any state or events
      emitted by the builder are discarded so game events are never applied twice.
    * If any prior choice, stack object, payment source, or target became invalid — or if
      `Preme.Stack.PaymentRecovery.completable?/1` rejects the rebuilt prompt relative to
      the pre-departure board — the announcement is rolled back via `:cancel`.
  """

  alias Preme.Engine
  alias Preme.LegalActions
  alias Preme.Prompt
  alias Preme.Prompt.PaymentResume
  alias Preme.SpecialActions
  alias Preme.Stack
  alias Preme.Stack.PaymentRecovery
  alias Preme.Stack.TargetAnnouncement

  @doc """
  Returns `true` when `prompt` is a cancellable announcement owned by `Preme.Stack`,
  `Preme.SpecialActions`, or `Preme.Engine`.

  Cancellable prompts owned by `Preme.Effects.VM` (such as mana choices inside a
  reversible mana ability) are not announcements and use their own departure handlers.
  """
  def announcement?(%Prompt{continuation: {module, _, _}} = prompt)
      when module in [Stack, SpecialActions, Engine], do: Prompt.cancellable?(prompt)

  def announcement?(_), do: false

  @doc """
  Revalidates and rebuilds `prompt` on the post-departure `state`, preserving `prompt.id`.

  Compares reachability against the pre-departure `before` state via
  `Preme.Stack.PaymentRecovery.completable?/1` so a pre-existing mana shortfall can remain
  open if payment is still reachable, while newly unpayable or invalidated announcements
  are rolled back by dispatching `:cancel` to `prompt`'s continuation.

  Returns `{:awaiting_input, player_id, updated_prompt, live_state, events}` on success,
  or the rolled-back `{:ok, restored, events}` / `{:awaiting_input, ...}` transition on
  cancellation.
  """
  def refresh(state, %Prompt{continuation: {mod, fun, ctx}} = prompt, before, events) do
    pid = prompt.player_id

    # Discard builder state/events; only the rebuilt prompt is grafted onto `state`.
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
