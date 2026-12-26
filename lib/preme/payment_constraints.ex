defmodule Preme.PaymentConstraints do
  @moduledoc """
  Read-only queries for mana-spending permissions, spending contexts, source
  reservations, and conservative resource-conflict sets during payment planning
  and execution (CR 106.6, CR 118.3, CR 601.2g–h, CR 602.2b).

  Used by `Preme.Stack`, `Preme.SpecialActions`, `Preme.PaymentPlanner.Search`,
  `Preme.Prompt.PaymentSpec`, and `Preme.Prompt.PaymentResume`. Callers can pass
  the same precomputed `t:Preme.Layers.snapshot/0` used to plan payment so every
  query evaluates against consistent layer characteristics without redundant
  recomputation.

  ## Resource reservation model

  - **Source constraints** (`source_constraints/4`) identify specific objects
    required by an ability's own costs (the source permanent itself and any
    grantor permanent tapped by `{:tap_object, :grantor}`).
  - **Conflict sets** (`conflicts/5`, `special_action_conflicts/4`) conservatively
    collect every eligible candidate for subsequent non-mana costs — even when
    only one candidate will ultimately be chosen — partitioned into
    `tap_or_leave`, `leave`, and `counter_or_leave`.
  """

  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.LKI
  alias Preme.Player
  alias Preme.Predicate.Facts
  alias Preme.RuleEffects
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CostFeasibility
  alias Preme.Stack.CounterRemoval

  @doc """
  Returns `true` if `player_id` may spend mana as though it were mana of any
  type to pay for `spell_id` at payment time (CR 118.14, CR 601.2h).

  When `plan_any_type?` is `true` (an intrinsic permission on the cast plan
  itself), returns `true` immediately. Otherwise checks live continuous
  `RuleEffects` against `state` (or precomputed `snapshot`) so static spending
  permissions are evaluated after CR 601.2g mana abilities resolve.
  """
  @spec live_spell_mana_of_any_type?(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          boolean(),
          Layers.snapshot() | nil
        ) :: boolean()
  def live_spell_mana_of_any_type?(
        state,
        player_id,
        spell_id,
        plan_any_type?,
        snapshot \\ nil
      )

  def live_spell_mana_of_any_type?(_state, _player_id, _spell_id, true, _snapshot), do: true

  def live_spell_mana_of_any_type?(state, player_id, spell_id, false, snapshot)
      when is_integer(spell_id) do
    case Map.get(state.objects, spell_id) do
      %GameObject{} = spell_obj ->
        snap = snapshot || Layers.evaluate_snapshot(state)

        case Map.get(snap.chars, spell_id) do
          %Characteristics{} = spell_chars ->
            RuleEffects.mana_of_any_type_for_spell?(
              snap.rules,
              state,
              player_id,
              spell_obj,
              spell_chars
            )

          _ ->
            false
        end

      _ ->
        false
    end
  end

  def live_spell_mana_of_any_type?(_state, _player_id, _spell_id, _plan, _snapshot), do: false

  @doc """
  Builds a `:spell` spending context map for `Preme.ManaPool` restriction and
  on-spend-effect checks (CR 106.6, CR 109.2c).

  Uses live characteristics from `snapshot` (or `Preme.Characteristics.get/2`)
  when `spell_id` is present in `state.objects`; otherwise returns `fallback`
  (or `%{kind: :spell, chars: nil}`).
  """
  @spec spell_spend_context(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          map() | nil,
          Layers.snapshot() | nil
        ) :: map() | nil
  def spell_spend_context(state, player_id, spell_id, fallback \\ nil, snapshot \\ nil)

  def spell_spend_context(state, player_id, spell_id, fallback, snapshot)
      when is_integer(spell_id) do
    case object_and_chars(state, spell_id, snapshot) do
      {%GameObject{} = spell_obj, {:ok, spell_chars}} ->
        facts =
          Facts.live(state,
            chars_map:
              if(match?(%{chars: cm} when is_map(cm), snapshot), do: snapshot.chars, else: :none),
            controller_id: player_id,
            source_object_id: spell_id,
            source_entity_id: :unavailable,
            source_power: :unavailable,
            choices: :unavailable
          )

        %{
          kind: :spell,
          chars: spell_chars,
          pred_ctx: Facts.object_context(facts, spell_obj)
        }

      _ ->
        fallback || %{kind: :spell, chars: nil}
    end
  end

  def spell_spend_context(_state, _player_id, _spell_id, fallback, _snapshot) do
    fallback || %{kind: :spell, chars: nil}
  end

  @doc """
  Builds an `:ability` spending context map for `Preme.ManaPool` restriction
  checks against ability source `src_oid` (CR 106.6, CR 109.2c).

  Reads live characteristics from `snapshot` (or `Preme.Characteristics.get/2`)
  when `src_oid` is still on the battlefield/in a zone, falling back to
  last-known information from `Preme.ObjectInfo` if the source has already left (e.g.
  sacrificed while paying an earlier cost), or `%{kind: :ability, chars: nil}`
  if unavailable.
  """
  @spec ability_spend_context(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          Layers.snapshot() | nil
        ) :: map()
  def ability_spend_context(state, player_id, src_oid, snapshot \\ nil)

  def ability_spend_context(state, player_id, src_oid, snapshot) when is_integer(src_oid) do
    case object_and_chars(state, src_oid, snapshot) do
      {%GameObject{} = obj, {:ok, chars}} ->
        facts =
          Facts.live(state,
            chars_map:
              if(match?(%{chars: cm} when is_map(cm), snapshot), do: snapshot.chars, else: :none),
            controller_id: player_id,
            source_entity_id: :unavailable,
            source_power: :unavailable,
            choices: :unavailable
          )

        %{
          kind: :ability,
          chars: chars,
          pred_ctx: Facts.object_context(facts, obj)
        }

      _ ->
        case Preme.ObjectInfo.record(state, src_oid) do
          %LKI{characteristics: chars} = lki ->
            %{
              kind: :ability,
              chars: chars,
              pred_ctx:
                state
                |> Facts.last_known(
                  controller_id: player_id,
                  source_entity_id: :unavailable,
                  source_power: :unavailable,
                  choices: :unavailable
                )
                |> Facts.object_context(lki)
            }

          _ ->
            %{kind: :ability, chars: nil}
        end
    end
  end

  def ability_spend_context(_state, _player_id, _src_oid, _snapshot),
    do: %{kind: :ability, chars: nil}

  defp object_and_chars(state, id, snapshot) do
    chars =
      case snapshot do
        %{chars: chars_map} -> Map.fetch(chars_map, id)
        _ -> Characteristics.get(state, id)
      end

    {Map.get(state.objects, id), chars}
  end

  @doc """
  Computes object-specific reservations required by an activated ability's own
  cost list `ab_cost` and prompt options `pr_opts` (CR 602.2b).

  Returns a map with:

  - `:tap_excluded` — `MapSet` of object IDs that must remain untapped (e.g.
    `src_oid` for `:tap` or `:source_requires_untapped?`, or a grantor object).
  - `:leave_excluded` — `MapSet` of object IDs that must remain in their zone
    (e.g. `src_oid` when `ab_cost` requires a live source, plus the grantor for
    `{:tap_object, :grantor}`).
  - `:counter_reqs` — `%{src_oid => true}` when `ab_cost` removes counters from
    `:self` or spends negative loyalty; otherwise `%{}`.
  """
  @spec source_constraints(
          GameObject.object_id() | nil,
          map(),
          [term()],
          map()
        ) :: %{
          tap_excluded: MapSet.t(GameObject.object_id()),
          leave_excluded: MapSet.t(GameObject.object_id()),
          counter_reqs: %{optional(GameObject.object_id()) => true}
        }
  def source_constraints(src_oid, ability, ab_cost, pr_opts) do
    %{
      tap_excluded: self_tap_excluded_oids(src_oid, ability, pr_opts),
      leave_excluded: self_leave_excluded_oids(src_oid, ability, ab_cost, pr_opts),
      counter_reqs: self_counter_reqs(src_oid, ab_cost)
    }
  end

  defp self_tap_excluded_oids(src_oid, ability, pr_opts) when is_integer(src_oid) do
    base = CostFeasibility.excluded_taps(src_oid, ability)

    if Map.get(pr_opts, :source_requires_untapped?, false) do
      MapSet.put(base, src_oid)
    else
      base
    end
  end

  defp self_tap_excluded_oids(_src_oid, _ability, _pr_opts), do: MapSet.new()

  defp self_leave_excluded_oids(src_oid, ability, ab_cost, pr_opts) do
    base =
      if is_integer(src_oid) and self_cost_requires_presence?(ab_cost, pr_opts) do
        MapSet.new([src_oid])
      else
        MapSet.new()
      end

    maybe_put_grantor_oid(base, ability, ab_cost)
  end

  defp maybe_put_grantor_oid(set, ability, ab_cost) do
    with true <- {:tap_object, :grantor} in ab_cost,
         grantor_oid when is_integer(grantor_oid) <- Map.get(ability, :from_object_id) do
      MapSet.put(set, grantor_oid)
    else
      _ -> set
    end
  end

  defp self_counter_reqs(src_oid, ab_cost) when is_integer(src_oid) do
    has_remove? =
      Enum.any?(ab_cost, fn
        {:remove_counters, :self, _, _} -> true
        {:loyalty, delta} when is_integer(delta) and delta < 0 -> true
        _ -> false
      end)

    if has_remove?, do: %{src_oid => true}, else: %{}
  end

  defp self_counter_reqs(_src_oid, _ab_cost), do: %{}

  defp self_cost_requires_presence?(ab_cost, pr_opts) do
    Map.get(pr_opts, :source_requires_untapped?, false) or requires_live_source?(ab_cost)
  end

  @doc """
  Returns `true` if `cost` requires the ability's source object to remain live
  in its zone rather than being satisfied via last-known information.
  """
  @spec requires_live_source?([term()]) :: boolean()
  def requires_live_source?(cost), do: Preme.Stack.PaymentSource.requirement(cost) != :last_known

  @doc """
  Computes conservative conflict object-ID sets for upcoming non-mana `post_costs`
  paid by `player_id` (optionally tied to source `src_oid`).

  Returns `%{tap_or_leave: MapSet.t(), leave: MapSet.t(), counter_or_leave: MapSet.t()}`:

  - `:tap_or_leave` — objects eligible for later tap or crew costs (must neither
    be tapped nor leave the battlefield).
  - `:leave` — objects eligible for later sacrifice, bounce, exile, discard,
    reveal-from-hand, add-counters-other, or return-unblocked-attacker costs.
  - `:counter_or_leave` — objects eligible for later counter-removal or crew
    costs (removing counters could either exhaust counters or lower crew power).

  Pass a precomputed `snapshot` when available to avoid recomputing
  `Preme.Characteristics.all/1`.
  """
  @spec conflicts(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          [term()],
          Layers.snapshot() | nil
        ) :: %{
          tap_or_leave: MapSet.t(GameObject.object_id()),
          leave: MapSet.t(GameObject.object_id()),
          counter_or_leave: MapSet.t(GameObject.object_id())
        }
  def conflicts(state, player_id, src_oid, post_costs, snapshot \\ nil)

  def conflicts(_state, _player_id, _src_oid, [], _snapshot) do
    empty_cost_conflicts()
  end

  def conflicts(state, player_id, src_oid, post_costs, snapshot) do
    chars_map = if snapshot, do: snapshot.chars, else: Characteristics.all(state)

    src_obj =
      if is_integer(src_oid),
        do: Preme.ObjectInfo.fetch(state, src_oid),
        else: nil

    ctx = %{state: state, player: player_id, id: src_oid, source: src_obj, chars: chars_map}
    Enum.reduce(post_costs, empty_cost_conflicts(), &add_cost_conflict(&1, &2, ctx))
  end

  defp empty_cost_conflicts do
    %{
      tap_or_leave: MapSet.new(),
      leave: MapSet.new(),
      counter_or_leave: MapSet.new()
    }
  end

  defp add_cost_conflict({:tap_objects, pred, n}, acc, %{source: %struct{} = obj} = ctx)
       when struct in [GameObject, LKI] and is_integer(n) and n > 0 do
    ids = CostCandidates.tap(ctx.state, ctx.player, obj, pred, MapSet.new(), ctx.chars)
    %{acc | tap_or_leave: Enum.into(ids, acc.tap_or_leave)}
  end

  # Crew costs require both untapped creatures and preserving their current power
  # (removing counters such as +1/+1 counters could reduce available total power).
  defp add_cost_conflict({:tap_creatures_total_power, n}, acc, ctx)
       when is_integer(n) and n > 0 do
    ids =
      ctx.state
      |> CostCandidates.crew(ctx.player, ctx.id, MapSet.new(), ctx.chars)
      |> MapSet.new(& &1.object_id)

    %{
      acc
      | tap_or_leave: MapSet.union(acc.tap_or_leave, ids),
        counter_or_leave: MapSet.union(acc.counter_or_leave, ids)
    }
  end

  defp add_cost_conflict({kind, pred, n}, acc, ctx)
       when kind in [
              :sacrifice,
              :return_to_hand,
              :exile_permanent,
              :discard,
              :discard_random,
              :reveal_from_hand,
              :exile_from_graveyard
            ] and is_integer(n) and n > 0 do
    reserve_objects(acc, ctx, kind, pred)
  end

  defp add_cost_conflict({:add_counters_other, pred, _kind, n}, acc, ctx)
       when is_integer(n) and n > 0 do
    reserve_objects(acc, ctx, :add_counters_other, pred)
  end

  defp add_cost_conflict({:remove_counters_among, pred, kind, n}, acc, ctx)
       when is_integer(n) and n > 0 do
    stub = %{spell_id: ctx.id, selected_cost_events: []}
    candidates = CounterRemoval.candidates(ctx.state, ctx.player, pred, kind, stub, ctx.chars)
    %{acc | counter_or_leave: Enum.into(candidates, acc.counter_or_leave, & &1.object_id)}
  end

  defp add_cost_conflict({:return_unblocked_attacker, n}, acc, ctx)
       when is_integer(n) and n > 0 do
    ids = CostCandidates.unblocked_attackers(ctx.state, ctx.player, MapSet.new(), ctx.chars)
    %{acc | leave: Enum.into(ids, acc.leave)}
  end

  defp add_cost_conflict(_other, acc, _ctx), do: acc

  defp reserve_objects(acc, ctx, kind, pred) do
    ids = object_candidates(ctx, kind, pred)
    %{acc | leave: Enum.into(ids, acc.leave)}
  end

  defp object_candidates(%{source: nil} = ctx, kind, pred) do
    stub = %{spell_id: ctx.id, selected_cost_oids: MapSet.new()}
    kind = if kind == :discard_random, do: :discard, else: kind
    CostCandidates.spell(ctx.state, ctx.player, kind, pred, stub, ctx.chars)
  end

  defp object_candidates(%{source: %struct{} = obj} = ctx, kind, pred)
       when struct in [GameObject, LKI] do
    case kind do
      hand when hand in [:discard, :discard_random, :reveal_from_hand] ->
        CostCandidates.discard(ctx.state, ctx.player, obj, pred, MapSet.new(), ctx.chars)

      :exile_from_graveyard ->
        CostCandidates.graveyard(ctx.state, ctx.player, obj, pred, MapSet.new(), ctx.chars)

      _ ->
        CostCandidates.controlled_permanents(
          ctx.state,
          ctx.player,
          obj,
          pred,
          MapSet.new(),
          ctx.chars
        )
    end
  end

  @doc """
  Computes `conflicts/5` for the remaining `[:action_ctx, :non_mana_costs]` of a
  special-action payment context `ctx`.
  """
  @spec special_action_conflicts(GameState.t(), Player.id(), map(), Layers.snapshot() | nil) ::
          map()
  def special_action_conflicts(state, player_id, ctx, snapshot) do
    post_costs = get_in(ctx, [:action_ctx, :non_mana_costs]) || []
    oid = Map.get(ctx, :object_id)
    conflicts(state, player_id, oid, post_costs, snapshot)
  end
end
