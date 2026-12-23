defmodule Preme.Predicate.Match do
  @moduledoc """
  Pure normalization and evaluation backend for `Preme.Predicate`.

  Operates strictly on prepared characteristic maps and metadata contexts without
  querying `Preme.GameState`. Expands predicate shorthands idempotently, evaluates
  object and player predicates, and classifies whether a predicate can match
  objects on `:stack`.

  During CR 608.2b revalidation and effect resolution, cross-slot dependency
  predicates (`{:attached_to_slot, slot_id}` and `{:controller, {:slot, slot_id}}`)
  consult `ctx[:valid_targets]` or `ctx[:targets]` strictly and never fall back
  to `ctx[:chosen_targets]` once either live-target map is present, ensuring an
  illegal upstream target cannot satisfy a dependent slot. By contrast,
  `{:not_in_slot, slot_id}` always checks `ctx[:chosen_targets]` to preserve
  CR 115.3 distinctness against the originally chosen targets.
  """
  @card_colors Preme.ManaTypes.colors()
  alias Preme.CardDefinition
  alias Preme.Player
  alias Preme.Zones

  @permanent_card_types [:artifact, :battle, :creature, :enchantment, :land, :planeswalker]

  @shorthand_types [
    :artifact,
    :creature,
    :enchantment,
    :instant,
    :land,
    :planeswalker,
    :sorcery
  ]

  # CR 115.4: "any target" is a target creature, player, planeswalker, or battle.
  @any_target {:or,
               [
                 :player,
                 {:and,
                  [
                    :permanent,
                    {:or, [{:type, :creature}, {:type, :planeswalker}, {:type, :battle}]}
                  ]}
               ]}

  @doc """
  Idempotently normalizes predicate shorthands into canonical `Preme.Predicate.t()`
  AST nodes (`normalize(normalize(p)) == normalize(p)`).

  Expands `:any_target` (CR 115.4), `:nonland_permanent`, `:creature_spell`,
  `:noncreature_spell`, bare card-type atoms (`:artifact`, `:creature`,
  `:enchantment`, `:instant`, `:land`, `:planeswalker`, `:sorcery`), and
  `{:controlled_by, :you | :opponent}`, recursing through proper `:and` / `:or`
  lists, `:not`, and `:source_matches`.
  """
  @spec normalize(term()) :: term()
  def normalize(:any_target), do: @any_target
  def normalize(:nonland_permanent), do: {:and, [:permanent, {:not, {:type, :land}}]}
  def normalize(:creature_spell), do: {:and, [:spell, {:type, :creature}]}
  def normalize(:noncreature_spell), do: {:and, [:spell, {:not, {:type, :creature}}]}
  def normalize(t) when t in @shorthand_types, do: {:type, t}
  def normalize({:controlled_by, who}) when who in [:you, :opponent], do: {:controller, who}

  def normalize({:and, preds}) when is_list(preds) do
    if List.improper?(preds), do: {:and, preds}, else: {:and, Enum.map(preds, &normalize/1)}
  end

  def normalize({:or, preds}) when is_list(preds) do
    if List.improper?(preds), do: {:or, preds}, else: {:or, Enum.map(preds, &normalize/1)}
  end

  def normalize({:not, inner}), do: {:not, normalize(inner)}
  def normalize({:source_matches, inner}), do: {:source_matches, normalize(inner)}
  def normalize(other), do: other

  # Keep this diagnostic out of release builds, including the call itself.
  if Mix.env() == :test do
    @facts %{
      mana_value_eq_x: [:x_value],
      mana_value_cmp_x: [:x_value],
      mana_value_cmp_power: [:source_power],
      chosen_subtype: [:choices],
      chosen_color: [:choices],
      attached: [:attached_to_source?],
      dealt_damage_by_self_this_turn: [:dealt_damage_by_self_this_turn?],
      was_dealt_damage: [:damage_pairs, :object_id],
      put_in_graveyard_this_turn: [:put_in_graveyard_this_turn?],
      cast_from_own_hand: [:cast_from_own_hand?],
      first_spell_cast_this_turn: [:object_id, :controller_id, :spells_cast],
      attacking: [:attacking?],
      attacking_or_blocking: [:in_combat?],
      face_down: [:face_down?],
      has_adventure: [:base, :face_down?],
      single_target: [:single_target?],
      tapped: [:tapped?],
      controller_dealt_combat_damage_by_self_this_turn: [:combat_damaged_players],
      has_counter: [:counters],
      not_in_slot: [:chosen_targets, :object_id],
      attached_to_slot: [:attached_to],
      source_matches: [:ability_source_chars, :ability_source_ctx]
    }

    @doc false
    def required_facts, do: @facts

    defp check_facts(pred, ctx) do
      for key <- Map.get(@facts, pred, []), not Map.has_key?(ctx, key) do
        if pid = Process.get(:predicate_fact_observer) do
          send(pid, {:missing_fact, pred, key})
        end

        if System.get_env("PREME_AUDIT_FACTS") do
          {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

          site =
            Enum.find(stack, fn {m, _, _, _} ->
              m not in [Process, Enum, __MODULE__, Preme.Predicate]
            end)

          report = {pred, key, site}

          unless Process.get(report) do
            Process.put(report, true)
            IO.puts(:stderr, "Missing predicate fact " <> inspect(report))
          end
        end
      end
    end
  end

  defmacrop audit_facts(pred, ctx) do
    if Mix.env() == :test do
      quote do: check_facts(unquote(pred), unquote(ctx))
    else
      quote do: :ok
    end
  end

  @doc """
  Evaluates whether an object with effective characteristics `chars` matches
  `pred` under `ctx` (with observer/source controller in `ctx.controller_id`).

  Reads candidate controller strictly from `chars.controller_id` (Layer 2
  effective control) and returns `false` for unrecognized predicate shapes or
  missing required context fields.
  """
  @spec matches_object?(map(), term(), Preme.Predicate.context()) :: boolean()
  def matches_object?(_chars, :any, _ctx), do: true
  def matches_object?(_chars, :player, _ctx), do: false
  def matches_object?(_chars, :opponent, _ctx), do: false
  def matches_object?(_chars, :controller, _ctx), do: false

  def matches_object?(_chars, :self, ctx) do
    oid = Map.get(ctx, :object_id)
    src = Map.get(ctx, :source_object_id)
    not is_nil(oid) and oid == src
  end

  # CR 400.7: Exclude the source object itself; off the battlefield, also exclude
  # the same physical card (`entity_id`) after a zone change.
  def matches_object?(_chars, :other, ctx) do
    oid = Map.get(ctx, :object_id)
    src = Map.get(ctx, :source_object_id)
    zone = Map.get(ctx, :zone)
    eid = Map.get(ctx, :entity_id)
    src_eid = Map.get(ctx, :source_entity_id)

    oid != src and (zone == :battlefield or is_nil(src_eid) or eid != src_eid)
  end

  def matches_object?(_chars, :attached, ctx) do
    audit_facts(:attached, ctx)
    Map.get(ctx, :attached_to_source?, false) == true
  end

  def matches_object?(_chars, :dealt_damage_by_self_this_turn, ctx) do
    audit_facts(:dealt_damage_by_self_this_turn, ctx)
    Map.get(ctx, :dealt_damage_by_self_this_turn?, false) == true
  end

  def matches_object?(_chars, :was_dealt_damage, ctx) do
    audit_facts(:was_dealt_damage, ctx)

    Enum.any?(Map.get(ctx, :damage_pairs, []), fn {_source, victim} ->
      victim == Map.get(ctx, :object_id)
    end)
  end

  def matches_object?(_chars, :put_in_graveyard_this_turn, ctx) do
    audit_facts(:put_in_graveyard_this_turn, ctx)
    Map.get(ctx, :put_in_graveyard_this_turn?, false) == true
  end

  # CR 111.6: A token is not a card and is distinguished from nontoken permanents.
  def matches_object?(_chars, :token, ctx) do
    Map.get(ctx, :token?, Map.get(ctx, :kind) == :token) == true
  end

  def matches_object?(_chars, :nontoken, ctx) do
    Map.get(ctx, :token?, Map.get(ctx, :kind) == :token) == false
  end

  # CR 108.2b: A card (not a token, copy, emblem or ability).
  def matches_object?(chars, :card, ctx) do
    Map.get(ctx, :kind, Map.get(chars, :kind)) == :card
  end

  # CR 707.10 / CR 702.85a / CR 702.40a: A cast spell on the stack (never a spell copy).
  def matches_object?(chars, :cast_spell, ctx) do
    Map.get(ctx, :zone, Map.get(chars, :zone)) == :stack and
      Map.get(ctx, :kind, Map.get(chars, :kind)) == :card
  end

  def matches_object?(chars, :cast_from_own_hand, ctx) do
    audit_facts(:cast_from_own_hand, ctx)
    matches_object?(chars, :cast_spell, ctx) and Map.get(ctx, :cast_from_own_hand?, false) == true
  end

  def matches_object?(chars, {:first_spell_cast_this_turn, zone_req}, ctx)
      when zone_req in [:any, :exile] do
    audit_facts(:first_spell_cast_this_turn, ctx)

    if matches_object?(chars, :cast_spell, ctx) do
      oid = Map.get(ctx, :object_id)
      ctrl = Map.get(ctx, :controller_id)
      spells_cast = Map.get(ctx, :spells_cast, [])

      first_matching =
        Enum.find(spells_cast, fn rec ->
          rec.player_id == ctrl and
            (zone_req == :any or Map.get(rec, :origin_zone) == zone_req)
        end)

      is_integer(oid) and match?(%{object_id: ^oid}, first_matching)
    else
      false
    end
  end

  # CR 506.4 / CR 508.1 / CR 509.1: An attacking or blocking creature (`ctx.in_combat?` /
  # `ctx.attacking?` are supplied from the combat state by the caller).
  def matches_object?(_chars, :attacking_or_blocking, ctx) do
    audit_facts(:attacking_or_blocking, ctx)
    Map.get(ctx, :in_combat?, false) == true
  end

  def matches_object?(_chars, :attacking, ctx) do
    audit_facts(:attacking, ctx)
    Map.get(ctx, :attacking?, false) == true
  end

  # CR 608.2c / CR 201.2a: Match a specific resolved object or any object with its non-empty name.
  def matches_object?(_chars, {:same_object, target_oid}, ctx) when is_integer(target_oid) do
    Map.get(ctx, :object_id) == target_oid
  end

  def matches_object?(_chars, {:same_object, ref}, ctx) do
    case get_in(ctx, [:resolved_objects, ref, :object_id]) do
      oid when is_integer(oid) -> Map.get(ctx, :object_id) == oid
      _ -> false
    end
  end

  def matches_object?(chars, {:same_name_as, target_name}, _ctx)
      when is_binary(target_name) and target_name != "" do
    target_name in object_names(chars)
  end

  def matches_object?(chars, {:same_name_as, ref}, ctx) when is_map(chars) do
    my_names = object_names(chars)

    if my_names == [] do
      false
    else
      case get_in(ctx, [:resolved_objects, ref]) do
        %{} = ref_info ->
          ref_names = object_names(ref_info)
          Enum.any?(my_names, &(&1 in ref_names))

        _ ->
          false
      end
    end
  end

  def matches_object?(_chars, {:same_name_as, _}, _ctx), do: false

  # CR 201.2a / CR 201.5 / CR 709.4a: Exact Layer 3 name check (nameless face-down objects
  # never match; off-stack split cards match either half's name).
  def matches_object?(chars, {:name, expected}, _ctx)
      when is_map(chars) and is_binary(expected) and expected != "" do
    expected in object_names(chars)
  end

  def matches_object?(_chars, {:name, _}, _ctx), do: false

  def matches_object?(_chars, :face_down, ctx) do
    audit_facts(:face_down, ctx)
    Map.get(ctx, :face_down?, false) == true
  end

  def matches_object?(_chars, :has_adventure, ctx) do
    audit_facts(:has_adventure, ctx)
    not Map.get(ctx, :face_down?, false) and CardDefinition.has_adventure?(Map.get(ctx, :base))
  end

  # CR 115.3 / CR 601.2c: Cross-slot distinctness ("another target ...").
  # Always reads `chosen_targets` so CR 608.2b revalidation preserves distinctness
  # relative to the originally chosen targets.
  def matches_object?(_chars, {:not_in_slot, slot_id}, ctx) when is_atom(slot_id) do
    audit_facts(:not_in_slot, ctx)
    oid = Map.get(ctx, :object_id)
    prior_refs = ctx |> Map.get(:chosen_targets, %{}) |> Map.get(slot_id, []) |> List.wrap()
    is_integer(oid) and {:object, oid} not in prior_refs
  end

  # CR 601.2c / CR 608.2b: Cross-slot attachment ("attached to that creature").
  # Prefers `valid_targets` (CR 608.2b revalidation) then `targets` (effect resolution)
  # without falling back to `chosen_targets`, so an upstream target that became illegal
  # cannot satisfy this slot; falls back to `chosen_targets` only during target selection.
  def matches_object?(_chars, {:attached_to_slot, slot_id}, ctx) when is_atom(slot_id) do
    audit_facts(:attached_to_slot, ctx)
    attached_to = Map.get(ctx, :attached_to)

    slot_map =
      case Map.fetch(ctx, :valid_targets) do
        {:ok, vt} when is_map(vt) ->
          vt

        _ ->
          case Map.fetch(ctx, :targets) do
            {:ok, t} when is_map(t) -> t
            _ -> Map.get(ctx, :chosen_targets, %{})
          end
      end

    refs = slot_map |> Map.get(slot_id, []) |> List.wrap()
    is_integer(attached_to) and {:object, attached_to} in refs
  end

  # CR 109.2 / CR 110.1: Permanents exist only on the battlefield.
  def matches_object?(chars, :permanent, ctx) do
    Map.get(ctx, :zone, Map.get(chars, :zone)) == :battlefield
  end

  # CR 110.4a: A permanent card is an artifact, battle, creature, enchantment, land, or planeswalker card.
  def matches_object?(%{types: types} = chars, :permanent_card, ctx) when is_list(types) do
    matches_object?(chars, :card, ctx) and Enum.any?(types, &(&1 in @permanent_card_types))
  end

  # CR 115.1 / CR 400.1: Zone membership predicates for graveyard/exile targeting and permissions.
  def matches_object?(chars, {:in_zone, :battlefield}, ctx) do
    zone = Map.get(ctx, :zone) || Map.get(chars, :zone)
    zone == :battlefield
  end

  def matches_object?(chars, {:in_zone, :graveyard}, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    Zones.zone_kind(zone) == :graveyard
  end

  def matches_object?(chars, {:in_zone, :your_graveyard}, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    you = Map.get(ctx, :controller_id)
    not is_nil(you) and zone == {:graveyard, you}
  end

  def matches_object?(chars, {:in_zone, :your_hand}, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    you = Map.get(ctx, :controller_id)
    not is_nil(you) and zone == {:hand, you}
  end

  def matches_object?(chars, {:in_zone, :exile}, ctx) do
    Map.get(ctx, :zone, Map.get(chars, :zone)) == :exile
  end

  # CR 108.3: Ownership checks use the physical card's immutable owner_id.
  def matches_object?(chars, {:owner, :you}, ctx) do
    you = Map.get(ctx, :controller_id)
    owner = Map.get(ctx, :owner_id, Map.get(chars, :owner_id))
    not is_nil(you) and not is_nil(owner) and owner == you
  end

  def matches_object?(chars, {:owner, :opponent}, ctx) do
    you = Map.get(ctx, :controller_id)
    owner = Map.get(ctx, :owner_id, Map.get(chars, :owner_id))
    not is_nil(you) and not is_nil(owner) and owner != you
  end

  # CR 601.2c / CR 601.2i: Matches a spell whose chosen targets include the observer permanent.
  def matches_object?(_chars, {:targets_object, :self}, ctx) do
    src = Map.get(ctx, :source_object_id)
    chosen = Map.get(ctx, :chosen_targets, %{})

    is_integer(src) and is_map(chosen) and
      Enum.any?(Map.values(chosen), fn refs -> {:object, src} in List.wrap(refs) end)
  end

  # CR 702.62b / CR 111.6: A suspended card is a face-up card (not a token) in exile with
  # suspend and at least one time counter on it.
  def matches_object?(chars, :suspended_card, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    kind = Map.get(ctx, :kind, Map.get(chars, :kind))
    counters = Map.get(ctx, :counters, %{})
    abilities = Map.get(chars, :abilities, [])

    zone == :exile and kind == :card and not Map.get(ctx, :face_down?, false) and
      Map.get(counters, "time", 0) > 0 and
      Enum.any?(abilities, &match?(%{kind: :suspend}, &1))
  end

  # CR 112.1 / CR 112.1a: A spell is a card (or spell copy) on the stack, never an ability.
  def matches_object?(chars, :spell, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    kind = Map.get(ctx, :kind, Map.get(chars, :kind))
    zone == :stack and kind in [:card, :copy]
  end

  # CR 113.3b / CR 602.1: An activated ability on the stack (not a spell or triggered ability).
  def matches_object?(chars, :activated_ability, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    kind = Map.get(ctx, :kind, Map.get(chars, :kind))
    sd = Map.get(ctx, :stack_data)
    zone == :stack and kind == :ability and is_map(sd) and Map.get(sd, :kind) == :ability
  end

  # CR 113.3c / CR 603.1: A triggered ability on the stack (not a spell or activated ability).
  def matches_object?(chars, :triggered_ability, ctx) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))
    kind = Map.get(ctx, :kind, Map.get(chars, :kind))
    sd = Map.get(ctx, :stack_data)

    zone == :stack and kind == :ability and is_map(sd) and
      Map.get(sd, :kind) == :triggered_ability
  end

  # CR 113.7 / CR 608.2h: Matches a stack ability whose source object (live or LKI) matches `inner`.
  def matches_object?(_chars, {:source_matches, inner}, ctx) do
    audit_facts(:source_matches, ctx)

    case {Map.get(ctx, :ability_source_chars), Map.get(ctx, :ability_source_ctx)} do
      {%{} = src_chars, %{} = src_ctx} ->
        matches_object?(src_chars, normalize(inner), src_ctx)

      _ ->
        false
    end
  end

  # CR 112.1 / CR 115.7a: Any spell or ability on the stack.
  def matches_object?(chars, :stack_object, ctx) do
    Map.get(ctx, :zone, Map.get(chars, :zone)) == :stack
  end

  # CR 115.9a: Checks the number of originally chosen targets on a stack object.
  def matches_object?(_chars, :single_target, ctx) do
    audit_facts(:single_target, ctx)
    Map.get(ctx, :single_target?, false) == true
  end

  def matches_object?(_chars, :tapped, ctx) do
    audit_facts(:tapped, ctx)
    Map.get(ctx, :tapped?, false) == true
  end

  # CR 510.2: Permanent whose current effective controller was dealt combat damage
  # by the source creature this turn.
  def matches_object?(
        %{controller_id: ctrl},
        :controller_dealt_combat_damage_by_self_this_turn,
        ctx
      ) do
    audit_facts(:controller_dealt_combat_damage_by_self_this_turn, ctx)

    case Map.get(ctx, :combat_damaged_players) do
      %MapSet{} = set when not is_nil(ctrl) -> MapSet.member?(set, ctrl)
      _ -> false
    end
  end

  def matches_object?(_chars, {:has_counter, kind}, ctx) when is_binary(kind) do
    audit_facts(:has_counter, ctx)
    Map.get(Map.get(ctx, :counters, %{}), kind, 0) > 0
  end

  # CR 202.3 / CR 107.3a: Compare effective mana value against a literal or announced X.
  def matches_object?(%{mana_value: mv}, {:mana_value_eq, :x}, ctx) when is_integer(mv) do
    audit_facts(:mana_value_eq_x, ctx)
    mv == (Map.get(ctx, :x_value) || 0)
  end

  def matches_object?(%{mana_value: mv}, {:mana_value_eq, n}, _ctx)
      when is_integer(mv) and is_integer(n) do
    mv == n
  end

  def matches_object?(%{mana_value: mv}, {:mana_value_cmp, op, :x}, ctx) when is_integer(mv) do
    audit_facts(:mana_value_cmp_x, ctx)
    compare_stat(op, mv, Map.get(ctx, :x_value) || 0)
  end

  def matches_object?(%{mana_value: mv}, {:mana_value_cmp, op, n}, _ctx)
      when is_integer(mv) and is_integer(n) do
    compare_stat(op, mv, n)
  end

  # CR 202.3 / CR 608.2b / CR 608.2h: Compare mana value against the source permanent's
  # current (or LKI if departed) power (`ctx.source_power`).
  def matches_object?(%{mana_value: mv}, {:mana_value_cmp, op, {:source_stat, :power}}, ctx)
      when is_integer(mv) do
    audit_facts(:mana_value_cmp_power, ctx)
    case Map.get(ctx, :source_power) do
      sp when is_integer(sp) -> compare_stat(op, mv, sp)
      _ -> false
    end
  end

  def matches_object?(chars, shorthand, ctx)
      when shorthand in [
             :any_target,
             :nonland_permanent,
             :creature_spell,
             :noncreature_spell,
             :artifact,
             :creature,
             :enchantment,
             :instant,
             :land,
             :planeswalker,
             :sorcery
           ] do
    matches_object?(chars, normalize(shorthand), ctx)
  end

  def matches_object?(chars, {:controlled_by, who}, ctx) do
    matches_object?(chars, {:controller, who}, ctx)
  end

  def matches_object?(%{types: types}, {:type, t}, _ctx) when is_list(types), do: t in types

  # CR 614.12a: Resolve `{:chosen, key}` from `ctx.choices` (e.g. during Stage 1 ETB replacements
  # before the permanent exists on `:battlefield`).
  def matches_object?(%{subtypes: subtypes}, {:subtype, {:chosen, key}}, ctx)
      when is_list(subtypes) do
    audit_facts(:chosen_subtype, ctx)
    case get_in(ctx, [:choices, key]) do
      st when is_binary(st) -> st in subtypes
      _ -> false
    end
  end

  def matches_object?(%{subtypes: subtypes}, {:subtype, st}, _ctx) when is_list(subtypes),
    do: st in subtypes

  def matches_object?(%{supertypes: supertypes}, {:supertype, sup}, _ctx)
      when is_list(supertypes), do: sup in supertypes

  def matches_object?(%{colors: colors}, {:color, {:chosen, key}}, ctx) when is_list(colors) do
    audit_facts(:chosen_color, ctx)
    case get_in(ctx, [:choices, key]) do
      c when c in @card_colors -> c in colors
      _ -> false
    end
  end

  def matches_object?(%{colors: colors}, {:color, c}, _ctx) when is_list(colors), do: c in colors

  def matches_object?(%{keywords: keywords}, {:keyword, kw}, _ctx) do
    has_keyword_entry?(keywords, kw)
  end

  # CR 608.2h: Caller supplies the source's current power (or last-known power if
  # departed) in `ctx.source_power`.
  def matches_object?(chars, {:stat_cmp, :power, :lt, {:source_stat, :power}}, ctx) do
    case Map.get(ctx, :source_power) do
      n when is_integer(n) -> matches_object?(chars, {:stat_cmp, :power, :lt, n}, ctx)
      _ -> false
    end
  end

  # CR 208.3: Only creatures have power and toughness on the battlefield;
  # uncrewed Vehicles or noncreature permanents fail stat comparisons.
  def matches_object?(%{types: types} = chars, {:stat_cmp, stat, op, n}, ctx)
      when stat in [:power, :toughness] and is_integer(n) do
    zone = Map.get(ctx, :zone, Map.get(chars, :zone))

    if (zone != :battlefield or :creature in types) and is_integer(Map.get(chars, stat)) do
      compare_stat(op, Map.get(chars, stat), n)
    else
      false
    end
  end

  # CR 613.1b: Read candidate controller strictly from effective Characteristics.
  def matches_object?(%{controller_id: ctrl}, {:controller, :you}, %{controller_id: you}) do
    not is_nil(you) and not is_nil(ctrl) and ctrl == you
  end

  def matches_object?(%{controller_id: ctrl}, {:controller, :opponent}, %{controller_id: you}) do
    not is_nil(you) and not is_nil(ctrl) and ctrl != you
  end

  def matches_object?(%{controller_id: ctrl}, {:controller, :triggering_player}, ctx) do
    tp = Map.get(ctx, :triggering_player_id)
    not is_nil(tp) and not is_nil(ctrl) and ctrl == tp
  end

  def matches_object?(%{controller_id: ctrl}, {:controller, {:player, pid}}, _ctx) do
    not is_nil(ctrl) and ctrl == pid
  end

  # CR 608.2b: During revalidation (`ctx[:valid_targets]`) or effect execution
  # (`ctx[:targets]`), read strictly from live valid targets and never fall back
  # to `ctx[:chosen_targets]` when an upstream slot has no surviving targets.
  # Consult `ctx[:chosen_targets]` only during CR 601.2c / CR 603.3d selection.
  def matches_object?(%{controller_id: ctrl}, {:controller, {:slot, slot_id}}, ctx)
      when is_atom(slot_id) and not is_nil(ctrl) do
    slot_map =
      cond do
        match?(%{valid_targets: vt} when is_map(vt), ctx) -> ctx.valid_targets
        match?(%{targets: t} when is_map(t), ctx) -> ctx.targets
        true -> Map.get(ctx, :chosen_targets, %{})
      end

    refs = slot_map |> Map.get(slot_id, []) |> List.wrap()
    {:player, ctrl} in refs
  end

  # CR 614.12a: a "chosen type" whose source made no choice names no type, so nothing has it.
  def matches_object?(_chars, {:unchosen, _kind}, _ctx), do: false

  def matches_object?(chars, {:and, preds}, ctx) when is_list(preds) do
    Enum.all?(preds, &matches_object?(chars, &1, ctx))
  end

  def matches_object?(chars, {:or, preds}, ctx) when is_list(preds) do
    Enum.any?(preds, &matches_object?(chars, &1, ctx))
  end

  def matches_object?(chars, {:not, inner}, ctx) do
    not matches_object?(chars, inner, ctx)
  end

  def matches_object?(_chars, _unknown, _ctx), do: false

  defp object_names(%{names: names}) when is_list(names) do
    Enum.filter(names, &(is_binary(&1) and &1 != ""))
  end

  defp object_names(%{name: name}) when is_binary(name) and name != "", do: [name]
  defp object_names(_), do: []

  @doc """
  Evaluates whether player `pid` matches `pred` under `ctx`.

  Supports `:any`, `:player`, `:opponent`, `:controller`, `:any_target`,
  `{:not_in_slot, slot_id}` (checked against `ctx[:chosen_targets]`),
  `{:or, preds}`, and non-empty `{:and, preds}`. Returns `false` for object-only
  or unrecognized predicates.
  """
  @spec matches_player?(Player.id(), term(), Preme.Predicate.context()) :: boolean()
  def matches_player?(_pid, :any, _ctx), do: true
  def matches_player?(_pid, :player, _ctx), do: true

  def matches_player?(pid, :opponent, %{controller_id: you}) do
    not is_nil(you) and pid != you
  end

  def matches_player?(pid, :controller, %{controller_id: you}) do
    not is_nil(you) and pid == you
  end

  def matches_player?(pid, :any_target, ctx),
    do: matches_player?(pid, normalize(:any_target), ctx)

  # CR 115.3 / CR 601.2c: Cross-slot distinctness for player targets ("other targets").
  def matches_player?(pid, {:not_in_slot, slot_id}, ctx) when is_atom(slot_id) do
    prior_refs = ctx |> Map.get(:chosen_targets, %{}) |> Map.get(slot_id, []) |> List.wrap()
    {:player, pid} not in prior_refs
  end

  def matches_player?(pid, {:or, preds}, ctx) when is_list(preds) do
    Enum.any?(preds, &matches_player?(pid, &1, ctx))
  end

  def matches_player?(pid, {:and, preds}, ctx) when is_list(preds) and preds != [] do
    Enum.all?(preds, &matches_player?(pid, &1, ctx))
  end

  def matches_player?(_pid, _other, _ctx), do: false

  @doc """
  Returns `true` if `pred` (after normalization) can match an object on `:stack`.

  Used during CR 603.3d trigger pre-filtering before `:order_triggers`.
  """
  @spec can_match_stack?(term()) :: boolean()
  def can_match_stack?(pred) do
    pred |> normalize() |> do_can_match_stack?()
  end

  defp do_can_match_stack?(:spell), do: true
  defp do_can_match_stack?(:stack_object), do: true
  defp do_can_match_stack?(:activated_ability), do: true
  defp do_can_match_stack?(:triggered_ability), do: true
  defp do_can_match_stack?(:any), do: true

  defp do_can_match_stack?({:and, preds}) when is_list(preds),
    do: Enum.any?(preds, &do_can_match_stack?/1)

  defp do_can_match_stack?({:or, preds}) when is_list(preds),
    do: Enum.any?(preds, &do_can_match_stack?/1)

  defp do_can_match_stack?(_), do: false

  # Parameterized keyword families match both bare atoms and their tagged tuple
  # forms (e.g. CR 702.11e: hexproof from a quality is still a hexproof ability).
  defp has_keyword_entry?(keywords, :hexproof) do
    Enum.any?(keywords, fn
      :hexproof -> true
      {:hexproof_from, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :ward) do
    Enum.any?(keywords, fn
      :ward -> true
      {:ward, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :crew) do
    Enum.any?(keywords, fn
      :crew -> true
      {:crew, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :protection) do
    Enum.any?(keywords, fn
      :protection -> true
      {:protection, _} -> true
      {:protection, _, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :bushido) do
    Enum.any?(keywords, fn
      :bushido -> true
      {:bushido, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :soulshift) do
    Enum.any?(keywords, fn
      :soulshift -> true
      {:soulshift, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :toxic) do
    Enum.any?(keywords, fn
      :toxic -> true
      {:toxic, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :backup) do
    Enum.any?(keywords, fn
      :backup -> true
      {:backup, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, :cycling) do
    Enum.any?(keywords, fn
      :cycling -> true
      {:typecycling, _} -> true
      _ -> false
    end)
  end

  defp has_keyword_entry?(keywords, kw) do
    if is_struct(keywords, MapSet), do: MapSet.member?(keywords, kw), else: kw in keywords
  end

  defp compare_stat(:eq, a, b), do: a == b
  defp compare_stat(:neq, a, b), do: a != b
  defp compare_stat(:lt, a, b), do: a < b
  defp compare_stat(:lte, a, b), do: a <= b
  defp compare_stat(:gt, a, b), do: a > b
  defp compare_stat(:gte, a, b), do: a >= b
  defp compare_stat(_, _, _), do: false
end
