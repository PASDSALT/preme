defmodule Preme.PaymentPlanner.Prober do
  @moduledoc """
  Engine-driven mana-source prober and observation cache for `Preme.PaymentPlanner`.

  Discovers every mana ability controlled by `player_id` across the
  battlefield, hand, graveyard, and exile inside a real payment window
  (`pending_prompt.allow_mana_abilities?: true`), measures its mana output and
  side effects, and classifies each outcome for the flow solver and
  automatic-payment policies.

  ## Observation paths and caching

    * **Fast path (`Preme.Effects.VM.tap_production/5`)** — used for simple
      battlefield `[:tap]` abilities when no replacement effects, delayed
      triggers, or non-ETB listeners are present and
      `Preme.Stack.quick_mana_ability_eligible?/7` passes (unless
      `force_engine: true` is passed).
    * **Engine continuation path** — activates the ability through
      `Preme.Stack.activate_mana_ability/4` on a zeroed-pool copy of `state`
      and steps through inner prompts (`:choose_mana`, `:choose_hybrid`,
      `:pay_mana`, `:pay_cost_objects`, `:choose_x`, `:choose_replacement`,
      `:order_graveyard_cards`) by invoking each prompt's continuation directly.
    * **Dependency-scoped cache reuse** — each entry tracks an ability
      signature plus a dependency scope (`:battlefield` for simple tap/mana
      abilities with battlefield-only conditions, or `:general` for everything
      else). Cached entries are reused across `probe_missing/4` calls whenever
      their signature, CR 605.3c lock status, and dependency scope match.
  """

  @mana_types Preme.ManaTypes.types()
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner.Capacity
  alias Preme.PaymentPlanner.Choices
  alias Preme.PaymentPlanner.Independence
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Prompt.ActionFacts
  alias Preme.Stack
  alias Preme.Zones

  @typedoc "Interactive object-selection cost observed while probing a mana ability."
  @type object_cost_spec :: %{
          kind: atom(),
          count: pos_integer(),
          candidates: [GameObject.object_id()]
        }

  @typedoc """
  Single observed activation outcome of a mana ability, capturing its chosen
  inner answers, required mana/object costs, produced `Preme.ManaPool`, state
  diff flags, flow-model eligibility (`d1_self_only?`, `life_tap?`), and
  automatic-payment policy flags (`auto_eligible?`, `lands_only_eligible?`).

  When `:independent_colors` is present, the outcome compactly represents an
  `any_combination?: true` multi-mana choice whose units share one activation
  capacity across those colors.
  """
  @type outcome :: %{
          optional(:independent_colors) => [ManaCost.mana_type()],
          oid: GameObject.object_id(),
          ab_id: term(),
          land?: boolean(),
          creature?: boolean(),
          chosen_mana: ManaCost.mana_type() | [ManaCost.mana_type()] | nil,
          hybrid_choice: ManaCost.normalized() | nil,
          mana_cost: ManaCost.normalized() | nil,
          filter_spend_context: map() | nil,
          mana_added: ManaPool.t(),
          total_yield: pos_integer(),
          object_costs: [object_cost_spec()],
          taps_self?: boolean(),
          leaves_self?: boolean(),
          removes_self_counters?: boolean(),
          alters_battlefield?: boolean(),
          d1_self_only?: boolean(),
          life_tap?: boolean(),
          damage_tap?: boolean(),
          auto_eligible?: boolean(),
          lands_only_eligible?: boolean()
        }

  @typedoc """
  Cached catalog of probed mana abilities for `player_id`, storing per-ability
  entries, dependency-scope snapshots, engine-probe count, unresolved
  `set_aside_abilities`, and outcomes indexed by `object_id`.
  """
  @type probe_catalog :: %{
          player_id: Player.id(),
          entries: map(),
          dependencies: map(),
          engine_probes: non_neg_integer(),
          set_aside_abilities: MapSet.t(),
          outcomes_by_oid: map()
        }

  @doc """
  Probes every effective mana ability controlled by `pid` in `state`,
  including currently unavailable or blocked abilities.

  Accepts `:snapshot` (pre-evaluated layers snapshot), `:source_filter`
  (`(obj, chars, ability -> boolean())`), and `:force_engine` (bypassing the
  `VM.tap_production/5` fast path).
  """
  def probe_sources(state, pid, opts \\ []), do: probe_missing(nil, state, pid, opts)

  @doc """
  Returns `true` iff `catalog` contains a reusable, non-stale entry for every
  effective mana ability currently controlled by `pid` in `state`.
  """
  def complete_for_state?(catalog, state, pid, opts \\ [])

  def complete_for_state?(%{player_id: pid, entries: entries} = catalog, state, pid, opts) do
    inventory = inventory(state, pid, opts, catalog)

    map_size(entries) == length(inventory.sources) and
      Enum.all?(inventory.sources, fn source ->
        reusable?(catalog, inventory, source)
      end)
  end

  def complete_for_state?(_, _, _, _), do: false

  @doc """
  Incrementally reconciles `catalog` against `state` for `pid` inside a live
  payment window (`pending_prompt.allow_mana_abilities?: true`).

  Reuses entries whose signature, CR 605.3c lock state, and dependency scope
  are unchanged, marks locked abilities as pending without probing them, and
  probes only new or invalidated abilities. Returns an empty catalog if `state`
  is not awaiting a mana-ability-capable prompt for `pid`.
  """
  def probe_missing(catalog, state, pid, opts \\ [])

  def probe_missing(
        catalog,
        %GameState{pending_prompt: %Prompt{allow_mana_abilities?: true, player_id: pid}} = state,
        pid,
        opts
      ) do
    inventory = inventory(state, pid, opts, catalog)
    base = clear_player_pool(state, pid)
    initial = empty_catalog(pid, inventory.dependencies)

    inventory.sources
    |> Enum.reduce(initial, fn source, acc ->
      {entry, count} = observe(catalog, inventory, source, base, pid)
      record(acc, source, entry, count)
    end)
    |> reverse_outcomes()
  end

  def probe_missing(_, _, pid, _), do: empty_catalog(pid, %{})

  defp empty_catalog(pid, deps) do
    %{
      player_id: pid,
      entries: %{},
      dependencies: deps,
      engine_probes: 0,
      set_aside_abilities: MapSet.new(),
      outcomes_by_oid: %{}
    }
  end

  defp reverse_outcomes(cat) do
    %{
      cat
      | set_aside_abilities: Independence.unresolved(cat),
        outcomes_by_oid:
          Map.new(cat.outcomes_by_oid, fn {id, outs} -> {id, Enum.reverse(outs)} end)
    }
  end

  @doc """
  Returns `{:activate_mana_ability, oid, ab_id}` actions for all currently
  eligible, unlocked mana abilities controlled by `pid` inside a nested
  payment prompt (CR 605.3c).
  """
  def nested_actions(state, pid, opts \\ []) do
    inv = inventory(state, pid, opts, nil)

    for source <- inv.sources,
        not source.locked?,
        Stack.quick_mana_ability_eligible?(
          state,
          pid,
          source.obj,
          source.chars,
          source.ab,
          {:prompt, state.pending_prompt},
          inv.snapshot
        ),
        do: {:activate_mana_ability, source.obj.object_id, source.ab.id}
  end

  @doc false
  def controlled_sources(state, pid, snapshot, filter \\ fn _, _, _ -> true end) do
    locks = ActionFacts.locked_abilities(state.pending_prompt)

    for {obj, chars} <- controlled_mana_objects(state, pid, snapshot.chars),
        ab <- chars.abilities,
        Characteristics.mana_ability?(ab),
        Characteristics.functions_in_zone?(ab, Zones.zone_kind(obj.zone)),
        filter.(obj, chars, ab) do
      key = {obj.object_id, ab.id}

      sig =
        {obj, chars, ab, state.turn_history.ability_activations[key],
         state.turn_history.ability_resolutions[key]}

      %{
        key: key,
        sig: sig,
        scope: scope(ab, chars),
        obj: obj,
        chars: chars,
        ab: ab,
        locked?: MapSet.member?(locks, key)
      }
    end
  end

  defp inventory(state, pid, opts, catalog) do
    snapshot = Keyword.get_lazy(opts, :snapshot, fn -> Layers.evaluate_snapshot(state) end)

    battlefield = Zones.ids(state, :battlefield)
    filter = Keyword.get(opts, :source_filter, fn _, _, _ -> true end)
    sources = controlled_sources(state, pid, snapshot, filter)

    has_general? = Enum.any?(sources, &(&1.scope == :general))

    common =
      {Map.take(state.objects, battlefield), Map.take(snapshot.chars, battlefield), battlefield,
       snapshot.rules, state.replacement_effects, state.continuous_effects,
       state.delayed_triggers, state.active_player_id, state.turn_number, state.phase, state.step}

    deps =
      if has_general? do
        %{
          battlefield: common,
          general: %{state | pending_prompt: nil, priority_player_id: nil}
        }
      else
        %{battlefield: common}
      end

    %{
      pid: pid,
      sources: sources,
      dependencies: deps,
      unchanged: unchanged_dependencies(catalog, deps),
      snapshot: snapshot,
      force_engine: Keyword.get(opts, :force_engine, false)
    }
  end

  defp unchanged_dependencies(%{dependencies: prior}, deps) do
    for {scope, facts} <- deps,
        Map.has_key?(prior, scope) and prior[scope] == facts,
        into: MapSet.new(),
        do: scope
  end

  defp unchanged_dependencies(_, _), do: MapSet.new()

  # Whitelist dependencies. Expressions we cannot classify retain the full
  # game facts, but never the continuation tree of an enclosing announcement.
  defp scope(ab, chars) do
    if Enum.all?(ab.cost, &simple_cost?/1) and battlefield_condition?(ab[:activation_condition]) and
         simple_effect?(ab.effect) and not tap_may_trigger?(chars),
       do: :battlefield,
       else: :general
  end

  # The production shortcut covers only tapping and adding mana. Neither
  # event enters the battlefield. Treat other listeners conservatively.
  defp tap_may_trigger?(chars) do
    Enum.any?(chars.abilities, fn
      %{kind: :triggered, event: :enters_battlefield} ->
        false

      ab ->
        not Independence.self_entering_replacement?(ab) and
          ab.kind in [:triggered, :replacement, :prevention]
    end)
  end

  defp simple_cost?(:tap), do: true
  defp simple_cost?({:mana, cost}), do: is_map(cost)
  defp simple_cost?(_), do: false

  defp simple_effect?(effect),
    do: constant_mana_op?(effect) or single_constant_life_seq?(effect)

  defp constant_mana_op?({op, _, n}) when op in [:add_mana, :add_mana_choice],
    do: is_integer(n) and n > 0

  defp constant_mana_op?({op, _, n, opts})
       when op in [:add_mana, :add_mana_choice] and is_integer(n) and n > 0 and is_map(opts) do
    is_nil(opts[:on_spend_effect]) and not Map.get(opts, :any_combination?, false)
  end

  defp constant_mana_op?(_), do: false

  defp single_constant_life_seq?({:seq, ops}) when is_list(ops) do
    {life_ops, other_ops} = Enum.split_with(ops, &Capacity.life_effect?/1)

    life_ops != [] and
      case other_ops do
        [mana_op] -> constant_mana_op?(mana_op)
        _ -> false
      end
  end

  defp single_constant_life_seq?(_), do: false

  defp battlefield_condition?(nil), do: true

  defp battlefield_condition?({op, parts}) when op in [:or, :and],
    do: Enum.all?(parts, &battlefield_condition?/1)

  defp battlefield_condition?({:exists, {:objects_in, :battlefield, _}}), do: true

  defp battlefield_condition?({:cmp, _, {:count, {:objects_in, :battlefield, _}}, n}),
    do: is_integer(n)

  defp battlefield_condition?(_), do: false

  defp reusable?(%{player_id: pid} = catalog, %{pid: pid} = inventory, source) do
    case catalog.entries[source.key] do
      %{sig: sig, pending?: pending} ->
        sig == source.sig and (not pending or source.locked?) and
          MapSet.member?(inventory.unchanged, source.scope)

      _ ->
        false
    end
  end

  defp reusable?(_, _, _), do: false

  defp observe(catalog, inventory, source, base, pid) do
    cond do
      reusable?(catalog, inventory, source) -> {catalog.entries[source.key], 0}
      source.locked? -> {entry(source, [], false), 0}
      true -> measure(inventory, source, base, pid)
    end
  end

  defp entry(source, outcomes, incomplete?) do
    %{
      sig: source.sig,
      scope: source.scope,
      blocked?: false,
      pending?: source.locked?,
      outcomes: outcomes,
      incomplete?: incomplete? or Enum.any?(outcomes, &untried_assignments?/1),
      ability: source.ab
    }
  end

  defp untried_assignments?(outcome) do
    Enum.any?(outcome.object_costs, fn cost -> length(cost.candidates) > cost.count end)
  end

  defp record(cat, source, entry, count) do
    {oid, _} = source.key

    outcomes =
      case entry.outcomes do
        [] -> cat.outcomes_by_oid
        outs -> Map.update(cat.outcomes_by_oid, oid, Enum.reverse(outs), &Enum.reverse(outs, &1))
      end

    aside =
      if entry.incomplete?,
        do: MapSet.put(cat.set_aside_abilities, source.key),
        else: cat.set_aside_abilities

    %{
      cat
      | entries: Map.put(cat.entries, source.key, entry),
        engine_probes: cat.engine_probes + count,
        outcomes_by_oid: outcomes,
        set_aside_abilities: aside
    }
  end

  defp measure(inv, %{obj: obj, chars: chars, ab: ab} = source, base, pid) do
    meta = %{
      oid: obj.object_id,
      source_zone: Zones.zone_kind(obj.zone),
      land?: :land in chars.types,
      creature?: :creature in chars.types,
      outer_id: base.pending_prompt.id,
      ability: ab
    }

    case describe(base, pid, source, inv) do
      :probe ->
        {outcomes, status} = probe_ability(base, pid, ab, meta)
        measured = entry(source, outcomes, status in [:incomplete, :blocked])
        {%{measured | blocked?: status == :blocked}, 1}

      {:ok, outputs} ->
        outcomes = Enum.map(outputs, &direct_outcome(meta, &1))
        blocked = outputs == [] and ab[:activation_condition] != nil and not obj.tapped?
        {%{entry(source, outcomes, blocked) | blocked?: blocked}, 0}
    end
  end

  defp describe(
         state,
         pid,
         %{obj: obj, chars: chars, ab: %{cost: [:tap]} = ab},
         %{force_engine: false} = inv
       )
       when obj.zone == :battlefield and state.replacement_effects == [] and
              state.delayed_triggers == [] do
    cond do
      tap_may_trigger?(chars) ->
        :probe

      Stack.quick_mana_ability_eligible?(
        state,
        pid,
        obj,
        chars,
        ab,
        {:prompt, state.pending_prompt},
        inv.snapshot
      ) ->
        VM.tap_production(state, pid, obj.object_id, chars, ab.effect)

      true ->
        {:ok, []}
    end
  end

  defp describe(_, _, _, _), do: :probe

  defp direct_outcome(meta, {choice, pool}) do
    %{
      oid: meta.oid,
      ab_id: meta.ability.id,
      land?: meta.land?,
      creature?: meta.creature?,
      chosen_mana: choice,
      hybrid_choice: nil,
      mana_cost: nil,
      filter_spend_context: nil,
      mana_added: pool,
      total_yield: ManaPool.total(pool),
      object_costs: [],
      taps_self?: true,
      leaves_self?: false,
      removes_self_counters?: false,
      alters_battlefield?: false,
      d1_self_only?: true,
      life_tap?: false,
      damage_tap?: false,
      auto_eligible?: true,
      lands_only_eligible?: meta.land?
    }
  end

  # --- Object & Ability Probing ---

  defp controlled_mana_objects(state, pid, chars_map) do
    zones_oids =
      Zones.ids(state, :battlefield) ++
        Zones.ids(state, {:hand, pid}) ++
        Zones.ids(state, {:graveyard, pid}) ++
        Zones.ids(state, :exile)

    Enum.flat_map(zones_oids, fn oid ->
      with %GameObject{} = obj <- Map.get(state.objects, oid),
           %Characteristics{controller_id: ^pid} = chars <- Map.get(chars_map, oid),
           true <- Enum.any?(chars.abilities, &Characteristics.mana_ability?/1) do
        [{obj, chars}]
      else
        _ -> []
      end
    end)
  end

  defp clear_player_pool(state, pid) do
    update_in(state.players[pid], &%{&1 | mana_pool: ManaPool.new()})
  end

  defp probe_ability(probe_base, pid, ab, meta) do
    result = Stack.activate_mana_ability(probe_base, pid, meta.oid, ab.id)

    case result do
      {:error, reason} ->
        {[], eligibility(reason)}

      _ ->
        {observed, aborted?} =
          drive_probe(result, probe_base, pid, meta, initial_trace(ab.id), [], 0)

        status = if aborted?, do: :incomplete, else: :measured
        {Enum.map(observed, &certify(&1, ab, aborted?)), status}
    end
  end

  defp eligibility(reason)
       when reason in [
              :activation_condition_not_met,
              :insufficient_life,
              :unpayable_cost,
              :insufficient_energy
            ],
       do: :blocked

  defp eligibility(:cannot_activate_mana_ability_for_own_cost), do: :incomplete
  defp eligibility(_), do: :unavailable

  @doc """
  Returns `true` if any live, unlocked set-aside ability in `probes` remains
  relevant under `policy` and could not be fully measured, preventing a false
  proof of impossibility.
  """
  def unresolved?(state, probes, spec, policy) do
    probes
    |> Map.get(:set_aside_abilities, MapSet.new())
    |> Enum.any?(fn {oid, _} = key ->
      Map.has_key?(state.objects, oid) and not MapSet.member?(spec.locked_abilities, key) and
        (policy == :all_sources or
           (not MapSet.member?(spec.self_tap_excluded, oid) and
              unresolved_tap?(
                state.objects[oid],
                spec.snapshot.chars[oid],
                probes.entries[key],
                policy
              )))
    end)
  end

  # Aborting the probe clears eligibility on the observed outcomes.
  # That prevents automatic use, but cannot rule out an unobserved tap.
  defp unresolved_tap?(
         %{zone: :battlefield, tapped?: false},
         chars,
         %{ability: %{cost: [:tap]}, incomplete?: true, blocked?: false},
         policy
       ),
       do: policy == :auto or :land in chars.types

  defp unresolved_tap?(_, _, _, _), do: false

  defp certify(outcome, _, true) do
    %{
      outcome
      | d1_self_only?: false,
        life_tap?: false,
        damage_tap?: false,
        auto_eligible?: false,
        lands_only_eligible?: false
    }
  end

  defp certify(outcome, ability, false) do
    limited? = ability[:max_per_turn] == 1 or ability[:max_per_object] == 1
    single? = limited? or outcome.leaves_self? or (:tap in ability.cost and outcome.taps_self?)

    %{outcome | d1_self_only?: outcome.d1_self_only? and single?}
  end

  defp initial_trace(ab_id) do
    %{
      ab_id: ab_id,
      chosen_mana: nil,
      hybrid_choice: nil,
      mana_cost: nil,
      filter_spend_context: nil,
      object_costs: [],
      picked_taps: [],
      picked_moves: [],
      extra_choice?: false
    }
  end

  defp drive_probe(_res, _base, _pid, _meta, _trace, _evs, depth) when depth > 12,
    do: {[], true}

  defp drive_probe({:error, _}, _base, _pid, _meta, _trace, _evs, _depth), do: {[], true}

  defp drive_probe(
         {:awaiting_input, pid, %Prompt{id: outer_id}, after_state, events},
         base,
         pid,
         %{outer_id: outer_id} = meta,
         trace,
         acc_events,
         _depth
       ) do
    case build_outcome(base, after_state, acc_events ++ events, meta, trace) do
      nil -> {[], true}
      outcome -> {[outcome], false}
    end
  end

  defp drive_probe(
         {:awaiting_input, pid,
          %Prompt{kind: :choose_mana, options: %{allowed: allowed} = opts} = pr, mid_state,
          mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       )
       when is_list(allowed) do
    {mod, fun, ctx} = pr.continuation
    extra? = trace.extra_choice? or not is_nil(trace.chosen_mana)

    {branches, truncated?} = mana_branches(meta.ability, opts, allowed)

    {outs, aborted?} =
      collect_branch_probes(branches, fn choice ->
        next_trace = %{trace | chosen_mana: choice, extra_choice?: extra?}

        next_trace =
          if is_list(choice) and compact_choice?(meta.ability, length(choice)),
            do: Map.put(next_trace, :independent_colors, allowed),
            else: next_trace

        mod
        |> apply(fun, [mid_state, pr, choice, ctx])
        |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)
      end)

    {outs, aborted? or truncated?}
  end

  defp drive_probe(
         {:awaiting_input, pid,
          %Prompt{kind: :choose_hybrid, options: %{alternatives: alts}} = pr, mid_state,
          mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       )
       when is_list(alts) do
    {mod, fun, ctx} = pr.continuation
    extra? = trace.extra_choice? or not is_nil(trace.hybrid_choice)

    collect_branch_probes(alts, fn alt ->
      next_trace = %{trace | hybrid_choice: alt, extra_choice?: extra?}

      mod
      |> apply(fun, [mid_state, pr, alt, ctx])
      |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)
    end)
  end

  defp drive_probe(
         {:awaiting_input, pid, %Prompt{kind: :pay_mana, options: %{cost: mana_cost}} = pr,
          mid_state, mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       ) do
    {mod, fun, ctx} = pr.continuation
    spend_ctx = extract_inner_spend_context(mid_state, pid, meta.oid, ctx)
    {seed_pool, seed_alloc} = seed_pool_and_allocation_for_cost(mana_cost)

    seeded_state =
      update_in(mid_state.players[pid], fn p ->
        %{p | mana_pool: seed_pool}
      end)

    extra? = trace.extra_choice? or not is_nil(trace.mana_cost)

    next_trace = %{
      trace
      | mana_cost: mana_cost,
        filter_spend_context: spend_ctx,
        extra_choice?: extra?
    }

    mod
    |> apply(fun, [seeded_state, pr, %{pay: seed_alloc}, ctx])
    |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)
  end

  defp drive_probe(
         {:awaiting_input, pid,
          %Prompt{
            kind: :pay_cost_objects,
            options: %{cost_kind: kind, count: count, candidates: cands}
          } = pr, mid_state, mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       )
       when is_list(cands) and is_integer(count) and count >= 0 and length(cands) >= count do
    # Prefer non-self candidates so we don't misclassify a general object cost
    # (e.g. sacrificing any creature) as a fixed self-sacrifice or self-tap, while
    # respecting any remaining interactive costs via the shared CostSolver.
    case Stack.solve_pending_cost_prompt(mid_state, pr, prefer_non_self: meta.oid) do
      :error ->
        # An incomplete probe leaves the ordinary search available.
        {[], true}

      {:ok, picked} ->
        spec = %{kind: kind, count: count, candidates: cands}

        next_trace =
          trace
          |> Map.update!(:object_costs, &(&1 ++ [spec]))
          |> record_probe_picked(kind, picked)

        {mod, fun, ctx} = pr.continuation

        mod
        |> apply(fun, [mid_state, pr, picked, ctx])
        |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)
    end
  end

  defp drive_probe(
         {:awaiting_input, pid, %Prompt{kind: :choose_x, options: opts} = pr, mid_state,
          mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       ) do
    x_val =
      case Map.get(opts, :max) do
        0 -> 0
        _ -> max(Map.get(opts, :min, 0), 1)
      end

    next_trace = %{trace | extra_choice?: true}
    {mod, fun, ctx} = pr.continuation

    mod
    |> apply(fun, [mid_state, pr, x_val, ctx])
    |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)
  end

  # CR 616.1: Replacement-order choices belong to the affected player or controller
  # of the affected object, which may be an opponent (`_prompt_pid != pid`).
  defp drive_probe(
         {:awaiting_input, _prompt_pid, %Prompt{kind: :choose_replacement, options: opts} = pr,
          mid_state, mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       ) do
    case Map.get(opts, :candidates) || Map.get(opts, :effects) do
      [first | _] ->
        choice = replacement_option_id(first)
        next_trace = %{trace | extra_choice?: true}
        {mod, fun, ctx} = pr.continuation

        mod
        |> apply(fun, [mid_state, pr, choice, ctx])
        |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)

      _ ->
        {[], true}
    end
  end

  # CR 404.3: The owner arranges cards put into their graveyard simultaneously.
  # Any arrangement completes the payment, so the probe uses the offered order.
  defp drive_probe(
         {:awaiting_input, _prompt_pid,
          %Prompt{kind: :order_graveyard_cards, options: %{cards: cards}} = pr, mid_state,
          mid_events},
         base,
         pid,
         meta,
         trace,
         acc_events,
         depth
       )
       when is_list(cards) and cards != [] do
    next_trace = %{trace | extra_choice?: true}
    {mod, fun, ctx} = pr.continuation

    mod
    |> apply(fun, [mid_state, pr, cards, ctx])
    |> drive_probe(base, pid, meta, next_trace, acc_events ++ mid_events, depth + 1)
  end

  defp drive_probe(
         {:awaiting_input, _prompt_pid, %Prompt{}, _mid_state, _mid_events},
         _base,
         _pid,
         _meta,
         _trace,
         _acc_events,
         _depth
       ) do
    {[], true}
  end

  defp drive_probe(_other, _base, _pid, _meta, _trace, _acc_events, _depth), do: {[], true}

  defp mana_branches(ability, %{any_combination?: true} = opts, allowed) do
    count = opts[:count] || opts[:amount] || 1

    if compact_choice?(ability, count) do
      {[List.duplicate(hd(allowed), count)], false}
    else
      choices = Choices.subsets(allowed, count, count, true) |> Enum.take(65)
      {Enum.take(choices, 64), length(choices) > 64}
    end
  end

  defp mana_branches(_, _, allowed), do: {allowed, false}

  defp collect_branch_probes(items, branch_fn) do
    {rev_res, aborted?} =
      Enum.reduce(items, {[], false}, fn item, {acc, ab?} ->
        {branch_res, branch_ab?} = branch_fn.(item)
        {Enum.reverse(branch_res, acc), ab? or branch_ab?}
      end)

    {Enum.reverse(rev_res), aborted?}
  end

  defp replacement_option_id(%{id: id}), do: id
  defp replacement_option_id(other), do: other

  defp record_probe_picked(trace, :tap, picked) do
    %{trace | picked_taps: picked ++ trace.picked_taps}
  end

  defp record_probe_picked(trace, kind, picked)
       when kind in [
              :sacrifice,
              :discard,
              :exile,
              :return,
              :exile_permanent,
              :exile_from_graveyard
            ] do
    %{trace | picked_moves: picked ++ trace.picked_moves}
  end

  defp record_probe_picked(trace, _kind, _picked), do: trace

  defp extract_inner_spend_context(_state, _pid, _oid, %{spend_context: %{} = sc}), do: sc

  defp extract_inner_spend_context(state, pid, oid, _ctx) do
    Stack.ability_spend_context(state, pid, oid)
  end

  defp seed_pool_and_allocation_for_cost(cost) do
    concrete =
      case ManaCost.expand_hybrid_costs(cost) do
        [first | _] -> first
        [] -> %{}
      end

    Enum.reduce(concrete, {ManaPool.new(), %{}}, fn
      {:generic, n}, {pool, alloc} when is_integer(n) and n > 0 ->
        {ManaPool.add(pool, :C, n), Map.update(alloc, :C, n, &(&1 + n))}

      {:S, n}, {pool, alloc} when is_integer(n) and n > 0 ->
        {ManaPool.add_special(pool, :C, n, snow_source?: true),
         Map.update(alloc, :C, n, &(&1 + n))}

      {mt, n}, {pool, alloc} when mt in @mana_types and is_integer(n) and n > 0 ->
        {ManaPool.add(pool, mt, n), Map.update(alloc, mt, n, &(&1 + n))}

      _, acc ->
        acc
    end)
  end

  # --- Outcome Construction & Diff ---

  @doc """
  Verifies that an executed mana-ability transition from `base` to `state`
  respects `policy`.

  Under `:all_sources`, requires only that the activation was not cancelled.
  Under `:auto` and `:lands_only`, re-checks the actual state diff and events
  so an ability that gained a trigger or replacement after an earlier
  activation cannot violate automatic-payment safety.
  """
  def safe_transition?(:all_sources, _, _, _, {oid, ab_id}, events),
    do: not Events.cancelled?(events, {:mana_ability, oid, ab_id})

  def safe_transition?(policy, base, state, pid, {oid, ab_id}, events) do
    chars = Characteristics.get!(base, oid)
    ab = Enum.find(chars.abilities, &(&1.id == ab_id))
    trace = initial_trace(ab_id)
    meta = %{oid: oid, source_zone: base.objects[oid].zone, ability: ab}

    ab != nil and (policy == :auto or :land in chars.types) and
      safe_effects?(base, meta, trace, diff_states(base, state, events, pid, oid, trace), events)
  end

  defp safe_effects?(base, meta, trace, diff, events) do
    auto_eligible?(meta, trace, diff) and
      not Enum.any?(events, &own_trigger?(&1, meta.oid, base.objects[meta.oid].entity_id))
  end

  defp build_outcome(base, after_state, events, meta, trace) do
    pid = after_state.pending_prompt.player_id
    mana_added = after_state.players[pid].mana_pool
    total_yield = ManaPool.total(mana_added)

    if total_yield == 0 do
      nil
    else
      diff = diff_states(base, after_state, events, pid, meta.oid, trace)

      auto? = safe_effects?(base, meta, trace, diff, events)

      outcome = %{
        oid: meta.oid,
        ab_id: trace.ab_id,
        land?: meta.land?,
        creature?: meta.creature?,
        chosen_mana: trace.chosen_mana,
        hybrid_choice: trace.hybrid_choice,
        mana_cost: normalize_empty_cost(trace.mana_cost),
        filter_spend_context: trace.filter_spend_context,
        mana_added: mana_added,
        total_yield: total_yield,
        object_costs: trace.object_costs,
        taps_self?: diff.taps_self?,
        leaves_self?: diff.leaves_self?,
        removes_self_counters?: diff.removes_self_counters?,
        alters_battlefield?: alters_battlefield?(trace, diff),
        d1_self_only?: d1_self_only?(trace, diff),
        life_tap?: life_tap?(meta, trace, diff),
        damage_tap?: damage_tap?(meta, trace, diff, events),
        auto_eligible?: auto?,
        lands_only_eligible?: auto? and meta.land?
      }

      Map.merge(outcome, Map.take(trace, [:independent_colors]))
    end
  end

  # One VM operation, with no subsequent instruction observing the choice.
  defp compact_choice?(
         %{effect: {:add_mana_choice, _, _, %{any_combination?: true} = opts}},
         count
       ) do
    count > 1 and is_nil(opts[:on_spend_effect])
  end

  defp compact_choice?(_, _), do: false

  defp normalize_empty_cost(nil), do: nil

  defp normalize_empty_cost(cost) when is_map(cost) do
    if ManaCost.zero?(cost), do: nil, else: cost
  end

  defp diff_states(base, after_state, events, pid, oid, trace) do
    raw_tapped = newly_tapped_oids(base, after_state, events)
    raw_moved = departed_oids(base, after_state)

    tapped_oids = MapSet.difference(raw_tapped, MapSet.new(trace.picked_taps))
    moved_oids = MapSet.difference(raw_moved, MapSet.new(trace.picked_moves))

    # The tap event is relevant to side effects, but the resource conflict
    # at CR 601.2h depends on how the activation ended.
    taps_self? =
      MapSet.member?(tapped_oids, oid) and
        match?(%GameObject{tapped?: true}, after_state.objects[oid])

    leaves_self? = MapSet.member?(moved_oids, oid)
    taps_others? = MapSet.size(MapSet.delete(tapped_oids, oid)) > 0
    moves_others? = MapSet.size(MapSet.delete(moved_oids, oid)) > 0

    {removes_self_counters?, other_counters_changed?, counters_added?} =
      diff_counters(base, after_state, events, oid)

    before_player = Map.fetch!(base.players, pid)
    after_player = Map.fetch!(after_state.players, pid)
    life_delta = before_player.life - after_player.life
    player_counters_changed? = before_player.counters != after_player.counters

    life_paid =
      Enum.reduce(events, 0, fn
        %Events.LifeChange{player_id: ^pid, delta: d, reason: :cost}, acc when d < 0 ->
          acc - d

        _, acc ->
          acc
      end)

    player_lost? = after_player.lost?
    other_players_changed? = other_players_changed?(base, after_state, pid)

    other_changes? =
      player_lost? or
        Events.non_reversible?(events) or
        other_players_changed? or
        Enum.any?(events, &unexpected_event?(&1, pid, oid, raw_tapped, raw_moved))

    battlefield_side_effect? =
      Events.non_reversible?(events) or
        Enum.any?(events, &battlefield_altering_event?(&1, pid, oid, raw_tapped, raw_moved))

    %{
      taps_self?: taps_self?,
      leaves_self?: leaves_self?,
      taps_others?: taps_others?,
      moves_others?: moves_others?,
      removes_self_counters?: removes_self_counters?,
      other_counters_changed?: other_counters_changed?,
      counters_added?: counters_added?,
      life_paid: life_paid,
      life_delta: life_delta,
      player_counters_changed?: player_counters_changed?,
      player_lost?: player_lost?,
      other_players_changed?: other_players_changed?,
      other_changes?: other_changes?,
      battlefield_side_effect?: battlefield_side_effect?
    }
  end

  defp newly_tapped_oids(base, after_state, events) do
    from_state =
      for {id, %GameObject{tapped?: false}} <- base.objects,
          match?(%GameObject{tapped?: true}, Map.get(after_state.objects, id)),
          into: MapSet.new() do
        id
      end

    Enum.reduce(events, from_state, fn
      %Events.TapPermanent{object_id: id, changed?: true}, acc -> MapSet.put(acc, id)
      _, acc -> acc
    end)
  end

  defp departed_oids(base, after_state) do
    for {id, _obj} <- base.objects,
        not Map.has_key?(after_state.objects, id),
        into: MapSet.new() do
      id
    end
  end

  defp diff_counters(base, after_state, events, oid) do
    {self_rem?, other_changed?, added?} =
      Enum.reduce(base.objects, {false, false, false}, fn {id, before_obj}, {sr, oc, ad} ->
        case Map.get(after_state.objects, id) do
          %GameObject{counters: after_c} ->
            compare_object_counters(id, oid, before_obj.counters, after_c, {sr, oc, ad})

          nil ->
            {sr, oc, ad}
        end
      end)

    # Also catch counter events on `oid` if `oid` subsequently left the battlefield.
    Enum.reduce(events, {self_rem?, other_changed?, added?}, fn
      %Events.RemoveCounter{object_id: ^oid, amount: amt}, {_sr, oc, ad}
      when is_integer(amt) and amt > 0 ->
        {true, oc, ad}

      %Events.AddCounter{object_id: ^oid, amount: amt}, {sr, oc, _ad}
      when is_integer(amt) and amt > 0 ->
        {sr, oc, true}

      %Events.RemoveCounter{object_id: id, amount: amt}, {sr, _oc, ad}
      when id != oid and is_integer(amt) and amt > 0 ->
        {sr, true, ad}

      %Events.AddCounter{object_id: id, amount: amt}, {sr, _oc, _ad}
      when id != oid and is_integer(amt) and amt > 0 ->
        {sr, true, true}

      _, acc ->
        acc
    end)
  end

  defp compare_object_counters(id, oid, before_c, after_c, acc) do
    all_kinds = Enum.uniq(Map.keys(before_c) ++ Map.keys(after_c))

    Enum.reduce(all_kinds, acc, fn kind, {sr, oc, ad} ->
      b = Map.get(before_c, kind, 0)
      a = Map.get(after_c, kind, 0)

      cond do
        a < b and id == oid -> {true, oc, ad}
        a > b and id == oid -> {sr, oc, true}
        a != b -> {sr, true, ad or a > b}
        true -> {sr, oc, ad}
      end
    end)
  end

  defp other_players_changed?(base, after_state, pid) do
    Enum.any?(base.players, fn
      {^pid, _} ->
        false

      {other_pid, %Player{} = before_p} ->
        after_p = Map.fetch!(after_state.players, other_pid)

        before_p.life != after_p.life or
          before_p.lost? != after_p.lost? or
          before_p.counters != after_p.counters or
          before_p.mana_pool != after_p.mana_pool
    end)
  end

  # Benign events of a pure mana ability: self tap/sacrifice/counter-removal,
  # activation/limit bookkeeping, mana add/spend, CR 106.6a mana-attached
  # delayed triggers, and external TriggerQueued reactions.
  defp own_trigger?(%Events.TriggerQueued{source_object_id: id}, id, _), do: true

  defp own_trigger?(%Events.TriggerQueued{source_entity_id: eid}, _, eid) when not is_nil(eid),
    do: true

  defp own_trigger?(_, _, _), do: false

  defp unexpected_event?(%Events.ActivateAbility{}, _pid, _oid, _tapped, _moved), do: false
  defp unexpected_event?(%Events.AddMana{player_id: pid}, pid, _oid, _tapped, _moved), do: false
  defp unexpected_event?(%Events.SpendMana{player_id: pid}, pid, _oid, _tapped, _moved), do: false

  defp unexpected_event?(%Events.RecordAbilityResolution{}, _pid, _oid, _tapped, _moved),
    do: false

  defp unexpected_event?(%Events.TriggerQueued{}, _pid, _oid, _tapped, _moved), do: false
  defp unexpected_event?(%Events.CeaseToExist{}, _pid, _oid, _tapped, _moved), do: false

  defp unexpected_event?(
         %Events.CreateDelayedTrigger{delayed_trigger: %{event: {:mana_spent, _}}},
         _pid,
         _oid,
         _tapped,
         _moved
       ),
       do: false

  defp unexpected_event?(%Events.TapPermanent{object_id: id}, _pid, _oid, tapped, _moved) do
    not MapSet.member?(tapped, id)
  end

  defp unexpected_event?(
         %Events.MoveZone{object_id: id, reason: reason},
         _pid,
         _oid,
         _tapped,
         moved
       )
       when reason in [:sacrifice, :exile, :cost] do
    not MapSet.member?(moved, id)
  end

  defp unexpected_event?(%Events.RemoveCounter{object_id: oid}, _pid, oid, _tapped, _moved),
    do: false

  defp unexpected_event?(%Events.RemovePlayerCounter{player_id: pid}, pid, _oid, _tapped, _moved),
    do: false

  defp unexpected_event?(
         %Events.LifeChange{player_id: pid, delta: d, reason: :cost},
         pid,
         _oid,
         _tapped,
         _moved
       )
       when d < 0,
       do: false

  defp unexpected_event?(_other, _pid, _oid, _tapped, _moved), do: true

  defp battlefield_altering_event?(%Events.DealDamage{target: {:player, pid}}, pid, _, _, _),
    do: false

  defp battlefield_altering_event?(%Events.LifeChange{player_id: pid}, pid, _, _, _), do: false

  defp battlefield_altering_event?(ev, pid, oid, tapped, moved) do
    unexpected_event?(ev, pid, oid, tapped, moved)
  end

  defp alters_battlefield?(trace, diff) do
    trace.object_costs != [] or
      diff.leaves_self? or
      diff.moves_others? or
      diff.taps_others? or
      diff.removes_self_counters? or
      diff.other_counters_changed? or
      diff.counters_added? or
      diff.battlefield_side_effect?
  end

  defp life_tap?(
         %{source_zone: :battlefield, ability: %{cost: [:tap], effect: effect}},
         trace,
         diff
       ) do
    trace.object_costs == [] and
      not trace.extra_choice? and
      is_nil(normalize_empty_cost(trace.mana_cost)) and
      diff.taps_self? and
      not diff.leaves_self? and
      not diff.taps_others? and
      not diff.moves_others? and
      not diff.removes_self_counters? and
      not diff.other_counters_changed? and
      not diff.counters_added? and
      diff.life_paid == 0 and
      not diff.player_counters_changed? and
      not diff.player_lost? and
      not diff.other_players_changed? and
      not diff.battlefield_side_effect? and
      single_constant_life_seq?(effect)
  end

  defp life_tap?(_, _, _), do: false

  defp damage_tap?(%{ability: %{effect: {:seq, ops}}} = meta, trace, diff, events) do
    life_tap?(meta, trace, diff) and
      not Enum.any?(events, &match?(%Events.TriggerQueued{}, &1)) and
      case constant_controller_damage_total(ops) do
        {:ok, expected_damage} -> diff.life_delta == expected_damage
        :error -> false
      end
  end

  defp damage_tap?(_, _, _, _), do: false

  defp constant_controller_damage_total(ops) do
    {life_ops, _} = Enum.split_with(ops, &Capacity.life_effect?/1)

    if life_ops != [] and
         Enum.all?(life_ops, fn
           {:deal_damage, :controller, n} when is_integer(n) and n > 0 -> true
           _ -> false
         end) do
      {:ok, Enum.sum_by(life_ops, fn {:deal_damage, :controller, n} -> n end)}
    else
      :error
    end
  end

  defp d1_self_only?(trace, diff) do
    trace.object_costs == [] and
      not trace.extra_choice? and
      not diff.taps_others? and
      not diff.moves_others? and
      no_side_effect_diff?(diff)
  end

  defp auto_eligible?(meta, trace, diff) do
    meta.source_zone == :battlefield and meta.ability.cost == [:tap] and
      is_nil(normalize_empty_cost(trace.mana_cost)) and
      d1_self_only?(trace, diff) and
      diff.taps_self? and
      not diff.leaves_self? and
      not diff.removes_self_counters?
  end

  defp no_side_effect_diff?(diff) do
    not diff.other_counters_changed? and
      not diff.counters_added? and
      diff.life_paid == 0 and
      diff.life_delta == 0 and
      not diff.player_counters_changed? and
      not diff.other_changes?
  end
end
