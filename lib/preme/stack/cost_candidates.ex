defmodule Preme.Stack.CostCandidates do
  @moduledoc """
  Selects eligible candidate object IDs in zone order for non-mana costs across
  spell casting, activated and mana abilities, and special actions (CR 601.2h,
  CR 602.2b, CR 701.26a, CR 702.122a).

  Joint feasibility checks (`Preme.Stack.CostFeasibility`,
  `Preme.Stack.CostDemands`) pass a precomputed `chars_map` to avoid redundant
  layer evaluation; interactive prompt builders (`Preme.Stack`,
  `Preme.Stack.ObjectCostPrompt`, `Preme.SpecialActions`) may omit `chars_map`
  to compute characteristics on demand. Also manages selection exclusions via
  `reserve/3` so non-reusable costs do not offer already-committed objects.
  """

  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.Predicate

  alias Preme.Stack.HandPlan

  defp reusable?(kind), do: kind == :add_counters_other or HandPlan.reusable?(kind)

  defp exclusions(kind, selected), do: if(reusable?(kind), do: MapSet.new(), else: selected)

  @doc """
  Records chosen object `ids` in the `selected` exclusion set unless `kind` is
  reusable (`:add_counters_other` or `:reveal_from_hand`).
  """
  def reserve(kind, ids, selected),
    do: if(reusable?(kind), do: selected, else: Enum.into(ids, selected))

  @doc """
  Returns candidate object IDs in zone order for a spell non-mana cost element.

  For `:tap` and `:tap_objects`, selects untapped controlled permanents
  excluding `cast_ctx.selected_tap_oids`. For all other supported kinds,
  selects from the kind's zone (`:battlefield`, `{:hand, player_id}`, or
  `{:graveyard, player_id}`) excluding `cast_ctx.selected_cost_oids` unless
  `kind` is reusable.
  """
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

  @doc """
  Returns candidate object IDs in zone order for a special-action non-mana cost
  (such as turning a face-down permanent face up), excluding
  `action_ctx.selected_cost_oids` unless `kind` is reusable.
  """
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

  @doc """
  Returns candidate object IDs in zone order for an activated or mana ability
  cost element.

  Dispatches battlefield-leaving kinds (`:sacrifice`, `:return_to_hand`,
  `:exile_permanent`) to `controlled_permanents/6`, `:exile_from_graveyard` to
  `graveyard/6`, and hand kinds (`:discard`, `:discard_random`,
  `:reveal_from_hand`) to `discard/6`. For `:reveal_from_hand`, `excluded` is
  ignored because reveal events execute in-place before discard events when
  costs are committed.
  """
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

  @doc """
  Selects battlefield permanents controlled by `player_id` matching `pred` in
  battlefield order, skipping IDs in `excluded`.
  """
  def controlled_permanents(state, player_id, source, pred, excluded, chars_map \\ nil) do
    select(state, :battlefield, context(player_id, source), pred, excluded, chars_map)
  end

  @doc """
  Selects untapped battlefield permanents controlled by `player_id` matching
  `pred` in battlefield order, skipping IDs in `excluded` (CR 701.26a).
  """
  def tap(state, player_id, source, pred, excluded, chars_map \\ nil) do
    select(state, :battlefield, context(player_id, source), pred, excluded, chars_map, :untapped)
  end

  @doc """
  Selects cards in `player_id`'s hand matching `pred` in hand order, skipping
  IDs in `excluded`.
  """
  def discard(state, player_id, source, pred, excluded, chars_map \\ nil) do
    select(state, {:hand, player_id}, context(player_id, source), pred, excluded, chars_map)
  end

  @doc """
  Selects cards in `player_id`'s graveyard matching `pred` in graveyard order,
  skipping IDs in `excluded`.
  """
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

  @doc """
  Selects unblocked attacking creatures controlled by `player_id` after
  blockers have been declared during combat, skipping `excluded_oids`
  (CR 702.49a). Returns `[]` outside post-blocker combat.
  """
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

  @doc """
  Selects untapped creatures controlled by `player_id` other than `src_oid`
  and `excluded_oids` for a crew cost (CR 702.122a).

  Returns `[%{object_id: oid, power: power}]` in battlefield order, treating
  non-integer power as `0` (CR 107.2).
  """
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

  @doc """
  Fetches the ability source `%Preme.GameObject{}` from `state.objects`,
  falling back to `%Preme.LKI{}` in `state.lki` if the source has already left
  the board. Raises if `oid` is absent from both maps.
  """
  def source(state, oid) do
    Map.get(state.objects, oid) || Map.fetch!(state.lki, oid)
  end
end
