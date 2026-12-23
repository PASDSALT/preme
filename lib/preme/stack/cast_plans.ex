defmodule Preme.Stack.CastPlans do
  @moduledoc """
  Enumerates legal ways to cast a spell — combining normal mana costs,
  alternative costs (face-down morph/megamorph/disguise, madness, foretell,
  plot, flashback, bestow, dash, card-intrinsic alternative costs, and static
  without-paying permissions), zone-casting permissions (adventure exile,
  aftermath, retrace, jump-start, card-intrinsic permissions, and rule-effect
  play permissions), and timing or conditional-flash variants (CR 601.2,
  CR 601.3, CR 118.9).

  Used by `Preme.Stack` for both legal-action discovery and spell casting so
  both paths apply the same restrictions and filters in the same order, and by
  `Preme.Effects.Permissions` for spell-level cast restriction checks.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CostModifiers
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.RuleEffects
  alias Preme.Stack.CastCost
  alias Preme.Turn.Timing
  alias Preme.TurnHistory

  @doc """
  Enumerates all legal cast plans for `player_id` casting `obj` (with effective
  characteristics `chars`) under `opts`.

  Enforces spell-intrinsic cast restrictions (`check_restrictions/4`), builds
  zone- and mode-specific candidate plans, filters by `opts[:using]` and
  `opts[:as]`, and expands or filters plans by timing and conditional flash
  unless `opts[:ignore_timing?]` is `true`.

  Returns `{:ok, plans}` or `{:error, reason}`.
  """
  def available(state, player_id, obj, chars, opts) do
    # CR 702.127a restricts an aftermath half even when another effect offers
    # to cast it for free or grants permission in a different zone.
    with :ok <- check_restrictions(state, player_id, obj.zone, chars),
         {:ok, plans} <- build_cast_plans(state, player_id, obj, chars, opts) do
      filter_plans_by_timing(state, player_id, obj, chars, plans, opts)
    end
  end

  @doc """
  Checks spell-intrinsic casting restrictions that cannot be waived by
  alternative timing, zone, or free-cast permissions (CR 113.6e, CR 601.3).

  Verifies that an aftermath half is cast only from a graveyard (CR 702.127a)
  and that `:attacked_this_step` restrictions are met during the declare
  attackers step (CR 508.6). Returns `:ok`,
  `{:error, :aftermath_requires_graveyard}`, or
  `{:error, :requires_attacked_this_step}`.
  """
  def check_restrictions(state, player_id, zone, chars) do
    with :ok <- check_aftermath_zone(zone, chars) do
      if Enum.any?(
           chars.abilities,
           &match?(%{kind: :cast_restriction, condition: :attacked_this_step}, &1)
         ) and
           not attacked_this_step?(state, player_id) do
        {:error, :requires_attacked_this_step}
      else
        :ok
      end
    end
  end

  defp attacked_this_step?(
         %{step: :declare_attackers, combat: %{attacked_players: attacked}},
         pid
       ),
       do: MapSet.member?(attacked, pid)

  defp attacked_this_step?(_, _), do: false

  # CR 702.127a: An aftermath half can only be cast from a graveyard (including
  # another player's graveyard if another permission allows casting from it).
  @doc false
  def check_aftermath_zone({:graveyard, _}, _chars), do: :ok

  def check_aftermath_zone(_zone, chars) do
    if :aftermath in chars.keywords, do: {:error, :aftermath_requires_graveyard}, else: :ok
  end

  defp build_cast_plans(state, player_id, obj, chars, opts) do
    snapshot = Map.get(opts, :snapshot)
    face = Map.get(opts, :face, 1)
    fd_kind = Map.get(opts, :face_down_cast_kind)

    raw_plans =
      cond do
        not is_nil(fd_kind) ->
          build_face_down_cast_plans(state, player_id, obj, chars, fd_kind, opts)

        Map.has_key?(opts, :madness_cost) ->
          madness_cast_plans(obj, Map.get(opts, :madness_cost))

        Map.get(opts, :from_exile_free?, false) ->
          exile_free_cast_plans(obj, player_id, opts)

        Map.get(opts, :from_exile_resolution?, false) ->
          exile_resolution_cast_plans(state, player_id, obj, chars, face, opts)

        obj.zone == {:hand, player_id} ->
          hand_cast_plans(state, player_id, obj, chars, snapshot)

        true ->
          non_hand_cast_plans(state, player_id, obj, chars, snapshot, face)
      end

    with plans when is_list(plans) <- raw_plans,
         {:ok, plans} <- filter_plans_by_using(plans, Map.get(opts, :using)) do
      filter_plans_by_as(plans, Map.get(opts, :as))
    end
  end

  defp madness_cast_plans(%GameObject{zone: :exile}, nil), do: {:error, :unpayable_mana_cost}

  defp madness_cast_plans(%GameObject{zone: :exile}, madness_cost) when is_map(madness_cost) do
    madness_cast_plans_from_parts(madness_cost, [])
  end

  defp madness_cast_plans(%GameObject{zone: :exile}, madness_cost) when is_list(madness_cost) do
    {base_mana, non_mana} =
      Enum.reduce(madness_cost, {%{}, []}, fn
        {:mana, mc}, {m_acc, nm_acc} when is_map(mc) -> {ManaCost.merge(m_acc, mc), nm_acc}
        other, {m_acc, nm_acc} -> {m_acc, nm_acc ++ [other]}
      end)

    madness_cast_plans_from_parts(base_mana, non_mana)
  end

  defp madness_cast_plans(_obj, _cost), do: {:error, :card_not_in_exile}

  defp madness_cast_plans_from_parts(base_mana, non_mana) do
    [
      %{
        using: :madness,
        base_mana: base_mana,
        additional_mana: %{},
        non_mana: non_mana,
        leave_stack_replacement: nil,
        cast_with_self_flash_sac?: false,
        mana_of_any_type?: false,
        permission_source: nil,
        permission_use: nil
      }
    ]
  end

  defp build_face_down_cast_plans(state, player_id, obj, fd_chars, kind, opts) do
    # CR 702.37c / CR 118.9a: A face-down `{3}` alternative cost cannot be
    # combined with another alternative cost such as without-paying or madness.
    cond do
      Map.get(opts, :from_exile_free?, false) or Map.has_key?(opts, :madness_cost) ->
        {:error, :unavailable_cast_method}

      direct_face_down_zone_allowed?(obj, player_id, opts) ->
        [face_down_plan(kind, nil, nil, false)]

      true ->
        permission_face_down_cast_plans(state, player_id, obj, fd_chars, kind, opts)
    end
  end

  defp direct_face_down_zone_allowed?(obj, player_id, opts) do
    obj.zone == {:hand, player_id} or
      (obj.zone == :exile and
         (Map.get(opts, :from_exile_resolution?, false) or obj.meta.on_adventure_for == player_id))
  end

  defp permission_face_down_cast_plans(state, player_id, obj, fd_chars, kind, opts) do
    snapshot = Map.get(opts, :snapshot) || Layers.evaluate_snapshot(state)

    perm_plans =
      snapshot.rules
      |> RuleEffects.matching_play_permissions(state, player_id, obj, fd_chars)
      |> Enum.reject(&Map.get(&1, :as_adventure?, false))
      |> Enum.flat_map(&face_down_plans_for_permission(&1, state, fd_chars, kind))

    if perm_plans == [], do: {:error, :card_not_in_hand}, else: perm_plans
  end

  defp face_down_plans_for_permission(perm, state, fd_chars, kind) do
    mana_any? = Map.get(perm, :mana_of_any_type?, false)

    if Map.get(perm, :per_permanent_type_per_turn?, false) do
      fd_chars.types
      |> Enum.filter(&(&1 in [:artifact, :battle, :creature, :enchantment, :planeswalker]))
      |> Enum.reject(
        &TurnHistory.permission_type_used?(state.turn_history, perm.source_object_id, &1)
      )
      |> Enum.map(fn ptype ->
        src = %{
          object_id: perm.source_object_id,
          entity_id: perm.source_entity_id,
          name: perm.source_name,
          as_type: ptype
        }

        face_down_plan(kind, src, {perm.source_object_id, ptype}, mana_any?)
      end)
    else
      src = %{
        object_id: perm.source_object_id,
        entity_id: perm.source_entity_id,
        name: perm.source_name,
        as_type: nil
      }

      [face_down_plan(kind, src, nil, mana_any?)]
    end
  end

  defp face_down_plan(kind, perm_source, perm_use, mana_any?) do
    %{
      using: kind,
      base_mana: %{generic: 3},
      additional_mana: %{},
      non_mana: [],
      leave_stack_replacement: nil,
      cast_with_self_flash_sac?: false,
      mana_of_any_type?: mana_any?,
      permission_source: perm_source,
      permission_use: perm_use
    }
  end

  defp without_paying_cast_plan do
    %{
      using: :without_paying,
      base_mana: %{},
      non_mana: [],
      leave_stack_replacement: nil,
      mana_of_any_type?: false,
      permission_source: nil,
      permission_use: nil
    }
  end

  defp exile_free_cast_plans(%GameObject{zone: zone}, player_id, %{from_zone: :hand}) do
    if zone == {:hand, player_id},
      do: [without_paying_cast_plan()],
      else: {:error, :card_not_in_hand}
  end

  defp exile_free_cast_plans(%GameObject{zone: :exile}, _player_id, _opts),
    do: [without_paying_cast_plan()]

  defp exile_free_cast_plans(_obj, _player_id, _opts), do: {:error, :card_not_in_exile}

  defp exile_resolution_cast_plans(
         state,
         player_id,
         %GameObject{zone: zone} = obj,
         chars,
         face,
         opts
       ) do
    expected = if Map.get(opts, :from_zone, :exile) == :hand, do: {:hand, player_id}, else: :exile

    if zone != expected do
      if expected == :exile, do: {:error, :card_not_in_exile}, else: {:error, :card_not_in_hand}
    else
      do_exile_resolution_cast_plans(state, player_id, obj, chars, face)
    end
  end

  defp do_exile_resolution_cast_plans(state, player_id, obj, chars, face) do
    resolution_plans =
      base_and_self_alt_plans(state, player_id, obj, chars, %{
        extra_non_mana: [],
        mana_of_any_type?: false,
        permission_source: nil,
        permission_use: nil
      })

    extra_plans =
      case non_hand_cast_plans(state, player_id, obj, chars, nil, face) do
        plans when is_list(plans) -> plans
        _ -> []
      end

    covered = MapSet.new(resolution_plans, &exile_resolution_plan_dedup_key/1)

    uncovered_extra =
      Enum.reject(
        extra_plans,
        &MapSet.member?(covered, exile_resolution_plan_dedup_key(&1))
      )

    case resolution_plans ++ uncovered_extra do
      [] -> {:error, :unpayable_mana_cost}
      plans -> plans
    end
  end

  defp exile_resolution_plan_dedup_key(plan) do
    {
      plan.using,
      plan.base_mana,
      Map.get(plan, :base_mana_reduction),
      plan.non_mana,
      Map.get(plan, :additional_mana),
      Map.get(plan, :permission_use),
      Map.get(plan, :mana_of_any_type?, false),
      Map.get(plan, :leave_stack_replacement)
    }
  end

  @doc """
  Returns the base mana cost to display for `plan`, applying any intrinsic
  `:base_mana_reduction` (such as a reduced-mana foretell cost) without
  reducing colored symbols.
  """
  def display_base_mana(plan) do
    case Map.get(plan, :base_mana_reduction, %{}) do
      red when is_map(red) and map_size(red) > 0 ->
        CostModifiers.subtract_mana(plan.base_mana, red, false)

      _ ->
        plan.base_mana
    end
  end

  defp hand_cast_plans(state, player_id, obj, chars, snapshot) do
    base_plans =
      base_and_self_alt_plans(state, player_id, obj, chars, %{
        extra_non_mana: [],
        mana_of_any_type?: false,
        permission_source: nil,
        permission_use: nil
      })

    snapshot = snapshot || Layers.evaluate_snapshot(state)

    static_without_paying =
      if has_static_hand_without_paying?(snapshot.rules.alt_cost_permissions, player_id) do
        [without_paying_cast_plan()]
      else
        []
      end

    case base_plans ++ static_without_paying do
      [] -> {:error, :unpayable_mana_cost}
      plans -> plans
    end
  end

  defp has_static_hand_without_paying?(alt_cost_permissions, player_id) do
    Enum.any?(alt_cost_permissions, fn perm ->
      perm.kind == :without_paying and perm.from == :hand and
        (perm.players == :all or MapSet.member?(perm.players, player_id))
    end)
  end

  # Non-hand zones: collect adventure exile (CR 716.3d), foretell (CR 702.143a),
  # plot (CR 702.170d), aftermath (CR 702.127a), retrace (CR 702.81a),
  # jump-start (CR 702.133a), flashback (CR 702.34a), card-intrinsic
  # `:cast_permission` abilities (CR 113.6f), global `RuleEffects` play
  # permissions (CR 601.3), and bestow variants (CR 702.103).
  defp non_hand_cast_plans(state, player_id, obj, chars, snapshot, face) do
    bestow_plans =
      if has_bestow?(chars) do
        bestowed_chars = Layers.apply_bestow_characteristics(chars)

        self_permission_cast_plans(state, player_id, obj, bestowed_chars, :bestow_only) ++
          rule_permission_cast_plans(
            state,
            player_id,
            obj,
            bestowed_chars,
            snapshot,
            :bestow_only,
            face
          )
      else
        []
      end

    plans =
      adventure_exile_cast_plans(state, player_id, obj, chars, snapshot, face) ++
        foretell_cast_plans(state, player_id, obj, chars, face) ++
        plot_cast_plans(state, player_id, obj, face) ++
        aftermath_cast_plans(state, player_id, obj, chars) ++
        retrace_cast_plans(state, player_id, obj, chars, snapshot) ++
        jump_start_cast_plans(state, player_id, obj, chars, snapshot) ++
        flashback_cast_plans(player_id, obj, chars) ++
        self_permission_cast_plans(state, player_id, obj, chars, :normal_only) ++
        rule_permission_cast_plans(state, player_id, obj, chars, snapshot, :normal_only, face) ++
        bestow_plans

    if plans == [], do: {:error, :card_not_in_hand}, else: plans
  end

  # CR 716.3d: A card exiled on an adventure may be cast as its main face
  # (face 1) from exile.
  defp adventure_exile_cast_plans(
         state,
         player_id,
         %GameObject{zone: :exile, meta: %{on_adventure_for: adv_pid}} = obj,
         chars,
         snapshot,
         1
       )
       when adv_pid == player_id do
    base_and_self_alt_plans(state, player_id, obj, chars, %{
      extra_non_mana: [],
      mana_of_any_type?: false,
      permission_source: nil,
      permission_use: nil,
      snapshot: snapshot
    })
  end

  defp adventure_exile_cast_plans(_state, _player_id, _obj, _chars, _snapshot, _face), do: []

  # CR 702.143a / CR 712.8c / CR 716.3a / CR 709.3a: A foretold card may be cast
  # on a later turn for its foretell cost. When foretold via an effect granting
  # `{:card_mana_cost_reduced, red}`, the foretell cost is the chosen face's
  # mana cost reduced by `red` (with `{X}` substituted before reduction); faces
  # without a mana cost cannot be cast. For a printed foretell cost on face 1 of
  # a modal double-faced card or adventurer card, face 2 is eligible only if
  # face 2 itself has foretell.
  defp foretell_cast_plans(
         state,
         player_id,
         %GameObject{
           zone: :exile,
           owner_id: owner_id,
           meta: %{foretold_turn: ft, foretold_cost: fc}
         } = obj,
         chars,
         face
       )
       when owner_id == player_id and is_integer(ft) do
    if state.turn_number > ft do
      case resolve_foretell_plan_cost(obj, chars, face, fc) do
        {:ok, base_mana, base_mana_reduction} ->
          [
            %{
              using: :foretell,
              base_mana: base_mana,
              base_mana_reduction: base_mana_reduction,
              additional_mana: %{},
              non_mana: [],
              leave_stack_replacement: nil,
              cast_with_self_flash_sac?: false,
              mana_of_any_type?: false,
              permission_source: nil,
              permission_use: nil
            }
          ]

        :none ->
          []
      end
    else
      []
    end
  end

  defp foretell_cast_plans(_state, _player_id, _obj, _chars, _face), do: []

  defp resolve_foretell_plan_cost(_obj, chars, _face, {:card_mana_cost_reduced, red_cost})
       when is_map(red_cost) do
    case chars.mana_cost do
      mc when is_map(mc) -> {:ok, mc, red_cost}
      _ -> :none
    end
  end

  defp resolve_foretell_plan_cost(
         %GameObject{base: %CardDefinition{layout: layout} = base},
         chars,
         face,
         fc
       )
       when is_map(fc) and layout in ["modal_dfc", "adventure"] and face != 1 do
    # CR 712.8c / CR 716.3a vs CR 702.143d: If face 1 has a printed foretell ability,
    # face 2 cannot borrow face 1's printed foretell cost unless face 2 itself has foretell.
    # If neither face has printed foretell, `fc` was granted to the exiled card by an effect
    # under CR 702.143d ("even if the resulting spell doesn't have foretell").
    {face1_card, _} = CardDefinition.effective_base(base, :stack, 1)
    face1_printed_foretell? = Enum.any?(face1_card.abilities, &match?(%{kind: :foretell}, &1))

    if face1_printed_foretell? do
      resolve_face_foretell_cost(chars)
    else
      {:ok, fc, %{}}
    end
  end

  defp resolve_foretell_plan_cost(_obj, _chars, _face, fc) when is_map(fc), do: {:ok, fc, %{}}
  defp resolve_foretell_plan_cost(_obj, _chars, _face, _fc), do: :none

  defp resolve_face_foretell_cost(chars) do
    case Enum.find(chars.abilities, &match?(%{kind: :foretell}, &1)) do
      %{cost: {:card_mana_cost_reduced, red_cost}}
      when is_map(red_cost) and is_map(chars.mana_cost) ->
        {:ok, chars.mana_cost, red_cost}

      %{cost: face_fc} when is_map(face_fc) ->
        {:ok, face_fc, %{}}

      _ ->
        :none
    end
  end

  # CR 702.170d: A plotted card may be cast on a later turn as a sorcery without paying its mana cost.
  defp plot_cast_plans(
         state,
         player_id,
         %GameObject{zone: :exile, owner_id: owner_id, meta: %{plotted_turn: pt}},
         _face
       )
       when owner_id == player_id and is_integer(pt) do
    if state.turn_number > pt do
      [
        %{
          using: :plot,
          base_mana: %{},
          additional_mana: %{},
          non_mana: [],
          leave_stack_replacement: nil,
          cast_with_self_flash_sac?: false,
          mana_of_any_type?: false,
          permission_source: nil,
          permission_use: nil,
          force_sorcery_timing?: true
        }
      ]
    else
      []
    end
  end

  defp plot_cast_plans(_state, _player_id, _obj, _face), do: []

  defp has_bestow?(%Characteristics{abilities: abs}) when is_list(abs) do
    Enum.any?(abs, &(&1.kind == :bestow))
  end

  defp has_bestow?(_), do: false

  # CR 702.127a: Aftermath grants casting permission from the owner's graveyard,
  # not an alternative cost; other permissions can still allow casts from
  # another player's graveyard.
  defp aftermath_cast_plans(state, player_id, obj, chars) do
    if obj.zone == {:graveyard, player_id} and :aftermath in chars.keywords do
      base_and_self_alt_plans(state, player_id, obj, chars, %{
        extra_non_mana: [],
        mana_of_any_type?: false,
        permission_source: nil,
        permission_use: nil
      })
    else
      []
    end
  end

  # CR 702.81a: Retrace grants graveyard casting permission with an additional
  # land-discard cost, keeping normal mana cost, timing, and stack exit rules.
  defp retrace_cast_plans(state, player_id, obj, chars, snapshot) do
    if obj.zone == {:graveyard, player_id} and :retrace in chars.keywords do
      base_and_self_alt_plans(state, player_id, obj, chars, %{
        normal_method: :retrace,
        extra_non_mana: [{:discard, {:and, [:card, {:type, :land}]}, 1}],
        mana_of_any_type?: false,
        permission_source: nil,
        permission_use: nil,
        snapshot: snapshot
      })
    else
      []
    end
  end

  # CR 702.133a: Jump-start grants graveyard casting permission with an
  # additional card-discard cost and exile-on-leaving-stack replacement; tag
  # only plans derived from this permission (including self alternative costs).
  defp jump_start_cast_plans(state, player_id, obj, chars, snapshot) do
    if obj.zone == {:graveyard, player_id} and :jump_start in chars.keywords and
         (:instant in chars.types or :sorcery in chars.types) do
      base_and_self_alt_plans(state, player_id, obj, chars, %{
        normal_method: :jump_start,
        extra_non_mana: [{:discard, :card, 1}],
        mana_of_any_type?: false,
        permission_source: nil,
        permission_use: nil,
        snapshot: snapshot
      })
      |> Enum.map(&%{&1 | leave_stack_replacement: :jump_start})
    else
      []
    end
  end

  defp flashback_cast_plans(player_id, obj, chars) do
    if obj.zone == {:graveyard, player_id} and
         (:instant in chars.types or :sorcery in chars.types) do
      chars.abilities
      |> Enum.filter(&(&1.kind == :flashback and Map.get(&1, :cost) != :unpayable))
      |> Enum.map(&flashback_plan_from_ability/1)
    else
      []
    end
  end

  defp flashback_plan_from_ability(ab) do
    cost = Map.get(ab, :cost, [])

    %{
      using: :flashback,
      base_mana: CastCost.first_mana(cost) || %{},
      non_mana: CastCost.non_mana(cost),
      leave_stack_replacement: :exile_always,
      mana_of_any_type?: false,
      permission_source: nil,
      permission_use: nil
    }
  end

  defp self_permission_cast_plans(state, player_id, obj, chars, mode) do
    self_perm_eval_ctx = %{controller_id: player_id, source_object_id: obj.object_id}

    chars.abilities
    |> Enum.filter(&self_cast_perm_active?(&1, state, obj.zone, player_id, self_perm_eval_ctx))
    |> Enum.flat_map(&self_cast_perm_plans(&1, state, player_id, obj, chars, mode))
  end

  defp self_cast_perm_active?(%{kind: :cast_permission, from: from} = ab, state, zone, pid, ctx) do
    cast_perm_zone_matches?(from, zone, pid) and
      case Map.get(ab, :condition) do
        nil -> true
        cond_expr -> Eval.eval_bool(state, cond_expr, ctx)
      end
  end

  defp self_cast_perm_active?(_ab, _state, _zone, _pid, _ctx), do: false

  defp self_cast_perm_plans(ab, state, player_id, obj, chars, mode) do
    perm_source = %{
      object_id: obj.object_id,
      entity_id: obj.entity_id,
      name: chars.name,
      as_type: nil
    }

    add_cost = Map.get(ab, :additional_cost, [])

    extra_mana =
      Enum.reduce(add_cost, %{}, fn
        {:mana, mc}, acc -> ManaCost.merge(acc, mc)
        _, acc -> acc
      end)

    # CR 118.9 / CR 601.2f: Zone-casting permission combines with both normal and
    # alternative costs, splitting its additional cost into mana and non-mana parts.
    base_and_self_alt_plans(state, player_id, obj, chars, %{
      extra_mana: extra_mana,
      extra_non_mana: CastCost.non_mana(add_cost),
      mana_of_any_type?: false,
      permission_source: perm_source,
      permission_use: nil,
      mode: mode
    })
  end

  defp rule_permission_cast_plans(state, player_id, obj, chars, snapshot, mode, face) do
    snapshot = snapshot || Layers.evaluate_snapshot(state)

    snapshot.rules
    |> RuleEffects.matching_play_permissions(state, player_id, obj, chars)
    |> Enum.filter(fn perm ->
      if Map.get(perm, :as_adventure?, false) do
        obj.base.layout == "adventure" and face == 2
      else
        true
      end
    end)
    |> Enum.flat_map(&plans_for_play_permission(&1, state, player_id, obj, chars, mode))
  end

  defp plans_for_play_permission(perm, state, player_id, obj, chars, mode) do
    mana_any? = Map.get(perm, :mana_of_any_type?, false)

    if Map.get(perm, :per_permanent_type_per_turn?, false) do
      per_type_play_permission_plans(perm, state, player_id, obj, chars, mana_any?, mode)
    else
      perm_source = %{
        object_id: perm.source_object_id,
        entity_id: perm.source_entity_id,
        name: perm.source_name,
        as_type: nil
      }

      base_and_self_alt_plans(state, player_id, obj, chars, %{
        extra_non_mana: [],
        mana_of_any_type?: mana_any?,
        permission_source: perm_source,
        permission_use: nil,
        mode: mode
      })
    end
  end

  # CR 305.9: Lands cannot be cast; emit one permission slice per unused
  # non-land permanent card type on this card.
  defp per_type_play_permission_plans(perm, state, player_id, obj, chars, mana_any?, mode) do
    chars.types
    |> Enum.filter(&(&1 in [:artifact, :battle, :creature, :enchantment, :planeswalker]))
    |> Enum.reject(
      &TurnHistory.permission_type_used?(state.turn_history, perm.source_object_id, &1)
    )
    |> Enum.flat_map(fn ptype ->
      perm_source = %{
        object_id: perm.source_object_id,
        entity_id: perm.source_entity_id,
        name: perm.source_name,
        as_type: ptype
      }

      base_and_self_alt_plans(state, player_id, obj, chars, %{
        extra_non_mana: [],
        mana_of_any_type?: mana_any?,
        permission_source: perm_source,
        permission_use: {perm.source_object_id, ptype},
        mode: mode
      })
    end)
  end

  defp base_and_self_alt_plans(state, player_id, obj, chars, extras) do
    extra_mana = Map.get(extras, :extra_mana, %{})
    mode = Map.get(extras, :mode, :all)

    normal_cast_plans(mode, chars, extra_mana, extras) ++
      self_alt_cast_plans(mode, state, player_id, obj, chars, extra_mana, extras) ++
      bestow_cast_plans(mode, chars, extra_mana, extras) ++
      dash_cast_plans(mode, state, player_id, chars, extra_mana, extras)
  end

  defp normal_cast_plans(:bestow_only, _chars, _extra_mana, _extras), do: []
  defp normal_cast_plans(_mode, %{mana_cost: nil}, _extra_mana, _extras), do: []

  defp normal_cast_plans(_mode, chars, extra_mana, extras) do
    [
      %{
        using: Map.get(extras, :normal_method, :normal),
        base_mana: chars.mana_cost,
        additional_mana: extra_mana,
        non_mana: extras.extra_non_mana,
        leave_stack_replacement: nil,
        cast_with_self_flash_sac?: false,
        mana_of_any_type?: extras.mana_of_any_type?,
        permission_source: extras.permission_source,
        permission_use: extras.permission_use
      }
    ]
  end

  defp self_alt_cast_plans(:bestow_only, _state, _pid, _obj, _chars, _extra_mana, _extras), do: []

  defp self_alt_cast_plans(_mode, state, player_id, obj, chars, extra_mana, extras) do
    alt_eval_ctx = %{controller_id: player_id, source_object_id: obj.object_id}

    chars.abilities
    |> Enum.filter(&matching_alt_cost_ability?(state, &1, alt_eval_ctx))
    |> Enum.map(fn ab ->
      cost = Map.get(ab, :cost, [])

      %{
        using: :alternative,
        base_mana: CastCost.first_mana(cost) || %{},
        additional_mana: extra_mana,
        non_mana: CastCost.non_mana(cost) ++ extras.extra_non_mana,
        leave_stack_replacement: nil,
        cast_with_self_flash_sac?: false,
        mana_of_any_type?: extras.mana_of_any_type?,
        permission_source: extras.permission_source,
        permission_use: extras.permission_use
      }
    end)
  end

  defp bestow_cast_plans(:normal_only, _chars, _extra_mana, _extras), do: []

  defp bestow_cast_plans(_mode, chars, extra_mana, extras) do
    chars.abilities
    |> Enum.filter(&(&1.kind == :bestow))
    |> Enum.map(fn ab ->
      cost = Map.get(ab, :cost, [])

      %{
        using: :bestow,
        base_mana: CastCost.first_mana(cost) || %{},
        additional_mana: extra_mana,
        non_mana: CastCost.non_mana(cost) ++ extras.extra_non_mana,
        leave_stack_replacement: nil,
        cast_with_self_flash_sac?: false,
        mana_of_any_type?: extras.mana_of_any_type?,
        permission_source: extras.permission_source,
        permission_use: extras.permission_use,
        bestowed?: true
      }
    end)
  end

  defp dash_cast_plans(:bestow_only, _state, _pid, _chars, _extra_mana, _extras), do: []

  defp dash_cast_plans(_mode, state, player_id, chars, extra_mana, extras) do
    case Enum.filter(chars.abilities, &(&1.kind == :dash)) do
      [] ->
        []

      dash_abs ->
        rules = snapshot_rules_or_eval(state, extras)

        Enum.map(dash_abs, fn %{cost: dash_cost} ->
          %{
            using: :dash,
            base_mana: RuleEffects.apply_dash_cost_reductions(rules, player_id, dash_cost),
            additional_mana: extra_mana,
            non_mana: extras.extra_non_mana,
            leave_stack_replacement: nil,
            cast_with_self_flash_sac?: false,
            mana_of_any_type?: extras.mana_of_any_type?,
            permission_source: extras.permission_source,
            permission_use: extras.permission_use,
            dashed?: true
          }
        end)
    end
  end

  defp snapshot_rules_or_eval(_state, %{snapshot: %{rules: r}}), do: r
  defp snapshot_rules_or_eval(state, _extras), do: Characteristics.rule_effects(state)

  defp cast_perm_zone_matches?(:your_graveyard, {:graveyard, owner}, pid), do: owner == pid
  defp cast_perm_zone_matches?(:exile, :exile, _pid), do: true
  defp cast_perm_zone_matches?(_, _, _), do: false

  defp filter_plans_by_using(plans, nil), do: {:ok, plans}

  defp filter_plans_by_using(plans, requested) do
    case Enum.filter(plans, &(&1.using == requested)) do
      [] -> {:error, :unavailable_cast_method}
      matching -> {:ok, matching}
    end
  end

  @doc """
  Filters `plans` to those granted by a permission or conditional-flash source
  with public object ID `with_oid`.

  Accepts `nil` (no filtering) or an integer `object_id` — never an internal
  `entity_id`. Returns `{:ok, matching}`, `{:error, :unavailable_cast_permission}`,
  or `{:error, :invalid_cast_permission}`.
  """
  def filter_by_permission(plans, nil), do: {:ok, plans}

  def filter_by_permission(plans, with_oid) when is_integer(with_oid) do
    case Enum.filter(plans, fn plan ->
           match?(%{permission_source: %{object_id: ^with_oid}}, plan) or
             match?(%{flash_source: %{object_id: ^with_oid}}, plan)
         end) do
      [] -> {:error, :unavailable_cast_permission}
      matching -> {:ok, matching}
    end
  end

  def filter_by_permission(_plans, _other), do: {:error, :invalid_cast_permission}

  defp filter_plans_by_as(plans, nil), do: {:ok, plans}

  defp filter_plans_by_as(plans, as_type) when is_atom(as_type) do
    case Enum.filter(plans, &match?(%{permission_source: %{as_type: ^as_type}}, &1)) do
      [] -> {:error, :unavailable_cast_type}
      matching -> {:ok, matching}
    end
  end

  defp filter_plans_by_as(_plans, _other), do: {:error, :invalid_cast_type}

  defp filter_plans_by_timing(state, player_id, obj, chars, plans, opts) do
    if Map.get(opts, :ignore_timing?, false) do
      {:ok, plans}
    else
      collect_timed_plans(state, player_id, obj, chars, plans, Map.get(opts, :snapshot))
    end
  end

  defp matching_alt_cost_ability?(state, %{kind: :alternative_cost} = ab, eval_ctx) do
    case Map.get(ab, :condition) do
      nil -> true
      cond_expr -> Eval.eval_bool(state, cond_expr, eval_ctx)
    end
  end

  defp matching_alt_cost_ability?(_state, _ab, _eval_ctx), do: false

  defp collect_timed_plans(state, player_id, obj, chars, plans, snap) do
    {ok_plans, first_err} =
      Enum.reduce(plans, {[], nil}, fn plan, {acc, err} ->
        plan_chars =
          if Map.get(plan, :bestowed?, false),
            do: Layers.apply_bestow_characteristics(chars),
            else: chars

        case timing_variants_for_plan(state, player_id, obj, plan, plan_chars, snap) do
          {:ok, variants} -> {acc ++ variants, err}
          {:error, _} = e -> {acc, err || e}
        end
      end)

    case ok_plans do
      [] -> first_err || {:error, :sorcery_timing_required}
      valid -> {:ok, valid}
    end
  end

  defp timing_variants_for_plan(
         state,
         player_id,
         _obj,
         %{force_sorcery_timing?: true} = plan,
         _chars,
         _snapshot
       ) do
    case Timing.sorcery_timing_check(state, player_id) do
      :ok -> {:ok, [plan]}
      err -> err
    end
  end

  defp timing_variants_for_plan(
         state,
         player_id,
         obj,
         plan,
         %Characteristics{types: types, keywords: kw, abilities: abilities} = chars,
         snapshot
       ) do
    if :instant in types or MapSet.member?(kw, :flash) or
         Timing.sorcery_timing_check(state, player_id) == :ok or
         Characteristics.self_conditional_flash_met?(state, player_id, obj, abilities, snapshot) do
      {:ok, [plan]}
    else
      rules = (snapshot || Layers.evaluate_snapshot(state)).rules

      variants =
        external_flash_variants(state, rules, player_id, obj, plan, chars) ++
          self_flash_sacrifice_variants(abilities, obj, plan, chars) ++
          flash_surcharge_variants(abilities, plan)

      case variants do
        [] -> Timing.sorcery_timing_check(state, player_id)
        list -> {:ok, list}
      end
    end
  end

  defp external_flash_variants(state, rules, player_id, obj, plan, chars) do
    rules
    |> RuleEffects.matching_conditional_flash_sources(state, player_id, obj, chars)
    |> Enum.map(&Map.put(plan, :flash_source, &1))
  end

  defp self_flash_sacrifice_variants(abilities, obj, plan, chars) do
    if Enum.any?(abilities, &(&1.kind == :conditional_flash_sacrifice)) do
      self_src = %{object_id: obj.object_id, entity_id: obj.entity_id, name: chars.name}

      [
        plan
        |> Map.put(:flash_source, self_src)
        |> Map.put(:cast_with_self_flash_sac?, true)
      ]
    else
      []
    end
  end

  defp flash_surcharge_variants(abilities, plan) do
    case conditional_flash_surcharge(abilities) do
      nil -> []
      surcharge -> [apply_flash_surcharge_to_plan(plan, surcharge)]
    end
  end

  defp apply_flash_surcharge_to_plan(plan, surcharge) when map_size(surcharge) == 0, do: plan

  defp apply_flash_surcharge_to_plan(plan, surcharge) do
    Map.update(plan, :additional_mana, surcharge, &ManaCost.merge(&1, surcharge))
  end

  defp conditional_flash_surcharge(abilities) do
    Enum.find_value(abilities, fn
      %{kind: :conditional_flash_cost, cost: cost} when is_map(cost) -> cost
      _ -> nil
    end)
  end
end
