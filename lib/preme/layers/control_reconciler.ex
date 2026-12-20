defmodule Preme.Layers.ControlReconciler do
  @moduledoc """
  Detects control changes produced by layer-2 effects (CR 613.1b) after each event
  batch and turns them into `%Preme.Events.ControlChanged{}` events (from the idea
  of `Pie.Layers.ControlReconciler`, D16, but pure and event-based).

  `obj.controller_id` stays the default controller set as the object entered
  (CR 110.2); the effective controller is `Characteristics` layer-2 output. Each
  battlefield permanent remembers the controller the last reconciliation saw
  (`observed_controller_id`). A difference is a control change. This module only
  detects changes; `EventPipeline` executes each `ControlChanged` (all mutations go
  through events), which:
    * resets continuous control for summoning sickness (CR 302.6), so control lost
      and regained in one turn still leaves a creature sick until its controller's
      next turn;
    * removes the permanent from combat (CR 506.4);
    * leaves attachments alone (CR 303.4e, CR 301.5).
  """

  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.Zones

  @doc """
  Returns a `%Events.ControlChanged{}` for every battlefield permanent whose
  effective (layer-2) controller differs from the one last observed.
  """
  @spec detect(GameState.t()) :: [Events.event()]
  def detect(%GameState{} = state) do
    bf_objs = Zones.objects(state, :battlefield)

    cond do
      bf_objs == [] ->
        []

      not Layers.has_layer2_effects?(state) and
          Enum.all?(bf_objs, &(observed(&1) == &1.controller_id)) ->
        []

      true ->
        chars_map = Characteristics.all(state)
        Enum.flat_map(bf_objs, &control_change_events(&1, chars_map))
    end
  end

  defp control_change_events(%GameObject{object_id: oid} = obj, chars_map) do
    effective = Map.fetch!(chars_map, oid).controller_id

    if effective != observed(obj),
      do: [%Events.ControlChanged{object_id: oid, from: observed(obj), to: effective}],
      else: []
  end

  defp observed(%GameObject{observed_controller_id: nil, controller_id: ctrl}), do: ctrl
  defp observed(%GameObject{observed_controller_id: obs}), do: obs
end
