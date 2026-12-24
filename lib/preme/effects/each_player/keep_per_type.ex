defmodule Preme.Effects.EachPlayer.KeepPerType do
  @moduledoc """
  Multi-player keep-one-per-type sacrifice question for
  `{:choose_keep_per_type_and_sacrifice, ...}` (CR 101.4, CR 101.4b, CR 701.21a).

  Each affected player chooses one permanent they control of each listed
  permanent type to keep, then all unchosen permanents are sacrificed
  simultaneously.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.ObjectChoices
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Prompt

  @impl true
  def ask(state, pid, _subject, %{allowed_types: allowed_types}, %{ctx: ctx, answers: answers}) do
    controlled = ObjectChoices.controlled_permanents_with_chars(state, pid)
    all = Enum.map(controlled, &elem(&1, 0))
    by_type = candidates_by_permanent_type(controlled, allowed_types)
    types = Enum.filter(allowed_types, &Map.has_key?(by_type, &1))

    cond do
      controlled == [] ->
        :skip

      types == [] ->
        {:auto, %{}}

      true ->
        player = Map.fetch!(state.players, pid)
        src_oid = Map.get(ctx, :source_object_id)

        previous_choices =
          for %{player_id: p, value: keep, auto?: false} <- answers, into: %{}, do: {p, keep}

        {:ask,
         %{
           kind: :choose_keep_per_type,
           message: "#{player.name}: Choose a permanent you control of each listed type to keep.",
           options: %{
             types: types,
             candidates_by_type: by_type,
             all_controlled: all,
             # CR 101.4b: later players know the earlier public choices.
             previous_choices: previous_choices,
             source_object_id: src_oid,
             source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
           }
         }}
    end
  end

  @impl true
  def accept(
        _state,
        %Prompt{options: %{types: types, candidates_by_type: by_type}},
        answer,
        _subject,
        _params,
        _run_ctx
      )
      when is_map(answer) and not is_struct(answer) do
    expected_keys = MapSet.new(types)
    actual_keys = MapSet.new(Map.keys(answer))

    valid? =
      expected_keys == actual_keys and
        Enum.all?(types, fn ptype ->
          oid = Map.get(answer, ptype)
          is_integer(oid) and oid in Map.fetch!(by_type, ptype)
        end)

    if valid?, do: {:ok, answer}, else: {:error, :invalid_keep_per_type_choice}
  end

  def accept(_state, _prompt, _answer, _subject, _params, _run_ctx),
    do: {:error, :invalid_keep_per_type_choice}

  @impl true
  def finish(state, answers, _params, _run_ctx) do
    chars_map = Characteristics.all(state)

    sac_events =
      for %{player_id: pid, value: keep_map} <- answers,
          kept = MapSet.new(Map.values(keep_map)),
          controlled = ObjectChoices.controlled_permanents_with_chars(state, pid),
          {oid, _chars} <- Enum.reject(controlled, fn {id, _} -> MapSet.member?(kept, id) end),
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
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none

  defp candidates_by_permanent_type(controlled, allowed_types) do
    Enum.reduce(allowed_types, %{}, fn ptype, acc ->
      matching = for {oid, %Characteristics{types: types}} <- controlled, ptype in types, do: oid
      if matching == [], do: acc, else: Map.put(acc, ptype, matching)
    end)
  end
end
