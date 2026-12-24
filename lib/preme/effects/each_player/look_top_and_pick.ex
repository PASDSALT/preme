defmodule Preme.Effects.EachPlayer.LookTopAndPick do
  @moduledoc """
  Multi-player `:choose_objects` question for `{:look_top_and_pick, ...}`
  (CR 701.20, CR 101.4).

  Top cards are shown (privately or publicly depending on `reveal_all?`) before
  the loop starts. Items are `{player_id, plan}` in APNAP order (`order: :given`);
  pure reorders and forced all-revealed picks record automatic answers without
  prompting, and surviving live picks move in a first pausable batch followed by
  `Preme.Effects.LibraryActions.after_look_pick_chosen_moves/4`.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.LibraryActions
  alias Preme.Player
  alias Preme.Projection.Descriptions
  alias Preme.Prompt

  @impl true
  def ask(state, pid, plan, %{opts: opts}, _run_ctx) do
    lib_owner = Map.get(plan, :library_owner_id, pid)

    cond do
      not Player.live?(state.players, lib_owner) or plan.looked == [] ->
        :skip

      Map.get(plan, :pure_reorder?, false) ->
        {:auto, []}

      LibraryActions.forced_all_revealed_look_pick?(plan, opts) ->
        {:auto, plan.candidates}

      true ->
        player = Map.fetch!(state.players, pid)
        eff = LibraryActions.effective_look_top_and_pick_opts(:any, opts)
        dest_label = look_pick_destination(eff.destination, lib_owner, pid)

        {:ask,
         %{
           kind: :choose_objects,
           message:
             "#{player.name}: Choose #{Descriptions.format_card_range(plan.min, plan.max)} to put #{dest_label}.",
           options: %{
             cards: plan.looked,
             candidates: plan.candidates,
             min: plan.min,
             max: plan.max,
             reason: :look_top_and_pick
           }
         }}
    end
  end

  @impl true
  def accept(
        _state,
        %Prompt{
          kind: :choose_objects,
          options: %{candidates: candidates, min: min_n, max: max_n}
        },
        chosen_ids,
        _plan,
        _params,
        _run_ctx
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, min_n, max_n) do
      {:ok, chosen_ids}
    else
      {:error, :invalid_object_choice}
    end
  end

  def accept(_state, _prompt, _answer, _plan, _params, _run_ctx),
    do: {:error, :invalid_object_choice}

  @impl true
  def finish(state, answers, %{opts: opts}, _run_ctx) do
    live_picks =
      for %{player_id: pid, subject: plan, value: chosen_ids} <- answers,
          lib_owner = Map.get(plan, :library_owner_id, pid),
          Player.live?(state.players, lib_owner) do
        %{
          player_id: pid,
          library_owner_id: lib_owner,
          looked: plan.looked,
          chosen: chosen_ids,
          rest: plan.looked -- chosen_ids
        }
      end

    LibraryActions.look_pick_finish_result(state, live_picks, opts)
  end

  @impl true
  def public?(_answer_or_pending, %{opts: opts}) do
    LibraryActions.effective_look_top_and_pick_opts(:any, opts).reveal_all?
  end

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none

  defp look_pick_destination(:battlefield, _, _), do: "onto the battlefield"
  defp look_pick_destination(:library_top, pid, pid), do: "back on top of your library"
  defp look_pick_destination(:library_top, _, _), do: "back on top of that player's library"
  defp look_pick_destination(:hand, _, _), do: "into your hand"
end
