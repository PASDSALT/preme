defmodule Preme.Replacements.Devour do
  @moduledoc """
  Handles devour enters-the-battlefield replacement choices (CR 702.82a) for
  `Preme.Replacements`.

  Devour lets the entering permanent's controller sacrifice any number of
  existing creatures they control on the battlefield (excluding permanents
  already leaving or claimed earlier in the same batch, CR 614.13a) and adds N
  "+1/+1" counters for each sacrificed creature. The resulting sacrifice moves
  are queued as side events so they undergo graveyard replacement planning
  before Stage 2 executes.
  """

  alias Preme.Characteristics
  alias Preme.Effects.OptionalPayment
  alias Preme.Zones

  @doc """
  Returns object IDs of live battlefield creatures controlled by `controller`
  that are not in `reserved` (CR 614.13a, CR 701.21a, CR 702.82a).

  Other permanents entering in the same simultaneous batch are not on the
  battlefield yet and cannot be sacrificed.
  """
  def candidates(state, controller, reserved) do
    chars = Characteristics.all(state)

    for oid <- Zones.ids(state, :battlefield),
        not MapSet.member?(reserved, oid),
        %{controller_id: ^controller, types: types} <- [Map.get(chars, oid)],
        :creature in types,
        do: oid
  end

  @doc """
  Builds a `:choose_objects` prompt offering `0..length(candidates)` creatures
  to sacrifice for devour `n`, attaching the pending devour state to `sub`.
  """
  def prompt(sub, cand, n, candidates) do
    opts = %{
      min: 0,
      max: length(candidates),
      candidates: candidates,
      reason: :devour,
      multiplier: n,
      source_object_id: cand.source_object_id,
      source_entity_id: cand.source_entity_id,
      source_name: cand.source_name
    }

    pending = {:devour, cand.controller_id, n, candidates, cand.key}
    {:choose, cand.controller_id, :choose_objects, opts, %{sub | pending: pending}}
  end

  @doc """
  Applies the player's chosen creature IDs `ids` for a pending devour prompt.

  Validates that `ids` is a duplicate-free list drawn from `candidates`, stages
  the corresponding sacrifice zone-move events on `sub.side_events` (so each
  move still goes through graveyard replacements and the batch's pre-event
  snapshot), adds `n` "+1/+1" counters per sacrificed creature to `sub.event`,
  and clears `sub.pending`.

  Returns `{:ok, updated_sub}` or `{:error, {:invalid_object_choice, ids}}`.
  """
  def choose(state, %{pending: {:devour, pid, n, candidates, _}} = sub, ids) do
    # Because `candidates` has unique battlefield IDs, multiset list difference
    # (`ids -- candidates == []`) rejects both unknown IDs and duplicate choices.
    if is_list(ids) and ids -- candidates == [] do
      sacrifices =
        state
        |> OptionalPayment.build_tagged_sacrifice_events(pid, ids)
        |> Enum.map(&elem(&1, 1))

      ev = add_counters(sub.event, n * length(ids))
      {:ok, %{sub | event: ev, side_events: sub.side_events ++ sacrifices, pending: nil}}
    else
      {:error, {:invalid_object_choice, ids}}
    end
  end

  defp add_counters(ev, 0), do: ev

  defp add_counters(ev, n) do
    counters = Map.update(ev.enters_with_counters || %{}, "+1/+1", n, &(&1 + n))
    %{ev | enters_with_counters: counters}
  end
end
