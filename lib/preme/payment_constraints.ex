defmodule Preme.PaymentConstraints do
  @moduledoc """
  Read-only queries for spending mana and reserving resources for later costs.

  Source constraints identify specific objects required by the ability. Conflict
  sets include all candidates for a later choice, even if only one is needed.
  Callers can supply the same layer snapshot used to plan payment.
  """

  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.LKI
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.RuleEffects
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CostFeasibility
  alias Preme.Stack.CounterRemoval

  # CR 601.2h checks spending permissions after mana abilities resolve.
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
        %{
          kind: :spell,
          chars: spell_chars,
          pred_ctx:
            Predicate.context_for_object(spell_obj, %{
              controller_id: player_id,
              source_object_id: spell_id
            })
        }

      _ ->
        fallback || %{kind: :spell, chars: nil}
    end
  end

  def spell_spend_context(_state, _player_id, _spell_id, fallback, _snapshot) do
    fallback || %{kind: :spell, chars: nil}
  end

  # Ability costs can use last-known information. Spell costs use the saved fallback.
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
        %{
          kind: :ability,
          chars: chars,
          pred_ctx: Predicate.context_for_object(obj, %{controller_id: player_id})
        }

      _ ->
        case Map.get(state.lki, src_oid) do
          %{characteristics: chars} = lki ->
            %{
              kind: :ability,
              chars: chars,
              pred_ctx: Predicate.context_for_object(lki, %{controller_id: player_id})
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

  @spec requires_live_source?([term()]) :: boolean()
  def requires_live_source?(cost) do
    Enum.any?(cost, fn
      :tap -> true
      {:sacrifice, :self} -> true
      {:exile, :self} -> true
      {:exile_from_graveyard, :self} -> true
      {:discard, :self} -> true
      :reveal_self_from_hand -> true
      {:return_to_hand, :self} -> true
      {:remove_counters, :self, _, _} -> true
      {:add_counters, :self, _, _} -> true
      {:loyalty, _} -> true
      _ -> false
    end)
  end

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
        do: Map.get(state.objects, src_oid) || Map.get(state.lki, src_oid),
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

  # Crew needs both untapped creatures and their current power.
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

  @spec special_action_conflicts(GameState.t(), Player.id(), map(), Layers.snapshot() | nil) ::
          map()
  def special_action_conflicts(state, player_id, ctx, snapshot) do
    post_costs = get_in(ctx, [:action_ctx, :non_mana_costs]) || []
    oid = Map.get(ctx, :object_id)
    conflicts(state, player_id, oid, post_costs, snapshot)
  end
end
