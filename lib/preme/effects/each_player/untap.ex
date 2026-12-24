defmodule Preme.Effects.EachPlayer.Untap do
  @moduledoc """
  Multi-player untap question for `{:choose_and_untap, ...}` (CR 101.4).

  Each resolved live player chooses up to `max` matching permanents; all chosen
  permanents untap simultaneously in one batch.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.ObjectChoices
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Prompt

  @impl true
  def ask(state, pid, _subject, %{pred: pred, max: max_n}, %{ctx: ctx}) do
    candidates = ObjectChoices.untap_candidates(state, pid, pred, ctx)

    if candidates == [] do
      :skip
    else
      eff_max = min(max_n, length(candidates))
      player = Map.fetch!(state.players, pid)

      {:ask,
       %{
         kind: :choose_objects,
         message: "#{player.name}: Choose up to #{eff_max} permanent(s) to untap.",
         options: %{
           candidates: candidates,
           min: 0,
           max: eff_max,
           reason: :choose_to_untap
         }
       }}
    end
  end

  @impl true
  def accept(_state, %Prompt{options: %{candidates: candidates, max: max_n}}, answer, _, _, _) do
    if Prompt.valid_selection?(answer, candidates, 0, max_n),
      do: {:ok, answer},
      else: {:error, :invalid_choose_objects}
  end

  @impl true
  def finish(state, answers, _params, _run_ctx) do
    untap_events =
      for %{player_id: pid, value: oids} <- answers,
          oid <- oids,
          match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)) do
        %Events.UntapPermanent{object_id: oid, player_id: pid}
      end
      |> Enum.uniq_by(& &1.object_id)

    if untap_events == [], do: :noop, else: {:events, untap_events}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: true

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none
end
