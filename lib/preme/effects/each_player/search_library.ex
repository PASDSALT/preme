defmodule Preme.Effects.EachPlayer.SearchLibrary do
  @moduledoc """
  Multi-player `:search_library` question for `{:search_library, ...}`
  (CR 701.23a–e, CR 701.24, CR 101.4).

  Each searching player views their library via private `%Events.CardsShown{}`
  before the loop starts. Items are `{player_id, plan}` in APNAP order
  (`order: :given`), and every live seat is prompted (even on an empty library).
  Once every live seat has answered, found cards are optionally revealed, moved
  simultaneously, and remaining libraries shuffled.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.LibraryActions
  alias Preme.Projection.Descriptions
  alias Preme.Prompt

  @impl true
  def ask(state, pid, plan, %{filter_pred: filter_pred}, _run_ctx) do
    # Always prompt :search_library (even on empty libraries with min: 0, max: 0)
    # so explicit `search: []` choices are consumed cleanly and illegal picks are validated.
    player = Map.fetch!(state.players, pid)

    {:ask,
     %{
       kind: :search_library,
       message:
         "#{player.name}: Search your library (choose #{Descriptions.format_card_range(plan.min, plan.max)}).",
       options: %{
         library: plan.library,
         candidates: plan.candidates,
         min: plan.min,
         max: plan.max,
         filter: filter_pred
       }
     }}
  end

  @impl true
  def accept(
        _state,
        %Prompt{
          kind: :search_library,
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
      {:error, :invalid_search_choice}
    end
  end

  def accept(_state, _prompt, _answer, _plan, _params, _run_ctx),
    do: {:error, :invalid_search_choice}

  @impl true
  def finish(state, answers, %{filter_pred: filter_pred, opts: opts}, %{ctx: ctx}) do
    live_searches = Enum.map(answers, fn %{player_id: pid, value: oids} -> {pid, oids} end)
    LibraryActions.search_finish_result(state, live_searches, filter_pred, opts, ctx)
  end

  @impl true
  def public?(_answer_or_pending, _params), do: false

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(
        _state,
        %Prompt{kind: :search_library, options: %{library: lib, candidates: cands} = opts} =
          prompt,
        %{waiting: [], answers: []} = each,
        _swap_id
      ) do
    {:ok, %{prompt | options: %{opts | library: Enum.sort(lib), candidates: Enum.sort(cands)}},
     each}
  end

  def map_hidden_ids(_state, %Prompt{kind: :search_library}, _each, _swap_id), do: :none

  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: {:error, :incompatible_checkpoint}
end
