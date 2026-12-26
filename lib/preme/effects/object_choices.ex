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
  alias Preme.Predicate.Facts
  alias Preme.Zones

  @doc """
  Returns battlefield object IDs matching `pred` in `pid`'s predicate context.
  """
  def untap_candidates(state, pid, pred, ctx) do
    state
    |> ExecutionContext.facts(pid, ctx)
    |> Facts.matching_zone_ids(:battlefield, pred)
  end

  @doc """
  Returns battlefield object IDs controlled by `pid` that match `pred`.
  """
  def controlled_battlefield_candidates(state, pid, pred, ctx) do
    state
    |> ExecutionContext.facts(pid, ctx)
    |> Facts.matching_zone_ids(:battlefield, pred, controlled_by: pid)
  end

  @doc """
  Returns object IDs in `from_zone` (`:your_graveyard`, `:your_hand`, or `:battlefield`
  controlled by `pid`) matching `pred` whose `entity_id` is not in `excluded_eids`.
  """
  def choose_and_move_candidates(state, pid, from_zone, pred, excluded_eids, ctx) do
    facts = ExecutionContext.facts(state, pid, ctx)
    zone = choose_and_move_zone(pid, from_zone)

    opts =
      if from_zone == :battlefield do
        [controlled_by: pid, excluded_entity_ids: excluded_eids]
      else
        [excluded_entity_ids: excluded_eids]
      end

    Facts.matching_zone_ids(facts, zone, pred, opts)
  end

  defp choose_and_move_zone(pid, :your_graveyard), do: {:graveyard, pid}
  defp choose_and_move_zone(pid, :your_hand), do: {:hand, pid}
  defp choose_and_move_zone(_pid, :battlefield), do: :battlefield

  @doc """
  Returns object IDs in `ctrl`'s graveyard matching the normalized predicate `pred`.
  """
  def matching_graveyard_cards(state, ctrl, pred, ctx) do
    state
    |> ExecutionContext.facts(ctrl, ctx)
    |> Facts.matching_zone_ids({:graveyard, ctrl}, pred)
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
    state
    |> ExecutionContext.facts(pid, ctx)
    |> Facts.matching_zone_ids({:hand, pid}, filter)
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
    state
    |> ExecutionContext.facts(pid, ctx, chars_map: chars_map)
    |> Facts.matching_zone_ids(:battlefield, pred, controlled_by: pid)
  end

  def matching_unless_candidates(state, chars_map, pid, %{kind: :discard, filter: pred}, ctx) do
    state
    |> ExecutionContext.facts(pid, ctx, chars_map: chars_map)
    |> Facts.matching_zone_ids({:hand, pid}, pred)
  end
end
