defmodule Preme.Effects.ObjectChoices do
  @moduledoc """
  Object-candidate filtering and move-event helpers shared by `Preme.Effects.VM`,
  `Preme.Effects.Movement`, `Preme.Effects.OptionalAction`, and `Preme.Effects.Departure`.

  Evaluates object predicates against current layered characteristics across battlefield,
  hand, and graveyard zones.
  """
  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Predicate
  alias Preme.Zones

  @doc """
  Returns battlefield object IDs matching `pred` in `pid`'s predicate context.
  """
  def untap_candidates(state, pid, pred, ctx) do
    chars_map = Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    state
    |> Zones.ids(:battlefield)
    |> Enum.filter(fn oid ->
      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
        {%GameObject{} = obj, %Characteristics{} = chars} ->
          Predicate.matches_object?(
            chars,
            norm_pred,
            ExecutionContext.battlefield_pred_ctx(state, obj, base_ctx, ctx)
          )

        _ ->
          false
      end
    end)
  end

  @doc """
  Returns battlefield object IDs controlled by `pid` that match `pred`.
  """
  def controlled_battlefield_candidates(state, pid, pred, ctx) do
    chars_map = Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    state.zones
    |> Map.get(:battlefield, [])
    |> Enum.filter(fn oid ->
      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
        {%GameObject{} = obj, %Characteristics{controller_id: ^pid} = chars} ->
          Predicate.matches_object?(
            chars,
            norm_pred,
            ExecutionContext.battlefield_pred_ctx(state, obj, base_ctx, ctx)
          )

        _ ->
          false
      end
    end)
  end

  @doc """
  Returns object IDs in `from_zone` (`:your_graveyard`, `:your_hand`, or `:battlefield`
  controlled by `pid`) matching `pred` whose `entity_id` is not in `excluded_eids`.
  """
  def choose_and_move_candidates(state, pid, from_zone, pred, excluded_eids, ctx) do
    cand_ctx = %{
      state: state,
      pid: pid,
      from_zone: from_zone,
      excluded_eids: excluded_eids,
      chars_map: Characteristics.all(state),
      norm_pred: Predicate.normalize(pred),
      base_ctx: ExecutionContext.predicate_base_ctx(state, pid, ctx),
      vm_ctx: ctx
    }

    zone_oids = choose_and_move_zone_oids(state, pid, from_zone)
    Enum.filter(zone_oids, &choose_and_move_candidate_matches?(&1, cand_ctx))
  end

  defp choose_and_move_zone_oids(state, pid, :your_graveyard),
    do: Zones.ids(state, {:graveyard, pid})

  defp choose_and_move_zone_oids(state, pid, :your_hand), do: Zones.ids(state, {:hand, pid})
  defp choose_and_move_zone_oids(state, _pid, :battlefield), do: Zones.ids(state, :battlefield)

  defp choose_and_move_candidate_matches?(oid, c) do
    case {Map.get(c.state.objects, oid), Map.get(c.chars_map, oid)} do
      {%GameObject{entity_id: eid} = obj, %Characteristics{} = chars} ->
        controller_ok? = c.from_zone != :battlefield or chars.controller_id == c.pid

        obj_ctx =
          if c.from_zone == :battlefield,
            do: ExecutionContext.battlefield_pred_ctx(c.state, obj, c.base_ctx, c.vm_ctx),
            else: Predicate.context_for_object(obj, c.base_ctx)

        controller_ok? and not MapSet.member?(c.excluded_eids, eid) and
          Predicate.matches_object?(chars, c.norm_pred, obj_ctx)

      _ ->
        false
    end
  end

  @doc """
  Returns object IDs in `ctrl`'s graveyard matching the normalized predicate `pred`.
  """
  def matching_graveyard_cards(state, ctrl, pred, ctx) do
    chars_map = Characteristics.all(state)
    base_ctx = ExecutionContext.predicate_base_ctx(state, ctrl, ctx)

    state
    |> Zones.ids({:graveyard, ctrl})
    |> Enum.filter(&object_matches_in_map?(state.objects, chars_map, &1, pred, base_ctx))
  end

  defp object_matches_in_map?(objects, chars_map, oid, pred, base_ctx) do
    case {Map.get(objects, oid), Map.get(chars_map, oid)} do
      {%GameObject{} = obj, %Characteristics{} = chars} ->
        Predicate.matches_object?(chars, pred, Predicate.context_for_object(obj, base_ctx))

      _ ->
        false
    end
  end

  @doc """
  Builds a `%Preme.Events.MoveZone{}` event returning `oid` to its owner's hand
  (`reason: :effect`, `position: :top`).
  """
  def build_return_to_hand_event(state, oid) do
    obj = Map.fetch!(state.objects, oid)

    %Events.MoveZone{
      object_id: oid,
      to: {:hand, obj.owner_id},
      controller_id: obj.owner_id,
      reason: :effect,
      position: :top
    }
  end

  @doc """
  Returns object IDs in `pid`'s hand matching `filter`, evaluated with `pid` as controller and
  `ctx[:source_object_id]` as source.
  """
  def matching_hand_candidates(state, pid, filter, ctx) do
    chars_map = Characteristics.all(state)
    norm_filter = Predicate.normalize(filter)
    base_ctx = %{controller_id: pid, source_object_id: Map.get(ctx, :source_object_id)}

    state
    |> Zones.ids({:hand, pid})
    |> Enum.filter(fn oid ->
      with %GameObject{} = obj <- Map.get(state.objects, oid),
           %Characteristics{} = chars <- Map.get(chars_map, oid) do
        Predicate.matches_object?(chars, norm_filter, Predicate.context_for_object(obj, base_ctx))
      else
        _ -> false
      end
    end)
  end

  @doc """
  Returns `[{object_id, %Preme.Characteristics{}}]` for all battlefield permanents controlled
  by `pid`.
  """
  def controlled_permanents_with_chars(state, pid) do
    chars_map = Characteristics.all(state)

    state
    |> Zones.ids(:battlefield)
    |> Enum.flat_map(fn oid ->
      case Map.get(chars_map, oid) do
        %Characteristics{controller_id: ^pid} = chars -> [{oid, chars}]
        _ -> []
      end
    end)
  end

  @doc """
  Returns candidate object IDs for an `:unless_player_acts` alternative (`:sacrifice` from
  controlled battlefield permanents or `:discard` from `pid`'s hand) using a precomputed
  `chars_map`.
  """
  def matching_unless_candidates(state, chars_map, pid, %{kind: :sacrifice, filter: pred}, ctx) do
    norm_pred = Predicate.normalize(pred)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    state.zones
    |> Map.get(:battlefield, [])
    |> Enum.filter(fn oid ->
      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
        {%GameObject{} = obj, %Characteristics{controller_id: ^pid} = chars} ->
          Predicate.matches_object?(
            chars,
            norm_pred,
            ExecutionContext.battlefield_pred_ctx(state, obj, base_ctx, ctx)
          )

        _ ->
          false
      end
    end)
  end

  def matching_unless_candidates(state, chars_map, pid, %{kind: :discard, filter: pred}, ctx) do
    norm_pred = Predicate.normalize(pred)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    state
    |> Zones.ids({:hand, pid})
    |> Enum.filter(fn oid ->
      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
        {%GameObject{} = obj, %Characteristics{} = chars} ->
          Predicate.matches_object?(
            chars,
            norm_pred,
            ExecutionContext.battlefield_pred_ctx(state, obj, base_ctx, ctx)
          )

        _ ->
          false
      end
    end)
  end
end
