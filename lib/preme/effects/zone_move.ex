defmodule Preme.Effects.ZoneMove do
  @moduledoc """
  Zone-change event preparation for `Preme.Effects.VM` and `Preme.Effects.OptionalAction`
  (CR 110.2a, CR 111.8, CR 400.3, CR 607.2a).

  Builds simultaneous `%Preme.Events.MoveZone{}` batches from resolved object IDs or
  `{chooser_player_id, object_id}` selection entries. Preserves the original chooser on
  selected entries and attaches linked-exile source metadata only on direct moves;
  `Preme.Effects.VM` owns the serializable continuations and submits returned events to
  `Preme.EventPipeline`.
  """
  alias Preme.{Characteristics, Events, GameObject, GameState}
  alias Preme.Effects.{ExecutionContext, Movement, ZonePlan}
  alias Preme.IR.Eval

  @typedoc "Object ID or `{chooser_player_id, object_id}` pair carried from player choices."
  @type entry :: integer() | {term(), integer()}
  @typep moves :: [Events.MoveZone.t()]

  @doc """
  Returns `true` when moving `id` to `dest` may be offered as an optional choice (CR 111.8,
  CR 608.2d).

  Verifies that `id` is a live object matching `opts[:from]`, passes `ZonePlan.offer?/3`, and
  has a live destination controller (for `:battlefield`) or live owner (for `:owner_choice`
  library placement).
  """
  @spec offer?(GameState.t(), integer(), atom(), map(), map()) :: boolean()
  def offer?(state, id, dest, opts, ctx) do
    with %GameObject{} = obj <- state.objects[id],
         true <- Movement.from_zone_matches?(obj.zone, opts[:from], ctx) do
      case dest do
        :battlefield ->
          ZonePlan.offer?(obj.kind, obj.zone, :battlefield) and
            ExecutionContext.live_player?(
              state,
              ZonePlan.controller(obj.owner_id, nil, ctx[:controller_id], opts[:controller])
            )

        _ ->
          {to, pos} = Movement.non_bf_zone_dest(dest, obj.owner_id, opts)

          ZonePlan.offer?(obj.kind, obj.zone, to) and
            (pos != :owner_choice or ExecutionContext.live_player?(state, obj.owner_id))
      end
    else
      _ -> false
    end
  end

  @doc """
  Resolves `{owner_id, object_id}` entries eligible for `:owner_choice` library placement,
  grouped in APNAP order via `Preme.Effects.ZonePlan.owner_order/2`.
  """
  @spec owner_choices(GameState.t(), term(), map(), map(), map()) :: [{term(), integer()}]
  def owner_choices(state, subj, opts, ctx, env) do
    opts = Map.put(opts, :from, Movement.effective_move_from(subj, opts))

    items =
      for id <- Eval.resolve_objects_tracking_zone_change(state, subj, ctx, env),
          offer?(state, id, :library, opts, ctx),
          do: {state.objects[id].owner_id, id}

    ZonePlan.owner_order(items, GameState.apnap_order(state, include_lost?: false))
  end

  @doc """
  Returns `true` when `owner` is still live and `id` still exists in `state.objects`.
  """
  @spec pending?(GameState.t(), term(), integer()) :: boolean()
  def pending?(state, owner, id) do
    ExecutionContext.live_player?(state, owner) and Map.has_key?(state.objects, id)
  end

  @doc """
  Builds `%Preme.Events.MoveZone{}` events for surviving `{owner_id, object_id, position}`
  library-placement choices.
  """
  @spec positioned(GameState.t(), [{term(), integer(), atom()}]) :: moves()
  def positioned(state, chosen) do
    for {owner, id, pos} <- chosen,
        pending?(state, owner, id),
        do: owner_move(id, owner, :library, %{position: pos})
  end

  @doc """
  Builds non-battlefield `%Preme.Events.MoveZone{}` events for player-chosen `entries`,
  omitting entries whose chooser departed or whose object no longer exists.
  """
  @spec chosen(GameState.t(), [entry()], atom(), map()) :: moves()
  def chosen(state, entries, dest, opts) do
    for entry <- entries,
        {_, id} <- live_entry(state, entry),
        %GameObject{owner_id: owner} <- [state.objects[id]],
        do: owner_move(id, owner, dest, opts)
  end

  @doc """
  Builds non-battlefield `%Preme.Events.MoveZone{}` events for directly resolved objects
  matching the effective `:from` constraint, populating `enters_with_counters` and (for linked
  enter/leave exile abilities per CR 607.2a) `link_to_source_id`.
  """
  @spec direct(GameState.t(), term(), atom(), map(), map(), map(), map()) :: moves()
  def direct(state, subj, dest, opts, counters, ctx, env) do
    from = Movement.effective_move_from(subj, opts)

    for id <- Eval.resolve_objects_tracking_zone_change(state, subj, ctx, env),
        %GameObject{owner_id: owner, zone: zone} <- [state.objects[id]],
        Movement.from_zone_matches?(zone, from, ctx) do
      move = owner_move(id, owner, dest, opts)

      %{
        move
        | link_to_source_id: linked_exile_source(state, dest, ctx),
          enters_with_counters: counters
      }
    end
  end

  defp owner_move(id, owner, dest, opts) do
    {to, pos} = Movement.non_bf_zone_dest(dest, owner, opts)
    %Events.MoveZone{object_id: id, to: to, controller_id: owner, reason: :effect, position: pos}
  end

  @doc """
  Builds battlefield-entry `%Preme.Events.MoveZone{}` events for `entries` not already on
  `:battlefield` that satisfy `spec.from_req` and resolve to a live entering controller
  (CR 110.2a).
  """
  @spec battlefield(GameState.t(), [entry()], map()) :: moves()
  def battlefield(state, entries, spec) do
    for entry <- entries,
        {chooser, id} <- live_entry(state, entry),
        %GameObject{zone: zone, owner_id: owner} <- [state.objects[id]],
        zone != :battlefield,
        Movement.from_zone_matches?(zone, spec.from_req, %{controller_id: spec.effect_ctrl}),
        ctrl = ZonePlan.controller(owner, chooser, spec.effect_ctrl, spec.ctrl_mode),
        ExecutionContext.live_player?(state, ctrl) do
      %Events.MoveZone{
        object_id: id,
        to: :battlefield,
        controller_id: ctrl,
        reason: :effect,
        position: :bottom,
        enters_tapped?: spec.tapped?,
        enters_with_counters: spec.counters,
        entering_effects: spec.entering_effects
      }
    end
  end

  defp live_entry(state, {pid, _} = entry) do
    if ExecutionContext.live_player?(state, pid), do: [entry], else: []
  end

  defp live_entry(_, id), do: [{nil, id}]

  # CR 607.2a. Pair an enter trigger with its linked leave trigger. A source
  # that already left cannot acquire a link, even if the card has returned.
  defp linked_exile_source(state, :exile, %{source_object_id: src, triggering_event: event}) do
    case event do
      %Events.MoveZone{to: :battlefield, new_object_id: ^src} -> linked_enter_source(state, src)
      %Events.CreateToken{object_ids: [^src]} -> linked_enter_source(state, src)
      _ -> nil
    end
  end

  defp linked_exile_source(_, _, _), do: nil

  defp linked_enter_source(state, src) do
    if match?(%GameObject{zone: :battlefield}, state.objects[src]) and
         Enum.any?(Characteristics.get!(state, src).abilities, fn
           %{event: :leaves_battlefield, effect: {:move_zone, {:linked_exiled, :self}, _, _}} ->
             true

           _ ->
             false
         end),
       do: src
  end
end
