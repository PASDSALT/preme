defmodule Preme.Layers.ControlReconciler do
  @moduledoc """
  Detects control changes produced by layer-2 continuous effects (CR 613.1b) after each
  event batch and returns pure `%Preme.Events.ControlChanged{}` events for
  `Preme.EventPipeline` to execute.

  `obj.controller_id` stays the default controller set when the permanent entered the
  battlefield (CR 110.2), while the effective controller is the layer-2 output of
  `Preme.Characteristics`. Each battlefield permanent records the last reconciled
  controller in `observed_controller_id` (falling back to `controller_id` when `nil`).
  Any mismatch produces a `%Preme.Events.ControlChanged{}` event.

  This module performs pure detection only; `Preme.EventPipeline` applies every state
  mutation by executing each event, which:

    * updates `observed_controller_id` and resets continuous control for summoning
      sickness (CR 302.6), so losing and regaining control in one turn still leaves a
      creature unable to attack or use tap abilities without haste until its controller's
      next turn;
    * removes the permanent from combat (CR 506.4);
    * expires floating `{:until_control_changes, _}` continuous effects locked onto the
      permanent;
    * leaves attachments undisturbed (CR 303.4e, CR 301.5).
  """

  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.Zones

  @doc """
  Returns a `%Preme.Events.ControlChanged{}` event for every battlefield permanent whose
  effective layer-2 controller differs from its last observed controller.

  Skips full characteristic evaluation when the battlefield is empty or when no layer-2
  effects are active and every battlefield permanent's observed controller already equals
  its default `controller_id`.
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
