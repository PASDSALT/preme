defmodule Preme.Replacements.Devour do
  @moduledoc false

  alias Preme.Characteristics
  alias Preme.Effects.OptionalPayment
  alias Preme.Zones

  # CR 614.13a, 701.21, 702.82. Only live creatures controlled by the
  # entering permanent's controller can be offered. Others entering in
  # this batch are not on the battlefield yet.
  def candidates(state, controller, reserved) do
    chars = Characteristics.all(state)

    for oid <- Zones.ids(state, :battlefield),
        not MapSet.member?(reserved, oid),
        %{controller_id: ^controller, types: types} <- [Map.get(chars, oid)],
        :creature in types,
        do: oid
  end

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

  # Stage the sacrifices alongside the entry. Each move still goes
  # through graveyard replacements and the batch's pre-event snapshot.
  def choose(state, %{pending: {:devour, pid, n, candidates, _}} = sub, ids) do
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
