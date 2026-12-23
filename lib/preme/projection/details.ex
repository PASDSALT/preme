defmodule Preme.Projection.Details do
  @moduledoc """
  Per-viewer detail projection helpers shared by `Preme.Projection.View` and
  `Preme.Projection.Events`, plus the projected data types re-exported by
  `Preme.Projection`.

  This module enforces hidden-information boundaries and formats engine internals
  into plain maps across five responsibilities:

  - **Visibility checks** (CR 400.2, CR 400.6, CR 401.5, CR 406.3, CR 702.143a):
    determining whether an object is visible to a player or `:spectator`,
    including objects pending face-up entry onto `:battlefield`, foretold versus
    ordinary face-down exiled cards, and action-frozen top-of-library reveals.
  - **Object and target references** (CR 400.2, CR 400.7, CR 602.2a): projecting
    live objects and last-known information into viewer-redacted references,
    revealing hidden-zone activated ability sources while keeping unrevealed
    hidden triggers redacted.
  - **Stack, keyword, and ability projection** (CR 113.3, CR 405.1, CR 702,
    CR 708.2): enriching stack spells and abilities with `:stack_info`,
    synthesizing missing keyword text, and collapsing redundant static keywords.
  - **Combat projection** (CR 506–511): projecting live battlefield attackers,
    attack targets, defending players, and blockers.
  - **Prompt context and summary rendering**: resolving prompt source references
    across stack, trigger, effect VM, library-action, and replacement
    continuations, and rendering trigger summaries, replacement candidates,
    target specifications, and `{SELF}`/`{GRANTOR}` text templates.
  """

  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.Effects.CounterMove
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ManaCost
  alias Preme.ModeSpec
  alias Preme.PendingTrigger
  alias Preme.Player
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.Stack
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers
  alias Preme.Zones

  @slot_order [:enchant, :t1, :t2, :t3, :t4]

  @typedoc "Viewer identity for projection: a player ID or `:spectator`."
  @type viewer :: Player.id() | :spectator

  @typedoc """
  Visibility-filtered reference to a live or last-known game object.

  When `hidden?` is `true`, `object_id` and `name` are `nil` while zone and owner
  metadata remain populated as public context. When an object is hidden by zone
  rules but was explicitly shown via `:shown_eids` or ability-source reveal rules,
  `object_id` remains `nil` while `name` is populated and `hidden?` is `false`.
  """
  @type projected_object_ref :: %{
          object_id: GameObject.object_id() | nil,
          name: String.t() | nil,
          zone: Zones.zone_kind() | nil,
          zone_key: Zones.zone_key() | nil,
          owner_id: Player.id() | nil,
          hidden?: boolean()
        }

  @typedoc """
  Visibility-filtered reference to a spell or ability target, tagged with
  `kind: :player` or `kind: :object`.

  Object target variants carry the same fields and redaction rules as
  `t:projected_object_ref/0`.
  """
  @type projected_target_ref ::
          %{kind: :player, player_id: Player.id()}
          | %{
              kind: :object,
              object_id: GameObject.object_id() | nil,
              name: String.t() | nil,
              zone: Zones.zone_kind() | nil,
              zone_key: Zones.zone_key() | nil,
              owner_id: Player.id() | nil,
              hidden?: boolean()
            }

  @typedoc """
  One entry in a projected target division (such as divided damage or counters),
  pairing a projected target reference with its positive integer allocation.
  """
  @type projected_division_entry :: %{
          target: projected_target_ref(),
          amount: pos_integer()
        }

  @typedoc """
  Projected attack target for an attacking creature: a defending player, a live
  battlefield planeswalker or battle (or fallback permanent), or `nil` when no
  live attack target is present.
  """
  @type projected_attack_target ::
          %{kind: :player, player_id: Player.id()}
          | %{
              kind: :planeswalker | :battle | :object,
              object_id: GameObject.object_id(),
              name: String.t()
            }
          | nil

  @typedoc """
  Public combat state snapshot (CR 506–511) containing the active damage step,
  declaration flags, and ID-sorted lists of live battlefield attackers and
  blockers.
  """
  @type projected_combat :: %{
          damage_step: CombatState.damage_step(),
          attackers_declared?: boolean(),
          blockers_declared?: boolean(),
          attackers: [
            %{
              attacker_id: GameObject.object_id(),
              target: projected_attack_target(),
              defending_player_id: Player.id() | nil,
              blocked?: boolean(),
              unblocked?: boolean(),
              blocked_by: [GameObject.object_id()],
              damage_assignment_order: nil
            }
          ],
          blockers: [
            %{
              blocker_id: GameObject.object_id(),
              blocking: [GameObject.object_id()]
            }
          ]
        }

  @typedoc "One projected modal choice pairing its 1-based `id` with its rendered `label`."
  @type projected_mode :: %{id: pos_integer(), label: String.t() | nil}

  @typedoc "Rules classification of a projected ability (CR 113.3)."
  @type projected_ability_kind :: :activated | :triggered | :static | :mana | :spell

  @typedoc """
  Plain-data projection of one effective ability on an object, including its
  identifier, printed `line` (`nil` when granted), CR `kind`, rendered or
  synthesized `text`, modal choices, and origin flags (`from_keyword?`,
  `granted?`).
  """
  @type projected_ability :: %{
          id: term(),
          line: pos_integer() | nil,
          kind: projected_ability_kind(),
          text: String.t() | nil,
          modes: [projected_mode()],
          from_keyword?: boolean(),
          granted?: boolean()
        }

  @typedoc "Plain-data keyword representation delegated to `Preme.Projection.Descriptions`."
  @type projected_keyword :: Descriptions.projected_keyword()

  @typedoc "Plain-data target requirement description delegated to `Preme.Projection.Descriptions`."
  @type projected_target_spec :: Descriptions.projected_target_spec()

  @typedoc """
  Stack metadata attached under `:stack_info` for projected spells and activated
  or triggered abilities on the stack (CR 405.1).

  Spell variants report cast method, costs, copy status, targets, divisions,
  modes, and revealed cost cards. Ability variants report the viewer-filtered
  `source`, rules text, targets, divisions, modes, and optional public
  disambiguators (`:squad_count`, `:enlisted_object_id`, `:counter_move`).
  """
  @type projected_stack_info ::
          %{
            kind: :spell,
            copy?: boolean(),
            targets: [projected_target_ref()],
            targets_by_slot: %{optional(TargetSpec.slot_id()) => [projected_target_ref()]},
            divisions: %{optional(TargetSpec.slot_id()) => [projected_division_entry()]},
            modes: [projected_mode()],
            x_value: non_neg_integer() | nil,
            kicked?: boolean(),
            cast_method:
              :normal
              | :flashback
              | :retrace
              | :jump_start
              | :without_paying
              | :alternative
              | :bestow
              | :madness
              | :dash
              | :foretell
              | :plot
              | :morph
              | :megamorph
              | :disguise
              | nil,
            additional_cost_choices: [atom()],
            entry_copy_payments: [%{ability_id: term(), count: pos_integer()}],
            revealed_cost_cards: [%{name: String.t(), hidden?: boolean()}],
            hybrid_choice: ManaCost.normalized() | nil,
            total_cost: ManaCost.normalized() | nil
          }
          | %{
              optional(:squad_count) => pos_integer(),
              optional(:enlisted_object_id) => GameObject.object_id(),
              optional(:counter_move) => %{
                from: GameObject.object_id(),
                to: GameObject.object_id(),
                kind: String.t()
              },
              kind: :activated | :triggered,
              source: projected_object_ref(),
              ability_id: term() | nil,
              line: pos_integer() | nil,
              rules_text: String.t() | nil,
              targets: [projected_target_ref()],
              targets_by_slot: %{optional(TargetSpec.slot_id()) => [projected_target_ref()]},
              divisions: %{optional(TargetSpec.slot_id()) => [projected_division_entry()]},
              modes: [projected_mode()],
              revealed_cost_cards: [%{name: String.t(), hidden?: boolean()}],
              x_value: non_neg_integer() | nil,
              hybrid_choice: ManaCost.normalized() | nil
            }

  # --- Visibility helpers ---

  @doc """
  Returns live object IDs currently pending face-up entry onto `:battlefield`
  under an active replacement-choice prompt, deduplicated in deterministic plan
  order.

  While replacement choices are pending for one or more objects moving face up
  onto `:battlefield` (such as a land played from a hidden zone or a card put
  onto `:battlefield` by an effect), every player can see those objects
  (CR 400.6, CR 305.1, CR 116.2a, CR 614.12a, CR 303.4f). Returns `[]` when no
  such replacement prompt is active.
  """
  @spec entering_battlefield_oid_list(GameState.t()) :: [GameObject.object_id()]
  def entering_battlefield_oid_list(%GameState{
        objects: objects,
        pending_prompt: %Prompt{
          continuation:
            {EventPipeline, :handle_replacement_choice, %{plan: %{items: items} = plan}}
        }
      })
      when is_map(items) do
    ordered_keys =
      case Map.get(plan, :order) do
        order when is_list(order) ->
          extra = Map.keys(items) -- order
          order ++ Enum.sort(extra)

        _ ->
          items |> Map.keys() |> Enum.sort()
      end

    {oids_rev, _seen} =
      Enum.reduce(ordered_keys, {[], MapSet.new()}, fn idx, acc ->
        collect_item_entering_battlefield_oids(Map.get(items, idx), objects, acc)
      end)

    Enum.reverse(oids_rev)
  end

  def entering_battlefield_oid_list(_state), do: []

  @doc """
  Returns the `MapSet` of live object IDs returned by
  `entering_battlefield_oid_list/1`.
  """
  @spec entering_battlefield_oids(GameState.t()) :: MapSet.t(GameObject.object_id())
  def entering_battlefield_oids(%GameState{} = state) do
    state |> entering_battlefield_oid_list() |> MapSet.new()
  end

  @doc """
  Returns `true` if `oid` is a live object currently pending face-up entry onto
  `:battlefield` under an active replacement-choice prompt.
  """
  @spec entering_battlefield?(GameState.t(), GameObject.object_id()) :: boolean()
  def entering_battlefield?(%GameState{} = state, oid) when is_integer(oid) do
    MapSet.member?(entering_battlefield_oids(state), oid)
  end

  def entering_battlefield?(_state, _oid), do: false

  defp collect_item_entering_battlefield_oids(item, objects, acc) when is_map(item) do
    acc_subs =
      item
      |> Map.get(:subs, [])
      |> List.wrap()
      |> Enum.reduce(acc, fn
        %{event: ev}, s -> put_entering_battlefield_event_oid(ev, objects, s)
        _, s -> s
      end)

    item
    |> Map.get(:done, [])
    |> List.wrap()
    |> Enum.reduce(acc_subs, &put_entering_battlefield_event_oid(&1, objects, &2))
  end

  defp collect_item_entering_battlefield_oids(_item, _objects, acc), do: acc

  # Face-down battlefield entries (morph, cloak, manifest) remain hidden during
  # replacement choices, so skip MoveZone events flagged `face_down?: true`.
  defp put_entering_battlefield_event_oid(
         %Events.MoveZone{object_id: oid, to: :battlefield} = ev,
         objects,
         acc
       )
       when is_integer(oid) do
    if Events.MoveZone.meta(ev, :face_down?, false),
      do: acc,
      else: add_live_entering_oid(oid, objects, acc)
  end

  defp put_entering_battlefield_event_oid(
         %Events.PlayLand{object_id: oid, move: nil},
         objects,
         acc
       )
       when is_integer(oid) do
    add_live_entering_oid(oid, objects, acc)
  end

  defp put_entering_battlefield_event_oid(
         %Events.PlayLand{object_id: oid, move: %Events.MoveZone{to: :battlefield}},
         objects,
         acc
       )
       when is_integer(oid) do
    add_live_entering_oid(oid, objects, acc)
  end

  defp put_entering_battlefield_event_oid(_ev, _objects, acc), do: acc

  defp add_live_entering_oid(oid, objects, {list, seen} = acc) do
    if Map.has_key?(objects, oid) and not MapSet.member?(seen, oid) do
      {[oid | list], MapSet.put(seen, oid)}
    else
      acc
    end
  end

  @doc """
  Returns whether `viewer_id` can currently see the live object `oid` in `state`.

  Applies face-down exile rules (CR 406.3, CR 702.143a), pending face-up
  battlefield entry visibility (CR 400.6), hand ownership (CR 402.3),
  top-of-library look/reveal rules with action-freeze suppression (CR 401.5), and
  public zone visibility (CR 400.2). Returns `false` when `oid` is not live in
  `state.objects`.

  ## Options

  - `:library_allowed_oids` — `:unrestricted` (default) or a `MapSet` limiting
    which top-of-library object IDs may be treated as visible.
  """
  @spec object_visible_to_viewer?(
          GameState.t(),
          RuleEffects.t(),
          GameObject.object_id(),
          viewer(),
          keyword()
        ) :: boolean()
  def object_visible_to_viewer?(
        %GameState{} = state,
        %RuleEffects{} = rules,
        oid,
        viewer_id,
        opts \\ []
      ) do
    case Map.fetch(state.objects, oid) do
      {:ok,
       %GameObject{
         zone: :exile,
         face_down?: true,
         owner_id: owner_id,
         meta: %{face_down_kind: :foretold}
       }} ->
        entering_battlefield?(state, oid) or viewer_id == owner_id

      {:ok, %GameObject{zone: :exile, face_down?: true}} ->
        entering_battlefield?(state, oid)

      {:ok, %GameObject{zone: zone}} ->
        if entering_battlefield?(state, oid) do
          true
        else
          zone_object_visible?(state, rules, zone, oid, viewer_id, opts)
        end

      :error ->
        false
    end
  end

  defp zone_object_visible?(state, rules, {:library, owner_id} = zone, oid, viewer_id, opts) do
    library_object_visible?(state, rules, zone, owner_id, oid, viewer_id, opts)
  end

  defp zone_object_visible?(_state, _rules, {:hand, owner_id}, _oid, viewer_id, _opts) do
    viewer_id == owner_id
  end

  defp zone_object_visible?(_state, _rules, zone, _oid, _viewer_id, _opts) do
    Zones.public?(zone)
  end

  defp library_object_visible?(state, rules, zone, owner_id, oid, viewer_id, opts) do
    allowed_set = Keyword.get(opts, :library_allowed_oids, :unrestricted)

    allowed_here? =
      allowed_set == :unrestricted or
        (is_struct(allowed_set, MapSet) and MapSet.member?(allowed_set, oid))

    top_oid = Zones.top(state, zone)

    if allowed_here? and top_oid == oid and not library_top_frozen?(state, owner_id, top_oid) do
      viewers = RuleEffects.top_of_library_viewers(rules, owner_id)

      if viewer_id == :spectator do
        # Spectators only see a library's top card when it is revealed to every player
        # (CR 401.5), not when a continuous effect lets only one player look at it.
        state.turn_order != [] and Enum.all?(state.turn_order, &MapSet.member?(viewers, &1))
      else
        MapSet.member?(viewers, viewer_id)
      end
    else
      false
    end
  end

  @doc """
  Returns `true` when `owner_id`'s top-of-library look/reveal is suppressed
  because the top card changed mid-action (CR 401.5).

  Checks `state.frozen_library_tops` for `owner_id` and returns `true` only when
  a snapshot entry exists and `top_oid` differs from the frozen object ID.
  """
  def library_top_frozen?(%GameState{frozen_library_tops: frozen}, owner_id, top_oid)
      when is_map(frozen) and map_size(frozen) > 0 do
    Map.has_key?(frozen, owner_id) and top_oid != Map.get(frozen, owner_id)
  end

  def library_top_frozen?(_state, _owner_id, _top_oid), do: false

  # --- Object and target reference projection (CR 400.2, CR 400.7) ---

  @doc """
  Projects a live or last-known object reference for `viewer_id`.

  Enforces CR 400.2 hidden-zone redaction and CR 400.7 last-known information
  fallbacks:

  - Live stack abilities retain their live `object_id` and `:stack` zone while
    delegating `name` and `hidden?` to `project_ability_source_ref/7`.
  - Other live objects visible via `object_visible_to_viewer?/5` expose their
    live `object_id` and effective name from `chars_map` (which must contain
    every live object). Objects hidden by zone rules whose `entity_id` appears in
    `:shown_eids` expose `name` with `object_id: nil` and `hidden?: false`; all
    other hidden live objects redact both `object_id` and `name` to `nil`.
  - Non-live or `nil` IDs fall back to `state.lki` or `:fallback_lki`, always
    returning `object_id: nil`.

  ## Options

  - `:shown_eids` — `MapSet` of entity IDs explicitly revealed to `viewer_id`.
  - `:library_allowed_oids` — forwarded to `object_visible_to_viewer?/5`.
  - `:fallback_lki` — fallback last-known snapshot map when `oid` is absent from
    `state.lki`.
  - `:fallback_zone`, `:fallback_name`, `:fallback_entity_id` — fallback fields
    when last-known metadata is partial or absent.
  """
  @spec project_object_ref(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          GameObject.object_id() | nil,
          viewer(),
          keyword()
        ) :: projected_object_ref()
  def project_object_ref(state, chars_map, rules, oid, viewer_id, opts \\ []) do
    case is_integer(oid) && Map.get(state.objects, oid) do
      %GameObject{kind: :ability, zone: :stack} = obj ->
        project_stack_ability_ref(state, chars_map, rules, obj, oid, viewer_id, opts)

      %GameObject{} = obj ->
        project_live_object_ref(state, chars_map, rules, obj, viewer_id, opts)

      _ ->
        project_non_live_object_ref(state, chars_map, rules, oid, viewer_id, opts)
    end
  end

  defp project_stack_ability_ref(state, chars_map, rules, obj, live_oid, viewer_id, opts) do
    sd = obj.stack_data || %{}

    src_ref =
      project_ability_source_ref(state, chars_map, rules, sd, viewer_id, obj.object_id, opts)

    %{
      object_id: live_oid,
      name: if(src_ref.hidden?, do: nil, else: src_ref.name),
      zone: :stack,
      zone_key: :stack,
      owner_id: obj.owner_id,
      hidden?: src_ref.hidden?
    }
  end

  defp project_live_object_ref(
         state,
         chars_map,
         rules,
         %GameObject{object_id: oid} = obj,
         viewer,
         opts
       ) do
    cond do
      object_visible_to_viewer?(state, rules, oid, viewer, opts) ->
        chars = Map.fetch!(chars_map, oid)

        %{
          object_id: oid,
          name: non_empty_string(chars.name),
          zone: Zones.zone_kind(obj.zone),
          zone_key: obj.zone,
          owner_id: obj.owner_id,
          hidden?: false
        }

      shown_eid?(opts, obj.entity_id) ->
        # Explicitly shown hidden-zone cards expose their name without leaking live object_id.
        chars = Map.fetch!(chars_map, oid)

        %{
          object_id: nil,
          name: non_empty_string(chars.name),
          zone: Zones.zone_kind(obj.zone),
          zone_key: obj.zone,
          owner_id: obj.owner_id,
          hidden?: false
        }

      true ->
        %{
          object_id: nil,
          name: nil,
          zone: Zones.zone_kind(obj.zone),
          zone_key: obj.zone,
          owner_id: obj.owner_id,
          hidden?: true
        }
    end
  end

  defp project_non_live_object_ref(state, chars_map, rules, oid, viewer_id, opts) do
    lki = (is_integer(oid) && Map.get(state.lki, oid)) || Keyword.get(opts, :fallback_lki)

    case lki do
      %{kind: :ability, zone: :stack} = ab_lki ->
        sd = Map.get(ab_lki, :stack_data) || %{}
        src_ref = project_ability_source_ref(state, chars_map, rules, sd, viewer_id, oid, opts)

        %{
          object_id: nil,
          name: if(src_ref.hidden?, do: nil, else: src_ref.name),
          zone: :stack,
          zone_key: :stack,
          owner_id: Map.get(ab_lki, :owner_id),
          hidden?: src_ref.hidden?
        }

      _ ->
        project_lki_ref(lki, viewer_id, opts)
    end
  end

  defp project_lki_ref(lki, viewer_id, opts) do
    zone = lki_field(lki, :zone) || Keyword.get(opts, :fallback_zone)
    owner_id = lki_field(lki, :owner_id) || zone_owner(zone)
    eid = lki_field(lki, :entity_id) || Keyword.get(opts, :fallback_entity_id)
    visible? = Zones.visible_to?(zone, viewer_id) or shown_eid?(opts, eid)

    %{
      object_id: nil,
      name:
        if(visible?,
          do: non_empty_string(lki_name(lki) || Keyword.get(opts, :fallback_name)),
          else: nil
        ),
      zone: zone && Zones.zone_kind(zone),
      zone_key: zone,
      owner_id: owner_id,
      hidden?: not visible?
    }
  end

  defp lki_field(lki, key) when is_map(lki), do: Map.get(lki, key)
  defp lki_field(_lki, _key), do: nil

  defp zone_owner(nil), do: nil
  defp zone_owner(zone), do: Zones.owner_of_zone(zone)

  @doc """
  Projects the source object reference for a stack ability from its `stack_data`
  map `sd`.

  Guards against self-referential `source_object_id` cycles using `exclude_oid`,
  delegates base projection to `project_object_ref/6`, and applies CR 602.2a /
  CR 701.20a reveal rules so activated abilities from hidden zones (and explicitly
  revealed triggers) expose their source name while keeping `object_id: nil`.

  Accepts `:shown_eids` and `:library_allowed_oids` in `opts`.
  """
  @spec project_ability_source_ref(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          map(),
          viewer(),
          GameObject.object_id() | nil,
          keyword()
        ) :: projected_object_ref()
  def project_ability_source_ref(state, chars_map, rules, sd, viewer_id, exclude_oid, opts \\ []) do
    src_oid = Map.get(sd, :source_object_id)

    # Prevent infinite recursion if an ability's stack_data references itself.
    if is_integer(exclude_oid) and src_oid == exclude_oid do
      %{object_id: nil, name: nil, zone: nil, zone_key: nil, owner_id: nil, hidden?: true}
    else
      ref_opts = [
        fallback_lki: Map.get(sd, :source_lki),
        fallback_zone: Map.get(sd, :source_zone),
        fallback_name: Map.get(sd, :source_name),
        fallback_entity_id: Map.get(sd, :source_entity_id),
        shown_eids: Keyword.get(opts, :shown_eids),
        library_allowed_oids: Keyword.get(opts, :library_allowed_oids, :unrestricted)
      ]

      base_ref = project_object_ref(state, chars_map, rules, src_oid, viewer_id, ref_opts)
      maybe_reveal_ability_source(state, chars_map, sd, src_oid, base_ref, opts)
    end
  end

  defp maybe_reveal_ability_source(
         state,
         chars_map,
         sd,
         src_oid,
         %{hidden?: true} = base_ref,
         opts
       ) do
    if ability_source_revealed?(sd, opts) do
      apply_revealed_name(base_ref, revealed_source_name(state, chars_map, sd, src_oid))
    else
      base_ref
    end
  end

  defp maybe_reveal_ability_source(_state, _chars_map, _sd, _src_oid, base_ref, _opts),
    do: base_ref

  defp apply_revealed_name(base_ref, name) when is_binary(name) and name != "" do
    %{base_ref | name: name, hidden?: false}
  end

  defp apply_revealed_name(base_ref, _name), do: base_ref

  # CR 602.2a / CR 701.20a: An ability activated from a hidden zone reveals its source card
  # from the time the ability is announced until it leaves the stack. Triggered abilities from
  # hidden zones stay unrevealed unless explicitly marked revealed or shown to the viewer.
  defp ability_source_revealed?(sd, opts) do
    Map.get(sd, :kind) == :ability or
      Map.get(sd, :source_revealed?, false) == true or
      shown_eid?(opts, Map.get(sd, :source_entity_id))
  end

  # Read live names only from `chars_map` (never `obj.base.name`) so face-down and
  # Layer 1 copy characteristics are respected.
  defp revealed_source_name(state, chars_map, sd, src_oid) do
    live_source_name(state, chars_map, src_oid) ||
      lki_source_name(state, src_oid) ||
      lki_name(Map.get(sd, :source_lki)) ||
      non_empty_string(Map.get(sd, :source_name))
  end

  defp live_source_name(_state, chars_map, src_oid) when is_integer(src_oid) do
    case Map.get(chars_map, src_oid) do
      %Characteristics{name: n} when is_binary(n) and n != "" -> n
      _ -> nil
    end
  end

  defp live_source_name(_state, _chars_map, _src_oid), do: nil

  defp lki_source_name(state, src_oid) when is_integer(src_oid),
    do: lki_name(Map.get(state.lki, src_oid))

  defp lki_source_name(_state, _src_oid), do: nil

  defp shown_eid?(opts, eid) when is_integer(eid) do
    case Keyword.get(opts, :shown_eids) do
      %MapSet{} = set -> MapSet.member?(set, eid)
      _ -> false
    end
  end

  defp shown_eid?(_opts, _eid), do: false

  # --- Stack object projection (CR 405) ---

  @doc """
  Enriches a projected stack object map `base` with viewer-filtered `:stack_info`
  (`t:projected_stack_info/0`).

  For stack abilities (`kind: :ability`), projects the source reference via
  `project_ability_source_ref/7`, renders `rules_text` and chosen modes with
  `{SELF}`/`{GRANTOR}` labels, projects targets, divisions, revealed cost cards,
  and optional disambiguators (`:counter_move`, `:enlisted_object_id`,
  `:squad_count`), and updates top-level `:name` to `""` when the source is
  hidden.

  For spells and spell copies, populates cast method (normalizing `:megamorph` to
  `:morph` for non-controllers and spectators on face-down spells per
  CR 702.37b–c / CR 708.2), copy status, targets, divisions, modes, costs,
  `entry_copy_payments`, and revealed cost cards.
  """
  @spec enrich_stack_object(
          map(),
          GameState.t(),
          GameObject.t(),
          Characteristics.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          viewer()
        ) :: map()
  def enrich_stack_object(base, state, %GameObject{kind: :ability} = obj, _chars, cm, rules, v) do
    sd = obj.stack_data || %{}
    source = project_ability_source_ref(state, cm, rules, sd, v, obj.object_id)
    self_label = if(source.hidden?, do: "this card", else: source.name || "this card")
    grantor_label = resolve_grantor_label(state, cm, rules, sd, self_label, v)
    targets_by_slot = project_targets_by_slot(state, cm, rules, Map.get(sd, :targets), v)

    divisions =
      project_divisions(state, cm, rules, Map.get(sd, :divisions), Map.get(sd, :targets), v)

    # CR 400.2 / CR 405.1 / CR 602.2a / CR 603.3: The stack is public and an ability on it
    # has the text of the ability that created it, plus its announced modes, X, hybrid choice,
    # and targets (each target projected per viewer). Only an unrevealed hidden source's card
    # identity (`name` / `source.object_id` / `source.name`) stays hidden.
    stack_info = %{
      kind: if(Map.get(sd, :kind) == :triggered_ability, do: :triggered, else: :activated),
      source: source,
      ability_id: Map.get(sd, :ability_id),
      line: Map.get(sd, :line),
      rules_text: render_text(Map.get(sd, :text), self_label, grantor_label),
      targets: flatten_targets_by_slot(targets_by_slot),
      targets_by_slot: targets_by_slot,
      divisions: divisions,
      modes: project_ability_modes(state, cm, sd, self_label, grantor_label),
      revealed_cost_cards: project_revealed_cost_cards(state, cm, sd),
      x_value: Map.get(sd, :x_value),
      hybrid_choice: Map.get(sd, :hybrid_choice)
    }

    stack_info =
      stack_info |> add_counter_move(state, sd) |> add_enlisted_object(sd) |> add_squad_count(sd)

    projected_name = if source.hidden?, do: "", else: source.name || ""

    base
    |> Map.put(:name, projected_name)
    |> Map.put(:stack_info, stack_info)
  end

  def enrich_stack_object(base, state, %GameObject{} = obj, chars, cm, rules, v) do
    sd = obj.stack_data || %{}
    targets_by_slot = project_targets_by_slot(state, cm, rules, Map.get(sd, :targets), v)

    divisions =
      project_divisions(state, cm, rules, Map.get(sd, :divisions), Map.get(sd, :targets), v)

    stack_info = %{
      kind: :spell,
      copy?: obj.kind == :copy or Map.get(sd, :copy?, false),
      targets: flatten_targets_by_slot(targets_by_slot),
      targets_by_slot: targets_by_slot,
      divisions: divisions,
      modes: project_spell_modes(sd, chars),
      x_value: Map.get(sd, :x_value),
      kicked?: Map.get(sd, :kicked?, false),
      cast_method: project_cast_method(Map.get(sd, :cast_method), obj, chars, v),
      additional_cost_choices: Map.get(sd, :additional_cost_choices, []),
      entry_copy_payments:
        for(
          {id, n} <- Enum.sort(Map.get(sd, :entry_copy_payments, %{})),
          do: %{ability_id: id, count: n}
        ),
      revealed_cost_cards: project_revealed_cost_cards(state, cm, sd),
      hybrid_choice: Map.get(sd, :hybrid_choice),
      total_cost: Map.get(sd, :total_cost)
    }

    Map.put(base, :stack_info, stack_info)
  end

  # CR 702.37b–c / CR 708.2: Casting face down via megamorph is publicly indistinguishable
  # from morph; normalize `:megamorph` to `:morph` for non-controllers and spectators.
  defp project_cast_method(:megamorph, %GameObject{face_down?: true}, chars, viewer)
       when viewer != chars.controller_id,
       do: :morph

  defp project_cast_method(method, _obj, _chars, _viewer), do: method

  defp project_revealed_cost_cards(state, cm, sd) do
    sd
    |> Map.get(:revealed_cost_object_ids, [])
    |> Enum.flat_map(fn oid ->
      case Map.get(cm, oid) || Map.get(state.objects, oid) do
        %Characteristics{name: name} when is_binary(name) -> [%{name: name, hidden?: false}]
        %GameObject{base: %{name: name}} when is_binary(name) -> [%{name: name, hidden?: false}]
        _ -> []
      end
    end)
  end

  defp project_targets_by_slot(state, cm, rules, targets, viewer_id) when is_map(targets) do
    Map.new(targets, fn {slot_id, refs} ->
      projected =
        refs
        |> List.wrap()
        |> Enum.map(&project_target_ref(state, cm, rules, &1, viewer_id))

      {slot_id, projected}
    end)
  end

  defp project_targets_by_slot(_state, _cm, _rules, _targets, _viewer_id), do: %{}

  defp flatten_targets_by_slot(targets_by_slot) when map_size(targets_by_slot) == 0, do: []

  defp flatten_targets_by_slot(targets_by_slot) do
    targets_by_slot
    |> Enum.sort_by(fn {slot_id, _} -> slot_sort_key(slot_id) end)
    |> Enum.flat_map(fn {_slot_id, refs} -> refs end)
  end

  defp slot_sort_key(slot_id) do
    case Enum.find_index(@slot_order, &(&1 == slot_id)) do
      nil -> {1, to_string(slot_id)}
      idx -> {0, idx}
    end
  end

  defp project_divisions(state, cm, rules, divisions, targets, viewer_id)
       when is_map(divisions) and map_size(divisions) > 0 do
    targets_map = if is_map(targets), do: targets, else: %{}

    Map.new(divisions, fn {slot_id, slot_div} ->
      {slot_id,
       project_slot_division(
         state,
         cm,
         rules,
         slot_div,
         Map.get(targets_map, slot_id, []),
         viewer_id
       )}
    end)
  end

  defp project_divisions(_state, _cm, _rules, _divisions, _targets, _viewer_id), do: %{}

  defp project_slot_division(state, cm, rules, slot_div, slot_targets, viewer_id)
       when is_map(slot_div) do
    ordered_refs = ordered_division_refs(slot_div, List.wrap(slot_targets))

    Enum.map(ordered_refs, fn ref ->
      %{
        target: project_target_ref(state, cm, rules, ref, viewer_id),
        amount: Map.fetch!(slot_div, ref)
      }
    end)
  end

  defp project_slot_division(_state, _cm, _rules, _slot_div, _slot_targets, _viewer_id), do: []

  # Emit divided targets in the slot's declared target order first, then any leftover keys.
  defp ordered_division_refs(slot_div, slot_targets) do
    from_targets = Enum.filter(slot_targets, &Map.has_key?(slot_div, &1))
    seen = MapSet.new(from_targets)

    leftovers =
      slot_div
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(seen, &1))
      |> Enum.sort()

    from_targets ++ leftovers
  end

  defp project_target_ref(_state, _cm, _rules, {:player, pid}, _viewer_id) do
    %{kind: :player, player_id: pid}
  end

  defp project_target_ref(state, cm, rules, {:object, oid}, viewer_id) when is_integer(oid) do
    state
    |> project_object_ref(cm, rules, oid, viewer_id)
    |> Map.put(:kind, :object)
  end

  defp project_target_ref(_state, _cm, _rules, other, _viewer_id) do
    %{kind: :player, player_id: other}
  end

  defp project_spell_modes(sd, chars) do
    case Map.get(sd, :chosen_modes, []) do
      [] ->
        []

      chosen ->
        stored_labels = Map.get(sd, :mode_labels, %{})
        fallback_labels = mode_labels_from_abilities(chars.abilities, nil)
        self_label = non_empty_string(chars.name) || "this card"

        Enum.map(chosen, fn id ->
          raw_label = Map.get(stored_labels, id) || Map.get(fallback_labels, id)
          %{id: id, label: render_text(raw_label, self_label, self_label)}
        end)
    end
  end

  defp project_ability_modes(state, cm, sd, self_label, grantor_label) do
    case Map.get(sd, :chosen_modes, []) do
      [] ->
        []

      chosen ->
        stored_labels = Map.get(sd, :mode_labels, %{})
        fallback_labels = ability_fallback_mode_labels(state, cm, sd)

        Enum.map(chosen, fn id ->
          raw_label = Map.get(stored_labels, id) || Map.get(fallback_labels, id)
          %{id: id, label: render_text(raw_label, self_label, grantor_label)}
        end)
    end
  end

  # CR 400.7 / CR 608.2h: Prefer last-known ability definitions over live
  # characteristics so mode labels reflect the source when the ability was stacked.
  defp ability_fallback_mode_labels(state, cm, sd) do
    ab_id = Map.get(sd, :ability_id)
    src_oid = Map.get(sd, :source_object_id)

    lki_abilities = lki_abilities_for(state, sd, src_oid)
    live_abilities = live_abilities_for(cm, src_oid)

    mode_labels_from_abilities(lki_abilities, ab_id)
    |> Map.merge(mode_labels_from_abilities(live_abilities, ab_id), fn _k, v1, _v2 -> v1 end)
  end

  defp lki_abilities_for(state, sd, src_oid) do
    entry = Map.get(sd, :source_lki) || (is_integer(src_oid) && Map.get(state.lki, src_oid))

    case entry do
      %{characteristics: %{abilities: abs}} when is_list(abs) -> abs
      _ -> []
    end
  end

  defp live_abilities_for(cm, src_oid) when is_integer(src_oid) do
    case Map.get(cm, src_oid) do
      %{abilities: abs} when is_list(abs) -> abs
      _ -> []
    end
  end

  defp live_abilities_for(_cm, _src_oid), do: []

  defp mode_labels_from_abilities(abilities, target_ab_id) when is_list(abilities) do
    Enum.reduce(abilities, %{}, fn ab, acc ->
      if is_nil(target_ab_id) or Map.get(ab, :id) == target_ab_id do
        collect_mode_spec_labels(Map.get(ab, :modes), acc)
      else
        acc
      end
    end)
  end

  defp mode_labels_from_abilities(_abilities, _target_ab_id), do: %{}

  defp collect_mode_spec_labels(modes, acc) when is_list(modes) do
    Enum.reduce(modes, acc, fn
      %ModeSpec{id: id, label: label}, m when is_binary(label) -> Map.put_new(m, id, label)
      _, m -> m
    end)
  end

  defp collect_mode_spec_labels(_modes, acc), do: acc

  # --- Keyword and ability projection (CR 113.3, CR 702) ---

  @doc """
  Projects a `MapSet` of internal keyword representations into a deduplicated
  list of plain `t:projected_keyword/0` values via
  `Preme.Projection.Descriptions.project_keyword/1`.
  """
  @spec project_keywords_for_viewer(MapSet.t(term())) :: [projected_keyword()]
  def project_keywords_for_viewer(%MapSet{} = keywords) do
    keywords
    |> MapSet.to_list()
    |> Enum.map(&Descriptions.project_keyword/1)
    |> Enum.uniq()
  end

  @doc """
  Projects an object's list of effective abilities into plain
  `t:projected_ability/0` maps with their CR ability kind (CR 113.3, CR 113.2c,
  CR 702).

  Emits synthesized keyword abilities (such as ward, prowess, or crew) in place
  of their parent `:keyword` entries so ability IDs match legal actions and
  prompts, suppresses duplicate sibling parts for multi-part keywords and
  `:suspend`, splits multi-keyword lines into individual entries, propagates
  `granted?` (setting `line: nil` when granted), and collapses redundant static
  keywords per CR 702 (preferring printed over granted) while preserving every
  distinct instance of non-redundant keywords. Returns `[]` when `abilities` is
  not a list.
  """
  @spec project_abilities_for_viewer(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          [map()],
          String.t() | nil,
          viewer()
        ) :: [projected_ability()]
  def project_abilities_for_viewer(state, cm, rules, abilities, self_name, viewer_id)
      when is_list(abilities) do
    synth_by_origin = index_synthesized_keyword_abilities(abilities)

    {projected_rev, _emitted} =
      Enum.reduce(abilities, {[], MapSet.new()}, fn ab, {acc, emitted} ->
        project_one_effective_ability(
          ab,
          synth_by_origin,
          state,
          cm,
          rules,
          self_name,
          viewer_id,
          {acc, emitted}
        )
      end)

    projected_rev
    |> Enum.reverse()
    |> dedupe_redundant_keyword_abilities()
  end

  def project_abilities_for_viewer(_state, _cm, _rules, _abilities, _self_name, _viewer_id),
    do: []

  # Multi-part keywords (such as fading, vanishing, graft, and modular) share one
  # synthesized ID with their primary trigger first; `Map.put_new/3` keeps that
  # primary entry so sibling parts are skipped via `emitted`.
  defp index_synthesized_keyword_abilities(abilities) do
    Enum.reduce(abilities, %{}, fn
      %{id: {tag, parent_id, kw_idx}} = ab, acc
      when tag in [:keyword_trigger, :granted_ability_keyword_trigger] and is_integer(kw_idx) ->
        Map.put_new(acc, {parent_id, kw_idx}, ab)

      _, acc ->
        acc
    end)
  end

  defp project_one_effective_ability(
         %{kind: :keyword, keywords: kws} = ab,
         synth_by_origin,
         state,
         cm,
         rules,
         self_name,
         viewer_id,
         acc_state
       )
       when is_list(kws) do
    single? = length(kws) == 1
    ab_id = Map.get(ab, :id)
    granted? = ability_granted?(ab)
    line = if granted?, do: nil, else: Map.get(ab, :line)

    kws
    |> Enum.with_index()
    |> Enum.reduce(acc_state, fn {kw, kw_idx}, acc_pair ->
      project_keyword_entry(
        {kw, kw_idx},
        {ab_id, line, single?, granted?},
        synth_by_origin,
        {state, cm, rules, self_name, viewer_id},
        acc_pair
      )
    end)
  end

  defp project_one_effective_ability(
         %{kind: :suspend, id: ab_id} = ab,
         _synth_by_origin,
         state,
         cm,
         rules,
         self_name,
         viewer_id,
         {acc, emitted}
       ) do
    if MapSet.member?(emitted, ab_id) do
      {acc, emitted}
    else
      proj = project_ability_for_viewer(state, cm, rules, ab, self_name, viewer_id)

      # Suppress the two synthesized suspend triggers so suspend projects once.
      emitted =
        emitted
        |> MapSet.put({:keyword_trigger, ab_id, 0})
        |> MapSet.put({:keyword_trigger, ab_id, 1})

      {[{proj, nil} | acc], emitted}
    end
  end

  defp project_one_effective_ability(
         ab,
         _synth_by_origin,
         state,
         cm,
         rules,
         self_name,
         viewer_id,
         {acc, emitted}
       )
       when is_map(ab) do
    if MapSet.member?(emitted, Map.get(ab, :id)) do
      {acc, emitted}
    else
      proj = project_ability_for_viewer(state, cm, rules, ab, self_name, viewer_id)
      {[{proj, nil} | acc], emitted}
    end
  end

  defp project_keyword_entry(
         {kw, kw_idx},
         {ab_id, line, single?, granted?},
         synth_by_origin,
         {state, cm, rules, self_name, viewer_id},
         {acc, emitted}
       ) do
    case Map.fetch(synth_by_origin, {ab_id, kw_idx}) do
      {:ok, synth_ab} ->
        emit_synthesized_keyword(synth_ab, state, cm, rules, self_name, viewer_id, {acc, emitted})

      :error ->
        proj = %{
          id: if(single?, do: ab_id, else: keyword_sub_id(ab_id, kw_idx)),
          line: line,
          kind: keyword_ability_kind(kw),
          text: Descriptions.format_keywords([kw]),
          modes: [],
          from_keyword?: true,
          granted?: granted?
        }

        dedupe_key =
          if Descriptions.redundant_keyword?(kw) do
            Descriptions.project_keyword(kw)
          else
            nil
          end

        {[{proj, dedupe_key} | acc], emitted}
    end
  end

  defp emit_synthesized_keyword(synth_ab, state, cm, rules, self_name, viewer_id, {acc, emitted}) do
    synth_id = Map.get(synth_ab, :id)

    if MapSet.member?(emitted, synth_id) do
      {acc, emitted}
    else
      proj = project_ability_for_viewer(state, cm, rules, synth_ab, self_name, viewer_id)
      {[{proj, nil} | acc], MapSet.put(emitted, synth_id)}
    end
  end

  # CR 702: Collapse redundant static keywords to a single entry, preferring
  # printed instances over granted ones while keeping non-redundant instances (`nil` key).
  defp dedupe_redundant_keyword_abilities(tagged_abilities) do
    printed_keys =
      Enum.reduce(tagged_abilities, MapSet.new(), fn
        {%{granted?: false}, key}, acc when not is_nil(key) -> MapSet.put(acc, key)
        _, acc -> acc
      end)

    {kept_rev, _seen} =
      Enum.reduce(tagged_abilities, {[], MapSet.new()}, fn
        {proj, nil}, {acc, seen} ->
          {[proj | acc], seen}

        {%{granted?: true} = proj, key}, {acc, seen} ->
          if MapSet.member?(printed_keys, key) or MapSet.member?(seen, key) do
            {acc, seen}
          else
            {[proj | acc], MapSet.put(seen, key)}
          end

        {proj, key}, {acc, seen} ->
          if MapSet.member?(seen, key) do
            {acc, seen}
          else
            {[proj | acc], MapSet.put(seen, key)}
          end
      end)

    Enum.reverse(kept_rev)
  end

  defp keyword_sub_id({:line, n}, kw_idx) when is_integer(n), do: {:line, n, kw_idx}
  defp keyword_sub_id(ab_id, kw_idx), do: {:keyword_entry, ab_id, kw_idx}

  defp keyword_ability_kind(:prowess), do: :triggered
  defp keyword_ability_kind(:evolve), do: :triggered
  defp keyword_ability_kind(:mentor), do: :triggered
  defp keyword_ability_kind(:battle_cry), do: :triggered
  defp keyword_ability_kind(:enlist), do: :triggered
  defp keyword_ability_kind(:myriad), do: :triggered
  defp keyword_ability_kind(:living_weapon), do: :triggered
  defp keyword_ability_kind(:for_mirrodin), do: :triggered
  defp keyword_ability_kind(:exalted), do: :triggered
  defp keyword_ability_kind(:cascade), do: :triggered
  defp keyword_ability_kind(:storm), do: :triggered
  defp keyword_ability_kind(:conspire), do: :triggered
  defp keyword_ability_kind(:flanking), do: :triggered
  defp keyword_ability_kind(:persist), do: :triggered
  defp keyword_ability_kind(:undying), do: :triggered
  defp keyword_ability_kind({:bushido, _}), do: :triggered
  defp keyword_ability_kind({:soulshift, _}), do: :triggered
  defp keyword_ability_kind({:afterlife, _}), do: :triggered
  defp keyword_ability_kind({:mobilize, _}), do: :triggered
  defp keyword_ability_kind({:fabricate, _}), do: :triggered
  defp keyword_ability_kind({:renown, _}), do: :triggered
  defp keyword_ability_kind({:modular, _}), do: :triggered
  defp keyword_ability_kind({:graft, _}), do: :triggered
  defp keyword_ability_kind(:ravenous), do: :triggered
  defp keyword_ability_kind({:rampage, _}), do: :triggered
  defp keyword_ability_kind({:casualty, _}), do: :triggered
  defp keyword_ability_kind({:fading, _}), do: :triggered
  defp keyword_ability_kind({:vanishing, _}), do: :triggered
  defp keyword_ability_kind({:backup, _}), do: :triggered
  defp keyword_ability_kind({:ward, _}), do: :triggered
  defp keyword_ability_kind({:squad, _}), do: :triggered
  defp keyword_ability_kind({:offspring, _}), do: :triggered
  defp keyword_ability_kind({:crew, _}), do: :activated
  defp keyword_ability_kind({:typecycling, _}), do: :activated
  defp keyword_ability_kind(_), do: :static

  @doc """
  Projects a single ability map `ab` into a `t:projected_ability/0` map for
  `viewer_id`.

  Resolves the CR ability kind (classifying mana abilities before `:activated`
  and `:triggered`), renders stored rules text or synthesizes missing keyword
  text with `{SELF}` and `{GRANTOR}` labels, projects modal choices, and sets
  `from_keyword?` and `granted?` (clearing `line` to `nil` when granted).
  """
  @spec project_ability_for_viewer(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          map(),
          String.t() | nil,
          viewer()
        ) :: projected_ability()
  def project_ability_for_viewer(state, cm, rules, ab, self_name, viewer_id) when is_map(ab) do
    self_label = non_empty_string(self_name) || "this card"
    grantor_label = resolve_grantor_label(state, cm, rules, ab, self_label, viewer_id)
    granted? = ability_granted?(ab)

    %{
      id: Map.get(ab, :id),
      line: if(granted?, do: nil, else: Map.get(ab, :line)),
      kind: project_ability_kind(ab),
      text: project_ability_text(ab, self_label, grantor_label),
      modes: project_mode_list(Map.get(ab, :modes), self_label, grantor_label),
      from_keyword?: ability_from_keyword?(ab),
      granted?: granted?
    }
  end

  # CR 605.1: Classify mana abilities first so activated and triggered mana
  # abilities report `:mana` instead of `:activated` or `:triggered`.
  defp project_ability_kind(ab) do
    cond do
      Characteristics.mana_ability?(ab) -> :mana
      Map.get(ab, :kind) == :activated -> :activated
      Map.get(ab, :kind) == :triggered -> :triggered
      Map.get(ab, :kind) == :spell -> :spell
      Map.get(ab, :kind) == :keyword -> keyword_line_kind(Map.get(ab, :keywords))
      true -> :static
    end
  end

  defp keyword_line_kind([kw]), do: keyword_ability_kind(kw)
  defp keyword_line_kind(_), do: :static

  defp project_ability_text(ab, self_label, grantor_label) do
    case Map.get(ab, :text) do
      text when is_binary(text) and text != "" ->
        render_text(text, self_label, grantor_label)

      _ ->
        synthesize_ability_text(ab, self_label, grantor_label)
    end
  end

  defp synthesize_ability_text(%{kind: :keyword, keywords: kws}, _self_label, _grantor_label)
       when is_list(kws) do
    Descriptions.format_keywords(kws)
  end

  defp synthesize_ability_text(%{kind: :enchant, filter: filter}, self_label, grantor_label) do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Enchant #{Descriptions.describe_predicate(filter, ctx)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, equip?: true, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Equip #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, equip?: true, cost: costs},
         self_label,
         grantor_label
       )
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Equip—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(%{kind: :kicker, cost: mc}, _self_label, _grantor_label)
       when is_map(mc) do
    "Kicker #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :kicker, cost: [{:mana, mc}]}, _self_label, _grantor_label)
       when is_map(mc) do
    "Kicker #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :kicker, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Kicker—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(%{kind: :bestow, cost: [{:mana, mc}]}, _self_label, _grantor_label)
       when is_map(mc) do
    "Bestow #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :bestow, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Bestow—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(
         %{kind: :buyback, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Buyback #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :buyback, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Buyback—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(%{kind: :dash, cost: mc}, _self_label, _grantor_label)
       when is_map(mc) do
    "Dash #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :morph, megamorph?: true, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Megamorph #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :morph, megamorph?: true, cost: costs},
         self_label,
         grantor_label
       )
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Megamorph—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(%{kind: :morph, cost: [{:mana, mc}]}, _self_label, _grantor_label)
       when is_map(mc) do
    "Morph #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :morph, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Morph—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(
         %{kind: :disguise, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Disguise #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :disguise, cost: mc}, _self_label, _grantor_label)
       when is_map(mc) do
    "Disguise #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :disguise, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Disguise—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(
         %{kind: :madness, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Madness #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :madness, cost: mc}, _self_label, _grantor_label)
       when is_map(mc) do
    "Madness #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :madness, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Madness—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(%{kind: :madness}, _self_label, _grantor_label), do: "Madness"

  defp synthesize_ability_text(
         %{kind: :suspend, count: :x_nonzero, cost: mc},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Suspend X—#{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :suspend, count: n, cost: mc},
         _self_label,
         _grantor_label
       )
       when is_integer(n) and is_map(mc) do
    "Suspend #{n}—#{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :suspend}, _self_label, _grantor_label), do: "Suspend"

  defp synthesize_ability_text(%{kind: :foretell, cost: mc}, _self_label, _grantor_label)
       when is_map(mc) do
    "Foretell #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :foretell, cost: {:card_mana_cost_reduced, red_cost}},
         _self_label,
         _grantor_label
       )
       when is_map(red_cost) do
    "Foretell (mana cost reduced by #{ManaCost.format(red_cost)})"
  end

  defp synthesize_ability_text(%{kind: :plot, cost: mc}, _self_label, _grantor_label)
       when is_map(mc) do
    "Plot #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :flashback, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Flashback #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(%{kind: :flashback, cost: costs}, self_label, grantor_label)
       when is_list(costs) and costs != [] do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Flashback—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(%{kind: :flashback}, _self_label, _grantor_label),
    do: "Flashback"

  defp synthesize_ability_text(
         %{
           kind: :cost_reduction,
           affinity?: true,
           amount: {:count, {:objects_in, :battlefield, pred}}
         },
         self_label,
         grantor_label
       ) do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Affinity for #{Descriptions.describe_predicate_plural(strip_affinity_controller(pred), ctx)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, cycling?: true, cost: [{:mana, mc}, {:discard, :self}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Cycling #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, cycling?: true, cost: costs},
         self_label,
         grantor_label
       )
       when is_list(costs) do
    other_costs = Enum.reject(costs, &(&1 == {:discard, :self}))
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Cycling—#{Descriptions.describe_cost_list(other_costs, ctx)}."
  end

  defp synthesize_ability_text(
         %{kind: :activated, unearth?: true, cost: [{:mana, mc}]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Unearth #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, unearth?: true, cost: costs},
         self_label,
         grantor_label
       )
       when is_list(costs) do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Unearth—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(
         %{
           kind: :triggered,
           cumulative_upkeep?: true,
           effect: {:cumulative_upkeep, :self, [{:mana, mc}]}
         },
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Cumulative upkeep #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{
           kind: :triggered,
           cumulative_upkeep?: true,
           effect: {:cumulative_upkeep, :self, costs}
         },
         self_label,
         grantor_label
       )
       when is_list(costs) do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Cumulative upkeep—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(
         %{kind: :activated, encore?: true, cost: [{:mana, mc} | _]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Encore #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, encore?: true},
         _self_label,
         _grantor_label
       ) do
    "Encore"
  end

  defp synthesize_ability_text(
         %{kind: :activated, ninjutsu?: true, cost: [{:mana, mc} | _]},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Ninjutsu #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :activated, station?: true},
         _self_label,
         _grantor_label
       ) do
    "Station"
  end

  defp synthesize_ability_text(
         %{kind: :triggered, echo?: true, effect: {:may_pay_cost, _, [{:mana, mc}], _}},
         _self_label,
         _grantor_label
       )
       when is_map(mc) do
    "Echo #{ManaCost.format(mc)}"
  end

  defp synthesize_ability_text(
         %{kind: :triggered, echo?: true, effect: {:may_pay_cost, _, costs, _}},
         self_label,
         grantor_label
       )
       when is_list(costs) do
    ctx = %{self_label: self_label, grantor_label: grantor_label}
    "Echo—#{Descriptions.describe_cost_list(costs, ctx)}."
  end

  defp synthesize_ability_text(_ab, _self_label, _grantor_label), do: nil

  # Remove the implicit `{:controller, :you}` predicate from affinity filters so
  # synthesized text reads as "Affinity for <plural type>".
  defp strip_affinity_controller({:and, parts}) when is_list(parts) do
    case strip_affinity_and_parts(parts) do
      [] -> :permanent
      [single] -> single
      rest -> {:and, rest}
    end
  end

  defp strip_affinity_controller(pred), do: pred

  defp strip_affinity_and_parts(parts) do
    Enum.flat_map(parts, fn
      {:controller, :you} -> []
      {:and, inner} when is_list(inner) -> strip_affinity_and_parts(inner)
      other -> [other]
    end)
  end

  defp ability_from_keyword?(%{kind: :keyword}), do: true

  defp ability_from_keyword?(%{kind: kind})
       when kind in [
              :enchant,
              :kicker,
              :flashback,
              :bestow,
              :buyback,
              :dash,
              :morph,
              :disguise,
              :madness,
              :suspend,
              :foretell,
              :plot
            ],
       do: true

  defp ability_from_keyword?(%{kind: :activated, equip?: true}), do: true
  defp ability_from_keyword?(%{kind: :activated, cycling?: true}), do: true
  defp ability_from_keyword?(%{kind: :activated, station?: true}), do: true
  defp ability_from_keyword?(%{kind: :triggered, echo?: true}), do: true
  defp ability_from_keyword?(%{kind: :triggered, cumulative_upkeep?: true}), do: true
  defp ability_from_keyword?(%{kind: :activated, unearth?: true}), do: true
  defp ability_from_keyword?(%{kind: :activated, encore?: true}), do: true
  defp ability_from_keyword?(%{kind: :activated, ninjutsu?: true}), do: true
  defp ability_from_keyword?(%{kind: :cost_reduction, affinity?: true}), do: true

  defp ability_from_keyword?(%{id: {tag, _, _}})
       when tag in [
              :keyword_trigger,
              :granted_keyword,
              :granted_keyword_trigger,
              :granted_ability_keyword_trigger
            ],
       do: true

  defp ability_from_keyword?(_ab), do: false

  defp ability_granted?(%{granted?: true}), do: true
  defp ability_granted?(%{id: id}), do: granted_ability_id?(id)
  defp ability_granted?(_ab), do: false

  defp granted_ability_id?({tag, _, _})
       when tag in [
              :granted_keyword,
              :granted_keyword_trigger,
              :granted_ability,
              :granted_ability_keyword_trigger
            ],
       do: true

  defp granted_ability_id?({:keyword_entry, inner_id, _}), do: granted_ability_id?(inner_id)
  defp granted_ability_id?(_id), do: false

  @doc """
  Projects a list of `%ModeSpec{}` structs or plain mode maps into
  `t:projected_mode/0` entries with `{SELF}` and `{GRANTOR}` placeholders
  rendered. Returns `[]` for non-list inputs.
  """
  @spec project_mode_list(term(), String.t() | nil, String.t() | nil) :: [projected_mode()]
  def project_mode_list(modes, self_label, grantor_label) when is_list(modes) do
    Enum.map(modes, fn
      %ModeSpec{id: id, label: label} ->
        %{id: id, label: render_text(label, self_label, grantor_label)}

      %{id: id, label: label} ->
        %{id: id, label: render_text(label, self_label, grantor_label)}

      %{id: id} ->
        %{id: id, label: nil}
    end)
  end

  def project_mode_list(_other, _self_label, _grantor_label), do: []

  # --- Target description context and retargeting ---

  @doc """
  Builds the template rendering context map passed to `project_target_spec/3`
  for an active targeting or retargeting `%Prompt{}`.

  Inspects `prompt.continuation` (spell casting, ability activation, trigger
  targeting, spell/ability copy new-targets, stack retargeting, or generic
  prompt options) to attach dynamic fields (`:x_value`, `:kicked?`,
  `:source_power`, `:choices`) and fallback `:self_label`. Withholds
  `:source_power`, `:choices`, and fallback names whenever the prompt source is
  hidden from `viewer_id`.
  """
  @spec target_description_ctx(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          viewer(),
          Prompt.t(),
          %{
            source: projected_object_ref() | nil,
            self_label: String.t(),
            grantor_label: String.t()
          }
        ) :: map()
  def target_description_ctx(
        state,
        cm,
        rules,
        viewer_id,
        %Prompt{continuation: cont, options: opts},
        %{source: source, self_label: self_l, grantor_label: gr_l}
      ) do
    base = %{self_label: self_l, grantor_label: gr_l}
    view = %{state: state, cm: cm, rules: rules, viewer_id: viewer_id, source: source}
    target_ctx_for_continuation(view, cont, opts, base)
  end

  defp target_ctx_for_continuation(
         %{state: state, cm: cm, rules: rules, viewer_id: viewer_id, source: source},
         {Stack, :handle_cast_choose_targets, %{cast_ctx: cast_ctx}},
         _opts,
         base
       ) do
    base =
      base
      |> put_fallback_label(source, Map.get(cast_ctx, :spell_name))
      |> Map.put(:x_value, Map.get(cast_ctx, :x_value))
      |> Map.put(:kicked?, Map.get(cast_ctx, :kicked?, false))

    if match?(%{hidden?: true}, source) do
      base
    else
      add_object_ctx(state, cm, rules, viewer_id, Map.get(cast_ctx, :spell_id), base)
    end
  end

  defp target_ctx_for_continuation(
         %{state: state, cm: cm, rules: rules, viewer_id: viewer_id, source: source},
         {Stack, :handle_activate_choose_targets, %{act_ctx: act_ctx}},
         _opts,
         base
       ) do
    base =
      base
      |> put_fallback_label(source, Map.get(act_ctx, :source_name))
      |> Map.put(:x_value, Map.get(act_ctx, :x_value))

    if match?(%{hidden?: true}, source) do
      base
    else
      add_object_ctx(state, cm, rules, viewer_id, Map.get(act_ctx, :source_oid), base)
    end
  end

  defp target_ctx_for_continuation(
         %{state: state, cm: cm, rules: rules, viewer_id: viewer_id, source: source},
         {Triggers, :handle_trigger_choose_targets, %{trigger: %PendingTrigger{} = trig}},
         _opts,
         base
       ) do
    add_trigger_ctx(state, cm, rules, viewer_id, trig, source, base)
  end

  defp target_ctx_for_continuation(
         %{state: state, cm: cm, rules: rules, viewer_id: viewer_id},
         {VM, :handle_new_targets, %{copy: %GameObject{} = copy}},
         _opts,
         base
       ) do
    sd = copy.stack_data || %{}
    {copy_label, hidden?} = copy_self_label_and_hidden(state, cm, rules, viewer_id, copy, sd)

    next =
      %{base | self_label: copy_label}
      |> Map.put(:x_value, Map.get(sd, :x_value))
      |> Map.put(:kicked?, Map.get(sd, :kicked?, false))

    if hidden? do
      next
    else
      add_stack_data_source_ctx(next, state, cm, rules, viewer_id, sd)
    end
  end

  defp target_ctx_for_continuation(
         %{state: state, cm: cm, rules: rules, viewer_id: viewer_id},
         {VM, :handle_retarget_stack_object, %{target_stack_oid: stack_oid}},
         _opts,
         base
       ) do
    add_stack_oid_ctx(state, cm, rules, viewer_id, stack_oid, base)
  end

  defp target_ctx_for_continuation(
         %{state: state, cm: cm, rules: rules, viewer_id: viewer_id, source: source},
         _cont,
         opts,
         base
       ) do
    if match?(%{hidden?: true}, source) do
      base
    else
      oid = Map.get(opts, :source_object_id) || Map.get(opts, :spell_id)
      add_object_ctx(state, cm, rules, viewer_id, oid, base)
    end
  end

  defp put_fallback_label(base, %{hidden?: true}, _candidate), do: base

  defp put_fallback_label(base, %{name: name}, _candidate) when is_binary(name) and name != "",
    do: base

  defp put_fallback_label(%{self_label: "this card"} = base, _source, candidate) do
    case non_empty_string(candidate) do
      nil -> base
      label -> %{base | self_label: label}
    end
  end

  defp put_fallback_label(base, _source, _candidate), do: base

  defp copy_self_label_and_hidden(
         state,
         cm,
         rules,
         viewer_id,
         %GameObject{kind: :ability} = copy,
         sd
       ) do
    src_ref = project_ability_source_ref(state, cm, rules, sd, viewer_id, copy.object_id, [])

    if src_ref.hidden? do
      {"this card", true}
    else
      {non_empty_string(src_ref.name) || "this card", false}
    end
  end

  defp copy_self_label_and_hidden(_state, _cm, _rules, _viewer_id, %GameObject{base: base}, _sd) do
    {non_empty_string(base && base.name) || "this card", false}
  end

  defp add_trigger_ctx(state, cm, rules, viewer_id, %PendingTrigger{} = trig, source, base) do
    base =
      base
      |> put_fallback_label(source, trig.source_name)
      |> Map.put(:x_value, Map.get(trig, :x_value))

    if match?(%{hidden?: true}, source) do
      base
    else
      base = add_object_ctx(state, cm, rules, viewer_id, trig.source_object_id, base)

      case trig.source_lki do
        %{characteristics: %{power: p}} when is_integer(p) ->
          Map.put_new(base, :source_power, p)

        _ ->
          base
      end
    end
  end

  defp add_stack_oid_ctx(state, cm, rules, viewer_id, stack_oid, base)
       when is_integer(stack_oid) do
    case Map.get(state.objects, stack_oid) do
      %GameObject{stack_data: %{} = sd} ->
        ref = project_object_ref(state, cm, rules, stack_oid, viewer_id)
        label = if ref.hidden?, do: "this card", else: non_empty_string(ref.name) || "this card"

        next =
          %{base | self_label: label}
          |> Map.put(:x_value, Map.get(sd, :x_value))
          |> Map.put(:kicked?, Map.get(sd, :kicked?, false))

        if ref.hidden? do
          next
        else
          next
          |> add_stack_data_source_ctx(state, cm, rules, viewer_id, sd)
          |> then(&add_object_ctx(state, cm, rules, viewer_id, stack_oid, &1))
        end

      _ ->
        base
    end
  end

  defp add_stack_oid_ctx(_state, _cm, _rules, _viewer_id, _stack_oid, base), do: base

  defp add_stack_data_source_ctx(base, state, cm, rules, viewer_id, sd) when is_map(sd) do
    base = add_object_ctx(state, cm, rules, viewer_id, Map.get(sd, :source_object_id), base)

    case Map.get(state.lki, Map.get(sd, :source_object_id)) do
      %{characteristics: %{power: p}} when is_integer(p) ->
        Map.put_new(base, :source_power, p)

      _ ->
        base
    end
  end

  defp add_object_ctx(state, cm, rules, viewer_id, oid, base) when is_integer(oid) do
    if object_visible_to_viewer?(state, rules, oid, viewer_id) do
      base =
        case Map.get(cm, oid) do
          %Characteristics{power: p} when is_integer(p) -> Map.put_new(base, :source_power, p)
          _ -> base
        end

      case Map.get(state.objects, oid) do
        %GameObject{choices: choices} when is_map(choices) and map_size(choices) > 0 ->
          Map.put_new(base, :choices, choices)

        _ ->
          base
      end
    else
      base
    end
  end

  defp add_object_ctx(_state, _cm, _rules, _viewer_id, _oid, base), do: base

  @doc """
  Resolves the preserved division amounts (`[pos_integer()] | nil`) for a
  retargeting slot (CR 115.7d).

  Returns `slot[:kept_division]` when already populated; otherwise reads
  existing divisions from the copy or stack object in `prompt.continuation` and
  delegates to `Preme.Targeting.slot_kept_division/3`.
  """
  @spec slot_kept_division(GameState.t(), Prompt.t(), map()) :: [pos_integer()] | nil
  def slot_kept_division(state, %Prompt{continuation: cont}, slot) when is_map(slot) do
    case Map.fetch(slot, :kept_division) do
      {:ok, kept_div} ->
        kept_div

      :error ->
        divisions = retarget_prompt_divisions(state, cont)
        Targeting.slot_kept_division(divisions, Map.get(slot, :slot_id), Map.get(slot, :current))
    end
  end

  defp retarget_prompt_divisions(_state, {VM, :handle_new_targets, %{copy: %GameObject{} = copy}}) do
    Map.get(copy.stack_data || %{}, :divisions)
  end

  defp retarget_prompt_divisions(
         state,
         {VM, :handle_retarget_stack_object, %{target_stack_oid: stack_oid}}
       )
       when is_integer(stack_oid) do
    case Map.get(state.objects, stack_oid) do
      %GameObject{stack_data: %{} = sd} -> Map.get(sd, :divisions)
      _ -> nil
    end
  end

  defp retarget_prompt_divisions(_state, _cont), do: nil

  @doc """
  Converts a `%TargetSpec{}` into a plain `t:projected_target_spec/0` map via
  `Preme.Projection.Descriptions.describe_target_spec/3`, or passes through an
  already-plain map carrying `:description`.
  """
  @spec project_target_spec(
          TargetSpec.t() | map(),
          {non_neg_integer(), non_neg_integer()},
          map()
        ) :: projected_target_spec()
  def project_target_spec(%TargetSpec{} = spec, bounds, ctx) do
    Descriptions.describe_target_spec(spec, bounds, ctx)
  end

  def project_target_spec(%{description: _} = already_plain, _bounds, _ctx), do: already_plain

  # --- Trigger, replacement, and text rendering ---

  @doc """
  Renders a pending trigger map `trig` into a viewer-filtered summary for
  trigger-ordering prompts.

  Redacts hidden source identities, substitutes `{SELF}` and `{GRANTOR}`
  placeholders in `:text` and `:modes`, and attaches optional public
  disambiguators (`:counter_move`, `:enlisted_object_id`, `:squad_count`).
  """
  @spec render_trigger_summary(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          map(),
          viewer()
        ) :: map()
  def render_trigger_summary(state, cm, rules, trig, viewer_id) when is_map(trig) do
    src_ref =
      project_object_ref(state, cm, rules, Map.get(trig, :source_object_id), viewer_id,
        fallback_lki: Map.get(trig, :source_lki),
        fallback_zone: Map.get(trig, :source_zone),
        fallback_name: Map.get(trig, :source_name)
      )

    self_label = if(src_ref.hidden?, do: "this card", else: src_ref.name || "this card")
    grantor_label = resolve_grantor_label(state, cm, rules, trig, self_label, viewer_id)

    %{
      id: Map.get(trig, :id),
      source_object_id: src_ref.object_id,
      source_name: if(src_ref.hidden?, do: nil, else: src_ref.name),
      ability_id: Map.get(trig, :ability_id),
      line: Map.get(trig, :line),
      text: render_text(Map.get(trig, :text), self_label, grantor_label),
      modes: project_mode_list(Map.get(trig, :modes), self_label, grantor_label)
    }
    |> add_counter_move(state, trig)
    |> add_enlisted_object(trig)
    |> add_squad_count(trig)
  end

  # Identical squad triggers can carry different payment counts; attach the public
  # count so ordering prompts and stack entries identify the same instance.
  defp add_squad_count(view, %{
         effect: {:create_token, _, _, {:entry_copy_count, id}, _},
         triggering_event: %{meta: %{entry_copy_payments: paid}}
       }),
       do: Map.put(view, :squad_count, Map.fetch!(paid, id))

  defp add_squad_count(view, _), do: view

  # Ordering prompts and stack entries must identify the same enlisted creature,
  # even when one attacker has multiple instances of enlist.
  defp add_enlisted_object(view, %{event: :enlist, triggering_object_id: oid}),
    do: Map.put(view, :enlisted_object_id, oid)

  defp add_enlisted_object(view, %{
         triggering_event: %Preme.Events.DeclareAttackers{enlisted: paid},
         source_object_id: source,
         ability_id: ability
       }) do
    case Map.fetch(paid, {source, ability}) do
      {:ok, oid} -> Map.put(view, :enlisted_object_id, oid)
      :error -> view
    end
  end

  defp add_enlisted_object(view, _), do: view

  @doc """
  Attaches a public `:counter_move` map (`%{from: oid, to: oid, kind: kind}`) to
  `view` when `source` describes an untargeted counter-moving trigger or
  `VM.handle_confirm_may` prompt (such as graft).

  For trigger or stack-data maps, only attaches `:counter_move` when both `:from`
  and `:to` are live objects on `:battlefield`. For `:confirm_may` prompts
  wrapping `{:move_counter, ...}`, resolves endpoints via
  `Preme.Effects.CounterMove.resolve/4`. Returns `view` unchanged otherwise.
  """
  def add_counter_move(view, state, %{
        effect: {:may, :controller, {:move_counter, :self, :triggering_object, kind}},
        source_object_id: from,
        triggering_object_id: to
      }) do
    if match?(%GameObject{zone: :battlefield}, state.objects[from]) and
         match?(%GameObject{zone: :battlefield}, state.objects[to]) do
      Map.put(view, :counter_move, %{from: from, to: to, kind: kind})
    else
      view
    end
  end

  def add_counter_move(view, state, %Prompt{
        continuation:
          {VM, :handle_confirm_may,
           %{inner_op: {:move_counter, _, _, _} = op, ctx: ctx, env: env}}
      }) do
    case CounterMove.resolve(state, op, ctx, env) do
      nil -> view
      move -> Map.put(view, :counter_move, Map.take(move, [:from, :to, :kind]))
    end
  end

  def add_counter_move(view, _state, _other) do
    view
  end

  @doc """
  Projects a replacement or damage-prevention candidate map `cand` for
  `viewer_id`.

  Projects integer `:source_object_id` references via `project_object_ref/6`
  (honoring optional `shown_eids`), redacts hidden source identities to `nil`
  and `"this card"`, resolves `:from_object_id` for `{GRANTOR}`, and renders
  `{SELF}`/`{GRANTOR}` placeholders in `:text`.
  """
  @spec render_replacement_candidate(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          map(),
          viewer(),
          MapSet.t() | nil
        ) :: map()
  def render_replacement_candidate(state, cm, rules, cand, viewer_id, shown_eids \\ nil)
      when is_map(cand) do
    raw_src_oid = Map.get(cand, :source_object_id)

    {src_oid, src_name, self_label} =
      if is_integer(raw_src_oid) do
        src_ref =
          project_object_ref(state, cm, rules, raw_src_oid, viewer_id,
            shown_eids: shown_eids,
            fallback_name: Map.get(cand, :source_name)
          )

        if src_ref.hidden? do
          {nil, nil, "this card"}
        else
          {src_ref.object_id, src_ref.name, src_ref.name || "this card"}
        end
      else
        name = non_empty_string(Map.get(cand, :source_name))
        {nil, name, name || "this card"}
      end

    grantor_label = resolve_grantor_label(state, cm, rules, cand, self_label, viewer_id)

    %{
      id: Map.get(cand, :id),
      kind: Map.get(cand, :kind),
      source_object_id: src_oid,
      source_name: src_name,
      line: Map.get(cand, :line),
      text: render_text(Map.get(cand, :text), self_label, grantor_label)
    }
  end

  @doc """
  Resolves the display label substituted for `{GRANTOR}` in granted ability,
  trigger, or replacement text.

  When `map` contains an integer `:from_object_id`, projects that object for
  `viewer_id` and returns its name when visible and non-empty, or a generic
  hidden-zone phrase (such as `"a card in <player>'s hand"` or `"a hidden card"`)
  when hidden. Returns `fallback_label` when `:from_object_id` is absent.
  """
  @spec resolve_grantor_label(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          map(),
          String.t(),
          viewer()
        ) :: String.t()
  def resolve_grantor_label(state, cm, rules, map, fallback_label, viewer_id) do
    case Map.get(map, :from_object_id) do
      from_oid when is_integer(from_oid) ->
        ref = project_object_ref(state, cm, rules, from_oid, viewer_id)

        if not ref.hidden? and is_binary(ref.name) and ref.name != "" do
          ref.name
        else
          describe_hidden_ref(state, ref)
        end

      _ ->
        fallback_label
    end
  end

  defp describe_hidden_ref(state, %{zone: zone, owner_id: owner_id}) do
    format_hidden_zone(zone, player_display_name(state, owner_id))
  end

  defp player_display_name(state, owner_id) when not is_nil(owner_id) do
    case Map.get(state.players, owner_id) do
      %Player{name: name} when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  defp player_display_name(_state, _owner_id), do: nil

  defp format_hidden_zone(:hand, name) when is_binary(name), do: "a card in #{name}'s hand"
  defp format_hidden_zone(:library, name) when is_binary(name), do: "a card in #{name}'s library"
  defp format_hidden_zone(:hand, nil), do: "a card in a hand"
  defp format_hidden_zone(:library, nil), do: "a card in a library"

  defp format_hidden_zone(zone, name)
       when is_atom(zone) and not is_nil(zone) and is_binary(name) do
    "a card in #{name}'s #{zone}"
  end

  defp format_hidden_zone(_zone, _name), do: "a hidden card"

  @doc """
  Substitutes `{SELF}` and `{GRANTOR}` placeholders in `text` using `self_label`
  (defaulting to `"this card"`) and `grantor_label` (defaulting to the resolved
  self label).

  Returns `text` unchanged when it contains no `"{"`, and `nil` for non-binary
  inputs.
  """
  @spec render_text(String.t() | nil, String.t() | nil, String.t() | nil) :: String.t() | nil
  def render_text(text, self_label, grantor_label) when is_binary(text) do
    if String.contains?(text, "{") do
      self_rep = non_empty_string(self_label) || "this card"
      grantor_rep = non_empty_string(grantor_label) || self_rep

      text
      |> String.replace("{SELF}", self_rep)
      |> String.replace("{GRANTOR}", grantor_rep)
    else
      text
    end
  end

  def render_text(_text, _self_label, _grantor_label), do: nil

  # --- Combat projection (CR 506–511) ---

  @doc """
  Projects `state.combat` into a public `t:projected_combat/0` snapshot
  (CR 506–511), or returns `nil` when combat is inactive.

  Filters attackers, blockers, and cross-references (`blocked_by`, `blocking`)
  to live `:battlefield` permanents, sorts attackers and blockers by object ID,
  preserves `blocked?` from `combat.blocked_attackers` even after blockers leave
  the battlefield (CR 509.1h), and requires `chars_map` to contain entries for
  live battlefield attack targets.
  """
  @spec project_combat(GameState.t(), %{optional(GameObject.object_id()) => Characteristics.t()}) ::
          projected_combat() | nil
  def project_combat(%GameState{combat: nil}, _chars_map), do: nil

  def project_combat(%GameState{combat: %CombatState{} = combat} = state, chars_map) do
    attackers =
      combat.attackers
      |> Enum.filter(fn {aid, _target} -> live_battlefield?(state, aid) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {aid, target} ->
        # CR 509.1h: Once blocked, an attacker remains blocked even if all blockers leave.
        blocked? = MapSet.member?(combat.blocked_attackers, aid)

        live_blockers =
          combat.blocked_by |> Map.get(aid, []) |> Enum.filter(&live_battlefield?(state, &1))

        %{
          attacker_id: aid,
          target: project_attack_target(state, chars_map, target),
          defending_player_id: Map.get(combat.attacker_defenders, aid),
          blocked?: blocked?,
          unblocked?: combat.blockers_declared? and not blocked?,
          blocked_by: live_blockers,
          damage_assignment_order: nil
        }
      end)

    blockers =
      combat.blockers
      |> Enum.filter(fn {bid, _aids} -> live_battlefield?(state, bid) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {bid, aids} ->
        %{
          blocker_id: bid,
          blocking: Enum.filter(aids, &live_battlefield?(state, &1))
        }
      end)

    %{
      damage_step: combat.damage_step,
      attackers_declared?: combat.attackers_declared?,
      blockers_declared?: combat.blockers_declared?,
      attackers: attackers,
      blockers: blockers
    }
  end

  defp project_attack_target(_state, _chars_map, nil), do: nil

  defp project_attack_target(_state, _chars_map, {:player, pid}) do
    %{kind: :player, player_id: pid}
  end

  defp project_attack_target(state, chars_map, {:object, oid}) when is_integer(oid) do
    if live_battlefield?(state, oid) do
      chars = Map.fetch!(chars_map, oid)

      kind =
        cond do
          :planeswalker in chars.types -> :planeswalker
          :battle in chars.types -> :battle
          true -> :object
        end

      %{kind: kind, object_id: oid, name: chars.name}
    else
      nil
    end
  end

  defp live_battlefield?(state, oid) do
    match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid))
  end

  # --- Prompt source projection ---

  @doc """
  Resolves a viewer-filtered `t:projected_object_ref/0` identifying the object
  responsible for an active `%Prompt{}`, or `nil` when the prompt has no source
  object.

  Dispatches on `prompt.continuation` across stack casting and activation prompts
  (revealing hidden-zone activated and mana ability sources per CR 602.2a and
  CR 605.3b), pending trigger prompts, effect VM and library-action prompts,
  damage-prevention split prompts, and replacement-choice prompts.
  """
  @spec project_prompt_source(
          GameState.t(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          RuleEffects.t(),
          Prompt.t(),
          viewer()
        ) :: projected_object_ref() | nil
  def project_prompt_source(state, cm, rules, %Prompt{continuation: {Stack, _fun, ctx}} = pr, v) do
    project_stack_prompt_source(state, cm, rules, pr.options, ctx, v)
  end

  def project_prompt_source(
        state,
        cm,
        rules,
        %Prompt{continuation: {Triggers, _fun, %{trigger: %PendingTrigger{} = trig}}},
        v
      ) do
    if is_integer(trig.source_object_id) or not is_nil(trig.source_zone) or
         not is_nil(trig.source_lki) do
      project_object_ref(state, cm, rules, trig.source_object_id, v,
        fallback_lki: trig.source_lki,
        fallback_zone: trig.source_zone,
        fallback_name: trig.source_name
      )
    else
      nil
    end
  end

  def project_prompt_source(
        state,
        cm,
        rules,
        %Prompt{continuation: {mod, _fun, meta}},
        v
      )
      when mod in [VM, LibraryActions] and is_map(meta) do
    project_vm_prompt_source(state, cm, rules, meta, v)
  end

  def project_prompt_source(
        state,
        cm,
        rules,
        %Prompt{
          kind: :choose_prevention_split,
          options: %{shield: %{source_object_id: oid} = shield},
          continuation: {EventPipeline, :handle_replacement_choice, _ctx}
        },
        v
      )
      when is_integer(oid) do
    project_object_ref(state, cm, rules, oid, v, fallback_name: Map.get(shield, :source_name))
  end

  def project_prompt_source(
        state,
        cm,
        rules,
        %Prompt{
          kind: :choose_replacement,
          continuation: {EventPipeline, :handle_replacement_choice, ctx}
        },
        v
      ) do
    project_choose_replacement_prompt_source(state, cm, rules, ctx, v)
  end

  def project_prompt_source(
        state,
        cm,
        rules,
        %Prompt{
          options: opts,
          continuation: {EventPipeline, :handle_replacement_choice, ctx}
        },
        v
      ) do
    project_replacement_prompt_source(state, cm, rules, opts, ctx, v)
  end

  def project_prompt_source(_state, _cm, _rules, _prompt, _viewer_id), do: nil

  @stack_oid_paths [
    [:spell_id],
    [:cast_ctx, :spell_id],
    [:stack_oid],
    [:act_ctx, :stack_oid],
    [:pay_ctx, :stack_oid]
  ]

  @source_oid_paths [
    [:source_oid],
    [:mana_ctx, :source_oid],
    [:pay_ctx, :source_oid]
  ]

  @source_name_paths [
    [:source_name],
    [:mana_ctx, :source_name],
    [:pay_ctx, :source_name]
  ]

  defp project_stack_prompt_source(state, cm, rules, opts, ctx, v) do
    stack_oid =
      opts[:spell_id] || opts[:ability_stack_id] || first_in_map(ctx, @stack_oid_paths)

    if is_integer(stack_oid) do
      project_object_ref(state, cm, rules, stack_oid, v)
    else
      project_stack_fallback_source(state, cm, rules, opts, ctx, v)
    end
  end

  defp project_stack_fallback_source(state, cm, rules, opts, ctx, v) do
    src_oid = opts[:source_object_id] || first_in_map(ctx, @source_oid_paths)

    if is_integer(src_oid) do
      src_name = opts[:source_name] || first_in_map(ctx, @source_name_paths)
      base_ref = project_object_ref(state, cm, rules, src_oid, v, fallback_name: src_name)
      maybe_reveal_mana_fallback_source(state, cm, base_ref, src_oid, src_name, opts, ctx)
    else
      nil
    end
  end

  # CR 605.3b / CR 602.2a: An activated mana ability from a hidden zone reveals its source card.
  defp maybe_reveal_mana_fallback_source(
         state,
         cm,
         %{hidden?: true} = base_ref,
         src_oid,
         src_name,
         opts,
         ctx
       ) do
    if opts[:source_kind] == :activated_ability or Map.has_key?(ctx, :mana_ctx) do
      apply_revealed_name(
        base_ref,
        revealed_source_name(state, cm, %{source_name: src_name}, src_oid)
      )
    else
      base_ref
    end
  end

  defp maybe_reveal_mana_fallback_source(_state, _cm, base_ref, _src_oid, _src_name, _opts, _ctx),
    do: base_ref

  defp first_in_map(map, paths) do
    Enum.find_value(paths, &get_in_map(map, &1))
  end

  # Prefer the live stack object while resolving a spell or ability; fall back to
  # `source_object_id` with explicit `source_revealed?` handling otherwise.
  defp project_vm_prompt_source(state, cm, rules, meta, v) do
    vm_ctx = Map.get(meta, :ctx) || %{}

    stack_oid =
      Map.get(vm_ctx, :stack_object_id) || on_complete_stack_oid(Map.get(meta, :on_complete))

    cond do
      is_integer(stack_oid) and
          match?(%GameObject{zone: :stack}, Map.get(state.objects, stack_oid)) ->
        project_object_ref(state, cm, rules, stack_oid, v)

      is_integer(Map.get(vm_ctx, :source_object_id)) ->
        base_ref =
          project_object_ref(state, cm, rules, vm_ctx.source_object_id, v,
            fallback_lki: Map.get(vm_ctx, :source_lki),
            fallback_zone: Map.get(vm_ctx, :source_zone),
            fallback_name: Map.get(vm_ctx, :source_name)
          )

        if base_ref.hidden? and Map.get(vm_ctx, :source_revealed?, false) == true do
          apply_revealed_name(
            base_ref,
            revealed_source_name(state, cm, vm_ctx, vm_ctx.source_object_id)
          )
        else
          base_ref
        end

      true ->
        nil
    end
  end

  defp on_complete_stack_oid({Stack, fun, %{stack_oid: oid}})
       when fun in [:finish_resolve_spell, :finish_resolve_ability] and is_integer(oid),
       do: oid

  defp on_complete_stack_oid(_), do: nil

  defp project_choose_replacement_prompt_source(
         state,
         cm,
         rules,
         %{plan: %{items: items, pending: idx}},
         v
       )
       when is_map(items) do
    case Map.get(items, idx) do
      %{subs: [%{event: ev} | _]} ->
        project_battlefield_replacement_event_source(state, cm, rules, ev, v)

      _ ->
        nil
    end
  end

  defp project_choose_replacement_prompt_source(_state, _cm, _rules, _ctx, _v), do: nil

  defp project_battlefield_replacement_event_source(
         _state,
         _cm,
         _rules,
         %Events.CreateToken{token_def: %{name: name}, controller_id: ctrl},
         _v
       ) do
    %{
      object_id: nil,
      name: non_empty_string(name),
      zone: :battlefield,
      zone_key: :battlefield,
      owner_id: ctrl,
      hidden?: false
    }
  end

  defp project_battlefield_replacement_event_source(
         state,
         cm,
         rules,
         %Events.MoveZone{object_id: oid, to: :battlefield},
         v
       )
       when is_integer(oid) do
    project_object_ref(state, cm, rules, oid, v)
  end

  defp project_battlefield_replacement_event_source(
         state,
         cm,
         rules,
         %Events.PlayLand{object_id: oid, move: nil},
         v
       )
       when is_integer(oid) do
    project_object_ref(state, cm, rules, oid, v)
  end

  defp project_battlefield_replacement_event_source(
         state,
         cm,
         rules,
         %Events.PlayLand{object_id: oid, move: %Events.MoveZone{to: :battlefield}},
         v
       )
       when is_integer(oid) do
    project_object_ref(state, cm, rules, oid, v)
  end

  defp project_battlefield_replacement_event_source(_state, _cm, _rules, _ev, _v), do: nil

  defp project_replacement_prompt_source(state, cm, rules, opts, ctx, v) do
    oid = Map.get(opts, :object_id) || Map.get(opts, :aura_object_id)

    if is_integer(oid) do
      project_object_ref(state, cm, rules, oid, v, fallback_name: Map.get(opts, :aura_name))
    else
      project_pending_replacement_event_source(state, cm, rules, ctx, v)
    end
  end

  defp project_pending_replacement_event_source(
         state,
         cm,
         rules,
         %{plan: %{items: items, pending: idx}},
         v
       )
       when is_map(items) do
    case Map.get(items, idx) do
      %{subs: [%{event: ev} | _]} ->
        project_replacement_event_source(state, cm, rules, ev, v)

      _ ->
        nil
    end
  end

  defp project_pending_replacement_event_source(_state, _cm, _rules, _ctx, _v), do: nil

  defp project_replacement_event_source(
         _state,
         _cm,
         _rules,
         %Events.CreateToken{token_def: %{name: name}, controller_id: ctrl},
         _v
       ) do
    %{
      object_id: nil,
      name: non_empty_string(name),
      zone: :battlefield,
      zone_key: :battlefield,
      owner_id: ctrl,
      hidden?: false
    }
  end

  defp project_replacement_event_source(state, cm, rules, %Events.MoveZone{object_id: oid}, v)
       when is_integer(oid) do
    project_object_ref(state, cm, rules, oid, v)
  end

  defp project_replacement_event_source(state, cm, rules, %Events.PlayLand{object_id: oid}, v)
       when is_integer(oid) do
    project_object_ref(state, cm, rules, oid, v)
  end

  defp project_replacement_event_source(_state, _cm, _rules, _ev, _v), do: nil

  # --- Internal lookup helpers ---

  defp get_in_map(map, [key]) when is_map(map), do: Map.get(map, key)

  defp get_in_map(map, [key | rest]) when is_map(map) do
    case Map.get(map, key) do
      sub when is_map(sub) -> get_in_map(sub, rest)
      _ -> nil
    end
  end

  defp get_in_map(_other, _path), do: nil

  defp lki_name(%{characteristics: %{name: name}}) when is_binary(name) and name != "", do: name
  defp lki_name(_), do: nil

  defp non_empty_string(s) when is_binary(s) and s != "", do: s
  defp non_empty_string(_), do: nil
end
