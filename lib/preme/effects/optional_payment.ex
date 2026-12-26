defmodule Preme.Effects.OptionalPayment do
  @moduledoc """
  Optional-cost parsing, payability validation, payment-event construction, and paid/unpaid
  branch frame preparation for `Preme.Effects.VM` and `Preme.Effects.Departure` (CR 118.12,
  CR 119.4, CR 702.21).
  """
  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.PlayerBinding
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Predicate.Facts
  alias Preme.Zones

  @doc """
  Validates `{payer_id, event}` deferred payment pairs gathered before simultaneous
  settlement, returning `{live_events, dropped_payers}`.

  If any payment event for a payer is no longer valid (for example, the payer departed or a
  sacrificed permanent left the battlefield), every deferred event for that payer is dropped
  and `payer_id` is added to `dropped_payers` (CR 118.3, CR 800.4f).
  """
  def filter_deferred_payment_events(state, payment_events) do
    chars_map = Characteristics.all(state)

    {valid_tagged, dropped_payers} =
      Enum.reduce(payment_events, {[], MapSet.new()}, fn {payer_id, ev}, {acc, dropped} ->
        if deferred_payment_event_valid?(state, chars_map, payer_id, ev) do
          {[{payer_id, ev} | acc], dropped}
        else
          {acc, MapSet.put(dropped, payer_id)}
        end
      end)

    live_events =
      valid_tagged
      |> Enum.reverse()
      |> Enum.flat_map(fn {payer_id, ev} ->
        if MapSet.member?(dropped_payers, payer_id), do: [], else: [ev]
      end)

    {live_events, dropped_payers}
  end

  defp deferred_payment_event_valid?(state, chars_map, payer_id, %Events.MoveZone{object_id: oid}) do
    ExecutionContext.live_player?(state, payer_id) and
      match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)) and
      match?(%Characteristics{controller_id: ^payer_id}, Map.get(chars_map, oid))
  end

  defp deferred_payment_event_valid?(state, _chars, payer_id, %Events.DiscardCard{
         player_id: pid,
         object_id: oid
       }) do
    ExecutionContext.live_player?(state, payer_id) and payer_id == pid and
      match?(%GameObject{zone: {:hand, ^pid}}, Map.get(state.objects, oid))
  end

  defp deferred_payment_event_valid?(state, _chars, payer_id, %Events.SpendMana{player_id: pid}) do
    ExecutionContext.live_player?(state, payer_id) and payer_id == pid
  end

  defp deferred_payment_event_valid?(state, _chars, payer_id, %Events.LifeChange{player_id: pid}) do
    ExecutionContext.live_player?(state, payer_id) and payer_id == pid
  end

  defp deferred_payment_event_valid?(state, _chars, payer_id, %Events.RemovePlayerCounter{
         player_id: pid,
         kind: kind,
         amount: amt
       }) do
    ExecutionContext.live_player?(state, payer_id) and payer_id == pid and
      Map.get(Map.fetch!(state.players, pid).counters, kind, 0) >= amt
  end

  defp deferred_payment_event_valid?(state, _chars, payer_id, %Events.AddCounter{object_id: oid}) do
    ExecutionContext.live_player?(state, payer_id) and
      match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid))
  end

  defp deferred_payment_event_valid?(state, _chars, payer_id, _ev) do
    ExecutionContext.live_player?(state, payer_id)
  end

  @doc """
  Builds the frame list (`[]` or `[bound_op]`) for a paid or unpaid branch of `:may_pay_cost`.

  Rebinds `op` to `{:player_list, pids}` in `:branch` mode when `bind_spec` enables rebinding
  or when `op` contains an explicit payer reference.
  """
  def build_may_pay_branch_frame([], _op, _bind_spec), do: []
  def build_may_pay_branch_frame(_pids, nil, _bind_spec), do: []

  def build_may_pay_branch_frame(pids, op, bind_spec) do
    case unpack_bind_spec(bind_spec) do
      {true, orig_subj} ->
        [PlayerBinding.bind(op, {:player_list, pids}, orig_subj, :branch)]

      {false, orig_subj} ->
        if PlayerBinding.explicit_payer?(op, orig_subj) do
          [PlayerBinding.bind(op, {:player_list, pids}, orig_subj, :branch)]
        else
          [op]
        end
    end
  end

  @doc """
  Wraps `%Preme.Events.MoveZone{reason: :sacrifice}` events for `chosen_ids` as
  `{pid, event}` pairs for deferred multi-payer settlement.
  """
  def build_tagged_sacrifice_events(state, pid, chosen_ids) do
    Enum.flat_map(chosen_ids, fn oid ->
      case Map.get(state.objects, oid) do
        %GameObject{owner_id: owner} ->
          [
            {pid,
             %Events.MoveZone{
               object_id: oid,
               to: {:graveyard, owner},
               controller_id: owner,
               reason: :sacrifice,
               position: :top
             }}
          ]

        _ ->
          []
      end
    end)
  end

  @doc """
  Builds payment events for `pid` covering mana spend, life payment, energy counter removal,
  self-counter addition (`from_effect?: false`), and random discards (updating RNG state).

  Accepts either a normalized `opt_costs` map or a bare integer life cost, and returns
  `{next_state, events}`.
  """
  def build_optional_payment_events(state, pid, mana_alloc, opt_costs, ctx) do
    player = Map.fetch!(state.players, pid)
    src_oid = Map.get(ctx, :source_object_id)
    normalized = normalize_opt_costs_fields(opt_costs)

    mana_evs = build_optional_mana_events(pid, mana_alloc)
    life_evs = build_optional_life_events(pid, player.life, normalized.life, src_oid)
    energy_evs = build_optional_energy_events(pid, normalized.energy)
    add_counter_evs = build_optional_add_counter_events(pid, src_oid, normalized.add_counters)

    {next_state, disc_evs} =
      build_optional_discard_random_events(state, pid, normalized.discard_random, ctx)

    {next_state, mana_evs ++ life_evs ++ energy_evs ++ add_counter_evs ++ disc_evs}
  end

  defp normalize_opt_costs_fields(opt_costs) when is_map(opt_costs), do: opt_costs

  defp normalize_opt_costs_fields(life) do
    %{life: life, energy: 0, discard_random: [], add_counters: []}
  end

  defp build_optional_mana_events(pid, {alloc, prefer_tags, prefer_units})
       when is_map(alloc) and map_size(alloc) > 0 do
    [
      %Events.SpendMana{
        player_id: pid,
        allocation: alloc,
        prefer_tags: prefer_tags,
        prefer_units: prefer_units,
        spend_context: %{kind: :optional_cost, chars: nil}
      }
    ]
  end

  defp build_optional_mana_events(pid, {alloc, prefer_tags})
       when is_map(alloc) and map_size(alloc) > 0 do
    [
      %Events.SpendMana{
        player_id: pid,
        allocation: alloc,
        prefer_tags: prefer_tags,
        spend_context: %{kind: :optional_cost, chars: nil}
      }
    ]
  end

  defp build_optional_mana_events(pid, alloc) when is_map(alloc) and map_size(alloc) > 0 do
    [
      %Events.SpendMana{
        player_id: pid,
        allocation: alloc,
        spend_context: %{kind: :optional_cost, chars: nil}
      }
    ]
  end

  defp build_optional_mana_events(_pid, _mana_alloc), do: []

  defp build_optional_life_events(pid, cur_life, life_cost, src_oid) when life_cost > 0 do
    [
      %Events.LifeChange{
        player_id: pid,
        delta: -life_cost,
        new_life: cur_life - life_cost,
        reason: :cost,
        source_id: src_oid
      }
    ]
  end

  defp build_optional_life_events(_pid, _cur_life, _life_cost, _src_oid), do: []

  defp build_optional_energy_events(pid, energy_cost) when energy_cost > 0 do
    [%Events.RemovePlayerCounter{player_id: pid, kind: "energy", amount: energy_cost}]
  end

  defp build_optional_energy_events(_pid, _energy_cost), do: []

  defp build_optional_add_counter_events(pid, src_oid, add_counters) do
    Enum.map(add_counters, fn {kind, n} ->
      %Events.AddCounter{
        object_id: src_oid,
        kind: kind,
        amount: n,
        from_effect?: false,
        by_player_id: pid
      }
    end)
  end

  defp build_optional_discard_random_events(state, _pid, [], _ctx), do: {state, []}

  defp build_optional_discard_random_events(state, pid, discard_random, ctx) do
    chars_map = Characteristics.all(state)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    {next_state, _excl, evs} =
      Enum.reduce(discard_random, {state, MapSet.new(), []}, fn {pred, n}, {acc_s, excl, acc} ->
        cands = optional_discard_candidates(acc_s, pid, pred, excl, chars_map, base_ctx)
        {picked, s2} = GameState.pick_random(acc_s, cands, n)

        new_evs =
          Enum.map(picked, fn oid ->
            %Events.DiscardCard{
              player_id: pid,
              object_id: oid,
              reason: :cost,
              caused_by_controller_id: Map.get(ctx, :controller_id)
            }
          end)

        next_excl = Enum.reduce(picked, excl, &MapSet.put(&2, &1))
        {s2, next_excl, acc ++ new_evs}
      end)

    {next_state, evs}
  end

  @doc """
  Returns object IDs in `pid`'s hand not in `excluded` that match `pred` under `base_ctx`.
  """
  def optional_discard_candidates(_state, pid, pred, excluded, chars_map, %Facts{} = facts) do
    facts = if is_map(facts.chars_map), do: facts, else: %{facts | chars_map: chars_map}
    Facts.matching_zone_ids(facts, {:hand, pid}, pred, excluded_oids: excluded)
  end

  def optional_discard_candidates(state, pid, pred, excluded, chars_map, base_ctx) do
    state
    |> Zones.ids({:hand, pid})
    |> Enum.filter(fn oid ->
      not MapSet.member?(excluded, oid) and
        case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
          {%GameObject{} = obj, %Characteristics{} = chars} ->
            Predicate.matches_object?(
              chars,
              pred,
              Predicate.context_for_object(state, obj, base_ctx)
            )

          _ ->
            false
        end
    end)
  end

  @doc """
  Normalizes a bind specification (`{bind?, orig_subj}` or bare `bind?`) into
  `{bind?, orig_subj | nil}`.
  """
  def unpack_bind_spec({bind?, orig_subj}), do: {bind?, orig_subj}
  def unpack_bind_spec(bind?), do: {bind?, nil}

  @doc """
  Parses a list of optional-cost elements (`:mana`, `:pay_life`, `:pay_energy`,
  `:discard_random`, `:add_counters`) into a normalized cost map.

  Returns `{:ok, opt_costs}` or `{:error, {:unsupported_ward_cost_element, element}}`.
  """
  def extract_optional_costs(costs) when is_list(costs) do
    init = %{mana: %{}, life: 0, energy: 0, discard_random: [], add_counters: []}

    Enum.reduce_while(costs, {:ok, init}, fn
      {:mana, mc}, {:ok, acc} when is_map(mc) ->
        {:cont, {:ok, %{acc | mana: ManaCost.merge(acc.mana, mc)}}}

      {:pay_life, n}, {:ok, acc} when is_integer(n) and n > 0 ->
        {:cont, {:ok, %{acc | life: acc.life + n}}}

      {:pay_energy, n}, {:ok, acc} when is_integer(n) and n > 0 ->
        {:cont, {:ok, %{acc | energy: acc.energy + n}}}

      {:discard_random, pred, n}, {:ok, acc} when is_integer(n) and n > 0 ->
        {:cont, {:ok, %{acc | discard_random: acc.discard_random ++ [{pred, n}]}}}

      {:add_counters, :self, kind, n}, {:ok, acc}
      when is_binary(kind) and is_integer(n) and n > 0 ->
        {:cont, {:ok, %{acc | add_counters: acc.add_counters ++ [{kind, n}]}}}

      other, _acc ->
        {:halt, {:error, {:unsupported_ward_cost_element, other}}}
    end)
  end

  def extract_optional_costs(other), do: {:error, {:unsupported_ward_cost_element, other}}

  @doc """
  Extracts `meta.opt_costs` when present, or synthesizes a normalized cost map from fallback
  `mana` and `life` fields.
  """
  def meta_opt_costs(%{opt_costs: opt_costs}, _mana, _life) when is_map(opt_costs),
    do: opt_costs

  def meta_opt_costs(_meta, mana, life) do
    %{mana: mana, life: life, energy: 0, discard_random: [], add_counters: []}
  end

  @doc """
  Returns `true` when `pid` can pay all non-mana components of `opt_costs`.
  """
  def optional_non_mana_payable?(state, pid, opt_costs, ctx) do
    check_optional_non_mana_costs(state, pid, opt_costs, ctx) == :ok
  end

  @doc """
  Checks whether `pid` can pay all non-mana components of `opt_costs`: life (CR 119.4),
  energy counters, adding counters to a live battlefield source, and disjoint random discards
  (via `Preme.CostSolver.disjoint_assignable?/1`).

  Returns `:ok`, `{:error, :insufficient_life}`, `{:error, :insufficient_energy}`, or
  `{:error, :unpayable_cost}`.
  """
  def check_optional_non_mana_costs(state, pid, opt_costs, ctx) do
    player = Map.fetch!(state.players, pid)

    with :ok <- check_optional_life_cost(player, opt_costs.life),
         :ok <- check_optional_energy_cost(player, opt_costs.energy),
         :ok <- check_optional_add_counters_cost(state, opt_costs.add_counters, ctx) do
      check_optional_discard_random_cost(state, pid, opt_costs.discard_random, ctx)
    end
  end

  defp check_optional_life_cost(%Player{life: life}, n) when is_integer(n) and n >= 0 do
    if Preme.LifePayment.payable?(life, n), do: :ok, else: {:error, :insufficient_life}
  end

  defp check_optional_energy_cost(_player, 0), do: :ok

  defp check_optional_energy_cost(%Player{counters: counters}, n)
       when is_integer(n) and n > 0 do
    if Map.get(counters, "energy", 0) >= n, do: :ok, else: {:error, :insufficient_energy}
  end

  defp check_optional_add_counters_cost(_state, [], _ctx), do: :ok

  defp check_optional_add_counters_cost(state, [_ | _], ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    if match?(%GameObject{zone: :battlefield}, Map.get(state.objects, src_oid)) do
      :ok
    else
      {:error, :unpayable_cost}
    end
  end

  defp check_optional_discard_random_cost(_state, _pid, [], _ctx), do: :ok

  defp check_optional_discard_random_cost(state, pid, discard_random, ctx) do
    chars_map = Characteristics.all(state)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    demands =
      Enum.map(discard_random, fn {pred, n} ->
        {n, optional_discard_candidates(state, pid, pred, MapSet.new(), chars_map, base_ctx)}
      end)

    if CostSolver.disjoint_assignable?(demands), do: :ok, else: {:error, :unpayable_cost}
  end

  @doc """
  Attempts an unambiguous automatic mana payment from `player.mana_pool` for `mana_cost`.

  Returns `{:ok, nil}` when `mana_cost` is zero, `{:ok, alloc}` when uniquely payable,
  `{:error, :ambiguous_mana_payment}` when player input is required, or `{:error, reason}` if
  the pool cannot pay the cost.
  """
  def resolve_optional_mana_auto(player, mana_cost) do
    if ManaCost.zero?(mana_cost) do
      {:ok, nil}
    else
      spend_ctx = %{kind: :optional_cost, chars: nil}

      case ManaPool.unambiguous_payment(player.mana_pool, mana_cost, spend_context: spend_ctx) do
        {:ok, alloc} -> {:ok, alloc}
        :ambiguous -> {:error, :ambiguous_mana_payment}
        {:error, _} = err -> err
      end
    end
  end
end
