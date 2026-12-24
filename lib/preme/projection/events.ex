defmodule Preme.Projection.Events do
  @moduledoc """
  Per-viewer event filtering and hidden-information redaction for player-facing
  game logs (CR 400.2, CR 401.5, CR 406.3, CR 701.20, CR 708.5).

  Transforms raw `%Preme.Events.*{}` structs emitted by a single engine
  transition (`before_state -> after_state`) into allowlisted plain maps
  (`%{type: atom(), actor_player_id: Player.id() | nil, ...}`) containing zero
  structs and zero internal identifiers (`entity_id`, `lki_snapshot`,
  `stack_data`, `definition_id`, etc.). Internal engine bookkeeping events are
  omitted.

  ## Pipeline and shared preparation

  Callers projecting one transition for multiple viewers (players plus
  `:spectator`) should use `prepare/3`, which computes the transition-wide
  `Preme.Characteristics` snapshots, ceased-object set, event OID-to-entity
  index, and (when needed) library tracking tables once, returning a closure
  that builds an isolated visibility context per viewer. `filter/4` is the
  single-viewer convenience entry point.

  ## Sequential visibility tracking

  Within a single transition, events are folded in emission order so mid-action
  visibility changes are respected accurately:

    * Initial visibility comes from `Preme.Projection.View.event_context_info/3`
      on `before_state` and `after_state`. Live `after_state` objects in
      viewer-visible zones (or entering the battlefield) enter
      `after_public_oids`, while hidden-zone objects exposed only by
      `after_state.pending_prompt` are staged until authorized by `CardsShown`.
    * `CardsShown` expands visible entity and prompt object IDs for authorized
      viewers (`:spectator` is authorized only when every player in `turn_order`
      is listed) (CR 701.20a).
    * `ShuffleLibrary`, `LibraryTopPut`, `LibraryBottomPut`, `ScryCompleted`,
      `SurveilCompleted`, and library-to-library `MoveZone` revoke prior
      reveal, look, and top-of-library authorization for affected library cards
      (CR 701.20d, CR 701.24a).
    * Mid-transition public zone moves and object creations register transient
      visible object IDs so later events in the same transition can still
      reference them, while destination object IDs that immediately cease to
      exist (`CeaseToExist`) are suppressed (CR 704.5d).

  ## Redaction rules

    * Card references (`t:card_ref/0`) omit hidden identities and redact new
      hidden-zone object IDs (for example, another player's hand on `DrawCard`).
    * Face-down spells and permanents expose their face-up identity only to
      their controller (CR 708.5); foretold cards in exile expose their identity
      only to their owner (CR 702.143a); other face-down exiled cards hide
      their identity from all viewers (CR 406.3).
    * Target references (`t:target_ref/0`) redact both `object_id` and `name`
      to `nil` whenever the targeted object is not visible to the viewer.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Projection.Details
  alias Preme.Projection.View
  alias Preme.Zones

  @typedoc """
  Viewer perspective for event filtering: a player ID or `:spectator`.

  A player sees public zones, their own hand, their own prompts, cards shown to
  them, face-down objects they control, and cards they foretold. `:spectator`
  sees only public zones and information revealed to every player in
  `turn_order`.
  """
  @type viewer :: Player.id() | :spectator

  @typedoc """
  Redaction-safe card reference included in filtered events.

  `object_id` is `nil` when the card's identity is known to the viewer (for
  example via a reveal) but its object ID in a hidden zone must remain hidden.
  """
  @type card_ref :: %{
          object_id: GameObject.object_id() | nil,
          name: String.t()
        }

  @typedoc """
  Redaction-safe target reference for spells, abilities, combat, damage, and
  attachments.

  Object targets outside the viewer's visible object set have both `object_id`
  and `name` redacted to `nil`.
  """
  @type target_ref ::
          %{kind: :object, object_id: GameObject.object_id() | nil, name: String.t() | nil}
          | %{kind: :player, player_id: Player.id()}

  @typedoc """
  Allowlisted plain map emitted for one player-facing event.

  Every map contains `:type` (snake-case event tag) and `:actor_player_id`
  (`Player.id() | nil`), along with event-specific plain data fields and no
  structs or internal engine IDs.
  """
  @type filtered_event :: %{required(:type) => atom(), optional(atom()) => term()}

  @doc """
  Filters raw `events` emitted by a single transition
  (`before_state -> after_state`) for `viewer` (a player ID or `:spectator`).

  Returns a list of allowlisted `t:filtered_event/0` maps in emission order,
  omitting internal bookkeeping events and redacting any card identities,
  object IDs, or target references `viewer` is not permitted to see. Returns
  `[]` immediately when `events` is empty.

  When filtering the same transition for multiple viewers, prefer `prepare/3`
  so transition-wide snapshots and indexes are computed only once.
  """
  @spec filter([Events.event()], GameState.t(), GameState.t(), viewer()) :: [filtered_event()]
  def filter([], _before_state, _after_state, _viewer), do: []

  def filter(events, %GameState{} = before_state, %GameState{} = after_state, viewer)
      when is_list(events) do
    prepare(events, before_state, after_state).(viewer)
  end

  # Events whose `advance_ctx_before/2` clauses consult `before_library_oids` or `library_eids`.
  # `prepare/3` skips precomputing those library maps when none of these structs appear in a
  # transition. Keep in sync with `advance_ctx_before/2` below (ratcheted by
  # `engine_cache_ratchets_test.exs`).
  @library_tracking_events [Events.ShuffleLibrary, Events.SurveilCompleted]

  # Test-ratchet accessor verifying `@library_tracking_events` covers every library-map reader.
  @doc false
  def library_tracking_events, do: @library_tracking_events

  @doc """
  Precomputes viewer-independent transition data for `events`
  (`before_state -> after_state`) and returns a `(viewer -> [filtered_event()])`
  filter closure.

  Sharing this preparation across all viewers avoids repeating
  `Preme.Characteristics.snapshot/1`, ceased-object scanning, event
  OID-to-entity indexing, and library tracking setup once per viewer. Each
  invocation of the returned closure still builds a fresh visibility context
  via `Preme.Projection.View.event_context_info/3` so viewer perspectives never
  bleed across calls.

  Returns a constant empty-list closure without taking snapshots when `events`
  is empty.
  """
  @spec prepare([Events.event()], GameState.t(), GameState.t()) :: (viewer() ->
                                                                      [filtered_event()])
  def prepare([], _, _), do: fn _viewer -> [] end

  def prepare(events, before_state, after_state) do
    needs_lib_tracking? =
      Enum.any?(events, fn ev -> is_struct(ev) and ev.__struct__ in @library_tracking_events end)

    shared = %{
      before_state: before_state,
      after_state: after_state,
      before_snap: Characteristics.snapshot(before_state),
      after_snap: Characteristics.snapshot(after_state),
      turn_order: after_state.turn_order,
      ceased_oids: collect_ceased_oids(events),
      before_library_oids:
        if(needs_lib_tracking?, do: collect_before_library_oids(before_state), else: %{}),
      library_eids: if(needs_lib_tracking?, do: collect_library_eids(before_state), else: %{}),
      event_oid_to_eid: Enum.reduce(events, %{}, &add_event_oid_to_eid/2)
    }

    fn viewer ->
      ctx = build_context(shared, viewer)
      {filtered, _final_ctx} = Enum.flat_map_reduce(events, ctx, &step_filter_event/2)
      filtered
    end
  end

  # --- Visibility context construction ---

  # Builds the per-viewer visibility state for one transition fold:
  # - `before_visible_oids`: OIDs visible in `before_state` (zones, prompts, entering battlefield)
  # - `after_public_oids`: live `after_state` OIDs in viewer-visible zones or entering battlefield
  # - `after_hidden_by_eid`: hidden-zone prompt OIDs from `before_state`, staged until `CardsShown`
  # - `transient_before_oids`: mid-transition public OIDs created or moved before `after_state`
  # - `shown_after_oids`: `after_hidden_by_eid` OIDs unlocked by an authorized `CardsShown`
  # - `prev_allowed_oids`: `before_visible_oids U transient_before_oids` (valid pre-move OIDs)
  # - `allowed_oids`: union of all currently authorized visible OIDs
  # - `shown_eids` / `authorized_eids`: entity IDs revealed or authorized during the transition
  defp build_context(shared, viewer) do
    %{
      before_state: before_state,
      after_state: after_state,
      before_snap: before_snap,
      after_snap: after_snap
    } = shared

    before_info = View.event_context_info(before_state, before_snap, viewer)
    after_info = View.event_context_info(after_state, after_snap, viewer)

    before_entering_bf = Details.entering_battlefield_oids(before_state)
    after_entering_bf = Details.entering_battlefield_oids(after_state)

    before_visible_oids =
      before_info.visible_oids
      |> then(&collect_prompt_oids(before_info.pending_prompt, &1))
      |> MapSet.union(before_entering_bf)

    after_prompt_oids = collect_prompt_oids(after_info.pending_prompt, MapSet.new())

    after_visible_oids =
      after_info.visible_oids
      |> MapSet.union(after_prompt_oids)
      |> MapSet.union(after_entering_bf)

    {after_public_oids, after_hidden_by_eid} =
      partition_after_visible_oids(
        after_visible_oids,
        %{
          before_state: before_state,
          after_state: after_state,
          before_objects: before_state.objects,
          after_objects: after_state.objects,
          viewer: viewer,
          event_oid_to_eid: shared.event_oid_to_eid,
          entering_bf: after_entering_bf,
          prompt_oids: after_prompt_oids
        }
      )

    allowed_oids = MapSet.union(before_visible_oids, after_public_oids)

    authorized_eids =
      collect_authorized_eids(before_state, after_state, before_visible_oids, MapSet.new())

    Map.merge(shared, %{
      viewer: viewer,
      before_visible_oids: before_visible_oids,
      after_public_oids: after_public_oids,
      after_hidden_by_eid: after_hidden_by_eid,
      transient_before_oids: MapSet.new(),
      shown_after_oids: MapSet.new(),
      prev_allowed_oids: before_visible_oids,
      allowed_oids: allowed_oids,
      shown_eids: MapSet.new(),
      authorized_eids: authorized_eids,
      before_name_overrides: before_info.name_overrides,
      after_name_overrides: after_info.name_overrides
    })
  end

  # Collects OIDs that ceased to exist during the transition (CR 704.5d) so `visible_new_oid/3`
  # does not expose a dangling destination OID for a token or copy that vanished immediately.
  defp collect_ceased_oids(events) do
    Enum.reduce(events, MapSet.new(), fn
      %Events.CeaseToExist{object_id: oid}, acc when is_integer(oid) -> MapSet.put(acc, oid)
      _, acc -> acc
    end)
  end

  # Partitions `after_visible_oids` so only live objects in viewer-visible zones (or entering the
  # battlefield) enter `after_public_oids`. Hidden-zone OIDs exposed only via `after_state`'s
  # pending prompt (and already present in `before_state`) are staged in `after_hidden_by_eid`
  # so they remain hidden prior to an authorized `CardsShown` and can be invalidated by shuffles.
  # Non-live OIDs (such as LKI references in prompts) and newly exposed top-of-library OIDs are
  # intentionally excluded from both sets.
  defp partition_after_visible_oids(after_visible_oids, info) do
    Enum.reduce(after_visible_oids, {MapSet.new(), %{}}, fn oid, acc ->
      partition_one_after_oid(Map.get(info.after_objects, oid), oid, info, acc)
    end)
  end

  defp partition_one_after_oid(%GameObject{zone: zone}, oid, info, {pub, hid}) do
    cond do
      zone_visible_to?(zone, info.viewer) or MapSet.member?(info.entering_bf, oid) ->
        {MapSet.put(pub, oid), hid}

      MapSet.member?(info.prompt_oids, oid) and Map.has_key?(info.before_objects, oid) ->
        {pub, index_hidden_oid(hid, lookup_oid_to_eid(info, oid), oid)}

      true ->
        {pub, hid}
    end
  end

  defp partition_one_after_oid(nil, _oid, _info, {pub, hid}) do
    {pub, hid}
  end

  defp index_hidden_oid(hid_acc, eid, oid) when is_integer(eid) do
    Map.update(hid_acc, eid, [oid], &[oid | &1])
  end

  defp index_hidden_oid(hid_acc, _eid, _oid), do: hid_acc

  defp refresh_allowed_oids(ctx) do
    prev_allowed = MapSet.union(ctx.before_visible_oids, ctx.transient_before_oids)

    allowed =
      prev_allowed
      |> MapSet.union(ctx.after_public_oids)
      |> MapSet.union(ctx.shown_after_oids)

    %{ctx | prev_allowed_oids: prev_allowed, allowed_oids: allowed}
  end

  defp refresh_allowed_oids(ctx, extra_oids) do
    base = refresh_allowed_oids(ctx)
    %{base | allowed_oids: MapSet.union(base.allowed_oids, extra_oids)}
  end

  # --- Sequential visibility tracking ---

  # Advances visibility in three phases per event:
  # 1. `advance_ctx_before/2` applies reveals (`CardsShown`) and library invalidations first.
  # 2. `current_event_extra_oids/2` exposes the event's own newly created/moved OID for
  #    `filter_one/2` without adding it to `prev_allowed_oids`.
  # 3. `advance_ctx_after/2` promotes persistent authorizations and transient OIDs for later events.
  defp step_filter_event(ev, ctx) do
    ctx_before = advance_ctx_before(ev, ctx)
    extra_oids = current_event_extra_oids(ev, ctx_before)

    ctx_for_filter =
      if MapSet.size(extra_oids) == 0,
        do: ctx_before,
        else: refresh_allowed_oids(ctx_before, extra_oids)

    out = Enum.map(filter_one(ev, ctx_for_filter), &Map.put(&1, :actor_player_id, actor(&1)))
    {out, advance_ctx_after(ev, ctx_before)}
  end

  defp actor(%{type: :turn_started, active_player_id: id}), do: id
  defp actor(%{type: :control_changed, to: id}), do: id

  defp actor(%{type: type})
       when type in [:destroy_permanent, :counter_stack_object, :deal_damage], do: nil

  defp actor(e), do: e[:player_id] || e[:controller_id]

  # CR 701.20a: Showing or revealing cards authorizes those entity IDs for matching viewers
  # and unlocks any matching hidden-zone prompt OIDs staged in `after_hidden_by_eid`.
  defp advance_ctx_before(%Events.CardsShown{entity_ids: eids, viewers: viewers}, ctx) do
    if viewer_authorized?(ctx.viewer, viewers, ctx.turn_order) do
      shown = Enum.reduce(eids, ctx.shown_eids, &MapSet.put(&2, &1))
      auth = Enum.reduce(eids, ctx.authorized_eids, &MapSet.put(&2, &1))

      exposed_oids =
        Enum.reduce(eids, ctx.shown_after_oids, fn eid, acc ->
          ctx.after_hidden_by_eid
          |> Map.get(eid, [])
          |> Enum.reduce(acc, &MapSet.put(&2, &1))
        end)

      %{ctx | shown_eids: shown, authorized_eids: auth, shown_after_oids: exposed_oids}
      |> refresh_allowed_oids()
    else
      ctx
    end
  end

  # CR 701.20d / CR 701.24a: Shuffling or reordering library cards ends any prior
  # reveal/look/top-of-library authorization for those cards.
  defp advance_ctx_before(%Events.ShuffleLibrary{player_id: pid}, ctx) do
    lib_eids = Map.get(ctx.library_eids, pid, MapSet.new())
    lib_before_oids = Map.get(ctx.before_library_oids, pid, MapSet.new())

    lib_transient_oids =
      Enum.reduce(lib_eids, MapSet.new(), fn eid, acc ->
        ctx.after_hidden_by_eid
        |> Map.get(eid, [])
        |> Enum.reduce(acc, &MapSet.put(&2, &1))
      end)

    invalidate_library_cards(ctx, MapSet.union(lib_before_oids, lib_transient_oids), lib_eids)
  end

  defp advance_ctx_before(%Events.LibraryBottomPut{object_ids: oids}, ctx) when is_list(oids) do
    invalidate_library_oids(ctx, oids)
  end

  defp advance_ctx_before(%Events.LibraryTopPut{object_ids: oids}, ctx) when is_list(oids) do
    invalidate_library_oids(ctx, oids)
  end

  defp advance_ctx_before(%Events.ScryCompleted{top: top_ids, bottom: bottom_ids}, ctx) do
    invalidate_library_oids(ctx, List.wrap(top_ids) ++ List.wrap(bottom_ids))
  end

  # CR 701.25a: Surveiled cards kept on top return to hidden library positions. Cards sent to
  # the graveyard normally had their entity IDs removed from `library_eids` by the preceding
  # `MoveZone`, so only cards redirected back into the library by a replacement remain in
  # `library_eids` and need their authorization revoked.
  defp advance_ctx_before(
         %Events.SurveilCompleted{player_id: pid, top: top_ids, graveyard: gy_ids},
         ctx
       ) do
    lib_eids = Map.get(ctx.library_eids, pid, MapSet.new())

    gy_in_lib =
      Enum.filter(List.wrap(gy_ids), fn oid ->
        eid = lookup_oid_to_eid(ctx, oid)
        is_integer(eid) and MapSet.member?(lib_eids, eid)
      end)

    invalidate_library_oids(ctx, List.wrap(top_ids) ++ gy_in_lib)
  end

  defp advance_ctx_before(_ev, ctx), do: ctx

  defp invalidate_library_oids(ctx, oids) do
    oid_set = MapSet.new(oids)

    eid_set =
      Enum.reduce(oids, MapSet.new(), fn oid, acc ->
        case lookup_oid_to_eid(ctx, oid) do
          eid when is_integer(eid) -> MapSet.put(acc, eid)
          _ -> acc
        end
      end)

    invalidate_library_cards(ctx, oid_set, eid_set)
  end

  defp invalidate_library_cards(ctx, oid_set, eid_set) do
    %{
      ctx
      | shown_eids: MapSet.difference(ctx.shown_eids, eid_set),
        authorized_eids: MapSet.difference(ctx.authorized_eids, eid_set),
        before_visible_oids: MapSet.difference(ctx.before_visible_oids, oid_set),
        transient_before_oids: MapSet.difference(ctx.transient_before_oids, oid_set),
        shown_after_oids: MapSet.difference(ctx.shown_after_oids, oid_set)
    }
    |> refresh_allowed_oids()
  end

  # Moving a card within or between libraries hides its position and revokes prior authorization.
  defp advance_ctx_after(
         %Events.MoveZone{
           from: {:library, _} = from,
           to: {:library, _} = to,
           object_id: oid,
           new_object_id: new_oid,
           entity_id: eid
         },
         ctx
       ) do
    oids = Enum.uniq(Enum.filter([oid, new_oid], &is_integer/1))

    %{ctx | library_eids: update_library_eids_move(ctx.library_eids, from, to, eid)}
    |> invalidate_library_oids(oids)
  end

  # Face-up moves into or out of viewer-visible zones authorize the card's entity ID, while
  # non-ceased destination OIDs in visible zones enter `transient_before_oids` for later events.
  defp advance_ctx_after(
         %Events.MoveZone{
           from: from,
           to: to,
           new_object_id: new_oid,
           entity_id: eid,
           lki_snapshot: lki
         } = ev,
         ctx
       ) do
    fd? = Events.MoveZone.meta(ev, :face_down?, false)
    lki_fd? = match?(%{face_down?: true}, lki)

    auth =
      if is_integer(eid) and
           ((not fd? and zone_visible_to?(to, ctx.viewer)) or
              (not lki_fd? and zone_visible_to?(from, ctx.viewer))),
         do: MapSet.put(ctx.authorized_eids, eid),
         else: ctx.authorized_eids

    trans =
      case visible_new_oid(ctx, to, new_oid) do
        oid when is_integer(oid) -> MapSet.put(ctx.transient_before_oids, oid)
        nil -> ctx.transient_before_oids
      end

    %{
      ctx
      | library_eids: update_library_eids_move(ctx.library_eids, from, to, eid),
        authorized_eids: auth,
        transient_before_oids: trans
    }
    |> refresh_allowed_oids()
  end

  defp advance_ctx_after(
         %Events.DrawCard{player_id: pid, entity_id: eid},
         ctx
       ) do
    auth =
      if pid == ctx.viewer and is_integer(eid),
        do: MapSet.put(ctx.authorized_eids, eid),
        else: ctx.authorized_eids

    %{
      ctx
      | library_eids: remove_library_eid(ctx.library_eids, pid, eid),
        authorized_eids: auth
    }
  end

  defp advance_ctx_after(
         %Events.DiscardCard{player_id: pid, entity_id: eid, move: %Events.MoveZone{} = mz},
         ctx
       ) do
    eff_eid = eid || mz.entity_id
    hidden_dest? = mz.shuffle_after? or match?({:library, _}, mz.to)

    auth =
      if is_integer(eff_eid) and not hidden_dest? and
           (pid == ctx.viewer or zone_visible_to?(mz.to, ctx.viewer)),
         do: MapSet.put(ctx.authorized_eids, eff_eid),
         else: ctx.authorized_eids

    %{
      ctx
      | library_eids: update_library_eids_move(ctx.library_eids, mz.from, mz.to, eff_eid),
        authorized_eids: auth
    }
  end

  defp advance_ctx_after(
         %Events.PlayLand{new_object_id: new_oid, entity_id: eid, move: %Events.MoveZone{} = mz},
         ctx
       ) do
    eff_eid = eid || mz.entity_id
    auth = maybe_put_eid(ctx.authorized_eids, eff_eid)

    trans =
      case visible_new_oid(ctx, mz.to, new_oid) do
        oid when is_integer(oid) -> MapSet.put(ctx.transient_before_oids, oid)
        nil -> ctx.transient_before_oids
      end

    %{
      ctx
      | library_eids: update_library_eids_move(ctx.library_eids, mz.from, mz.to, eff_eid),
        authorized_eids: auth,
        transient_before_oids: trans
    }
    |> refresh_allowed_oids()
  end

  defp advance_ctx_after(%Events.PlayLand{entity_id: eid}, ctx) do
    %{ctx | authorized_eids: maybe_put_eid(ctx.authorized_eids, eid)}
  end

  # CR 708.5: A face-down spell on the stack authorizes its face-up entity ID only for its caster.
  defp advance_ctx_after(
         %Events.CastSpell{object_id: oid, entity_id: eid, player_id: caster_id},
         ctx
       ) do
    if not event_oid_face_down?(ctx, oid) or ctx.viewer == caster_id do
      %{ctx | authorized_eids: maybe_put_eid(ctx.authorized_eids, eid)}
    else
      ctx
    end
  end

  defp advance_ctx_after(%Events.CreateToken{object_ids: oids, entity_ids: eids}, ctx) do
    auth = Enum.reduce(List.wrap(eids), ctx.authorized_eids, &maybe_put_eid(&2, &1))
    trans = Enum.reduce(List.wrap(oids), ctx.transient_before_oids, &maybe_put_eid(&2, &1))
    %{ctx | authorized_eids: auth, transient_before_oids: trans} |> refresh_allowed_oids()
  end

  defp advance_ctx_after(%Events.CreateEmblem{object_id: oid, entity_id: eid}, ctx) do
    %{
      ctx
      | authorized_eids: maybe_put_eid(ctx.authorized_eids, eid),
        transient_before_oids: maybe_put_eid(ctx.transient_before_oids, oid)
    }
    |> refresh_allowed_oids()
  end

  defp advance_ctx_after(
         %Events.CreateSpellCopy{object: %GameObject{object_id: oid, entity_id: eid}},
         ctx
       ) do
    %{
      ctx
      | authorized_eids: maybe_put_eid(ctx.authorized_eids, eid),
        transient_before_oids: maybe_put_eid(ctx.transient_before_oids, oid)
    }
    |> refresh_allowed_oids()
  end

  defp advance_ctx_after(%Events.PutAbilityOnStack{stack_object_id: oid}, ctx) do
    %{ctx | transient_before_oids: maybe_put_eid(ctx.transient_before_oids, oid)}
    |> refresh_allowed_oids()
  end

  defp advance_ctx_after(%Events.TriggerStacked{stack_object_id: oid}, ctx) do
    %{ctx | transient_before_oids: maybe_put_eid(ctx.transient_before_oids, oid)}
    |> refresh_allowed_oids()
  end

  defp advance_ctx_after(_ev, ctx), do: ctx

  # --- OID-to-entity index and library tracking ---

  defp maybe_put_eid(set, eid) when is_integer(eid), do: MapSet.put(set, eid)
  defp maybe_put_eid(set, _), do: set

  defp lookup_oid_to_eid(ctx, oid) when is_integer(oid) do
    case Map.fetch(ctx.event_oid_to_eid, oid) do
      {:ok, eid} ->
        eid

      :error ->
        object_eid(ctx.after_state.objects, oid) ||
          object_eid(ctx.before_state.objects, oid) ||
          Preme.ObjectInfo.entity_id(ctx.before_state, oid) ||
          Preme.ObjectInfo.entity_id(ctx.after_state, oid)
    end
  end

  defp lookup_oid_to_eid(_ctx, _oid), do: nil

  defp object_eid(objects, oid) do
    case Map.get(objects, oid) do
      %GameObject{entity_id: eid} when is_integer(eid) -> eid
      _ -> nil
    end
  end

  defp add_event_oid_to_eid(
         %Events.MoveZone{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc
    |> maybe_put_oid_eid(old_oid, eid)
    |> maybe_put_oid_eid(new_oid, eid)
  end

  defp add_event_oid_to_eid(
         %Events.DrawCard{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc
    |> maybe_put_oid_eid(old_oid, eid)
    |> maybe_put_oid_eid(new_oid, eid)
  end

  defp add_event_oid_to_eid(
         %Events.DiscardCard{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc
    |> maybe_put_oid_eid(old_oid, eid)
    |> maybe_put_oid_eid(new_oid, eid)
  end

  defp add_event_oid_to_eid(
         %Events.PlayLand{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc
    |> maybe_put_oid_eid(old_oid, eid)
    |> maybe_put_oid_eid(new_oid, eid)
  end

  defp add_event_oid_to_eid(_ev, acc), do: acc

  defp maybe_put_oid_eid(acc, oid, eid) when is_integer(oid), do: Map.put(acc, oid, eid)
  defp maybe_put_oid_eid(acc, _oid, _eid), do: acc

  defp collect_before_library_oids(state) do
    Map.new(state.turn_order, fn pid ->
      {pid, MapSet.new(Zones.ids(state, {:library, pid}))}
    end)
  end

  defp collect_library_eids(state) do
    Map.new(state.turn_order, fn pid ->
      {pid, player_library_eids(state, pid)}
    end)
  end

  defp player_library_eids(state, pid) do
    state
    |> Zones.ids({:library, pid})
    |> Enum.reduce(MapSet.new(), fn oid, acc ->
      case Map.get(state.objects, oid) do
        %GameObject{entity_id: eid} when is_integer(eid) -> MapSet.put(acc, eid)
        _ -> acc
      end
    end)
  end

  defp update_library_eids_move(lib_map, _from, _to, _eid) when map_size(lib_map) == 0,
    do: lib_map

  defp update_library_eids_move(lib_map, from, to, eid) when is_integer(eid) do
    lib_map
    |> maybe_remove_library_zone(from, eid)
    |> maybe_add_library_zone(to, eid)
  end

  defp update_library_eids_move(lib_map, _from, _to, _eid), do: lib_map

  defp maybe_remove_library_zone(lib_map, {:library, pid}, eid),
    do: remove_library_eid(lib_map, pid, eid)

  defp maybe_remove_library_zone(lib_map, _zone, _eid), do: lib_map

  defp maybe_add_library_zone(lib_map, {:library, pid}, eid) do
    Map.update(lib_map, pid, MapSet.new([eid]), &MapSet.put(&1, eid))
  end

  defp maybe_add_library_zone(lib_map, _zone, _eid), do: lib_map

  defp remove_library_eid(lib_map, _pid, _eid) when map_size(lib_map) == 0, do: lib_map

  defp remove_library_eid(lib_map, pid, eid) when is_integer(eid) do
    Map.update(lib_map, pid, MapSet.new(), &MapSet.delete(&1, eid))
  end

  defp remove_library_eid(lib_map, _pid, _eid), do: lib_map

  # --- Projected OID extraction and name lookup ---

  # Test parity helper used to verify `Preme.Projection.View.event_context_info/3` collects
  # the exact same visible object IDs as a full `Preme.Projection.View.for_player/2` projection.
  @doc false
  @spec collect_projected_oids(map()) :: MapSet.t(GameObject.object_id())
  def collect_projected_oids(proj) do
    zone_objs =
      proj.battlefield ++
        Map.get(proj, :entering_battlefield, []) ++
        proj.stack ++
        proj.exile ++
        proj.command ++
        Enum.flat_map(Map.values(proj.players), &player_projected_objects/1)

    base =
      Enum.reduce(zone_objs, MapSet.new(), fn
        %{object_id: oid}, acc when is_integer(oid) -> MapSet.put(acc, oid)
        _, acc -> acc
      end)

    collect_prompt_oids(proj.pending_prompt, base)
  end

  defp player_projected_objects(p) do
    hand = if is_list(p.hand), do: p.hand, else: []

    top =
      case p.library do
        %{top: %{} = obj} -> [obj]
        _ -> []
      end

    hand ++ p.graveyard ++ top
  end

  defp collect_prompt_oids(nil, acc), do: acc

  defp collect_prompt_oids(prompt, acc) when is_map(prompt) do
    acc =
      case Map.get(prompt, :options) do
        opts when is_map(opts) -> walk_term_oids(opts, acc)
        _ -> acc
      end

    case Map.get(prompt, :source) do
      src when is_map(src) -> walk_term_oids(src, acc)
      _ -> acc
    end
  end

  defp collect_prompt_oids(_other, acc), do: acc

  defp walk_term_oids(%{object_id: oid} = map, acc) when is_integer(oid) do
    acc = MapSet.put(acc, oid)
    Enum.reduce(Map.values(map), acc, &walk_term_oids/2)
  end

  defp walk_term_oids(map, acc) when is_map(map) and not is_struct(map) do
    Enum.reduce(Map.values(map), acc, &walk_term_oids/2)
  end

  defp walk_term_oids(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &walk_term_oids/2)
  end

  defp walk_term_oids({:object, oid}, acc) when is_integer(oid), do: MapSet.put(acc, oid)
  defp walk_term_oids(_other, acc), do: acc

  defp current_event_extra_oids(
         %Events.MoveZone{to: to, new_object_id: new_oid},
         ctx
       ) do
    case visible_new_oid(ctx, to, new_oid) do
      oid when is_integer(oid) -> MapSet.new([oid])
      nil -> MapSet.new()
    end
  end

  defp current_event_extra_oids(%Events.CreateToken{object_ids: oids}, _ctx)
       when is_list(oids) do
    Enum.reduce(oids, MapSet.new(), &maybe_put_eid(&2, &1))
  end

  defp current_event_extra_oids(
         %Events.CreateSpellCopy{object: %GameObject{object_id: oid}},
         _ctx
       ) do
    maybe_put_eid(MapSet.new(), oid)
  end

  defp current_event_extra_oids(%Events.CreateEmblem{object_id: oid}, _ctx) do
    maybe_put_eid(MapSet.new(), oid)
  end

  defp current_event_extra_oids(%Events.PutAbilityOnStack{stack_object_id: oid}, _ctx) do
    maybe_put_eid(MapSet.new(), oid)
  end

  defp current_event_extra_oids(%Events.TriggerStacked{stack_object_id: oid}, _ctx) do
    maybe_put_eid(MapSet.new(), oid)
  end

  defp current_event_extra_oids(_ev, _ctx), do: MapSet.new()

  defp collect_authorized_eids(before_state, after_state, allowed_oids, shown_eids) do
    Enum.reduce(allowed_oids, shown_eids, fn oid, acc ->
      eid = lookup_entity_id(after_state, oid) || lookup_entity_id(before_state, oid)
      if is_integer(eid), do: MapSet.put(acc, eid), else: acc
    end)
  end

  defp lookup_entity_id(state, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{entity_id: eid} ->
        eid

      nil ->
        case Preme.ObjectInfo.record(state, oid) do
          %{entity_id: eid} -> eid
          _ -> nil
        end
    end
  end

  defp lookup_state_name(state, snap, overrides, oid) do
    case Map.fetch(overrides, oid) do
      {:ok, name} -> name
      :error -> lookup_object_or_lki_name(state, snap.chars, oid)
    end
  end

  defp lookup_object_or_lki_name(state, chars_map, oid) do
    case Map.fetch(state.objects, oid) do
      {:ok, obj} -> chars_display_name(obj, chars_map)
      :error -> lki_display_name(Preme.ObjectInfo.record(state, oid))
    end
  end

  defp chars_display_name(%GameObject{kind: :ability}, _chars_map), do: nil

  defp chars_display_name(%GameObject{object_id: oid}, chars_map) do
    case Map.get(chars_map, oid) do
      %Characteristics{name: name} when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  defp lki_display_name(%{kind: :ability}), do: nil

  defp lki_display_name(%{characteristics: %{name: name}})
       when is_binary(name) and name != "" do
    name
  end

  defp lki_display_name(_lki), do: nil

  # Checks whether `viewer` is permitted to see a `CardsShown` event targeting `viewers`.
  # `:spectator` is authorized only when every player in `turn_order` is included (public reveal).
  @doc false
  @spec viewer_authorized?(viewer(), [Player.id()], [Player.id()]) :: boolean()
  def viewer_authorized?(:spectator, viewers, turn_order) do
    turn_order != [] and Enum.all?(turn_order, &(&1 in viewers))
  end

  def viewer_authorized?(viewer, viewers, _turn_order), do: viewer in viewers

  # CR 400.2: Reports whether `zone` is inherently visible to `viewer` (public zones to everyone,
  # a hand only to its owner, and libraries to no viewer by default).
  @doc false
  @spec zone_visible_to?(Zones.zone_key() | nil, viewer()) :: boolean()
  def zone_visible_to?(nil, _viewer), do: false
  def zone_visible_to?(:battlefield, _viewer), do: true
  def zone_visible_to?(:stack, _viewer), do: true
  def zone_visible_to?(:exile, _viewer), do: true
  def zone_visible_to?(:command, _viewer), do: true
  def zone_visible_to?({:graveyard, _}, _viewer), do: true
  def zone_visible_to?({:hand, owner}, viewer), do: owner == viewer
  def zone_visible_to?({:library, _}, _viewer), do: false

  # --- Per-event filtering ---

  defp filter_one(%Events.StartingPlayerChosen{} = ev, _ctx) do
    [
      %{
        type: :starting_player_chosen,
        chooser_id: ev.chooser_id,
        starting_player_id: ev.starting_player_id,
        turn_order: ev.turn_order
      }
    ]
  end

  defp filter_one(%Events.MulliganDecision{} = ev, _ctx) do
    [
      %{
        type: :mulligan_decision,
        player_id: ev.player_id,
        decision: ev.decision,
        mulligans_taken: ev.mulligans_taken
      }
    ]
  end

  defp filter_one(%Events.TurnStarted{} = ev, _ctx) do
    [%{type: :turn_started, turn_number: ev.turn_number, active_player_id: ev.active_player_id}]
  end

  defp filter_one(%Events.PhaseChanged{phase: phase}, _ctx) do
    [%{type: :phase_changed, phase: phase}]
  end

  defp filter_one(%Events.StepChanged{phase: phase, step: step}, _ctx) do
    [%{type: :step_changed, phase: phase, step: step}]
  end

  defp filter_one(%Events.DrawCard{failed?: true, player_id: pid}, _ctx) do
    [%{type: :draw_card, player_id: pid, card: nil, failed?: true}]
  end

  defp filter_one(
         %Events.DrawCard{
           player_id: pid,
           object_id: old_oid,
           new_object_id: new_oid,
           entity_id: eid
         },
         ctx
       ) do
    visible? =
      pid == ctx.viewer or
        (is_integer(old_oid) and MapSet.member?(ctx.before_visible_oids, old_oid)) or
        (is_integer(eid) and MapSet.member?(ctx.shown_eids, eid))

    # Even when a non-drawing viewer knows which card was drawn (for example, a revealed top of
    # library or prior `CardsShown`), redact its new hand `object_id` to `nil` so hidden-zone IDs
    # cannot be correlated across transitions.
    card =
      if visible? do
        oid = if pid == ctx.viewer, do: visible_oid(ctx, new_oid), else: nil
        make_card_ref(oid, resolve_name(ctx, new_oid || old_oid, eid, nil))
      else
        nil
      end

    [%{type: :draw_card, player_id: pid, card: card, failed?: false}]
  end

  defp filter_one(%Events.MoveZone{} = ev, ctx) do
    prev_oid = visible_prev_oid(ctx, ev.object_id)
    new_oid = visible_new_oid(ctx, ev.to, ev.new_object_id)

    [
      %{
        type: :move_zone,
        card: move_zone_card_ref(ev, ctx, prev_oid, new_oid),
        from: ev.from,
        to: ev.to,
        previous_object_id: prev_oid,
        new_object_id: new_oid,
        position: ev.position,
        owner_id: ev.owner_id,
        controller_id: ev.controller_id,
        reason: ev.reason
      }
    ]
  end

  defp filter_one(%Events.PlayLand{} = ev, ctx) do
    oid = visible_oid(ctx, ev.new_object_id) || visible_oid(ctx, ev.object_id)
    lki = ev.move && ev.move.lki_snapshot
    name = resolve_name(ctx, ev.new_object_id || ev.object_id, ev.entity_id, lki)
    [%{type: :play_land, player_id: ev.player_id, card: make_card_ref(oid, name)}]
  end

  defp filter_one(%Events.DiscardCard{} = ev, ctx) do
    [
      %{
        type: :discard_card,
        player_id: ev.player_id,
        card: discard_card_ref(ev, ctx),
        reason: ev.reason
      }
    ]
  end

  defp filter_one(%Events.CardCycled{} = ev, ctx) do
    oid = visible_oid(ctx, ev.new_object_id) || visible_oid(ctx, ev.object_id)
    name = resolve_name(ctx, oid, ev.entity_id, nil)

    [
      %{
        type: :card_cycled,
        player_id: ev.player_id,
        card: make_card_ref(oid, name)
      }
    ]
  end

  # CR 708.5: Face-down spells expose their face-up card name only to their caster.
  defp filter_one(%Events.CastSpell{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)

    name =
      if event_oid_face_down?(ctx, ev.object_id) do
        if ctx.viewer == ev.player_id,
          do: resolve_face_up_name(ctx, ev.object_id, ev.entity_id),
          else: nil
      else
        resolve_name(ctx, ev.object_id, ev.entity_id, nil)
      end

    targets = lookup_stack_targets(ctx, ev.object_id)

    [
      %{
        type: :cast_spell,
        player_id: ev.player_id,
        card: make_card_ref(oid, name),
        targets: targets
      }
    ]
  end

  defp filter_one(%Events.ActivateAbility{} = ev, ctx) do
    targets =
      if is_integer(ev.stack_object_id),
        do: lookup_stack_targets(ctx, ev.stack_object_id),
        else: []

    [
      %{
        type: :activate_ability,
        player_id: ev.player_id,
        source: activate_ability_source_ref(ev, ctx),
        ability_id: ev.ability_id,
        line: ev.line,
        mana_ability?: is_nil(ev.stack_object_id),
        stack_object_id: visible_oid(ctx, ev.stack_object_id),
        targets: targets
      }
    ]
  end

  # CR 708.5: Face-down spells resolving from the stack redact their identity from non-casters.
  defp filter_one(%Events.ResolveSpell{} = ev, ctx) do
    oid = visible_oid(ctx, ev.new_object_id) || visible_oid(ctx, ev.object_id)
    fd? = event_oid_face_down?(ctx, ev.object_id) or event_oid_face_down?(ctx, ev.new_object_id)

    name =
      if fd? do
        if ctx.viewer == ev.player_id,
          do: resolve_face_up_name(ctx, ev.new_object_id || ev.object_id, ev.entity_id),
          else: nil
      else
        resolve_name(ctx, ev.object_id || ev.new_object_id, ev.entity_id, nil)
      end

    [%{type: :resolve_spell, player_id: ev.player_id, card: make_card_ref(oid, name)}]
  end

  defp filter_one(%Events.ResolveAbility{} = ev, ctx) do
    stack_oid = visible_prev_oid(ctx, ev.object_id)
    name = resolve_name(ctx, ev.object_id, nil, ev.lki_snapshot)

    [
      %{
        type: :resolve_ability,
        player_id: ev.player_id,
        card: make_card_ref(stack_oid, name),
        stack_object_id: stack_oid,
        ability_id: ev.ability_id,
        line: ev.line,
        fizzled?: ev.fizzled?
      }
    ]
  end

  defp filter_one(%Events.CounterStackObject{} = ev, ctx) do
    stack_oid = visible_prev_oid(ctx, ev.object_id)
    name = resolve_name(ctx, ev.object_id, nil, ev.lki_snapshot)

    [
      %{
        type: :counter_stack_object,
        card: make_card_ref(stack_oid, name),
        stack_object_id: stack_oid
      }
    ]
  end

  defp filter_one(%Events.CreateSpellCopy{object: %GameObject{} = obj}, ctx) do
    oid = visible_oid(ctx, obj.object_id)
    name = resolve_name(ctx, obj.object_id, obj.entity_id, nil)
    targets = extract_stack_data_targets(ctx, obj.stack_data)

    [
      %{
        type: :create_spell_copy,
        player_id: obj.controller_id,
        card: make_card_ref(oid, name),
        targets: targets
      }
    ]
  end

  defp filter_one(%Events.RetargetStackObject{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)
    name = resolve_name(ctx, ev.object_id, nil, nil)

    [
      %{
        type: :retarget_stack_object,
        card: make_card_ref(oid, name),
        new_targets: format_target_map(ctx, ev.new_targets)
      }
    ]
  end

  defp filter_one(%Events.TriggerQueued{} = ev, ctx) do
    source =
      resolve_trigger_source(
        ctx,
        ev.source_zone,
        ev.source_object_id,
        ev.source_entity_id,
        ev.source_name
      )

    [%{type: :trigger_queued, controller_id: ev.controller_id, source: source, line: ev.line}]
  end

  defp filter_one(%Events.TriggerStacked{} = ev, ctx) do
    source =
      resolve_trigger_source(
        ctx,
        ev.source_zone,
        ev.source_object_id,
        ev.source_entity_id,
        ev.source_name
      )

    targets = extract_stack_data_targets(ctx, ev.stack_data)

    [
      %{
        type: :trigger_stacked,
        controller_id: ev.controller_id,
        source: source,
        line: ev.line,
        stack_object_id: visible_oid(ctx, ev.stack_object_id),
        targets: targets
      }
    ]
  end

  defp filter_one(%Events.TriggerRemoved{} = ev, ctx) do
    source =
      resolve_trigger_source(ctx, nil, ev.source_object_id, ev.source_entity_id, ev.source_name)

    [
      %{
        type: :trigger_removed,
        controller_id: ev.controller_id,
        source: source,
        line: ev.line,
        reason: ev.reason
      }
    ]
  end

  defp filter_one(%Events.CardsShown{entity_ids: eids, viewers: viewers, reason: reason}, ctx) do
    cards =
      if viewer_authorized?(ctx.viewer, viewers, ctx.turn_order) do
        Enum.flat_map(eids, &resolve_shown_card_ref(ctx, &1))
      else
        nil
      end

    [
      %{
        type: :cards_shown,
        reason: reason,
        viewers: viewers,
        count: length(eids),
        cards: cards
      }
    ]
  end

  # CR 701.18 / CR 701.25: Scry, surveil, and library put events expose only counts, never the
  # ordered object IDs or card identities placed on top or bottom of a library.
  defp filter_one(%Events.ScryCompleted{} = ev, _ctx) do
    [
      %{
        type: :scry_completed,
        player_id: ev.player_id,
        looked_count: ev.looked_count,
        top_count: length(ev.top),
        bottom_count: length(ev.bottom)
      }
    ]
  end

  defp filter_one(%Events.SurveilCompleted{} = ev, _ctx) do
    [
      %{
        type: :surveil_completed,
        player_id: ev.player_id,
        looked_count: ev.looked_count,
        top_count: length(ev.top),
        graveyard_count: length(ev.graveyard)
      }
    ]
  end

  defp filter_one(
         %Events.LibraryBottomPut{player_id: pid, object_ids: oids, random?: rand?},
         _ctx
       ) do
    [%{type: :library_bottom_put, player_id: pid, count: length(oids), random?: rand?}]
  end

  defp filter_one(%Events.LibraryTopPut{player_id: pid, object_ids: oids}, _ctx) do
    [%{type: :library_top_put, player_id: pid, count: length(oids)}]
  end

  defp filter_one(%Events.ShuffleLibrary{player_id: pid}, _ctx) do
    [%{type: :shuffle_library, player_id: pid}]
  end

  defp filter_one(%Events.DeclareAttackers{player_id: pid, attackers: attackers}, ctx) do
    entries =
      attackers
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {aid, target} ->
        %{
          attacker: combatant_ref(ctx, aid),
          target: format_target_ref(ctx, target)
        }
      end)

    [%{type: :declare_attackers, player_id: pid, attackers: entries}]
  end

  defp filter_one(%Events.DeclareBlockers{player_id: pid, blockers: blockers}, ctx) do
    entries =
      for {bid, aids} <- Enum.sort_by(blockers, &elem(&1, 0)),
          aid <- aids do
        %{
          blocker: combatant_ref(ctx, bid),
          attacker: combatant_ref(ctx, aid)
        }
      end

    [%{type: :declare_blockers, player_id: pid, blockers: entries}]
  end

  defp filter_one(%Events.DealDamage{} = ev, ctx) do
    src_oid = visible_oid(ctx, ev.source_id)
    src_name = resolve_name(ctx, ev.source_id, nil, nil)

    [
      %{
        type: :deal_damage,
        source: make_card_ref(src_oid, src_name),
        target: format_target_ref(ctx, ev.target),
        amount: ev.amount,
        combat?: ev.combat?,
        excess: ev.excess
      }
    ]
  end

  defp filter_one(%Events.LifeChange{} = ev, _ctx) do
    [
      %{
        type: :life_change,
        player_id: ev.player_id,
        delta: ev.delta,
        new_life: ev.new_life,
        reason: ev.reason
      }
    ]
  end

  defp filter_one(%kind{object_id: id}, ctx) when kind in [Events.PhaseIn, Events.PhaseOut] do
    type = if kind == Events.PhaseIn, do: :phase_in, else: :phase_out
    [%{type: type, card: make_card_ref(visible_oid(ctx, id), resolve_name(ctx, id, nil, nil))}]
  end

  defp filter_one(%Events.TapPermanent{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)

    [
      %{
        type: :tap_permanent,
        player_id: ev.player_id,
        card: make_card_ref(oid, resolve_name(ctx, ev.object_id, nil, nil)),
        changed?: ev.changed?
      }
    ]
  end

  defp filter_one(%Events.UntapPermanent{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)

    [
      %{
        type: :untap_permanent,
        player_id: ev.player_id,
        card: make_card_ref(oid, resolve_name(ctx, ev.object_id, nil, nil)),
        changed?: ev.changed?
      }
    ]
  end

  defp filter_one(%Events.DestroyPermanent{} = ev, ctx) do
    oid = visible_oid(ctx, ev.new_object_id) || visible_oid(ctx, ev.object_id)
    name = resolve_name(ctx, ev.object_id, nil, ev.lki_snapshot)
    [%{type: :destroy_permanent, card: make_card_ref(oid, name), reason: ev.reason}]
  end

  defp filter_one(%Events.RegeneratePermanent{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)
    name = resolve_name(ctx, ev.object_id, nil, nil)
    [%{type: :regenerate_permanent, card: make_card_ref(oid, name)}]
  end

  defp filter_one(%Events.ControlChanged{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)

    [
      %{
        type: :control_changed,
        card: make_card_ref(oid, resolve_name(ctx, ev.object_id, nil, nil)),
        from: ev.from,
        to: ev.to
      }
    ]
  end

  defp filter_one(%Events.AttachPermanent{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)
    target = format_attach_target(ctx, ev.target_id)

    [
      %{
        type: :attach_permanent,
        card: make_card_ref(oid, resolve_name(ctx, ev.object_id, nil, nil)),
        target: target
      }
    ]
  end

  defp filter_one(%Events.UnattachPermanent{} = ev, ctx) do
    oid = visible_oid(ctx, ev.object_id)

    [
      %{
        type: :unattach_permanent,
        card: make_card_ref(oid, resolve_name(ctx, ev.object_id, nil, nil)),
        reason: ev.reason
      }
    ]
  end

  defp filter_one(%Events.CreateToken{} = ev, ctx) do
    cards =
      Enum.map(ev.object_ids, fn oid ->
        make_card_ref(
          visible_oid(ctx, oid),
          resolve_name(ctx, oid, nil, nil) || ev.token_def.name
        )
      end)

    [
      %{
        type: :create_token,
        controller_id: ev.controller_id,
        name: ev.token_def.name,
        count: max(length(ev.object_ids), ev.amount),
        cards: cards
      }
    ]
  end

  defp filter_one(%Events.Investigate{} = ev, ctx) do
    visible_oids = Enum.filter(ev.object_ids, &MapSet.member?(ctx.allowed_oids, &1))

    [
      %{
        type: :investigate,
        player_id: ev.player_id,
        object_ids: visible_oids
      }
    ]
  end

  # Omitted in favor of `ExploreCompleted`, which reports the final player-facing outcome.
  defp filter_one(%Events.Explore{}, _ctx), do: []

  defp filter_one(%Events.ExploreCompleted{} = ev, ctx) do
    [
      %{
        type: :explore_completed,
        object_id: visible_oid(ctx, ev.object_id),
        controller_id: ev.controller_id,
        was_land?: ev.was_land?
      }
    ]
  end

  defp filter_one(%Events.CreateEmblem{} = ev, ctx) do
    [
      %{
        type: :create_emblem,
        controller_id: ev.controller_id,
        name: ev.emblem_name,
        object_id: visible_oid(ctx, ev.object_id)
      }
    ]
  end

  defp filter_one(%Events.BecomeRenowned{object_id: oid}, ctx) do
    card =
      if MapSet.member?(ctx.allowed_oids, oid) do
        make_card_ref(oid, resolve_name(ctx, oid, nil, nil))
      else
        nil
      end

    [%{type: :become_renowned, card: card}]
  end

  defp filter_one(%Events.AddCounter{} = ev, ctx) do
    card =
      if MapSet.member?(ctx.allowed_oids, ev.object_id) do
        make_card_ref(ev.object_id, resolve_name(ctx, ev.object_id, nil, nil))
      else
        nil
      end

    [%{type: :add_counter, card: card, kind: ev.kind, amount: ev.amount}]
  end

  defp filter_one(%Events.RemoveCounter{} = ev, ctx) do
    card =
      if MapSet.member?(ctx.allowed_oids, ev.object_id) do
        make_card_ref(ev.object_id, resolve_name(ctx, ev.object_id, nil, nil))
      else
        nil
      end

    [%{type: :remove_counter, card: card, kind: ev.kind, amount: ev.amount}]
  end

  defp filter_one(%Events.AddPlayerCounter{} = ev, _ctx) do
    [
      %{
        type: :add_player_counter,
        player_id: ev.player_id,
        kind: ev.kind,
        amount: ev.amount
      }
    ]
  end

  defp filter_one(%Events.RemovePlayerCounter{} = ev, _ctx) do
    [
      %{
        type: :remove_player_counter,
        player_id: ev.player_id,
        kind: ev.kind,
        amount: ev.amount
      }
    ]
  end

  defp filter_one(%Events.AddMana{} = ev, _ctx) do
    [%{type: :add_mana, player_id: ev.player_id, mana_type: ev.mana_type, amount: ev.amount}]
  end

  defp filter_one(%Events.SpendMana{} = ev, _ctx) do
    [%{type: :spend_mana, player_id: ev.player_id, allocation: ev.allocation}]
  end

  defp filter_one(%Events.EmptyManaPool{} = ev, _ctx) do
    [%{type: :empty_mana_pool, player_id: ev.player_id, removed: ev.removed}]
  end

  defp filter_one(%Events.ActionCancelled{} = ev, _ctx) do
    [%{type: :action_cancelled, player_id: ev.player_id, reason: ev.reason}]
  end

  defp filter_one(%Events.PlayerLost{} = ev, _ctx) do
    [%{type: :player_lost, player_id: ev.player_id, reason: ev.reason}]
  end

  defp filter_one(%Events.PlayerWon{} = ev, _ctx) do
    [%{type: :player_won, player_id: ev.player_id, reason: ev.reason}]
  end

  defp filter_one(%Events.PlayerConceded{} = ev, _ctx) do
    [%{type: :player_conceded, player_id: ev.player_id}]
  end

  defp filter_one(%Events.TurnedFaceUp{} = ev, ctx) do
    [
      %{
        type: :turned_face_up,
        player_id: ev.player_id,
        object_id: visible_oid(ctx, ev.object_id),
        card: project_event_object_ref(ctx, ev.object_id, []),
        method: ev.method
      }
    ]
  end

  defp filter_one(%Events.BecamePlotted{} = ev, ctx) do
    [
      %{
        type: :became_plotted,
        player_id: ev.player_id,
        object_id: visible_oid(ctx, ev.object_id),
        card: project_event_object_ref(ctx, ev.object_id, [])
      }
    ]
  end

  # CR 702.143a: A foretold card is exiled face down; redact its card identity from non-owners
  # while keeping the exiled object's public `object_id` visible.
  defp filter_one(%Events.CardForetold{} = ev, ctx) do
    card =
      if ctx.viewer == ev.player_id do
        ref = project_event_object_ref(ctx, ev.object_id, [])
        name = ref.name || resolve_face_up_name(ctx, ev.object_id, ev.entity_id)
        %{ref | name: name}
      else
        nil
      end

    [
      %{
        type: :card_foretold,
        player_id: ev.player_id,
        object_id: visible_oid(ctx, ev.object_id),
        card: card
      }
    ]
  end

  defp filter_one(%Events.GameEnded{} = ev, _ctx) do
    [%{type: :game_ended, outcome: ev.outcome}]
  end

  # Internal engine bookkeeping events omitted from player-facing logs.
  defp filter_one(%mod{}, _)
       when mod in [
              Events.BecomesTargeted,
              Events.CeaseToExist,
              Events.ClearDamage,
              Events.CreateDelayedTrigger,
              Events.ExpireContinuousEffects,
              Events.MoveCounter,
              Events.OptionalActionDeclined,
              Events.PutAbilityOnStack,
              Events.RecordAbilityResolution,
              Events.RegisterContinuousEffect,
              Events.RegisterReplacementEffect,
              Events.ReplacementsOrdered,
              Events.ScheduleExtraPhase,
              Events.UpdatePreventionShield
            ],
       do: []

  defp filter_one(event, _),
    do: raise(ArgumentError, "unhandled projection/events event #{inspect(event)}")

  # --- Zone-move, discard, and ability source redaction ---

  defp move_zone_card_ref(ev, ctx, prev_oid, new_oid) do
    if move_zone_card_visible?(ev, ctx, prev_oid, new_oid) do
      oid = new_oid || prev_oid
      name = resolve_name(ctx, ev.new_object_id || ev.object_id, ev.entity_id, ev.lki_snapshot)
      make_card_ref(oid, name)
    else
      nil
    end
  end

  defp move_zone_card_visible?(ev, ctx, prev_oid, new_oid) do
    from_vis? = move_from_visible?(ev, ctx, prev_oid)

    to_vis? =
      not Events.MoveZone.meta(ev, :face_down?, false) and
        (zone_visible_to?(ev.to, ctx.viewer) or not is_nil(new_oid))

    shown? = is_integer(ev.entity_id) and MapSet.member?(ctx.shown_eids, ev.entity_id)
    from_vis? or to_vis? or shown?
  end

  # Origin visibility accounts for face-down rules: foretold exiled cards are visible only to
  # their owner (CR 702.143a), other face-down exiled cards to nobody (CR 406.3), and face-down
  # stack/battlefield objects only to their controller (CR 708.5).
  defp move_from_visible?(ev, ctx, prev_oid) do
    case ev.lki_snapshot do
      %{face_down?: true, face_down_kind: :foretold} when ev.from == :exile ->
        ev.owner_id == ctx.viewer

      %{face_down?: true} when ev.from == :exile ->
        false

      %{face_down?: true, controller_id: ctrl} ->
        ctrl == ctx.viewer

      %{face_down?: true} ->
        ev.controller_id == ctx.viewer

      _ ->
        zone_visible_to?(ev.from, ctx.viewer) or not is_nil(prev_oid)
    end
  end

  defp visible_prev_oid(ctx, oid) when is_integer(oid) do
    if MapSet.member?(ctx.prev_allowed_oids, oid), do: oid, else: nil
  end

  defp visible_prev_oid(_ctx, _oid), do: nil

  # CR 704.5d: Suppresses a destination OID that immediately ceased to exist in the same
  # transition (for example, a token entering a graveyard) or entered a hidden zone.
  defp visible_new_oid(ctx, to_zone, new_oid) when is_integer(new_oid) do
    if not MapSet.member?(ctx.ceased_oids, new_oid) and zone_visible_to?(to_zone, ctx.viewer) do
      new_oid
    else
      nil
    end
  end

  defp visible_new_oid(_ctx, _to_zone, _new_oid), do: nil

  defp discard_card_ref(ev, ctx) do
    if discard_visible?(ev, ctx) do
      oid = visible_oid(ctx, ev.new_object_id) || visible_oid(ctx, ev.object_id)
      lki = ev.move && ev.move.lki_snapshot
      make_card_ref(oid, resolve_name(ctx, ev.new_object_id || ev.object_id, ev.entity_id, lki))
    else
      nil
    end
  end

  defp discard_visible?(ev, ctx) do
    dest = (ev.move && ev.move.to) || {:graveyard, ev.player_id}
    revealed? = match?(%Events.MoveZone{reveal?: true}, ev.move)

    ev.player_id == ctx.viewer or revealed? or zone_visible_to?(dest, ctx.viewer) or
      (is_integer(ev.entity_id) and MapSet.member?(ctx.shown_eids, ev.entity_id))
  end

  defp activate_ability_source_ref(ev, ctx) do
    case find_stack_ability_data(ctx, ev.stack_object_id, nil) do
      {:ok, state, snap, sd} ->
        ref =
          Details.project_ability_source_ref(
            state,
            snap.chars,
            snap.rules,
            sd,
            ctx.viewer,
            ev.stack_object_id,
            shown_eids: ctx.authorized_eids,
            library_allowed_oids: ctx.allowed_oids
          )

        if ref.hidden?,
          do: nil,
          else: make_card_ref(visible_oid(ctx, ev.source_object_id), ref.name)

      :not_ability ->
        ref =
          project_event_object_ref(ctx, ev.source_object_id,
            fallback_entity_id: ev.source_entity_id
          )

        # CR 602.2a / CR 605.3b: An activated mana ability from a hidden zone reveals its
        # source card even when ActivateAbility is emitted on a later transition after CardsShown.
        if ref.hidden? and not Map.get(ev, :source_revealed?, false) do
          nil
        else
          oid = visible_oid(ctx, ev.source_object_id)

          name =
            ref.name ||
              resolve_non_ability_name(ctx, ev.source_object_id, ev.source_entity_id, nil)

          make_card_ref(oid, name)
        end
    end
  end

  # --- Card, face-down, trigger, and target resolution ---

  defp visible_oid(ctx, oid) when is_integer(oid) do
    if MapSet.member?(ctx.allowed_oids, oid), do: oid, else: nil
  end

  defp visible_oid(_ctx, _oid), do: nil

  # Preserves `%{object_id: id, name: nil}` for visible nameless combatants (such as face-down
  # creatures on the battlefield) rather than collapsing the combatant entry to `nil`.
  defp combatant_ref(ctx, oid) do
    case {visible_oid(ctx, oid), resolve_name(ctx, oid, nil, nil)} do
      {id, nil} when is_integer(id) -> %{object_id: id, name: nil}
      {id, name} -> make_card_ref(id, name)
    end
  end

  defp make_card_ref(oid, name) when is_binary(name) and name != "" do
    %{object_id: oid, name: name}
  end

  defp make_card_ref(_oid, _name), do: nil

  # Resolves a viewer-safe display name: stack abilities delegate source visibility to
  # `Details.project_ability_source_ref/7`; other objects fall back through LKI, state name
  # overrides / characteristics, and entity-ID lookup.
  defp resolve_name(ctx, oid, eid, lki) do
    case find_stack_ability_data(ctx, oid, lki) do
      {:ok, state, snap, sd} ->
        ref =
          Details.project_ability_source_ref(
            state,
            snap.chars,
            snap.rules,
            sd,
            ctx.viewer,
            oid,
            shown_eids: ctx.authorized_eids,
            library_allowed_oids: ctx.allowed_oids
          )

        if ref.hidden?, do: nil, else: ref.name

      :not_ability ->
        resolve_non_ability_name(ctx, oid, eid, lki)
    end
  end

  defp resolve_non_ability_name(ctx, oid, eid, lki) do
    lki_display_name(lki) ||
      lookup_indexed_name(ctx, oid) ||
      lookup_entity_name(ctx, eid)
  end

  defp lookup_indexed_name(ctx, oid) when is_integer(oid) do
    lookup_state_name(ctx.after_state, ctx.after_snap, ctx.after_name_overrides, oid) ||
      lookup_state_name(ctx.before_state, ctx.before_snap, ctx.before_name_overrides, oid)
  end

  defp lookup_indexed_name(_ctx, _oid), do: nil

  defp lookup_entity_name(ctx, eid) when is_integer(eid), do: resolve_name_by_entity(ctx, eid)
  defp lookup_entity_name(_ctx, _eid), do: nil

  defp find_stack_ability_data(ctx, _oid, %{kind: :ability, stack_data: %{} = sd}) do
    {:ok, ctx.after_state, ctx.after_snap, sd}
  end

  defp find_stack_ability_data(ctx, oid, _lki) when is_integer(oid) do
    find_stack_ability_in_state(ctx.after_state, ctx.after_snap, oid) ||
      find_stack_ability_in_state(ctx.before_state, ctx.before_snap, oid) ||
      :not_ability
  end

  defp find_stack_ability_data(_ctx, _oid, _lki), do: :not_ability

  defp find_stack_ability_in_state(state, snap, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{kind: :ability, stack_data: %{} = sd} ->
        {:ok, state, snap, sd}

      _ ->
        case Preme.ObjectInfo.record(state, oid) do
          %{kind: :ability, stack_data: %{} = sd} -> {:ok, state, snap, sd}
          _ -> nil
        end
    end
  end

  defp project_event_object_ref(ctx, oid, extra_opts) do
    opts =
      Keyword.merge(extra_opts,
        shown_eids: ctx.authorized_eids,
        library_allowed_oids: ctx.allowed_oids
      )

    ref =
      Details.project_object_ref(
        ctx.after_state,
        ctx.after_snap.chars,
        ctx.after_snap.rules,
        oid,
        ctx.viewer,
        opts
      )

    if ref.hidden? do
      Details.project_object_ref(
        ctx.before_state,
        ctx.before_snap.chars,
        ctx.before_snap.rules,
        oid,
        ctx.viewer,
        opts
      )
    else
      ref
    end
  end

  defp resolve_name_by_entity(ctx, eid) do
    find_entity_name(ctx.after_state, ctx.after_snap, eid) ||
      find_entity_name(ctx.before_state, ctx.before_snap, eid)
  end

  defp find_entity_name(state, snap, eid) do
    obj_name =
      Enum.find_value(state.objects, fn
        {_oid, %GameObject{entity_id: ^eid} = obj} -> chars_display_name(obj, snap.chars)
        _ -> nil
      end)

    obj_name ||
      Enum.find_value(Preme.ObjectInfo.records(state), fn
        {_oid, %{entity_id: ^eid} = lki} -> lki_display_name(lki)
        _ -> nil
      end)
  end

  # For `CardsShown`, prefers the `before_state` OID when already visible to the viewer,
  # otherwise falls back to the `after_state` or `before_state` object via `visible_oid/2`.
  # Face-down cards resolve their underlying face name via `CardDefinition.effective_base/3`.
  defp resolve_shown_card_ref(ctx, eid) do
    before_ref = find_entity_oid_and_name(ctx.before_state, ctx.before_snap, eid)
    after_ref = find_entity_oid_and_name(ctx.after_state, ctx.after_snap, eid)
    pick_shown_card_ref(ctx, before_ref, after_ref)
  end

  defp pick_shown_card_ref(ctx, {before_oid, before_name} = before_ref, after_ref)
       when is_binary(before_name) and before_name != "" do
    if MapSet.member?(ctx.prev_allowed_oids, before_oid) do
      [%{object_id: before_oid, name: before_name}]
    else
      pick_shown_after_or_fallback(ctx, after_ref, before_ref)
    end
  end

  defp pick_shown_card_ref(ctx, _before_ref, after_ref) do
    pick_shown_after_or_fallback(ctx, after_ref, nil)
  end

  defp pick_shown_after_or_fallback(ctx, {after_oid, after_name}, _fallback)
       when is_binary(after_name) and after_name != "" do
    [%{object_id: visible_oid(ctx, after_oid), name: after_name}]
  end

  defp pick_shown_after_or_fallback(ctx, _after_ref, {before_oid, before_name})
       when is_binary(before_name) and before_name != "" do
    [%{object_id: visible_oid(ctx, before_oid), name: before_name}]
  end

  defp pick_shown_after_or_fallback(_ctx, _after_ref, _fallback), do: []

  defp find_entity_oid_and_name(state, snap, eid) do
    live =
      Enum.find_value(state.objects, fn
        {oid, %GameObject{entity_id: ^eid} = obj} ->
          case object_shown_name(obj, snap.chars) do
            name when is_binary(name) and name != "" -> {oid, name}
            _ -> nil
          end

        _ ->
          nil
      end)

    live ||
      Enum.find_value(Preme.ObjectInfo.records(state), fn
        {oid, %{entity_id: ^eid} = lki} ->
          case lki_shown_name(lki) do
            name when is_binary(name) and name != "" -> {oid, name}
            _ -> nil
          end

        _ ->
          nil
      end)
  end

  defp object_shown_name(%GameObject{face_down?: true, base: %CardDefinition{} = card} = obj, _cm) do
    {face_card, _} = CardDefinition.effective_base(card, obj.zone, obj.active_face || 1)
    if face_card.name == "", do: nil, else: face_card.name
  end

  defp object_shown_name(obj, chars_map), do: chars_display_name(obj, chars_map)

  defp lki_shown_name(%{face_down?: true, base: %CardDefinition{} = card} = lki) do
    {face_card, _} = CardDefinition.effective_base(card, lki.zone, Map.get(lki, :active_face, 1))
    if face_card.name == "", do: nil, else: face_card.name
  end

  defp lki_shown_name(lki), do: lki_display_name(lki)

  defp event_oid_face_down?(_ctx, nil), do: false

  defp event_oid_face_down?(ctx, oid) do
    match?(%{face_down?: true}, Map.get(ctx.after_state.objects, oid)) or
      match?(%{face_down?: true}, Map.get(ctx.before_state.objects, oid)) or
      match?(%{face_down?: true}, Preme.ObjectInfo.record(ctx.after_state, oid)) or
      match?(%{face_down?: true}, Preme.ObjectInfo.record(ctx.before_state, oid))
  end

  defp resolve_face_up_name(ctx, oid, eid) do
    lookup_face_up_oid_name(ctx.after_state, oid) ||
      lookup_face_up_oid_name(ctx.before_state, oid) ||
      (is_integer(eid) and
         case find_entity_oid_and_name(ctx.after_state, ctx.after_snap, eid) ||
                find_entity_oid_and_name(ctx.before_state, ctx.before_snap, eid) do
           {_oid, name} -> name
           _ -> nil
         end) || nil
  end

  defp lookup_face_up_oid_name(_state, nil), do: nil

  defp lookup_face_up_oid_name(state, oid) do
    case Preme.ObjectInfo.fetch(state, oid) do
      %{base: %CardDefinition{} = card, zone: z} = obj ->
        {face_card, _} = CardDefinition.effective_base(card, z, Map.get(obj, :active_face, 1))
        if face_card.name == "", do: nil, else: face_card.name

      _ ->
        nil
    end
  end

  defp resolve_trigger_source(ctx, source_zone, src_oid, src_eid, src_name) do
    ref =
      project_event_object_ref(ctx, src_oid,
        fallback_zone: source_zone,
        fallback_name: src_name,
        fallback_entity_id: src_eid
      )

    if ref.hidden? do
      nil
    else
      oid = visible_oid(ctx, src_oid)
      name = ref.name || src_name || resolve_name(ctx, src_oid, src_eid, nil)
      make_card_ref(oid, name)
    end
  end

  defp lookup_stack_targets(ctx, stack_oid) when is_integer(stack_oid) do
    sd =
      lookup_stack_data(ctx.after_state, stack_oid) ||
        lookup_stack_data(ctx.before_state, stack_oid)

    extract_stack_data_targets(ctx, sd)
  end

  defp lookup_stack_targets(_ctx, _oid), do: []

  defp lookup_stack_data(state, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{stack_data: %{} = sd} ->
        sd

      _ ->
        case Preme.ObjectInfo.record(state, oid) do
          %{stack_data: %{} = sd} -> sd
          _ -> nil
        end
    end
  end

  defp extract_stack_data_targets(ctx, %{targets: targets}) when is_map(targets) do
    format_target_map(ctx, targets)
  end

  defp extract_stack_data_targets(_ctx, _sd), do: []

  defp format_target_map(ctx, targets) when is_map(targets) do
    targets
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {_slot, refs} ->
      refs
      |> List.wrap()
      |> Enum.map(&format_target_ref(ctx, &1))
    end)
  end

  defp format_target_map(_ctx, _), do: []

  # Redacts both `object_id` and `name` to `nil` whenever a targeted object is outside
  # `ctx.allowed_oids`.
  defp format_target_ref(_ctx, {:player, pid}) do
    %{kind: :player, player_id: pid}
  end

  defp format_target_ref(ctx, {:object, oid}) when is_integer(oid) do
    if MapSet.member?(ctx.allowed_oids, oid) do
      %{kind: :object, object_id: oid, name: resolve_name(ctx, oid, nil, nil)}
    else
      %{kind: :object, object_id: nil, name: nil}
    end
  end

  defp format_target_ref(_ctx, other) do
    %{kind: :player, player_id: other}
  end

  defp format_attach_target(_ctx, {:player, pid}), do: %{kind: :player, player_id: pid}

  defp format_attach_target(ctx, oid) when is_integer(oid) do
    format_target_ref(ctx, {:object, oid})
  end

  defp format_attach_target(_ctx, nil), do: nil
end
