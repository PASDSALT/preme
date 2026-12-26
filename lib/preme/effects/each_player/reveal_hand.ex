defmodule Preme.Effects.EachPlayer.RevealHand do
  @moduledoc """
  Multi-victim reveal-hand-and-choose question for
  `{:reveal_hand_and_choose_discard, ...}` and `{:reveal_hand_and_choose_exile, ...}`
  (CR 701.20a, CR 701.9b, CR 101.4).

  All affected victims' hands are revealed publicly before the loop starts.
  Items are `{chooser_pid, victim_pid}` in victim APNAP order (`order: :given`);
  the chooser selects one matching card per live victim with a legal match, and
  all resulting discards or exiles execute together in one batch.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.ExecutionContext
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Predicate.Facts
  alias Preme.Prompt
  alias Preme.Zones

  @impl true
  def ask(state, chooser_pid, victim_pid, %{pred: pred, hand_action: action}, %{ctx: ctx}) do
    if Player.live?(state.players, victim_pid) do
      hand_oids = Zones.ids(state, {:hand, victim_pid})
      candidates = reveal_candidates(state, hand_oids, chooser_pid, pred, ctx)

      if candidates == [] do
        :skip
      else
        exile? = action == :reveal_hand_and_choose_exile
        verb = if exile?, do: "exiled", else: "discarded"
        chooser = Map.fetch!(state.players, chooser_pid)

        {:ask,
         %{
           kind: :choose_objects,
           message: "#{chooser.name}: Choose a card from revealed hand to be #{verb}.",
           options: %{
             candidates: candidates,
             revealed_hand: hand_oids,
             min: 1,
             max: 1,
             reason: if(exile?, do: :choose_reveal_exile, else: :choose_reveal_discard)
           }
         }}
      end
    else
      :skip
    end
  end

  @impl true
  def accept(
        _state,
        %Prompt{kind: :choose_objects, options: %{candidates: candidates}},
        answer,
        victim_pid,
        _params,
        _run_ctx
      ) do
    chosen =
      case answer do
        [oid] when is_integer(oid) -> oid
        oid when is_integer(oid) -> oid
        _ -> nil
      end

    if chosen != nil and chosen in candidates do
      {:ok, %{victim_id: victim_pid, object_id: chosen}}
    else
      {:error, :invalid_choose_objects}
    end
  end

  @impl true
  def finish(state, answers, %{hand_action: action}, %{ctx: ctx}) do
    choice_events =
      answers
      |> Enum.filter(fn %{value: %{victim_id: v_pid, object_id: oid}} ->
        Player.live?(state.players, v_pid) and Map.has_key?(state.objects, oid)
      end)
      |> Enum.map(fn %{value: %{victim_id: v_pid, object_id: oid}} ->
        if action == :reveal_hand_and_choose_exile do
          %Events.MoveZone{object_id: oid, to: :exile, reason: :effect, position: :bottom}
        else
          %Events.DiscardCard{
            player_id: v_pid,
            object_id: oid,
            reason: :effect,
            caused_by_controller_id: Map.get(ctx, :controller_id)
          }
        end
      end)

    if choice_events == [], do: :noop, else: {:events, choice_events}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: true

  @impl true
  def pinned_hidden_ids(state, %{
        current: {_pid, cur_victim},
        waiting: waiting,
        answers: answers,
        params: params
      }) do
    param_victims =
      case Map.get(params, :victims) do
        list when is_list(list) -> if List.improper?(list), do: [], else: list
        _ -> []
      end

    victims =
      ([cur_victim | param_victims] ++
         Enum.map(waiting, &elem(&1, 1)) ++
         Enum.map(answers, & &1.subject))
      |> Enum.uniq()
      |> Enum.filter(&Player.live?(state.players, &1))

    Enum.flat_map(victims, &Zones.ids(state, {:hand, &1}))
  end

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none

  defp reveal_candidates(state, hand_oids, chooser_pid, pred, ctx) do
    facts = ExecutionContext.facts(state, chooser_pid, ctx)
    norm_pred = Predicate.normalize(pred)

    Enum.filter(hand_oids, fn oid ->
      case {Map.get(state.objects, oid), Facts.object_chars(facts, oid)} do
        {%GameObject{} = obj, %{} = chars} ->
          Predicate.matches_object?(chars, norm_pred, Facts.object_context(facts, obj))

        _ ->
          false
      end
    end)
  end
end
