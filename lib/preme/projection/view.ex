defmodule Preme.Projection.View do
  @moduledoc """
  Per-viewer and omniscient plain-map projections of `%Preme.GameState{}` plus
  object face-visibility queries.

  Coordinates `Preme.Projection.Details`, `Preme.Projection.Descriptions`, and
  `Preme.Projection.Facts` behind the `Preme.Projection` facade, and supplies a
  lightweight visibility snapshot (`event_context_info/3`) to
  `Preme.Projection.Events`.

  ## Per-viewer vs. omniscient projection

  - `for_player/2` (and `for_player_with_snapshot/3`) produces a viewer-scoped
    map for a player ID or `:spectator`, redacting hidden zones, stripping
    internal identifiers (`entity_id`, `stack_data`, compiled predicates/costs),
    enriching stack entries via `Preme.Projection.Details`, and attaching
    derived battlefield facts via `Preme.Projection.Facts`.
  - `omniscient/1` produces an unredacted plain-map view for drivers and tests,
    exposing all zone object ID lists, per-object rule/history fields and
    `visible_to`, last-known information (`lki`), `entity_to_object`,
    `ceased_token_entities`, `cost_modifiers`, `frozen_library_tops`, and the
    raw `pending_prompt`.

  ## Visibility and hidden-zone redaction

  `visible_to/2` (and `visible_to_with_rules/3`) determines which players (in
  `turn_order`) can currently see an object's face:

  - Face-down exiled cards are hidden from all players (`[]`, CR 406.3) unless
    foretold (`face_down_kind: :foretold`), in which case only the owner may
    look at them (CR 702.143a).
  - Face-down spells and permanents on the stack or battlefield are visible
    only to their controller (CR 708.5); player projections keep public
    Layer 1 characteristics nameless (`name: nil, face_down?: true`) while
    attaching `:face_up` only for the controller.
  - Cards revealed by a stack ability (activated from a hidden zone or revealed
    as a cost, CR 602.2a, CR 701.20a) or currently entering the battlefield
    (CR 400.6) are visible to all players.
  - Opponent hands and libraries collapse to `%{count: n}`, adding `:top` to a
    library only when top-of-library rules grant visibility and the library top
    is not frozen (CR 401.2, CR 401.5); `:spectator` sees a library top only
    when every player in `turn_order` can see it.

  ## Prompt projection

  Only the answering player receives the full projected prompt with rendered
  placeholders, expanded hidden-zone card maps, plain-data filters/costs/specs,
  stripped internal IDs, and `:revealed_cards` from
  `Preme.Projection.Facts.reveals/1`. Other viewers and `:spectator` receive a
  minimal `%{waiting_for, kind, source}` summary.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ManaPool
  alias Preme.Player
  alias Preme.Projection.Descriptions
  alias Preme.Projection.Details
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.TurnHistory
  alias Preme.Zones

  # --- Object visibility ---

  @doc """
  Returns the list of player IDs (in `turn_order`) who can currently see
  `object_id`'s face (CR 400.2, CR 401.5, CR 406.3, CR 701.20a, CR 708.5).

  Returns `[]` when `object_id` does not exist in `state` or is hidden from all
  players.
  """
  @spec visible_to(GameState.t(), GameObject.object_id()) :: [Player.id()]
  def visible_to(%GameState{} = state, object_id) do
    visible_to_with_rules(state, object_id, Characteristics.rule_effects(state))
  end

  # Reuses precomputed `%Preme.RuleEffects{}` when callers already hold a
  # characteristics snapshot (e.g. `omniscient/1` and `Preme.Determinize`).
  @doc false
  def visible_to_with_rules(%GameState{} = state, object_id, %RuleEffects{} = rules) do
    case GameState.fetch_object(state, object_id) do
      {:ok, %GameObject{} = obj} -> visible_to_object(state, object_id, obj, rules)
      {:error, _} -> []
    end
  end

  defp visible_to_object(
         _state,
         _object_id,
         %GameObject{
           zone: :exile,
           face_down?: true,
           meta: %{face_down_kind: :foretold},
           owner_id: owner
         },
         _rules
       ) do
    # CR 702.143a: A player who foretold a card may look at it while it's exiled face down.
    if is_nil(owner), do: [], else: [owner]
  end

  defp visible_to_object(_state, _object_id, %GameObject{zone: :exile, face_down?: true}, _rules) do
    # CR 406.3: Face-down exiled cards are not visible to any player unless an effect says so.
    []
  end

  defp visible_to_object(
         state,
         object_id,
         %GameObject{zone: zone, face_down?: true} = obj,
         _rules
       )
       when zone in [:stack, :battlefield] do
    # CR 708.5: A face-down spell or permanent's face-up identity is visible only to its controller.
    ctrl = face_down_controller_id(state, object_id, obj)
    if is_nil(ctrl), do: [], else: [ctrl]
  end

  defp visible_to_object(state, object_id, %GameObject{zone: zone}, rules) do
    if revealed_by_stack_ability?(state, object_id) or
         Details.entering_battlefield?(state, object_id) do
      state.turn_order
    else
      zone_visible_players(state, object_id, zone, rules)
    end
  end

  defp face_down_controller_id(state, object_id, obj) do
    case Characteristics.get(state, object_id) do
      {:ok, %{controller_id: c}} when not is_nil(c) -> c
      _ -> obj.controller_id
    end
  end

  defp zone_visible_players(state, object_id, {:library, owner_id} = zone, rules) do
    top_oid = Zones.top(state, zone)

    top_viewers =
      if top_oid == object_id and not Details.library_top_frozen?(state, owner_id, top_oid) do
        RuleEffects.top_of_library_viewers(rules, owner_id)
      else
        MapSet.new()
      end

    Enum.filter(state.turn_order, &MapSet.member?(top_viewers, &1))
  end

  defp zone_visible_players(state, _object_id, zone, _rules) do
    Enum.filter(state.turn_order, &Zones.visible_to?(zone, &1))
  end

  # CR 701.20a / CR 602.2a: A card revealed because an ability is activated from a hidden
  # zone, or revealed from hand as part of a spell or ability's cost, remains revealed to
  # all players from announcement until the spell or ability leaves the stack.
  defp revealed_by_stack_ability?(%GameState{} = state, object_id) do
    state
    |> Zones.objects(:stack)
    |> Enum.any?(fn
      %GameObject{kind: :ability, stack_data: %{} = sd} ->
        (Map.get(sd, :source_object_id) == object_id and
           (Map.get(sd, :source_revealed?, false) == true or Map.get(sd, :kind) == :ability)) or
          object_id in Map.get(sd, :revealed_cost_object_ids, [])

      %GameObject{kind: :card, stack_data: %{revealed_cost_object_ids: oids}}
      when is_list(oids) ->
        object_id in oids

      _ ->
        false
    end)
  end

  # --- Per-viewer state projection ---

  @doc """
  Projects `state` for `viewer_id` (a player ID or `:spectator`) as plain data.

  Redacts opponent hands and hidden libraries, redacts unauthorized face-down
  exiled cards, strips internal identifiers such as `entity_id`, summarizes
  other players' pending prompts, and attaches public battlefield facts and
  mana-supply counts via `Preme.Projection.Facts`.
  """
  @spec for_player(GameState.t(), Player.id() | :spectator) :: map()
  def for_player(%GameState{} = state, viewer_id) do
    for_player_with_snapshot(state, Characteristics.snapshot(state), viewer_id)
  end

  # Projects `state` for `viewer_id` using a precomputed characteristics
  # snapshot so multi-viewer projections avoid recomputing layers per viewer.
  @doc false
  @spec for_player_with_snapshot(GameState.t(), map(), Player.id() | :spectator) :: map()
  def for_player_with_snapshot(
        %GameState{} = state,
        %{chars: chars_map, rules: rules},
        viewer_id
      ) do
    %{
      viewer_id: viewer_id,
      status: state.status,
      outcome: state.outcome,
      turn_number: state.turn_number,
      turn_order: state.turn_order,
      active_player_id: state.active_player_id,
      priority_player_id: state.priority_player_id,
      passed_priority: project_passed_priority(state),
      phase: state.phase,
      step: state.step,
      combat: Details.project_combat(state, chars_map),
      players: project_players_for_viewer(state, chars_map, rules, viewer_id),
      battlefield:
        project_zone(state, chars_map, rules, :battlefield, false, viewer_id)
        |> Enum.map(fn base ->
          id = base.object_id
          Preme.Projection.Facts.permanent(base, state.objects[id], chars_map[id])
        end),
      entering_battlefield: project_entering_battlefield(state, chars_map, rules, viewer_id),
      stack: project_stack_for_viewer(state, chars_map, rules, viewer_id),
      exile: project_zone(state, chars_map, rules, :exile, false, viewer_id),
      command: project_zone(state, chars_map, rules, :command, false, viewer_id),
      pending_prompt: project_prompt(state, chars_map, rules, state.pending_prompt, viewer_id)
    }
    |> Preme.Projection.Facts.supply()
  end

  # --- Event context projection ---

  # Lightweight projection for `Preme.Projection.Events` returning only the exact
  # viewer-visible object IDs, projected prompt (for prompt-exposed OIDs), and the
  # sparse map of object IDs whose projected display name differs from `chars.name`
  # (authorized face-down exiled cards and stack abilities).
  @doc false
  @spec event_context_info(GameState.t(), map(), Player.id() | :spectator) :: %{
          visible_oids: MapSet.t(GameObject.object_id()),
          pending_prompt: map() | nil,
          name_overrides: %{optional(GameObject.object_id()) => String.t()}
        }
  def event_context_info(
        %GameState{zones: zones} = state,
        %{chars: chars_map, rules: rules},
        viewer_id
      ) do
    bf_ids = Map.get(zones, :battlefield, [])

    eb_ids =
      Enum.filter(Details.entering_battlefield_oid_list(state), &Map.has_key?(state.objects, &1))

    stack_ids = Map.get(zones, :stack, [])
    exile_ids = Map.get(zones, :exile, [])
    cmd_ids = Map.get(zones, :command, [])
    player_oids = collect_player_visible_oids(state, rules, viewer_id)

    visible_oids =
      MapSet.new(bf_ids ++ eb_ids ++ stack_ids ++ exile_ids ++ cmd_ids ++ player_oids)

    name_overrides =
      %{}
      |> collect_exile_name_overrides(state, chars_map, rules, exile_ids, viewer_id)
      |> collect_stack_name_overrides(state, chars_map, rules, stack_ids, viewer_id)

    pending_prompt =
      if state.pending_prompt == nil,
        do: nil,
        else: project_prompt(state, chars_map, rules, state.pending_prompt, viewer_id)

    %{
      visible_oids: visible_oids,
      pending_prompt: pending_prompt,
      name_overrides: name_overrides
    }
  end

  defp collect_player_visible_oids(%GameState{zones: zones} = state, rules, viewer_id) do
    Enum.reduce(state.players, [], fn {pid, _player}, acc ->
      hand = if pid == viewer_id, do: Map.get(zones, {:hand, pid}, []), else: []
      gy = Map.get(zones, {:graveyard, pid}, [])
      top = visible_library_top_oids(state, pid, rules, viewer_id)
      top ++ hand ++ gy ++ acc
    end)
  end

  defp visible_library_top_oids(state, pid, rules, viewer_id) do
    case List.first(Map.get(state.zones, {:library, pid}, [])) do
      nil ->
        []

      top_oid ->
        top_viewers = zone_visible_players(state, top_oid, {:library, pid}, rules)

        globally_visible? =
          top_viewers != [] and Enum.all?(state.turn_order, &(&1 in top_viewers))

        if viewer_id in top_viewers or (viewer_id == :spectator and globally_visible?),
          do: [top_oid],
          else: []
    end
  end

  defp collect_exile_name_overrides(acc, _state, _chars_map, _rules, [], _viewer_id), do: acc

  defp collect_exile_name_overrides(acc, state, chars_map, rules, exile_ids, viewer_id) do
    Enum.reduce(exile_ids, acc, fn oid, m ->
      maybe_put_exile_override(m, Map.get(state.objects, oid), state, chars_map, rules, viewer_id)
    end)
  end

  defp maybe_put_exile_override(
         acc,
         %GameObject{object_id: oid, zone: :exile, face_down?: true} = obj,
         state,
         chars_map,
         rules,
         viewer_id
       ) do
    if face_down_exile_visibility(state, obj, rules, viewer_id, false) == :authorized do
      eff_chars = authorized_exile_chars(obj, Map.fetch!(chars_map, oid))
      maybe_put_nonempty_name(acc, oid, eff_chars.name)
    else
      acc
    end
  end

  defp maybe_put_exile_override(acc, _obj, _state, _chars_map, _rules, _viewer_id), do: acc

  defp collect_stack_name_overrides(acc, _state, _chars_map, _rules, [], _viewer_id), do: acc

  defp collect_stack_name_overrides(acc, state, chars_map, rules, stack_ids, viewer_id) do
    Enum.reduce(stack_ids, acc, fn oid, m ->
      maybe_put_stack_override(m, Map.get(state.objects, oid), state, chars_map, rules, viewer_id)
    end)
  end

  defp maybe_put_stack_override(
         acc,
         %GameObject{object_id: oid, kind: :ability} = obj,
         state,
         chars_map,
         rules,
         viewer_id
       ) do
    sd = obj.stack_data || %{}
    source = Details.project_ability_source_ref(state, chars_map, rules, sd, viewer_id, oid)
    if source.hidden?, do: acc, else: maybe_put_nonempty_name(acc, oid, source.name)
  end

  defp maybe_put_stack_override(acc, _obj, _state, _chars_map, _rules, _viewer_id), do: acc

  defp maybe_put_nonempty_name(acc, oid, name) when is_binary(name) and name != "",
    do: Map.put(acc, oid, name)

  defp maybe_put_nonempty_name(acc, _oid, _name), do: acc

  # --- Omniscient state projection ---

  @doc """
  Returns a full unredacted projection of `state` for omniscient drivers and
  tests, preserving the opaque `%Preme.GameState{}` boundary.

  Exposes all zone object ID lists (including hands and libraries), full
  per-object maps with internal rule/history fields and `visible_to`,
  last-known information (`lki`), `entity_to_object` and
  `ceased_token_entities` indices, `cost_modifiers`, `frozen_library_tops`, and
  the raw `pending_prompt`.
  """
  @spec omniscient(GameState.t()) :: map()
  def omniscient(%GameState{} = state) do
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)

    objects =
      Map.new(state.objects, fn {oid, obj} ->
        {oid, project_object(state, obj, Map.fetch!(chars_map, oid), true, chars_map, rules, nil)}
      end)

    lki =
      Map.new(Preme.ObjectInfo.records(state), fn {oid, entry} ->
        {oid, project_lki_entry(entry)}
      end)

    entity_to_object =
      Enum.reduce(state.objects, %{}, fn
        {oid, %GameObject{entity_id: eid}}, acc when not is_nil(eid) ->
          Map.put(acc, eid, oid)

        _, acc ->
          acc
      end)

    ceased_token_entities =
      Preme.ObjectInfo.records(state)
      |> Map.values()
      |> Enum.reduce(MapSet.new(), fn
        %{entity_id: eid, kind: :token, zone: z}, acc
        when not is_nil(eid) and z != :battlefield ->
          if Map.has_key?(entity_to_object, eid), do: acc, else: MapSet.put(acc, eid)

        _, acc ->
          acc
      end)

    players =
      Map.new(state.players, fn {pid, player} ->
        {pid,
         %{
           id: player.id,
           name: player.name,
           life: player.life,
           counters: player.counters,
           mana_pool: ManaPool.non_zero_map(player.mana_pool),
           lands_played_this_turn: player.lands_played_this_turn,
           lost?: player.lost?,
           conceded?: player.conceded?,
           hand: Zones.ids(state, {:hand, pid}),
           library: Zones.ids(state, {:library, pid}),
           graveyard: Zones.ids(state, {:graveyard, pid}),
           emblems: player_emblem_names(state, chars_map, pid)
         }}
      end)

    %{
      status: state.status,
      outcome: state.outcome,
      turn_number: state.turn_number,
      turn_order: state.turn_order,
      active_player_id: state.active_player_id,
      priority_player_id: state.priority_player_id,
      passed_priority: project_passed_priority(state),
      phase: state.phase,
      step: state.step,
      combat: state.combat,
      combat_damage_step: (state.combat && state.combat.damage_step) || :none,
      players: players,
      battlefield: Zones.ids(state, :battlefield),
      stack: Zones.ids(state, :stack),
      exile: Zones.ids(state, :exile),
      command: Zones.ids(state, :command),
      objects: objects,
      lki: lki,
      entity_to_object: entity_to_object,
      ceased_token_entities: ceased_token_entities,
      cost_modifiers: rules.cost_modifiers,
      frozen_library_tops: state.frozen_library_tops,
      pending_prompt: state.pending_prompt
    }
  end

  defp project_lki_entry(entry) when is_map(entry) do
    name =
      case Map.get(entry, :characteristics) do
        %{name: n} when is_binary(n) and n != "" -> n
        _ -> nil
      end

    source_name =
      case Map.get(entry, :stack_data) do
        %{source_name: sn} when is_binary(sn) and sn != "" -> sn
        _ -> nil
      end

    %{
      entity_id: Map.get(entry, :entity_id),
      zone: Map.get(entry, :zone),
      name: name,
      source_name: source_name,
      face_down?: Map.get(entry, :face_down?, false)
    }
  end

  # --- Zone and object projection ---

  defp project_players_for_viewer(state, chars_map, rules, viewer_id) do
    Map.new(state.players, fn {pid, player} ->
      hand =
        if pid == viewer_id do
          project_zone(state, chars_map, rules, {:hand, pid}, false, viewer_id)
        else
          %{count: Zones.count(state, {:hand, pid})}
        end

      top_oid = Zones.top(state, {:library, pid})

      # CR 401.2: The top of a library is shown ONLY under top-of-library rules,
      # never because an object happens to sit at index 0 while entering the
      # battlefield (CR 400.6) or revealed by a stack ability (CR 701.20a).
      top_viewers =
        if top_oid != nil,
          do: zone_visible_players(state, top_oid, {:library, pid}, rules),
          else: []

      globally_visible? =
        top_viewers != [] and
          Enum.all?(state.turn_order, &(&1 in top_viewers))

      library =
        if top_oid != nil and
             (viewer_id in top_viewers or (viewer_id == :spectator and globally_visible?)) do
          top_obj = Map.fetch!(state.objects, top_oid)
          top_chars = Map.fetch!(chars_map, top_oid)

          %{
            count: Zones.count(state, {:library, pid}),
            top: project_object(state, top_obj, top_chars, false, chars_map, rules, viewer_id)
          }
        else
          %{count: Zones.count(state, {:library, pid})}
        end

      {pid,
       %{
         id: player.id,
         name: player.name,
         life: player.life,
         counters: player.counters,
         mana_pool: ManaPool.non_zero_map(player.mana_pool),
         lost?: player.lost?,
         hand: hand,
         library: library,
         graveyard: project_zone(state, chars_map, rules, {:graveyard, pid}, false, viewer_id),
         emblems: player_emblem_names(state, chars_map, pid)
       }}
    end)
  end

  defp player_emblem_names(state, chars_map, pid) do
    state
    |> Zones.ids(:command)
    |> Enum.flat_map(fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      if obj.kind == :emblem and chars.controller_id == pid do
        [chars.name]
      else
        []
      end
    end)
  end

  defp project_passed_priority(%GameState{status: :finished}), do: []

  defp project_passed_priority(%GameState{
         turn_order: order,
         players: players,
         passed_priority: passed
       }) do
    Enum.filter(order, fn pid ->
      MapSet.member?(passed, pid) and Player.live?(players, pid)
    end)
  end

  defp project_entering_battlefield(state, chars_map, rules, viewer_id) do
    state
    |> Details.entering_battlefield_oid_list()
    |> Enum.flat_map(fn oid ->
      case Map.fetch(state.objects, oid) do
        {:ok, obj} ->
          [
            project_object(
              state,
              obj,
              Map.fetch!(chars_map, oid),
              false,
              chars_map,
              rules,
              viewer_id
            )
          ]

        :error ->
          []
      end
    end)
  end

  defp project_stack_for_viewer(state, chars_map, rules, viewer_id) do
    state
    |> Zones.objects(:stack)
    |> Enum.map(fn obj ->
      chars = Map.fetch!(chars_map, obj.object_id)

      state
      |> project_object(obj, chars, false, chars_map, rules, viewer_id)
      |> Details.enrich_stack_object(state, obj, chars, chars_map, rules, viewer_id)
    end)
  end

  defp project_zone(state, chars_map, rules, zone_key, include_internal?, viewer_id) do
    state
    |> Zones.objects(zone_key)
    |> Enum.map(fn obj ->
      project_object(
        state,
        obj,
        Map.fetch!(chars_map, obj.object_id),
        include_internal?,
        chars_map,
        rules,
        viewer_id
      )
    end)
  end

  defp project_object(
         state,
         %GameObject{} = obj,
         %Characteristics{} = chars,
         include_internal?,
         chars_map,
         rules,
         viewer_id
       ) do
    base =
      case face_down_exile_visibility(state, obj, rules, viewer_id, include_internal?) do
        :redacted ->
          redacted_exile_projection(obj, chars)

        :authorized ->
          eff_chars = authorized_exile_chars(obj, chars)

          standard_object_projection(
            state,
            obj,
            eff_chars,
            include_internal?,
            chars_map,
            rules,
            viewer_id
          )

        :normal ->
          standard_object_projection(
            state,
            obj,
            chars,
            include_internal?,
            chars_map,
            rules,
            viewer_id
          )
      end

    if include_internal? do
      Map.merge(base, project_internal_fields(state, obj, chars, rules))
    else
      base
    end
  end

  defp face_down_exile_visibility(
         state,
         %GameObject{zone: :exile, face_down?: true} = obj,
         rules,
         viewer_id,
         false
       ) do
    if viewer_id in visible_to_with_rules(state, obj.object_id, rules),
      do: :authorized,
      else: :redacted
  end

  defp face_down_exile_visibility(_state, _obj, _rules, _viewer_id, _include_internal?),
    do: :normal

  defp authorized_exile_chars(%GameObject{base: %CardDefinition{} = base} = obj, chars) do
    {face_card, split_names} = CardDefinition.effective_base(base, :exile, obj.active_face || 1)

    %{
      chars
      | name: face_card.name,
        names: split_names,
        mana_cost: face_card.mana_cost,
        mana_value: face_card.mana_value,
        supertypes: face_card.supertypes,
        types: face_card.types,
        subtypes: face_card.subtypes,
        colors: face_card.colors,
        power: face_card.power,
        toughness: face_card.toughness,
        defense: face_card.defense,
        loyalty: face_card.loyalty
    }
  end

  defp authorized_exile_chars(_obj, chars), do: chars

  defp redacted_exile_projection(obj, chars) do
    # CR 406.3a: Non-authorized viewers see a nameless face-down exiled card with
    # zero face-up characteristics.
    %{
      object_id: obj.object_id,
      kind: obj.kind,
      name: nil,
      names: [],
      face_down?: true,
      zone: Zones.zone_kind(obj.zone),
      zone_key: obj.zone,
      owner_id: obj.owner_id,
      controller_id: chars.controller_id,
      tapped?: false,
      damage_marked: 0,
      renowned?: Map.get(obj.meta, :renowned?, false),
      counters: obj.counters,
      attached_to: nil,
      power: nil,
      toughness: nil,
      loyalty: nil,
      defense: nil,
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: [],
      subtypes: [],
      colors: [],
      keywords: [],
      abilities: [],
      token?: obj.kind == :token
    }
  end

  defp standard_object_projection(
         state,
         obj,
         chars,
         include_internal?,
         chars_map,
         rules,
         viewer_id
       ) do
    base = %{
      object_id: obj.object_id,
      kind: obj.kind,
      name: if(chars.name == "", do: nil, else: chars.name),
      names: chars.names,
      face_down?: obj.face_down?,
      zone: Zones.zone_kind(obj.zone),
      zone_key: obj.zone,
      owner_id: obj.owner_id,
      controller_id: chars.controller_id,
      tapped?: obj.tapped?,
      damage_marked: obj.damage_marked,
      renowned?: Map.get(obj.meta, :renowned?, false),
      counters: obj.counters,
      attached_to: obj.attached_to,
      power: chars.power,
      toughness: chars.toughness,
      loyalty: chars.loyalty,
      defense: chars.defense,
      mana_cost: chars.mana_cost,
      mana_value: chars.mana_value,
      supertypes: chars.supertypes,
      types: chars.types,
      subtypes: chars.subtypes,
      colors: chars.colors,
      keywords: project_object_keywords(chars.keywords, include_internal?),
      abilities:
        project_object_abilities(state, chars_map, rules, chars, include_internal?, viewer_id),
      token?: obj.kind == :token
    }

    maybe_put_controller_face_up(base, obj, chars, include_internal?, viewer_id)
  end

  # CR 708.5: At any time, a player may look at a face-down spell or permanent they control.
  # Keep public Layer 1 characteristics nameless (`name: nil, face_down?: true`) while exposing
  # the face-up identity only in the controller's projection.
  defp maybe_put_controller_face_up(
         base,
         %GameObject{zone: zone, face_down?: true, base: %CardDefinition{} = card} = obj,
         %Characteristics{controller_id: ctrl},
         false,
         viewer_id
       )
       when zone in [:stack, :battlefield] and viewer_id == ctrl do
    {face_card, _split_names} = CardDefinition.effective_base(card, zone, obj.active_face || 1)

    face_up = %{
      name: face_card.name,
      mana_cost: face_card.mana_cost,
      mana_value: face_card.mana_value,
      supertypes: face_card.supertypes,
      types: face_card.types,
      subtypes: face_card.subtypes,
      colors: face_card.colors,
      power: face_card.power,
      toughness: face_card.toughness,
      defense: face_card.defense,
      loyalty: face_card.loyalty
    }

    Map.put(base, :face_up, face_up)
  end

  defp maybe_put_controller_face_up(base, _obj, _chars, _include_internal?, _viewer_id), do: base

  defp project_object_keywords(keywords, true), do: MapSet.to_list(keywords)
  defp project_object_keywords(keywords, false), do: Details.project_keywords_for_viewer(keywords)

  defp project_object_abilities(_state, _chars_map, _rules, chars, true, _viewer_id),
    do: chars.abilities

  defp project_object_abilities(state, chars_map, rules, chars, false, viewer_id) do
    Details.project_abilities_for_viewer(
      state,
      chars_map,
      rules,
      chars.abilities,
      chars.name,
      viewer_id
    )
  end

  # --- Omniscient internal object fields ---

  defp project_internal_fields(state, %GameObject{object_id: oid} = obj, chars, rules) do
    history = state.turn_history

    %{
      entity_id: obj.entity_id,
      visible_to: visible_to_with_rules(state, oid, rules),
      stack_data: obj.stack_data,
      timestamp: obj.timestamp,
      summoning_sick?: Characteristics.summoning_sick_for?(obj, chars),
      can_attack?: RuleEffects.can_attack?(rules, oid),
      can_block?: RuleEffects.can_block?(rules, oid),
      can_untap_in_untap_step?: RuleEffects.can_untap_in_untap_step?(rules, oid),
      must_attack?: RuleEffects.must_attack?(rules, oid),
      max_one_blocker?: RuleEffects.max_one_blocker?(rules, oid),
      must_be_blocked_count: RuleEffects.must_be_blocked_count(rules, oid),
      cant_be_blocked_by: Map.get(rules.cant_be_blocked_by, oid, []),
      damaged_by_deathtouch?: obj.damaged_by_deathtouch?,
      linked_exiled_ids: obj.linked_exiled_ids,
      exile_linked_ids: exile_linked_ids_for(state.exile_links, oid),
      exile_linked_from_ids: exile_linked_from_ids_for(state.exile_links, oid),
      chosen_modes: obj.chosen_modes,
      tracking_delayed_triggers: project_tracking_delayed_triggers(state.delayed_triggers, oid),
      sourced_delayed_triggers: project_sourced_delayed_triggers(state.delayed_triggers, oid),
      pending_trigger_refs: project_pending_trigger_refs(state.pending_triggers, oid),
      locked_replacement_effects: project_locked_replacements(state.replacement_effects, oid),
      locked_continuous_effects: project_locked_continuous(state.continuous_effects, oid),
      loyalty_activated_this_turn?: TurnHistory.loyalty_activated?(history, oid),
      ability_activations_this_turn: object_history_map(history.ability_activations, oid),
      ability_triggers_this_turn: object_history_map(history.ability_triggers, oid),
      ability_resolutions_this_turn: object_history_map(history.ability_resolutions, oid),
      permission_uses_this_turn: object_history_map(history.permission_uses, oid),
      attack_count_this_turn: Map.get(history.attack_counts, oid, 0),
      damage_dealt_to_this_turn: damage_dealt_by(history.damage_dealt_this_turn, oid),
      damage_received_from_this_turn: damage_received_by(history.damage_dealt_this_turn, oid),
      combat_damage_to_players_this_turn:
        combat_damage_players_for(history.combat_damage_to_players, oid),
      put_in_graveyard_this_turn?: MapSet.member?(history.put_in_graveyard_this_turn, oid),
      ability_activations: obj.activations,
      choices: obj.choices
    }
  end

  defp object_history_map(entries, oid) do
    Map.new(for {{o, key}, count} <- entries, o == oid, do: {key, count})
  end

  defp exile_linked_ids_for(exile_links, oid) do
    for %{source_object_id: ^oid, exiled_object_id: ex_oid} <- exile_links, do: ex_oid
  end

  defp exile_linked_from_ids_for(exile_links, oid) do
    for %{source_object_id: src_oid, exiled_object_id: ^oid} <- exile_links, do: src_oid
  end

  defp project_sourced_delayed_triggers(delayed_triggers, oid) do
    for dt <- delayed_triggers, dt.source_object_id == oid do
      %{
        controller_id: dt.controller_id,
        line: dt.line,
        event: dt.event,
        filter: dt.filter,
        targets: dt.targets,
        effect: dt.effect,
        x_value: dt.x_value,
        once?: dt.once?,
        expires: dt.expires
      }
    end
  end

  defp project_pending_trigger_refs(pending_triggers, oid) do
    Enum.flat_map(pending_triggers, fn pt ->
      src_ref = if pt.source_object_id == oid, do: :self, else: pt.source_entity_id
      sig = {pt.controller_id, src_ref, pt.ability_id, pt.event, pt.effect}
      refs = []
      refs = if pt.source_object_id == oid, do: [{:source, sig} | refs], else: refs
      refs = if pt.from_object_id == oid, do: [{:from_object, sig} | refs], else: refs

      refs =
        if pt.triggering_subject == {:object, oid},
          do: [{:triggering_subject, sig} | refs],
          else: refs

      if oid in (pt.tracked_object_ids || []) do
        [{:tracked, sig} | refs]
      else
        refs
      end
    end)
  end

  defp project_tracking_delayed_triggers(delayed_triggers, oid) do
    for dt <- delayed_triggers, oid in (dt.tracked_object_ids || []) do
      %{
        controller_id: dt.controller_id,
        source_entity_id: dt.source_entity_id,
        line: dt.line,
        event: dt.event,
        filter: dt.filter,
        targets: dt.targets,
        effect: dt.effect,
        x_value: dt.x_value,
        once?: dt.once?,
        expires: dt.expires,
        tracked_positions: tracked_positions_for(dt.tracked_object_ids, oid)
      }
    end
  end

  defp tracked_positions_for(tracked_ids, oid) do
    tracked_ids
    |> Enum.with_index()
    |> Enum.flat_map(fn {t_oid, idx} -> if t_oid == oid, do: [idx], else: [] end)
  end

  defp project_locked_replacements(replacement_effects, oid) do
    for re <- replacement_effects,
        is_struct(re.affected_object_ids, MapSet) and
          MapSet.member?(re.affected_object_ids, oid) do
      %{
        controller_id: re.controller_id,
        kind: re.kind,
        duration: re.duration,
        pattern: re.pattern,
        modification: re.modification
      }
    end
  end

  defp project_locked_continuous(continuous_effects, oid) do
    for ce <- continuous_effects,
        is_struct(ce.affected_object_ids, MapSet) and
          MapSet.member?(ce.affected_object_ids, oid) do
      %{
        controller_id: ce.controller_id,
        duration: ce.duration,
        condition: ce.condition,
        modifications: ce.modifications
      }
    end
  end

  defp damage_dealt_by(pairs, oid) do
    for {src, victim} <- pairs, src == oid, do: if(victim == oid, do: :self, else: victim)
  end

  defp damage_received_by(pairs, oid) do
    for {src, victim} <- pairs, victim == oid, do: if(src == oid, do: :self, else: src)
  end

  defp combat_damage_players_for(pairs, oid) do
    for {src, pid} <- pairs, src == oid, do: pid
  end

  # --- Prompt projection ---

  defp project_prompt(_state, _chars_map, _rules, nil, _viewer_id), do: nil

  defp project_prompt(state, chars_map, rules, %Prompt{player_id: pid} = prompt, viewer_id)
       when pid == viewer_id do
    source = Details.project_prompt_source(state, chars_map, rules, prompt, viewer_id)
    self_label = prompt_self_label(source, prompt.options)

    grantor_label =
      Details.resolve_grantor_label(
        state,
        chars_map,
        rules,
        prompt.options,
        self_label,
        viewer_id
      )

    %{
      id: prompt.id,
      player_id: prompt.player_id,
      kind: prompt.kind,
      message: Details.render_text(prompt.message, self_label, grantor_label),
      options:
        state
        |> project_prompt_options_with_source(
          chars_map,
          rules,
          viewer_id,
          prompt,
          %{source: source, self_label: self_label, grantor_label: grantor_label}
        )
        |> sanitize_prompt_option_source(state, chars_map, rules, viewer_id, source),
      allow_mana_abilities?: prompt.allow_mana_abilities?,
      cancellable?: cancellable_prompt?(state, prompt),
      source: source
    }
    |> Preme.Projection.Facts.reveals()
  end

  defp project_prompt(
         state,
         chars_map,
         rules,
         %Prompt{player_id: pid, kind: kind} = prompt,
         viewer_id
       ) do
    %{
      waiting_for: pid,
      kind: kind,
      source: Details.project_prompt_source(state, chars_map, rules, prompt, viewer_id)
    }
  end

  defp prompt_self_label(%{hidden?: true}, _opts), do: "this card"
  defp prompt_self_label(%{name: name}, _opts) when is_binary(name) and name != "", do: name
  defp prompt_self_label(_source, %{source_name: n}) when is_binary(n) and n != "", do: n
  defp prompt_self_label(_source, _opts), do: "this card"

  defp cancellable_prompt?(%GameState{status: :finished}, _prompt), do: false

  defp cancellable_prompt?(%GameState{players: players}, %Prompt{player_id: pid} = prompt) do
    Player.live?(players, pid) and Prompt.cancellable?(prompt)
  end

  # Resolve hidden-zone card IDs in prompt options to projected card maps
  # (without `entity_id`) for the prompted player, render `{SELF}` / `{GRANTOR}`
  # placeholders, convert structs and compiled terms to plain data, and strip
  # internal entity and grantor IDs.
  defp project_prompt_options_with_source(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :choose_targets, options: %{spec: spec} = opts} = prompt,
         render_ctx
       ) do
    desc_ctx =
      Details.target_description_ctx(state, chars_map, rules, viewer_id, prompt, render_ctx)

    min_t = Map.get(opts, :min_targets, 0)
    max_t = Map.get(opts, :max_targets, min_t)

    opts
    |> Map.put(:spec, Details.project_target_spec(spec, {min_t, max_t}, desc_ctx))
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
    |> Map.delete(:from_object_id)
    |> Map.delete(:from_line)
    |> Map.delete(:for_entity_id)
    |> Map.delete(:triggering_object_id)
    |> Map.delete(:triggering_object_entity_id)
    |> Map.delete(:refers_to_event_object?)
  end

  defp project_prompt_options_with_source(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: kind, options: %{slots: slots} = opts} = prompt,
         render_ctx
       )
       when kind in [:choose_new_targets, :retarget_stack_object] and is_list(slots) do
    retarget_ctx =
      Details.target_description_ctx(state, chars_map, rules, viewer_id, prompt, render_ctx)
      |> Map.put(:retarget?, true)

    projected_slots =
      Enum.map(slots, fn slot ->
        count = slot |> Map.get(:current, []) |> List.wrap() |> length()
        kept_div = Details.slot_kept_division(state, prompt, slot)
        slot = Map.put(slot, :kept_division, kept_div)

        case Map.fetch(slot, :spec) do
          {:ok, spec} ->
            Map.put(slot, :spec, Details.project_target_spec(spec, {count, count}, retarget_ctx))

          :error ->
            slot
        end
      end)

    opts
    |> Map.put(:slots, projected_slots)
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
  end

  defp project_prompt_options_with_source(
         state,
         chars_map,
         rules,
         viewer_id,
         prompt,
         %{self_label: self_label, grantor_label: grantor_label}
       ) do
    project_prompt_options(state, chars_map, rules, viewer_id, prompt, self_label, grantor_label)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: kind, options: %{cards: card_ids} = opts},
         _self_label,
         _grantor_label
       )
       when kind in [
              :scry,
              :surveil,
              :choose_objects,
              :choose_cast_from_exile,
              :separate_piles,
              :order_graveyard_cards,
              :order_library_cards
            ] and
              is_list(card_ids) do
    opts
    |> Map.put(:cards, project_object_ids(state, chars_map, rules, viewer_id, card_ids))
    |> then(fn o ->
      case Map.get(o, :candidates) do
        cand_ids when is_list(cand_ids) ->
          Map.put(
            o,
            :candidates,
            project_object_ids(state, chars_map, rules, viewer_id, cand_ids)
          )

        _ ->
          o
      end
    end)
    |> Map.delete(:source_entity_id)
  end

  # CR 700.3: The player choosing a pile sees only the face-up cards and the count
  # of face-down cards; face-down card identities are stripped from the projection.
  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :choose_pile, options: %{face_up: fu_ids} = opts},
         _self_label,
         _grantor_label
       )
       when is_list(fu_ids) do
    opts
    |> Map.put(:face_up, project_object_ids(state, chars_map, rules, viewer_id, fu_ids))
    |> Map.delete(:face_down)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :opening_hand, options: %{candidates: cand_ids} = opts},
         _self_label,
         _grantor_label
       )
       when is_list(cand_ids) do
    opts
    |> Map.put(:candidates, project_object_ids(state, chars_map, rules, viewer_id, cand_ids))
    |> then(fn o ->
      case Map.get(o, :hand) do
        hand_ids when is_list(hand_ids) ->
          Map.put(o, :hand, project_object_ids(state, chars_map, rules, viewer_id, hand_ids))

        _ ->
          o
      end
    end)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :choose_option, options: opts},
         _self_label,
         _grantor_label
       )
       when is_map(opts) do
    Map.delete(opts, :source_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: kind, options: %{candidates: cand_ids} = opts},
         self_label,
         grantor_label
       )
       when kind in [:pay_cost_objects, :sacrifice_objects, :choose_objects] and is_list(cand_ids) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}

    opts
    |> Map.put(:candidates, project_object_ids(state, chars_map, rules, viewer_id, cand_ids))
    |> maybe_replace_filter_with_description(desc_ctx)
    |> then(fn o ->
      case Map.get(o, :revealed_hand) do
        hand_ids when is_list(hand_ids) ->
          Map.put(
            o,
            :revealed_hand,
            project_object_ids(state, chars_map, rules, viewer_id, hand_ids)
          )

        _ ->
          o
      end
    end)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :choose_card_name, options: opts},
         _self_label,
         _grantor_label
       )
       when is_map(opts) do
    opts
    |> then(fn o ->
      case Map.get(o, :looked_hand) do
        hand_ids when is_list(hand_ids) ->
          Map.put(
            o,
            :looked_hand,
            project_object_ids(state, chars_map, rules, viewer_id, hand_ids)
          )

        _ ->
          o
      end
    end)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :remove_counters, options: %{candidates: cands} = opts},
         _self_label,
         _grantor_label
       )
       when is_list(cands) do
    projected =
      Enum.map(cands, &project_remove_counter_candidate(&1, state, chars_map, rules, viewer_id))

    opts
    |> Map.put(:candidates, projected)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: kind, options: %{hand: hand_ids} = opts},
         _self_label,
         _grantor_label
       )
       when kind in [:discard, :cleanup_discard, :mulligan_decision, :mulligan_bottom] and
              is_list(hand_ids) do
    opts
    |> Map.put(:hand, project_object_ids(state, chars_map, rules, viewer_id, hand_ids))
    |> Map.delete(:source_entity_id)
  end

  # Sort library and candidate IDs by `object_id` so the search prompt does not
  # leak the library's top-to-bottom order.
  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :search_library, options: %{library: lib_ids} = opts},
         self_label,
         grantor_label
       )
       when is_list(lib_ids) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}

    opts
    |> Map.put(
      :library,
      project_object_ids(state, chars_map, rules, viewer_id, Enum.sort(lib_ids))
    )
    |> Map.update(:candidates, [], &Enum.sort/1)
    |> maybe_replace_filter_with_description(desc_ctx)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :order_triggers, options: %{triggers: triggers} = opts},
         _self_label,
         _grantor_label
       )
       when is_list(triggers) do
    sanitized =
      Enum.map(triggers, &Details.render_trigger_summary(state, chars_map, rules, &1, viewer_id))

    %{opts | triggers: sanitized}
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :choose_modes, options: %{modes: modes} = opts},
         self_label,
         grantor_label
       )
       when is_list(modes) do
    opts
    |> Map.put(:modes, Details.project_mode_list(modes, self_label, grantor_label))
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
    |> Map.delete(:from_object_id)
    |> Map.delete(:from_line)
    |> Map.delete(:for_entity_id)
    |> Map.delete(:triggering_object_id)
    |> Map.delete(:triggering_object_entity_id)
    |> Map.delete(:refers_to_event_object?)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{
           kind: :choose_prevention_split,
           options: %{shield: shield, entries: entries} = opts
         },
         _self_label,
         _grantor_label
       )
       when is_map(shield) and is_list(entries) do
    sanitized_shield =
      Details.render_replacement_candidate(state, chars_map, rules, shield, viewer_id)

    sanitized_entries =
      Enum.map(entries, fn entry ->
        src_ref =
          if is_integer(entry.source_object_id) do
            Details.project_object_ref(state, chars_map, rules, entry.source_object_id, viewer_id)
          else
            %{object_id: nil, name: nil}
          end

        entry
        |> Map.put(:source_object_id, src_ref.object_id)
        |> Map.put(
          :source_name,
          src_ref.name || if(is_nil(src_ref.object_id), do: nil, else: entry.source_name)
        )
        |> sanitize_event_target_field(state, chars_map, rules, viewer_id)
      end)

    opts
    |> Map.put(:shield, sanitized_shield)
    |> Map.put(:entries, sanitized_entries)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :choose_replacement, options: %{candidates: cands} = opts},
         _self_label,
         _grantor_label
       )
       when is_list(cands) do
    shown = replacement_inspection(state, opts, viewer_id)

    sanitized =
      Enum.map(
        cands,
        fn cand ->
          rendered =
            Details.render_replacement_candidate(state, chars_map, rules, cand, viewer_id, shown)

          case cand do
            %{hit: hit} ->
              Map.put(rendered, :hit, sanitize_event(hit, state, chars_map, rules, viewer_id))

            _ ->
              rendered
          end
        end
      )

    opts
    |> Map.put(:candidates, sanitized)
    |> normalize_replacement_event_summary(state, chars_map, rules, viewer_id)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :choose_additional_cost, options: %{choices: choices} = opts},
         self_label,
         grantor_label
       )
       when is_list(choices) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}

    projected =
      Enum.map(choices, fn choice ->
        label =
          case Map.get(choice, :cost) do
            [] -> "Decline"
            costs when is_list(costs) -> Descriptions.describe_cost_list(costs, desc_ctx)
            _ -> Map.get(choice, :label, "")
          end

        projected_choice = %{
          index: Map.get(choice, :index),
          id: Map.get(choice, :id),
          label: label
        }

        case choice do
          %{id: :offspring, cost: [{:mana, cost}]} ->
            Map.put(projected_choice, :mana_value, Preme.ManaCost.mana_value(cost))

          _ ->
            projected_choice
        end
      end)

    opts
    |> Map.put(:choices, projected)
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
  end

  # Strip internal `entity_id` from permission and flash sources, redact any
  # hidden-zone source `object_id`, and replace compiled `non_mana` costs with
  # plain-text `non_mana_costs` strings.
  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :choose_cast_plan, options: %{plans: plans} = opts},
         self_label,
         grantor_label
       )
       when is_list(plans) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}

    sanitized_plans =
      Enum.map(plans, fn plan ->
        {non_mana, plan} = Map.pop(plan, :non_mana, [])

        plan =
          plan
          |> sanitize_plan_source(:permission_source, state, chars_map, rules, viewer_id)
          |> sanitize_plan_source(:flash_source, state, chars_map, rules, viewer_id)

        non_mana_costs =
          non_mana
          |> List.wrap()
          |> Enum.map(&Descriptions.describe_cost_element(&1, desc_ctx))

        Map.put(plan, :non_mana_costs, non_mana_costs)
      end)

    opts
    |> Map.put(:plans, sanitized_plans)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :pay_optional_cost, options: opts},
         self_label,
         grantor_label
       )
       when is_map(opts) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}
    {costs, clean} = Map.pop(opts, :cost)

    clean =
      case costs do
        list when is_list(list) ->
          Map.put(clean, :cost_text, Descriptions.describe_cost_list(list, desc_ctx))

        _ ->
          clean
      end

    Map.delete(clean, :source_entity_id)
  end

  defp project_prompt_options(
         state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :confirm_may, options: opts} = prompt,
         _self_label,
         _grantor_label
       )
       when is_map(opts) do
    {leading, clean} = Map.pop(opts, :action)
    {action, clean} = Map.pop(clean, :action_steps, leading)

    clean
    |> Map.put(:description, Descriptions.describe_may_action(action))
    |> Map.delete(:source_entity_id)
    |> Details.add_counter_move(state, prompt)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :choose_kicker, options: opts},
         self_label,
         grantor_label
       )
       when is_map(opts) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}

    opts =
      case Map.get(opts, :kicker_cost) do
        costs when is_list(costs) ->
          mana_map =
            Enum.find_value(costs, fn
              {:mana, mc} when is_map(mc) -> mc
              _ -> nil
            end)

          opts
          |> Map.put(:kicker_cost, mana_map)
          |> Map.put(:kicker_cost_text, Descriptions.describe_cost_list(costs, desc_ctx))

        mc when is_map(mc) and not is_struct(mc) ->
          Map.put(opts, :kicker_cost_text, Preme.ManaCost.format(mc))

        _ ->
          opts
      end

    opts
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :choose_buyback, options: opts},
         self_label,
         grantor_label
       )
       when is_map(opts) do
    desc_ctx = %{self_label: self_label, grantor_label: grantor_label}

    opts =
      case Map.get(opts, :buyback_cost) do
        costs when is_list(costs) ->
          mana_map =
            Enum.find_value(costs, fn
              {:mana, mc} when is_map(mc) -> mc
              _ -> nil
            end)

          opts
          |> Map.put(:buyback_cost, mana_map)
          |> Map.put(:buyback_cost_text, Descriptions.describe_cost_list(costs, desc_ctx))

        mc when is_map(mc) and not is_struct(mc) ->
          Map.put(opts, :buyback_cost_text, Preme.ManaCost.format(mc))

        _ ->
          opts
      end

    opts
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
  end

  defp project_prompt_options(
         state,
         chars_map,
         rules,
         viewer_id,
         %Prompt{kind: :choose_play_permission, options: %{permissions: perms} = opts},
         _self_label,
         _grantor_label
       )
       when is_list(perms) do
    sanitized_perms =
      Enum.map(perms, fn perm ->
        perm
        |> Map.delete(:source_entity_id)
        |> redact_hidden_live_oid(:source_object_id, state, chars_map, rules, viewer_id)
      end)

    opts
    |> Map.put(:permissions, sanitized_perms)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: :choose_attach, options: opts},
         _self_label,
         _grantor_label
       )
       when is_map(opts) do
    opts
    |> Map.delete(:aura_entity_id)
    |> Map.delete(:source_entity_id)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{kind: kind, options: opts},
         _self_label,
         _grantor_label
       )
       when kind in [
              :choose_targets,
              :choose_modes,
              :divide_among_targets,
              :choose_keep_per_type,
              :choose_creature_type,
              :choose_color,
              :choose_cast_plan,
              :choose_additional_cost,
              :choose_squad,
              :choose_kicker,
              :choose_buyback,
              :choose_x,
              :choose_hybrid,
              :pay_mana,
              :retarget_stack_object,
              :remove_counters
            ] and is_map(opts) do
    opts
    |> Map.delete(:source_entity_id)
    |> Map.delete(:from_entity_id)
    |> Map.delete(:from_object_id)
    |> Map.delete(:from_line)
    |> Map.delete(:for_entity_id)
    |> Map.delete(:triggering_object_id)
    |> Map.delete(:triggering_object_entity_id)
    |> Map.delete(:refers_to_event_object?)
  end

  defp project_prompt_options(
         _state,
         _chars_map,
         _rules,
         _viewer_id,
         %Prompt{options: opts},
         _self_label,
         _grantor_label
       ),
       do: opts

  # --- Prompt option sanitization helpers ---

  defp maybe_replace_filter_with_description(opts, desc_ctx) do
    case Map.pop(opts, :filter) do
      {nil, clean} ->
        clean

      {pred, clean} ->
        Map.put(clean, :description, Descriptions.describe_predicate(pred, desc_ctx))
    end
  end

  # CR 400.6. The owner inspects the moving card for replacement effects.
  # Only the candidate list gets this permission. Normal library visibility
  # still governs the card's position and object reference.
  defp replacement_inspection(
         state,
         %{event: %{kind: :zone_move, object_id: oid, to: {:graveyard, pid}}},
         pid
       ) do
    case state.objects[oid] do
      %GameObject{zone: {:library, ^pid}, owner_id: ^pid, entity_id: eid} -> MapSet.new([eid])
      _ -> nil
    end
  end

  defp replacement_inspection(_, _, _), do: nil

  defp normalize_replacement_event_summary(
         %{event: %{kind: _} = ev} = opts,
         state,
         chars_map,
         rules,
         viewer_id
       ) do
    %{opts | event: sanitize_event(ev, state, chars_map, rules, viewer_id)}
  end

  defp normalize_replacement_event_summary(opts, _state, _chars_map, _rules, _viewer_id),
    do: opts

  defp sanitize_event(%{hits: hits} = ev, state, cm, rules, viewer) do
    %{ev | hits: Enum.map(hits, &sanitize_event(&1, state, cm, rules, viewer))}
  end

  defp sanitize_event(%{kind: k} = ev, state, chars_map, rules, viewer_id) do
    ev
    |> Map.put(:kind, Descriptions.normalize_event_kind(k))
    |> sanitize_event_oid_field(:source_id, state, chars_map, rules, viewer_id)
    |> sanitize_event_oid_field(:object_id, state, chars_map, rules, viewer_id)
    |> sanitize_event_target_field(state, chars_map, rules, viewer_id)
  end

  defp sanitize_event_oid_field(ev, key, state, chars_map, rules, viewer_id) do
    case Map.fetch(ev, key) do
      {:ok, oid} when is_integer(oid) ->
        ref = Details.project_object_ref(state, chars_map, rules, oid, viewer_id)
        Map.put(ev, key, ref.object_id)

      _ ->
        ev
    end
  end

  defp redact_hidden_live_oid(map, key, state, chars_map, rules, viewer_id) do
    case Map.fetch(map, key) do
      {:ok, oid} when is_integer(oid) ->
        if Map.has_key?(state.objects, oid) do
          ref = Details.project_object_ref(state, chars_map, rules, oid, viewer_id)
          Map.put(map, key, ref.object_id)
        else
          map
        end

      _ ->
        map
    end
  end

  defp sanitize_event_target_field(%{target: {:object, oid}} = ev, state, cm, rules, viewer_id)
       when is_integer(oid) do
    ref = Details.project_object_ref(state, cm, rules, oid, viewer_id)
    Map.put(ev, :target, if(is_integer(ref.object_id), do: {:object, ref.object_id}, else: nil))
  end

  defp sanitize_event_target_field(ev, _state, _cm, _rules, _viewer_id), do: ev

  # Align `:source_object_id` and `:source_name` keys inside prompt options with
  # the visibility-checked prompt source so hidden sources are never leaked.
  defp sanitize_prompt_option_source(opts, state, cm, rules, viewer_id, prompt_source)
       when is_map(opts) do
    cond do
      match?(%{hidden?: true}, prompt_source) ->
        opts
        |> maybe_put_existing(:source_object_id, nil)
        |> maybe_put_existing(:source_name, nil)

      Map.get(opts, :source_kind) == :triggered_ability and is_map(prompt_source) ->
        opts
        |> maybe_put_existing(:source_object_id, Map.get(prompt_source, :object_id))
        |> maybe_put_existing(:source_name, Map.get(prompt_source, :name))

      is_integer(Map.get(opts, :source_object_id)) ->
        ref =
          Details.project_object_ref(state, cm, rules, opts.source_object_id, viewer_id,
            fallback_name: Map.get(opts, :source_name)
          )

        opts
        |> Map.put(:source_object_id, ref.object_id)
        |> maybe_put_existing(:source_name, if(ref.hidden?, do: nil, else: ref.name))

      true ->
        opts
    end
  end

  defp maybe_put_existing(map, key, val) do
    if Map.has_key?(map, key), do: Map.put(map, key, val), else: map
  end

  defp project_remove_counter_candidate(
         %{object_id: oid} = entry,
         state,
         chars_map,
         rules,
         viewer_id
       ) do
    sanitized =
      entry
      |> Map.delete(:entity_id)
      |> Map.delete(:source_entity_id)

    case Map.fetch(state.objects, oid) do
      {:ok, obj} ->
        Map.put(
          sanitized,
          :object,
          project_object(
            state,
            obj,
            Map.fetch!(chars_map, oid),
            false,
            chars_map,
            rules,
            viewer_id
          )
        )

      :error ->
        sanitized
    end
  end

  defp sanitize_plan_source(plan, key, state, chars_map, rules, viewer_id) do
    case Map.get(plan, key) do
      %{} = ps ->
        ps =
          ps
          |> Map.delete(:entity_id)
          |> redact_hidden_live_oid(:object_id, state, chars_map, rules, viewer_id)

        Map.put(plan, key, ps)

      _ ->
        plan
    end
  end

  defp project_object_ids(state, chars_map, rules, viewer_id, oids) do
    Enum.flat_map(oids, fn oid ->
      case Map.fetch(state.objects, oid) do
        {:ok, obj} ->
          [
            project_object(
              state,
              obj,
              Map.fetch!(chars_map, oid),
              false,
              chars_map,
              rules,
              viewer_id
            )
          ]

        :error ->
          []
      end
    end)
  end
end
