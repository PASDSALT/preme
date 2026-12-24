defmodule Preme.Effects.EachPlayer.Sacrifice do
  @moduledoc """
  Multi-player sacrifice question for `{:choose_and_sacrifice, ...}` (CR 101.4,
  CR 701.21a).

  Each resolved live player chooses `min(count, length(candidates))` matching
  permanents they control; all chosen permanents are sacrificed simultaneously.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Characteristics
  alias Preme.Effects.ObjectChoices
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Predicate
  alias Preme.Prompt

  @impl true
  def ask(state, pid, _subject, %{pred: pred, count: count}, %{ctx: ctx}) do
    candidates = ObjectChoices.controlled_battlefield_candidates(state, pid, pred, ctx)
    req = min(count, length(candidates))

    cond do
      req == 0 ->
        :skip

      # CR 603.5 / CR 608.2d: A single-object named sacrifice inside `:may` is already
      # decided by `:confirm_may`, so skip a redundant pick prompt.
      Predicate.names_single_object?(pred) and req == 1 and length(candidates) == 1 ->
        {:auto, candidates}

      true ->
        player = Map.fetch!(state.players, pid)

        {:ask,
         %{
           kind: :sacrifice_objects,
           message: "#{player.name}: Choose #{req} permanent(s) to sacrifice.",
           options: %{
             count: req,
             min: req,
             max: req,
             filter: pred,
             candidates: candidates,
             source_entity_id: Map.get(ctx, :source_entity_id)
           }
         }}
    end
  end

  @impl true
  def accept(_state, %Prompt{options: %{candidates: candidates, count: req}}, answer, _, _, _) do
    if Prompt.valid_selection?(answer, candidates, req, req),
      do: {:ok, answer},
      else: {:error, :invalid_sacrifice_choice}
  end

  @impl true
  def finish(state, answers, _params, _run_ctx) do
    chars_map = Characteristics.all(state)

    sac_events =
      for %{player_id: pid, value: oids} <- answers,
          oid <- oids,
          %GameObject{zone: :battlefield, owner_id: owner_id} <- [Map.get(state.objects, oid)],
          %Characteristics{controller_id: ^pid} <- [Map.get(chars_map, oid)] do
        %Events.MoveZone{
          object_id: oid,
          to: {:graveyard, owner_id},
          controller_id: owner_id,
          reason: :sacrifice,
          position: :top
        }
      end
      |> Enum.uniq_by(& &1.object_id)

    {:events, sac_events}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: true

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none
end
