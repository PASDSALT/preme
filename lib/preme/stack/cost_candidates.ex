defmodule Preme.Stack.CostCandidates do
  @moduledoc """
  Selects objects in zone order for non-mana costs. Feasibility checks can supply
  their characteristics snapshot. Prompt construction can compute it on demand.
  """

  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.Predicate

  alias Preme.Stack.HandPlan

  defp reusable?(kind), do: kind == :add_counters_other or HandPlan.reusable?(kind)

  defp exclusions(kind, selected), do: if(reusable?(kind), do: MapSet.new(), else: selected)

  def reserve(kind, ids, selected),
    do: if(reusable?(kind), do: selected, else: Enum.into(ids, selected))

  def spell(state, player_id, kind, pred, cast_ctx, chars_map \\ nil) do
    ctx = %{controller_id: player_id, source_object_id: cast_ctx.spell_id}

    if kind in [:tap, :tap_objects] do
      excluded = Map.get(cast_ctx, :selected_tap_oids, MapSet.new())
      select(state, :battlefield, ctx, pred, excluded, chars_map, :untapped)
    else
      zone = cost_zone(kind, player_id)

      excluded = exclusions(kind, cast_ctx.selected_cost_oids)
      select(state, zone, ctx, pred, excluded, chars_map)
    end
  end

  def special_action(state, player_id, kind, pred, action_ctx, chars_map) do
    ctx = %{controller_id: player_id, source_object_id: action_ctx.object_id}
    excluded = exclusions(kind, action_ctx.selected_cost_oids)
    select(state, cost_zone(kind, player_id), ctx, pred, excluded, chars_map)
  end

  defp cost_zone(kind, _)
       when kind in [:sacrifice, :return, :return_to_hand, :exile_permanent, :add_counters_other],
       do: :battlefield

  defp cost_zone(kind, player_id) when kind in [:discard, :reveal_from_hand],
    do: {:hand, player_id}

  defp cost_zone(:exile_from_graveyard, player_id), do: {:graveyard, player_id}

  # Reveals can precede any selected discard when events are committed.
  def activation(state, player_id, source, kind, pred, excluded, chars_map \\ nil)

  def activation(state, player_id, source, kind, pred, excluded, chars_map)
      when kind in [:sacrifice, :return_to_hand, :exile_permanent] do
    controlled_permanents(state, player_id, source, pred, excluded, chars_map)
  end

  def activation(state, player_id, source, :exile_from_graveyard, pred, excluded, chars_map) do
    graveyard(state, player_id, source, pred, excluded, chars_map)
  end

  def activation(state, player_id, source, kind, pred, excluded, chars_map)
      when kind in [:discard, :discard_random, :reveal_from_hand] do
    discard(state, player_id, source, pred, exclusions(kind, excluded), chars_map)
  end

  def controlled_permanents(state, player_id, source, pred, excluded, chars_map \\ nil) do
    select(state, :battlefield, context(player_id, source), pred, excluded, chars_map)
  end

  def tap(state, player_id, source, pred, excluded, chars_map \\ nil) do
    select(state, :battlefield, context(player_id, source), pred, excluded, chars_map, :untapped)
  end

  def discard(state, player_id, source, pred, excluded, chars_map \\ nil) do
    select(state, {:hand, player_id}, context(player_id, source), pred, excluded, chars_map)
  end

  def graveyard(state, player_id, source, pred, excluded, chars_map) do
    select(state, {:graveyard, player_id}, context(player_id, source), pred, excluded, chars_map)
  end

  defp context(player_id, source) do
    %{
      controller_id: player_id,
      source_object_id: source.object_id,
      source_entity_id: source.entity_id
    }
  end

  defp select(state, zone, ctx, pred, excluded, chars_map, tap_status \\ :any) do
    chars_map = chars_map || Characteristics.all(state)

    for oid <- Map.get(state.zones, zone, []),
        not MapSet.member?(excluded, oid),
        %GameObject{} = obj <- [Map.get(state.objects, oid)],
        %Characteristics{} = chars <- [Map.get(chars_map, oid)],
        zone != :battlefield or chars.controller_id === ctx.controller_id,
        tap_status == :any or obj.tapped? === false,
        Predicate.matches_object?(chars, pred, Predicate.context_for_object(obj, ctx)),
        do: oid
  end

  def unblocked_attackers(state, player_id, excluded_oids, chars_map \\ nil) do
    case state.combat do
      %{blockers_declared?: true, unblocked_attackers: unblocked} ->
        chars_map = chars_map || Characteristics.all(state)

        state.zones
        |> Map.get(:battlefield, [])
        |> Enum.filter(
          &unblocked_controlled_creature?(&1, player_id, unblocked, excluded_oids, chars_map)
        )

      _ ->
        []
    end
  end

  defp unblocked_controlled_creature?(oid, player_id, unblocked, excluded_oids, chars_map) do
    MapSet.member?(unblocked, oid) and
      not MapSet.member?(excluded_oids, oid) and
      match?(
        %Characteristics{controller_id: ^player_id, types: types} when is_list(types),
        Map.get(chars_map, oid)
      ) and :creature in Map.fetch!(chars_map, oid).types
  end

  def crew(state, player_id, src_oid, excluded_oids, chars_map \\ nil) do
    chars_map = chars_map || Characteristics.all(state)

    state.zones
    |> Map.get(:battlefield, [])
    |> Enum.reject(&(&1 == src_oid or MapSet.member?(excluded_oids, &1)))
    |> Enum.flat_map(&crew_candidate(&1, state.objects, chars_map, player_id))
  end

  defp crew_candidate(oid, objects, chars_map, player_id) do
    with {%GameObject{tapped?: false},
          %Characteristics{controller_id: ^player_id, types: types, power: power}} <-
           {Map.get(objects, oid), Map.get(chars_map, oid)},
         true <- :creature in types do
      [%{object_id: oid, power: if(is_integer(power), do: power, else: 0)}]
    else
      _ -> []
    end
  end

  def source(state, oid) do
    Map.get(state.objects, oid) || Map.fetch!(state.lki, oid)
  end
end
