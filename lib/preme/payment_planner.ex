defmodule Preme.PaymentPlanner do
  @moduledoc """
  Pure, deterministic mana-payment planner coordinator for CR 601.2g–h payment
  windows (CR 106.6, CR 107.4e, CR 107.4h, CR 118.14, CR 602.2b, CR 605.3a/c).

  ## Planning pipeline

    1. **Direct pool check** — unless `:fixed_helpers` pins non-empty helper
       payments, attempts to pay strictly from the player's floating mana pool
       via `Preme.PaymentPlanner.D1Solver` and verifies the transition through
       `Preme.Engine.handle_action/3` (plus any `:continue` check).
    2. **Source probing** — reconciles the player's mana-ability catalog via
       `Preme.PaymentPlanner.Prober.probe_missing/4`, reusing cached entries
       whose signatures and dependency scopes have not changed.
    3. **Flow-exact solve** — partitions probed permanents into self-contained
       flow sources versus set-aside interactions (using
       `Preme.PaymentPlanner.Independence`) and solves over the exact network
       in `Preme.PaymentPlanner.D1Solver` (`:optimal` lexicographic policy cost
       or `:witness` fast feasibility).
    4. **Bounded engine search & pruning** — hands unresolved interactions,
       set-aside sources, nested CR 605.3c mana payments, or `:all_sources`
       helper combinations (convoke, improvise, delve) to
       `Preme.PaymentPlanner.Search`, then prunes redundant activations on
       `:plan` queries.

  ## Soundness contract

  Every returned plan is engine-verified by executing its mana-ability
  activations and submitting explicit payment answers. Any search or bundle
  cutoff produces `{:error, {:unsure, reason}}`, which fails open for
  legal-action feasibility (`can_pay?/3` returns `true`) and fails closed for
  automatic execution (`auto_pay/3` returns the error rather than guessing).
  """

  alias Preme.CostSolver
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner.Capacity
  alias Preme.PaymentPlanner.Choices
  alias Preme.PaymentPlanner.D1Solver
  alias Preme.PaymentPlanner.Helpers
  alias Preme.PaymentPlanner.Independence
  alias Preme.PaymentPlanner.OptionalXBounds
  alias Preme.PaymentPlanner.Prober
  alias Preme.PaymentPlanner.Search
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Prompt.PaymentSpec
  alias Preme.Prompt.StackContext
  alias Preme.Stack
  alias Preme.Stack.CostFeasibility
  alias Preme.Triggers.Collection
  alias Preme.Zones

  @max_x_cap 64
  @valid_source_policies [:auto, :lands_only, :all_sources]

  @typedoc """
  Policy governing which mana abilities the planner may activate:

    * `:auto` — side-effect-free battlefield `[:tap]` abilities only.
    * `:lands_only` — subset of `:auto` restricted to lands.
    * `:all_sources` — all controlled mana abilities, plus convoke, improvise,
      and delve helper combinations.
  """
  @type source_policy :: :auto | :lands_only | :all_sources

  @typedoc """
  Flow optimization mode: `:optimal` minimizes lexicographic policy cost via
  SSAP; `:witness` stops at the first feasible flow for fast legality checks.
  """
  @type solve_mode :: :optimal | :witness

  @typedoc """
  Planned mana-ability activation `{object_id, ability_id, chosen_mana}`,
  where `chosen_mana` is a mana type, a color list for `any_combination?: true`
  choices, or `nil` when no mana choice is needed.
  """
  @type activation ::
          {GameObject.object_id(), term(), ManaCost.mana_type() | [ManaCost.mana_type()] | nil}

  @typedoc """
  Recorded inner-prompt answers replayed during a single planned activation
  (`answers` for search-discovered sequences; `inner_pay`, `inner_tags`, and
  `hybrid_choice` for flow-extracted filter and hybrid steps).
  """
  @type step_detail :: %{
          optional(:answers) => [term()],
          optional(:inner_pay) => ManaPool.payment_allocation() | nil,
          optional(:inner_tags) => [term()] | nil,
          optional(:hybrid_choice) => ManaCost.normalized() | nil
        }

  @typedoc """
  Verified mana payment plan containing ordered mana-ability `activations`,
  paired `step_details`, outer pool `allocation` (and optional exact
  `unit_allocation`), automatic CR 106.6 `tags`, and optional helper object IDs
  (`convoke`, `improvise`, `delve`).
  """
  @type plan :: %{
          optional(:convoke) => [integer()],
          optional(:improvise) => [integer()],
          optional(:delve) => [integer()],
          optional(:tags) => [term()],
          optional(:unit_allocation) => ManaPool.unit_allocation(),
          activations: [activation()],
          allocation: ManaPool.allocation(),
          step_details: [step_detail()]
        }

  @typedoc """
  Reason a payment query could not prove impossibility (`:set_aside_sources`
  for unmodeled/truncated/budget-capped interactions, or `:verification_failed`
  when candidate plans failed engine or `:continue` verification).
  """
  @type unsure_reason :: :set_aside_sources | :verification_failed

  @typedoc "Error returned when no verified payment plan can be produced."
  @type plan_error ::
          :no_pending_payment
          | :wrong_prompt_player
          | :cannot_pay
          | {:unsure, unsure_reason()}
          | term()

  @typedoc """
  Three-way engine-verified payment feasibility verdict returned by
  `feasibility/3`:

    * `:ok` — engine-verified payable under the requested `:sources` policy.
    * `{:unsure, reason}` — inconclusive (set-aside sources, search or bundle
      cutoff, or verification ambiguity); callers must preserve uncertainty
      rather than treating it as proven unpayable or silently auto-paying.
    * `{:error, reason}` — proven unpayable or inapplicable (such as
      `:cannot_pay`, `:insufficient_life`, `:no_pending_payment`, or
      `:wrong_prompt_player`).
  """
  @type feasibility_result :: :ok | {:unsure, unsure_reason()} | {:error, term()}

  @typedoc "Cached catalog of probed mana abilities returned by `probe_sources/3`."
  @type probe_catalog :: Prober.probe_catalog()

  @typedoc "Three-valued per-amount feasibility verdict for `optional_x_bounds/3`."
  @type optional_x_verdict :: :reachable | :unreachable | {:unknown, term()}

  @typedoc """
  Sound upper-bound closure witness for `optional_x_bounds/3`:

    * `:prompt_bound` — closed by the prompt's finite `max`.
    * `:payment_bound` — closed by a sound mana-supply upper bound under the
      requested policy and exclusions.
    * `:unproven` — no finite upper bound could be proven (`upper_bound: nil`).
  """
  @type optional_x_upper_bound_proof :: :prompt_bound | :payment_bound | :unproven

  @typedoc """
  Per-policy bounded feasibility facts returned under `policies[policy]` by
  `optional_x_bounds/3`.
  """
  @type optional_x_policy_bounds :: %{
          policy: source_policy(),
          examined_min: non_neg_integer() | nil,
          examined_max: non_neg_integer() | nil,
          verdicts: %{optional(non_neg_integer()) => optional_x_verdict()},
          reachable_values: [non_neg_integer()],
          unreachable_values: [non_neg_integer()],
          unknown_values: [non_neg_integer()],
          unknown_reasons: [term()],
          upper_bound: integer() | nil,
          upper_bound_proof: optional_x_upper_bound_proof(),
          proven_unreachable_from: non_neg_integer() | nil,
          highest_witnessed: non_neg_integer() | nil,
          exact_max: non_neg_integer() | nil,
          exact_max?: boolean(),
          proven_impossible?: boolean(),
          unexamined_below?: boolean(),
          unexamined_above?: boolean(),
          complete?: boolean(),
          budget_exhausted?: boolean(),
          work_used: non_neg_integer()
        }

  @typedoc """
  Plain-data bounded feasibility summary returned by `optional_x_bounds/3` for
  a pending `has_x?: true` `:pay_optional_cost` prompt.

  Contains only requested policies under `:policies` so unprobed policies remain
  distinct from proven impossibility, preserves `X = 0` as distinct from
  declining, and excludes private source details, UI strings, offer caps, and
  policy ranking.
  """
  @type optional_x_bounds :: %{
          prompt_id: pos_integer(),
          kind: :pay_optional_cost,
          stage: :payment,
          zero_distinct_from_decline?: boolean(),
          zero_allowed?: boolean(),
          prompt_min: non_neg_integer(),
          prompt_max: non_neg_integer() | nil,
          window_min: non_neg_integer(),
          window_max: non_neg_integer() | nil,
          excluded_object_id: integer() | nil,
          source_filter_applied?: boolean(),
          requested_policies: [source_policy()],
          policies: %{optional(source_policy()) => optional_x_policy_bounds()},
          proven_impossible?: boolean(),
          budget_exhausted?: boolean(),
          work_used: non_neg_integer()
        }

  @typedoc "Structural or option validation error returned by `optional_x_bounds/3`."
  @type optional_x_bounds_error ::
          :game_finished
          | {:unknown_player, Player.id()}
          | :player_lost
          | :no_pending_payment
          | :wrong_prompt_player
          | :prompt_id_mismatch
          | :invalid_prompt_id
          | :not_optional_x_payment
          | :invalid_options
          | {:unknown_option, atom()}
          | :invalid_bounds
          | :invalid_source_policy
          | :invalid_exclusion
          | :invalid_source_filter
          | :invalid_budget

  # --- Public API ---

  @doc """
  Probes every activatable mana ability controlled by `player_id` inside the
  current engine-produced payment window (`pending_prompt.allow_mana_abilities?`).
  """
  @spec probe_sources(GameState.t(), Player.id(), keyword()) :: probe_catalog()
  def probe_sources(%GameState{} = state, player_id, opts \\ []) do
    Prober.probe_sources(state, player_id, opts)
  end

  @doc """
  Reconciles a shared catalog with current effective mana abilities, replacing
  stale observations and removing identities that disappeared.
  """
  @spec probe_missing(probe_catalog(), GameState.t(), Player.id(), keyword()) :: probe_catalog()
  def probe_missing(catalog, %GameState{} = state, player_id, opts \\ []) do
    Prober.probe_missing(catalog, state, player_id, opts)
  end

  @doc """
  Returns `true` iff `catalog` is complete and non-stale for `state`.
  """
  @spec probes_complete_for_state?(probe_catalog(), GameState.t(), Player.id(), keyword()) ::
          boolean()
  def probes_complete_for_state?(catalog, %GameState{} = state, player_id, opts \\ []) do
    Prober.complete_for_state?(catalog, state, player_id, opts)
  end

  @doc """
  Plans and engine-verifies a deterministic mana payment for the pending
  `:pay_mana` or `:pay_optional_cost` prompt in `state` owned by `player_id`.

  Accepts the same options as `plan_and_verify/3` and returns `{:ok, plan}` on
  success or `{:error, reason}` when no verified plan is found.
  """
  @spec plan(GameState.t(), Player.id(), keyword()) :: {:ok, plan()} | {:error, plan_error()}
  def plan(%GameState{} = state, player_id, opts \\ []) when is_list(opts) do
    case plan_and_verify(state, player_id, opts) do
      {:ok, plan, _after_pay_result} -> {:ok, plan}
      {:error, _} = err -> err
    end
  end

  @doc """
  Same as `plan/3`, also returning the verified post-payment
  `Preme.Engine.handle_action/3` result (with planned mana-ability activation
  events prepended in order) so callers such as `Preme.LegalActions`,
  `Preme.Stack`, and `Preme.Effects.VM` can reuse the verified transition
  directly without replaying the plan a second time.

  ## Options

    * `:sources` — `t:source_policy/0` (`:auto`, `:lands_only`, or
      `:all_sources`; defaults to `:auto`). Only `:all_sources` selects helper
      payments on its own.
    * `:mode` — `t:solve_mode/0` (`:optimal` or `:witness`; defaults to
      `:optimal`).
    * `:probes` — shared `t:probe_catalog/0` reconciled incrementally via
      `probe_missing/4`.
    * `:snapshot` — pre-evaluated layers snapshot for `state`.
    * `:source_filter` — `(obj, chars, ability -> boolean())` predicate
      filtering every candidate mana ability, including nested activations.
    * `:fixed_helpers` — pins a list of `{keyword, object_id}` helper payments
      (`[]` disables helpers).
    * `:prefer_pool` — initially usable mana map preferred when allocating a
      helper payment.
    * `:continue` — 1-arity (`(after_pay -> :yes | :no | :unknown)`) or
      2-arity (`(after_pay, remaining_budget -> {answer, next_budget})`)
      post-payment continuation predicate.
    * `:search_budget` — maximum branch attempts for `Preme.PaymentPlanner.Search`.
  """
  @spec plan_and_verify(GameState.t(), Player.id(), keyword()) ::
          {:ok, plan(), term()} | {:error, plan_error()}
  def plan_and_verify(%GameState{} = state, player_id, opts \\ []) when is_list(opts) do
    elem(plan_with_catalog(state, player_id, opts), 0)
  end

  @doc """
  Executes a verified automatic payment for `pid` in `state`.

  Returns the verified post-payment engine transition on success, maps a proven
  `:cannot_pay` shortage to `{:error, :insufficient_mana}`, and returns any
  other error (including `{:error, {:unsure, _}}`) untouched so automatic
  payment fails closed on uncertainty.
  """
  def auto_pay(state, pid, opts) do
    case plan_and_verify(state, pid, opts) do
      {:ok, _, verified} -> verified
      {:error, :cannot_pay} -> {:error, :insufficient_mana}
      {:error, _} = error -> error
    end
  end

  @doc """
  Computes bounded three-valued feasibility facts for a pending `has_x?: true`
  `:pay_optional_cost` prompt across one or more requested `:policies`, sharing
  one layers snapshot and one filtered mana-source probe catalog across all
  policies, candidate `X` values, and upper-bound checks.

  ## Options

    * `:prompt_id` — optional positive integer asserting the active prompt ID
      (`:prompt_id_mismatch` or `:invalid_prompt_id` on mismatch/malformed ID).
    * `:policies` — non-empty list of `t:source_policy/0` values to evaluate
      (defaults to `[:auto, :all_sources]`). Policies omitted from `:policies`
      are absent from the returned `:policies` map so unprobed policies stay
      distinct from proven impossibility.
    * `:min` — inclusive lower bound of the examined window (integer
      `>= prompt_min`; defaults to `prompt_min`). Values below `:min` remain
      unexamined (`unexamined_below?: true` unless ruled out by `upper_bound`).
    * `:max` — inclusive upper bound of the examined window (clamped to finite
      `prompt_max`; defaults to `window_min + 12`).
    * `:manland_exclude_oid` — optional integer object ID excluded from mana
      abilities identically to `Preme.Playtest.Attempt.run/4`.
    * `:source_filter` — optional `(obj, chars, ability -> boolean())` filter
      composed with `:manland_exclude_oid` across probing, upper-bound proof,
      and per-value feasibility checks.
    * `:budget` — positive integer cap on total per-value planner work across
      the query (default `1024`, keeping the planner's existing per-value
      search budget).

  ## Soundness and scope

    * Preserves `X = 0` as an ordinary payable amount distinct from declining.
    * Top-level `proven_impossible?` is `true` only when `:all_sources` was
      requested and proven impossible (`complete?: true`, `reachable_values: []`).
    * Values ruled out by a finite `upper_bound` (`upper_bound_proof` in
      `[:payment_bound, :prompt_bound]`) are represented compactly via
      `proven_unreachable_from` (`max(prompt_min, upper_bound + 1)`) rather than
      materialized into `:verdicts`, keeping output size bounded by `:budget`
      even for large requested `:max` windows while distinguishing the proven
      tail from unexamined ranges (`unexamined_below?` / `unexamined_above?`).
    * Returns strictly plain data with no source details, UI strings, offer
      caps, automatic consent, or policy ranking.
    * Never mutates `state`; structural/context mismatches return `{:error, reason}`
      rather than an empty or unpayable bounds map.
  """
  @spec optional_x_bounds(GameState.t(), Player.id(), keyword()) ::
          {:ok, optional_x_bounds()} | {:error, optional_x_bounds_error()}
  def optional_x_bounds(%GameState{} = state, player_id, opts \\ []) do
    OptionalXBounds.query(state, player_id, opts)
  end

  # Cross-module sound upper bound on total mana units (floating pool + controlled
  # mana abilities + `:all_sources` helper payments) that `player_id` can spend
  # under `policy` for `spec`. Returns `{:ok, max_units}` only when every source
  # and interaction is soundly upper-bounded; returns `:unknown` otherwise.
  @doc false
  @spec mana_supply_upper_bound(
          GameState.t(),
          Player.id(),
          map(),
          source_policy(),
          probe_catalog() | nil,
          keyword()
        ) :: {:ok, non_neg_integer()} | :unknown
  def mana_supply_upper_bound(%GameState{} = state, player_id, spec, policy, probes, opts \\ []) do
    snapshot = spec.snapshot
    filter = Keyword.get(opts, :source_filter, fn _, _, _ -> true end)
    live_sources = Prober.controlled_sources(state, player_id, snapshot, filter)
    pool_total = ManaPool.total(state.players[player_id].mana_pool)

    cond do
      live_sources == [] ->
        {:ok, pool_total + helper_upper_bound(state, player_id, spec, policy)}

      probes_cover_live_sources?(probes, player_id, live_sources) ->
        probed_supply_upper_bound(state, player_id, spec, policy, probes, pool_total)

      true ->
        static_entries =
          Map.new(live_sources, fn src -> {src.key, %{ability: src.ab, outcomes: []}} end)

        capacity_supply_upper_bound(state, player_id, spec, static_entries, policy)
    end
  end

  defp probes_cover_live_sources?(
         %{player_id: pid, entries: entries},
         pid,
         live_sources
       )
       when is_map(entries) do
    map_size(entries) == length(live_sources) and
      Enum.all?(live_sources, fn src ->
        case Map.get(entries, src.key) do
          %{sig: sig, pending?: pending?} ->
            sig == src.sig and (not pending? or src.locked?)

          _ ->
            false
        end
      end)
  end

  defp probes_cover_live_sources?(_, _, _), do: false

  defp probed_supply_upper_bound(state, player_id, spec, policy, probes, pool_total) do
    cond do
      Prober.unresolved?(state, probes, spec, policy) ->
        :unknown

      has_battlefield_altering_source?(state, probes, spec, policy) ->
        capacity_supply_upper_bound(state, player_id, spec, probes.entries, policy)

      not Independence.stable_inventory?(
        state,
        player_id,
        spec.snapshot,
        probes.entries,
        altering?: false
      ) ->
        :unknown

      MapSet.size(Independence.unstable(probes, policy, life_taps: :life)) > 0 ->
        :unknown

      true ->
        case probed_non_altering_total(state, player_id, spec, policy, probes) do
          {:ok, source_total} ->
            {:ok, pool_total + source_total + helper_upper_bound(state, player_id, spec, policy)}

          :fallback_capacity ->
            capacity_supply_upper_bound(state, player_id, spec, probes.entries, policy)

          :unknown ->
            :unknown
        end
    end
  end

  defp probed_non_altering_total(state, player_id, spec, policy, probes) do
    probes.outcomes_by_oid
    |> Enum.reduce_while({:ok, 0}, fn {oid, outcomes}, {:ok, acc} ->
      if Map.has_key?(state.objects, oid) do
        admitted = filter_admitted_outcomes(state, oid, outcomes, spec, policy)

        case admitted_permanent_upper_bound(
               oid,
               admitted,
               probes.entries,
               state,
               player_id,
               spec.snapshot
             ) do
          {:ok, max_yield} -> {:cont, {:ok, acc + max_yield}}
          :fallback_capacity -> {:halt, :fallback_capacity}
          :unknown -> {:halt, :unknown}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  defp admitted_permanent_upper_bound(_oid, [], _entries, _state, _pid, _snapshot), do: {:ok, 0}

  defp admitted_permanent_upper_bound(oid, admitted, entries, state, pid, snapshot) do
    chars = snapshot.chars[oid]

    outcomes_bounded? =
      Enum.all?(admitted, fn o ->
        (o.d1_self_only? or o.life_tap?) and
          case Map.get(entries, {oid, o.ab_id}) do
            %{scope: :battlefield} ->
              true

            %{scope: :general, ability: ab} when not is_nil(chars) ->
              constant_mana_effect?(state, pid, oid, chars, ab)

            _ ->
              false
          end
      end)

    if not outcomes_bounded? do
      :unknown
    else
      ab_count = admitted |> Enum.map(& &1.ab_id) |> Enum.uniq() |> length()

      cond do
        Enum.all?(admitted, &is_nil(&1.mana_cost)) ->
          if mutually_exclusive_outcomes?(admitted, ab_count) do
            {:ok, admitted |> Enum.map(& &1.total_yield) |> Enum.max()}
          else
            total =
              admitted
              |> Enum.group_by(& &1.ab_id)
              |> Enum.reduce(0, fn {_ab_id, outs}, acc ->
                acc + (outs |> Enum.map(& &1.total_yield) |> Enum.max())
              end)

            {:ok, total}
          end

        filter_d1?(admitted, ab_count) ->
          {:ok, 0}

        true ->
          :fallback_capacity
      end
    end
  end

  defp constant_mana_effect?(state, pid, oid, chars, %{effect: {:seq, ops}}) do
    case Enum.reject(ops, &Capacity.life_effect?/1) do
      [op] -> constant_mana_effect?(state, pid, oid, chars, %{effect: op})
      _ -> false
    end
  end

  defp constant_mana_effect?(state, pid, oid, chars, %{effect: {op, types, n, opts}})
       when op in [:add_mana, :add_mana_choice] and is_integer(n) and n > 0 and is_map(opts) do
    match?(
      {:ok, [_ | _]},
      VM.tap_production(
        state,
        pid,
        oid,
        chars,
        {op, types, n, Map.delete(opts, :any_combination?)}
      )
    )
  end

  defp constant_mana_effect?(state, pid, oid, chars, %{effect: effect}) do
    match?({:ok, [_ | _]}, VM.tap_production(state, pid, oid, chars, effect))
  end

  defp constant_mana_effect?(_, _, _, _, _), do: false

  defp capacity_supply_upper_bound(state, player_id, spec, entries, policy) do
    case Capacity.upper(state, player_id, spec, entries) do
      %{total: mana_total} ->
        {:ok, mana_total + helper_upper_bound(state, player_id, spec, policy)}

      :unknown ->
        :unknown
    end
  end

  defp helper_upper_bound(state, player_id, spec, :all_sources),
    do: Helpers.available_count(state, player_id, spec)

  defp helper_upper_bound(_state, _player_id, _spec, _policy), do: 0

  # Cross-module entry point returning `{result, updated_catalog}` for callers
  # that reuse probes across multiple queries in the same state.
  @doc false
  def plan_with_catalog(state, pid, opts) do
    {result, probes, _} = plan_with_budget(state, pid, opts)
    {result, probes}
  end

  # Cross-module entry point returning `{result, updated_catalog, remaining_budget}`
  # for callers that thread a shared search budget across alternatives.
  @doc false
  def plan_with_budget(state, pid, opts) do
    run_query(state, pid, opts, Search.work(opts, :plan))
  end

  # Existence-only query returning `{:ok, probes, remaining}` instead of a
  # pruned plan. Full engine verification and `:continue` still run before
  # reporting success.
  @doc false
  def feasibility_with_budget(state, pid, opts) do
    work = Search.work(opts, :feasibility)

    case run_query(state, pid, opts, work) do
      {{:ok, _, _}, probes, remaining} -> {:ok, probes, remaining}
      other -> other
    end
  end

  defp run_query(state, pid, opts, work) do
    cached = Keyword.get(opts, :probes)
    mode = Keyword.get(opts, :mode, :optimal)
    fixed = opts[:fixed_helpers]

    with {:ok, _policy} <- validate_source_policy(opts, :auto),
         {:ok, spec} <- PaymentSpec.from_state(state, pid, opts) do
      if is_list(fixed) and fixed != [] do
        plan_with_sources(state, pid, spec, mode, opts, work)
      else
        pool = try_d1_and_verify(state, pid, state.players[pid].mana_pool, [[]], spec, mode)

        case Search.assess(pool, opts, work) do
          {{:ok, _, _} = paid, next} -> {paid, cached, next.remaining}
          {_, next} -> plan_with_sources(state, pid, spec, mode, opts, next)
        end
      end
    else
      error ->
        {error, cached, work.remaining}
    end
  end

  defp validate_source_policy(opts, default) do
    policy = Keyword.get(opts, :sources, default)

    if policy in @valid_source_policies do
      {:ok, policy}
    else
      {:error, :invalid_source_policy}
    end
  end

  defp plan_with_sources(state, pid, spec, mode, opts, work) do
    policy = Keyword.get(opts, :sources, :auto)
    probes = resolve_probes(state, pid, spec, opts)

    {initial, work} =
      solve_d1_payment(state, pid, spec, policy, probes, mode, opts) |> Search.assess(opts, work)

    Search.resolve(state, spec, probes, initial, opts, work)
  end

  # Internal flow-solve entry point shared with `Preme.PaymentPlanner.Search.resume/2`
  # to re-solve after each searched mana-ability activation returns to the window.
  @doc false
  def solve_d1_payment(state, player_id, spec, policy, probes, mode, opts) do
    case check_pre_mana_costs_with_probes(state, player_id, spec, policy, probes) do
      :ok ->
        solve_with_helpers(spec, opts[:fixed_helpers], fn demand ->
          run_d1_payment_solver(state, player_id, demand, policy, probes, mode)
        end)

      {:error, _} = err ->
        err
    end
  end

  defp solve_with_helpers(spec, [_ | _] = picks, solve) do
    reserved = MapSet.new(picks, &elem(&1, 1))
    fixed = Map.put(spec, :helper_payment, Helpers.grouped(picks))
    fixed = %{fixed | self_tap_excluded: MapSet.union(spec.self_tap_excluded, reserved)}

    spec
    |> Helpers.residuals(picks)
    |> Enum.reduce_while({:error, :cannot_pay}, fn cost, previous ->
      case solve.(%{fixed | cost: cost}) do
        {:ok, _, _} = paid -> {:halt, paid}
        {:error, {:unsure, :bundle_limit}} = cutoff -> {:halt, cutoff}
        {:error, :cannot_pay} -> {:cont, previous}
        error -> {:cont, error}
      end
    end)
  end

  defp solve_with_helpers(spec, _, solve), do: solve.(spec)

  defp check_pre_mana_costs_with_probes(state, player_id, spec, policy, probes) do
    case Stack.check_pre_mana_battlefield_costs(
           state,
           player_id,
           state.pending_prompt,
           spec.snapshot
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        if has_battlefield_altering_source?(state, probes, spec, policy) do
          {:error, {:unsure, :set_aside_sources}}
        else
          {:error, reason}
        end
    end
  end

  defp run_d1_payment_solver(state, player_id, spec, policy, probes, mode) do
    # Only a proposal unless constant damage taps are proven complete below.
    # Life changes stay outside exact X bounds and automatic payment.
    spec = Map.put(spec, :allow_life_taps?, state.players[player_id].life > spec.life_cost)

    complete_damage_taps? =
      complete_damage_taps_allowed?(state, player_id, spec, policy, probes)

    spec = Map.put(spec, :complete_damage_taps?, complete_damage_taps?)
    {d1_sources, aside?} = partition_sources(state, probes, spec, policy)

    unstable =
      if complete_damage_taps?,
        do: Independence.unstable(probes, policy, life_taps: :damage),
        else: Independence.unstable(probes, policy)

    base_set_aside? = aside? or MapSet.size(unstable) > 0

    spec = Map.put(spec, :policy, policy)
    player = Map.fetch!(state.players, player_id)

    {status, combos} =
      D1Solver.expand_bundle_choices(
        d1_sources,
        spec.cost,
        spec.spend_context,
        spec.any_type?,
        player.mana_pool
      )

    spec = Map.put(spec, :partial?, status == :partial)
    result = try_d1_and_verify(state, player_id, player.mana_pool, combos, spec, mode)

    case result do
      {:ok, plan, after_pay_result} ->
        {:ok, plan, after_pay_result}

      _ when status == :partial ->
        {:error, {:unsure, :bundle_limit}}

      {:engine_error, reason} ->
        {:error, reason}

      :verify_failed ->
        {:error, {:unsure, :verification_failed}}

      :infeasible ->
        if base_set_aside?,
          do: {:error, {:unsure, :set_aside_sources}},
          else: {:error, :cannot_pay}
    end
  end

  @doc """
  Checks whether `player_id` can pay the pending `:pay_mana` or
  `:pay_optional_cost` prompt in `state`, preserving inconclusive planner
  verdicts.

  Defaults to `sources: :all_sources`. Returns:

    * `:ok` — engine-verified payable under the requested `:sources` policy.
    * `{:unsure, reason}` — inconclusive (set-aside sources, search or bundle
      cutoff, or verification ambiguity). Callers must not treat this as proven
      unpayable or silently auto-pay.
    * `{:error, reason}` — proven unpayable or inapplicable (such as
      `:cannot_pay`, `:insufficient_life`, `:no_pending_payment`, or
      `:wrong_prompt_player`).

  Accepts the same options as `plan_and_verify/3` (including `:sources`,
  `:mode`, `:x_value` for `has_x?: true` optional costs, `:probes`, and
  `:snapshot`).
  """
  @spec feasibility(GameState.t(), Player.id(), keyword()) :: feasibility_result()
  def feasibility(%GameState{} = state, player_id, opts \\ []) when is_list(opts) do
    opts = Keyword.put_new(opts, :sources, :all_sources)

    case feasibility_with_budget(state, player_id, opts) do
      {:ok, _, _} -> :ok
      {{:error, {:unsure, reason}}, _, _} -> {:unsure, reason}
      {{:error, reason}, _, _} -> {:error, reason}
    end
  end

  @doc """
  Returns `true` if `player_id` can pay (or the planner is unsure, failing open)
  the pending payment prompt in `state`. Defaults to `:all_sources` for feasibility.

  Use `feasibility/3` or `plan/3` when callers must distinguish engine-verified
  payability from `{:unsure, reason}`.
  """
  @spec can_pay?(GameState.t(), Player.id(), keyword()) :: boolean()
  def can_pay?(%GameState{} = state, player_id, opts \\ []) do
    case feasibility(state, player_id, opts) do
      :ok -> true
      {:unsure, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Executes a planned payment (`plan.activations` paired with `plan.step_details`)
  through `Stack.activate_mana_ability/4`, replaying every recorded inner choice.
  """
  @spec execute_plan(GameState.t(), Player.id(), plan(), [term()]) ::
          {:ok, GameState.t(), [term()]} | {:error, term()}
  def execute_plan(state, player_id, plan, acc_events \\ [])

  def execute_plan(%GameState{} = state, _player_id, %{activations: []}, acc_events)
      when is_list(acc_events) do
    {:ok, state, acc_events}
  end

  def execute_plan(
        %GameState{pending_prompt: %Prompt{}} = state,
        player_id,
        %{activations: acts} = plan,
        acc_events
      )
      when is_list(acts) and is_list(acc_events) do
    details =
      case Map.get(plan, :step_details) do
        list when is_list(list) and length(list) == length(acts) ->
          list

        _ ->
          List.duplicate(%{}, length(acts))
      end

    do_execute_steps(state, player_id, Enum.zip(acts, details), acc_events, :all_sources)
  end

  def execute_plan(_state, _player_id, _plan, _acc_events) do
    {:error, :no_pending_payment}
  end

  @doc """
  Computes a payable `X` bound for a normalized cost or cost callback.

  For a static `ManaCost.t()`, uses binary search when CR 106.6 spending
  permissions do not vary with `X` (CR 202.3e), or enumerates downward when
  restricted mana can change usability as `X` changes. For a
  `(non_neg_integer() -> ManaCost.t())` callback (for example backed by
  `Preme.CostModifiers.compute_total_cost/4`), enumerates downward and requires
  a finite `:max` to prove `exact?: true`. Constant maps retain `X = 0` by
  convention unless `:max` is supplied. Unresolved or set-aside sources yield
  an inexact lower bound (`exact?: false`) or `{:error, {:unsure, reason}}`.

  ## Options

    * `:probes` — shared `t:probe_catalog/0` from an engine payment window
      (required when `player_id` controls mana sources outside an active
      payment prompt).
    * `:spend_context` — CR 106.6 spending context (default
      `%{kind: :optional_cost, chars: nil}`).
    * `:any_type?` — CR 118.14 mana-of-any-type flag (default `false`).
    * `:locked_abilities` — CR 605.3c locked ability set (default
      `MapSet.new()`).
    * `:sources` — `t:source_policy/0` (default `:all_sources`).
    * `:max` — hard prompt upper bound (for example `0` under CR 107.3b).
    * `:life_cost` — outer life cost required alongside mana (default `0`).
  """
  @spec max_payable_x(
          GameState.t(),
          Player.id(),
          ManaCost.t() | (non_neg_integer() -> ManaCost.t()),
          keyword()
        ) ::
          {:ok, non_neg_integer(), %{exact?: boolean()}}
          | {:error, :cannot_pay | :invalid_source_policy | {:unsure, unsure_reason()}}
  def max_payable_x(%GameState{} = state, player_id, cost_or_fn, opts \\ []) when is_list(opts) do
    with {:ok, policy} <- validate_source_policy(opts, :all_sources) do
      snapshot = Keyword.get(opts, :snapshot) || Layers.evaluate_snapshot(state)
      spec = PaymentSpec.for_x(state, player_id, snapshot, opts)

      with {:ok, probes} <-
             resolve_x_probes(
               state,
               player_id,
               opts[:probes],
               snapshot,
               Keyword.take(opts, [:source_filter])
             ),
           :ok <- x_life_cost(state, player_id, spec, policy, probes) do
        {measured, aside} = partition_sources(state, probes, spec, policy)
        unstable = Independence.unstable(probes, policy)
        sources = Enum.reject(measured, &MapSet.member?(unstable, &1.oid))

        ctx = %{
          pool: state.players[player_id].mana_pool,
          d1_sources: sources,
          set_aside?:
            aside or MapSet.size(unstable) > 0 or
              (policy == :all_sources and Helpers.enabled?(spec)),
          spend_context: spec.spend_context,
          any_type?: spec.any_type?,
          variable_spending?:
            variable_spending?(spec.spend_context, state.players[player_id].mana_pool, probes),
          opt_max: opts[:max]
        }

        maximum(cost_or_fn, ctx)
      end
    end
  end

  defp maximum(fun, ctx) when is_function(fun, 1), do: search_callback(fun, ctx)

  defp maximum(raw, ctx) do
    with {:ok, cost} <- ManaCost.normalize(raw), do: search_max_x(cost, ctx)
  end

  defp x_life_cost(state, pid, spec, policy, probes) do
    if CostFeasibility.can_pay_life?(state.players[pid].life, spec.life_cost) do
      :ok
    else
      x_infeasible_result(%{set_aside?: policy == :all_sources and map_size(probes.entries) > 0})
    end
  end

  @doc """
  Prepends activation events to a continuation result (`{:ok, ...}` or
  `{:awaiting_input, ...}`), leaving `{:error, _}` untouched.
  """
  @spec prepend_events([term()], term()) :: term()
  def prepend_events([], result), do: result
  def prepend_events(evs, {:ok, st, more}), do: {:ok, st, evs ++ more}

  def prepend_events(evs, {:awaiting_input, pid, pr, st, more}),
    do: {:awaiting_input, pid, pr, st, evs ++ more}

  def prepend_events(_evs, other), do: other

  # --- Static and callback X bounds ---

  defp resolve_x_probes(
         %{pending_prompt: %Prompt{allow_mana_abilities?: true}} = state,
         pid,
         cat,
         snapshot,
         filter_opts
       ) do
    {:ok, Prober.probe_missing(cat, state, pid, [{:snapshot, snapshot} | filter_opts])}
  end

  defp resolve_x_probes(state, pid, nil, snapshot, filter_opts) do
    empty = Prober.probe_sources(state, pid, filter_opts)
    resolve_x_probes(state, pid, empty, snapshot, filter_opts)
  end

  defp resolve_x_probes(state, pid, cat, snapshot, filter_opts) do
    if Prober.complete_for_state?(cat, state, pid, [{:snapshot, snapshot} | filter_opts]),
      do: {:ok, cat},
      else: {:error, {:unsure, :set_aside_sources}}
  end

  # CR 106.6, 202.3e. A restricted unit can become usable or unusable
  # as X changes. Its predicate sees the printed cost, before reductions.
  defp variable_spending?(%{kind: :spell, chars: %{mana_cost: cost}}, pool, probes) do
    ManaCost.has_x?(cost) and
      (restricted?(pool) or
         Enum.any?(probes.outcomes_by_oid, fn {_, outs} ->
           Enum.any?(outs, &restricted?(&1.mana_added))
         end))
  end

  defp variable_spending?(_, _, _), do: false

  defp restricted?(pool),
    do: Enum.any?(ManaPool.restriction_counts(pool), fn {{_, r}, _} -> r != nil end)

  defp at_x(%{variable_spending?: false} = ctx, _), do: ctx

  defp at_x(ctx, x) do
    mv = ManaCost.mana_value(ctx.spend_context.chars.mana_cost, x_value: x)
    put_in(ctx.spend_context.chars.mana_value, mv)
  end

  defp search_max_x(cost, ctx) do
    cost_fn = &ManaCost.substitute_x(cost, &1)
    mult = Map.get(cost, :X, 0)
    upper = static_upper(cost_fn, mult, ctx)

    if ctx.variable_spending? do
      search_down(cost_fn, ctx, upper, true)
    else
      case x_feasible?(cost_fn.(0), ctx) do
        {false, next} ->
          x_infeasible_result(next)

        {true, _} when mult == 0 ->
          {:ok, upper, %{exact?: true}}

        {true, next} ->
          {x, final} = binary_search_x(cost_fn, 0, upper + 1, next)
          {:ok, x, %{exact?: not final.set_aside? or x == ctx.opt_max}}
      end
    end
  end

  defp static_upper(_, 0, ctx), do: ctx.opt_max || 0

  defp static_upper(cost_fn, mult, ctx) do
    # CR 107.4e: each two-brid symbol needs at least one unit.
    base = cost_fn.(0) |> Map.values() |> Enum.sum()
    available = d1_max_available_mana(ctx.pool, ctx.d1_sources)
    min(ctx.opt_max || available, div(max(available - base, 0), mult))
  end

  # Arbitrary costs may have holes. A finite upper bound lets us prove
  # maximality by descending enumeration, even if zero is unaffordable.
  defp search_callback(fun, ctx) do
    upper = ctx.opt_max || d1_max_available_mana(ctx.pool, ctx.d1_sources) + @max_x_cap

    search_down(fun, ctx, upper, is_integer(ctx.opt_max))
  end

  defp search_down(fun, ctx, upper, bounded?) do
    Enum.reduce_while(upper..0//-1, ctx, fn x, acc ->
      case ManaCost.normalize(fun.(x)) do
        {:ok, cost} -> callback_answer(cost, x, at_x(acc, x), bounded?)
        error -> {:halt, error}
      end
    end)
    |> case do
      %{} = final when bounded? -> x_infeasible_result(final)
      %{} -> {:error, {:unsure, :set_aside_sources}}
      result -> result
    end
  end

  defp callback_answer(cost, x, ctx, bounded?) do
    case x_feasible?(cost, ctx) do
      {true, next} ->
        {:halt, {:ok, x, %{exact?: bounded? and (not next.set_aside? or x == ctx.opt_max)}}}

      {false, next} ->
        {:cont, next}
    end
  end

  defp x_infeasible_result(%{set_aside?: true}), do: {:error, {:unsure, :set_aside_sources}}
  defp x_infeasible_result(_x_ctx), do: {:error, :cannot_pay}

  defp binary_search_x(_cost_fn, lo, hi, x_ctx) when hi - lo <= 1, do: {lo, x_ctx}

  defp binary_search_x(cost_fn, lo, hi, x_ctx) do
    mid = div(lo + hi, 2)

    case x_feasible?(cost_fn.(mid), x_ctx) do
      {true, ctx1} -> binary_search_x(cost_fn, mid, hi, ctx1)
      {false, ctx1} -> binary_search_x(cost_fn, lo, mid, ctx1)
    end
  end

  defp x_feasible?(cost, x_ctx) do
    {status, combos} =
      D1Solver.expand_bundle_choices(
        x_ctx.d1_sources,
        cost,
        x_ctx.spend_context,
        x_ctx.any_type?,
        x_ctx.pool
      )

    next_ctx = %{x_ctx | set_aside?: x_ctx.set_aside? or status == :partial}

    ok? =
      D1Solver.feasible_any?(
        next_ctx.pool,
        combos,
        cost,
        next_ctx.spend_context,
        next_ctx.any_type?
      )

    {ok?, next_ctx}
  end

  defp d1_max_available_mana(pool, d1_sources) do
    Enum.reduce(d1_sources, ManaPool.total(pool), fn
      %{kind: :single}, acc ->
        acc + 1

      %{kind: :bundle, outcome: %{total_yield: y}}, acc ->
        acc + y

      %{kind: :bundle_choice, outcomes: outcomes}, acc ->
        acc + (outcomes |> Enum.map(& &1.total_yield) |> Enum.max(fn -> 0 end))

      %{kind: :filter}, acc ->
        acc
    end)
  end

  # --- Core Flow Solver & Engine Verification ---

  defp resolve_probes(state, player_id, spec, opts) do
    probe_opts = Keyword.put(opts, :snapshot, spec.snapshot)
    Prober.probe_missing(opts[:probes], state, player_id, probe_opts)
  end

  defp try_d1_and_verify(state, pid, pool, combos, spec, :witness) do
    Enum.reduce_while(combos, :infeasible, fn combo, acc ->
      verify_witness_combo(state, pid, pool, combo, spec, acc)
    end)
  end

  defp try_d1_and_verify(state, pid, pool, combos, spec, :optimal) do
    spec = with_tag_costs(state, pool, spec)

    case D1Solver.solve_combinations(
           pool,
           combos,
           spec.cost,
           spec.spend_context,
           spec.any_type?
         ) do
      {:ok, plan} ->
        case verify_plan_through_engine(state, pid, plan, spec) do
          {:ok, _, _} = ok ->
            ok

          {:engine_error, _} = err ->
            err

          :verify_failed ->
            try_remaining_optimal_plans(state, pid, pool, combos, spec, plan)
        end

      :infeasible ->
        :infeasible
    end
  end

  defp with_tag_costs(_state, %{units: []}, spec), do: spec

  defp with_tag_costs(state, pool, spec) do
    context = spec.spend_context
    counts = ManaPool.bonus_counts(pool, context, matching_tags(state, context))
    put_in(spec.spend_context[:bonus_counts], counts)
  end

  defp matching_tags(state, context) do
    spell_id = if context[:kind] == :spell, do: state.pending_prompt.options[:spell_id]
    Collection.matching_mana_tags(state, spell_id)
  end

  defp verify_witness_combo(state, pid, pool, combo, spec, acc) do
    case D1Solver.solve_witness(pool, combo, spec.cost, spec.spend_context, spec.any_type?) do
      {:ok, plan} ->
        case verify_plan_through_engine(state, pid, plan, spec) do
          {:ok, _, _} = ok -> {:halt, ok}
          {:engine_error, _} = err -> {:halt, err}
          :verify_failed -> {:cont, :verify_failed}
        end

      :infeasible ->
        {:cont, acc}
    end
  end

  defp try_remaining_optimal_plans(_, _, _, _, %{partial?: true}, _), do: :verify_failed

  defp try_remaining_optimal_plans(state, pid, pool, combos, spec, failed_plan) do
    pool
    |> D1Solver.solve_combinations_ranked(
      combos,
      spec.cost,
      spec.spend_context,
      spec.any_type?
    )
    |> Enum.reject(&(&1 == failed_plan))
    |> Enum.reduce_while(:verify_failed, fn alt_plan, _acc ->
      case verify_plan_through_engine(state, pid, alt_plan, spec) do
        {:ok, _, _} = ok -> {:halt, ok}
        {:engine_error, _} = err -> {:halt, err}
        :verify_failed -> {:cont, :verify_failed}
      end
    end)
  end

  # --- Source Filtering & Flow / Set-Aside Partitioning ---

  defp has_battlefield_altering_source?(state, probes, spec, policy) do
    aborted? = Prober.unresolved?(state, probes, spec, policy)

    aborted? or
      Enum.any?(probes.outcomes_by_oid, fn {oid, outcomes} ->
        Map.has_key?(state.objects, oid) and
          state
          |> filter_admitted_outcomes(oid, outcomes, spec, policy)
          |> Enum.any?(&Map.get(&1, :alters_battlefield?, false))
      end)
  end

  defp partition_sources(state, probes, spec, policy) do
    # A source can remove the very effect that hides other abilities.
    # Such abilities are missing even from the unavailable probe entries.
    aborted_set_aside? =
      Prober.unresolved?(state, probes, spec, policy) or
        (policy == :all_sources and has_battlefield_altering_source?(state, probes, spec, policy) and
           not Independence.stable_inventory?(
             state,
             probes.player_id,
             spec.snapshot,
             probes.entries
           ))

    probes.outcomes_by_oid
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce({[], aborted_set_aside?}, fn {oid, outcomes}, acc ->
      if Map.has_key?(state.objects, oid) do
        admitted = filter_admitted_outcomes(state, oid, outcomes, spec, policy)
        classify_permanent(oid, admitted, spec, acc)
      else
        acc
      end
    end)
    |> then(fn {d1, set_aside?} -> {Enum.reverse(d1), set_aside?} end)
  end

  defp filter_admitted_outcomes(state, oid, outcomes, spec, policy) do
    Enum.flat_map(outcomes, fn o ->
      with true <- policy_admits?(o, policy),
           false <- MapSet.member?(spec.locked_abilities, {oid, o.ab_id}),
           false <- o.taps_self? and MapSet.member?(spec.self_tap_excluded, oid),
           false <- o.leaves_self? and MapSet.member?(spec.self_leave_excluded, oid),
           true <- live_object_costs_available?(state, o.object_costs) do
        [o]
      else
        _ -> []
      end
    end)
  end

  defp policy_admits?(o, :lands_only), do: o.lands_only_eligible?
  defp policy_admits?(o, :auto), do: o.auto_eligible?
  defp policy_admits?(_o, :all_sources), do: true

  defp live_object_costs_available?(_state, []), do: true

  defp live_object_costs_available?(state, obj_costs) do
    obj_costs
    |> Enum.group_by(&object_cost_resource_group(Map.get(&1, :kind, :sacrifice)))
    |> Enum.all?(fn
      {:hand, specs} ->
        specs
        |> Enum.map(fn %{kind: kind, count: count, candidates: ids} ->
          {kind, count, Enum.filter(ids, &live_object_cost_candidate?(state, kind, &1))}
        end)
        |> Preme.Stack.HandPlan.feasible?()

      {:add_counters_other, specs} ->
        Enum.all?(specs, fn %{count: count, candidates: cands} ->
          Enum.count(cands, &live_object_cost_candidate?(state, :add_counters_other, &1)) >= count
        end)

      {_group, specs} ->
        demands =
          Enum.map(specs, fn %{count: count, candidates: cands} = spec ->
            kind = Map.get(spec, :kind, :sacrifice)
            {count, Enum.filter(cands, &live_object_cost_candidate?(state, kind, &1))}
          end)

        CostSolver.disjoint_assignable?(demands)
    end)
  end

  defp object_cost_resource_group(kind) when kind in [:sacrifice, :return, :exile_permanent],
    do: :battlefield_leave

  defp object_cost_resource_group(kind) when kind in [:discard, :reveal_from_hand], do: :hand
  defp object_cost_resource_group(:exile_from_graveyard), do: :graveyard
  defp object_cost_resource_group(:add_counters_other), do: :add_counters_other
  defp object_cost_resource_group(other), do: other

  defp live_object_cost_candidate?(state, :tap, oid) do
    match?(%GameObject{zone: :battlefield, tapped?: false}, Map.get(state.objects, oid))
  end

  defp live_object_cost_candidate?(state, kind, oid)
       when kind in [:sacrifice, :return, :exile_permanent, :add_counters_other] do
    match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid))
  end

  defp live_object_cost_candidate?(state, kind, oid) when kind in [:discard, :reveal_from_hand] do
    case Map.get(state.objects, oid) do
      %GameObject{zone: z} -> Zones.zone_kind(z) == :hand
      _ -> false
    end
  end

  defp live_object_cost_candidate?(state, :exile_from_graveyard, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: z} -> Zones.zone_kind(z) == :graveyard
      _ -> false
    end
  end

  defp live_object_cost_candidate?(state, _other, oid) do
    Map.has_key?(state.objects, oid)
  end

  defp classify_permanent(_oid, [], _spec, acc), do: acc

  defp classify_permanent(oid, admitted, spec, {d1_acc, set_aside?}) do
    if all_d1_self_contained?(oid, admitted, spec) do
      case build_d1_source(oid, admitted) do
        {:ok, d1_src} -> {[d1_src | d1_acc], set_aside?}
        :set_aside -> keep_direct_subset(oid, admitted, d1_acc)
      end
    else
      keep_direct_subset(
        oid,
        Enum.filter(admitted, fn o ->
          (o.d1_self_only? or (spec[:allow_life_taps?] == true and o[:life_tap?] == true)) and
            not outcome_conflicts_post_cost?(oid, o, spec.post_conflicts, spec.self_counter_reqs)
        end),
        d1_acc
      )
    end
  end

  defp keep_direct_subset(oid, admitted, acc) do
    case Enum.filter(admitted, &is_nil(&1.mana_cost)) do
      [] ->
        {acc, true}

      direct ->
        case build_d1_source(oid, direct) do
          {:ok, src} -> {[src | acc], true}
          _ -> {acc, true}
        end
    end
  end

  defp all_d1_self_contained?(oid, outcomes, spec) do
    conflicts = spec.post_conflicts
    damage_taps? = spec[:complete_damage_taps?] == true

    Enum.all?(outcomes, fn o ->
      (o.d1_self_only? or (damage_taps? and o[:damage_tap?] == true)) and
        not outcome_conflicts_post_cost?(oid, o, conflicts, spec.self_counter_reqs)
    end)
  end

  defp complete_damage_taps_allowed?(state, player_id, spec, :all_sources, probes) do
    spec[:allow_life_taps?] == true and
      spec.life_cost == 0 and
      not has_life_cost?(spec.remaining_costs) and
      not has_battlefield_altering_source?(state, probes, spec, :all_sources) and
      Independence.stable_inventory?(
        state,
        player_id,
        spec.snapshot,
        probes.entries,
        altering?: false
      )
  end

  defp complete_damage_taps_allowed?(_state, _player_id, _spec, _policy, _probes), do: false

  defp has_life_cost?(costs) when is_list(costs),
    do: Enum.any?(costs, &match?({:pay_life, _}, &1))

  defp has_life_cost?(_), do: false

  defp outcome_conflicts_post_cost?(oid, o, conflicts, self_counter_reqs) do
    tap_conflict? =
      (o.taps_self? or o.leaves_self?) and MapSet.member?(conflicts.tap_or_leave, oid)

    leave_conflict? = o.leaves_self? and MapSet.member?(conflicts.leave, oid)
    counter_conflict? = outcome_conflicts_counters?(oid, o, conflicts, self_counter_reqs)
    tap_conflict? or leave_conflict? or counter_conflict?
  end

  defp outcome_conflicts_counters?(oid, o, conflicts, self_counter_reqs) do
    removes_self? = o.removes_self_counters?

    ((o.leaves_self? or removes_self?) and MapSet.member?(conflicts.counter_or_leave, oid)) or
      (removes_self? and Map.has_key?(self_counter_reqs, oid))
  end

  defp build_d1_source(oid, [first | _] = outcomes) do
    ab_count = outcomes |> Enum.map(& &1.ab_id) |> Enum.uniq() |> length()

    cond do
      single_direct_d1?(outcomes, ab_count) ->
        {:ok,
         %{
           kind: :single,
           oid: oid,
           land?: first.land?,
           creature?: first.creature?,
           outcomes: outcomes
         }}

      bundle_direct_d1?(outcomes) ->
        {:ok,
         %{
           kind: :bundle,
           oid: oid,
           land?: first.land?,
           creature?: first.creature?,
           outcome: first
         }}

      bundle_choice_d1?(outcomes, ab_count) ->
        {:ok,
         %{
           kind: :bundle_choice,
           oid: oid,
           land?: first.land?,
           creature?: first.creature?,
           outcomes: outcomes
         }}

      filter_d1?(outcomes, ab_count) ->
        {:ok,
         %{
           kind: :filter,
           oid: oid,
           land?: first.land?,
           creature?: first.creature?,
           filter_spend_context: first.filter_spend_context,
           outcomes: outcomes
         }}

      true ->
        :set_aside
    end
  end

  defp single_direct_d1?(outcomes, ab_count) do
    Enum.all?(outcomes, &(is_nil(&1.mana_cost) and &1.total_yield == 1)) and
      mutually_exclusive_outcomes?(outcomes, ab_count)
  end

  defp bundle_direct_d1?([%{mana_cost: nil, total_yield: y}]) when y >= 2, do: true
  defp bundle_direct_d1?(_), do: false

  defp bundle_choice_d1?(outcomes, ab_count) do
    Enum.all?(outcomes, &is_nil(&1.mana_cost)) and
      Enum.any?(outcomes, &(&1.total_yield >= 2)) and
      mutually_exclusive_outcomes?(outcomes, ab_count)
  end

  defp mutually_exclusive_outcomes?(outcomes, ab_count) do
    ab_count == 1 or Enum.all?(outcomes, & &1.taps_self?) or
      Enum.all?(outcomes, & &1.leaves_self?)
  end

  defp filter_d1?(outcomes, 1) do
    Enum.all?(outcomes, fn o ->
      not is_nil(o.mana_cost) and ManaCost.mana_value(o.mana_cost) == 1 and o.total_yield == 1
    end)
  end

  defp filter_d1?(_outcomes, _ab_count), do: false

  # --- Engine Verification & Execution ---

  # Internal replay helper used by `Preme.PaymentPlanner.Search.prune/4` to test
  # whether dropping an activation still pays after re-solving the remaining pool.
  @doc false
  def verify_shorter_plan(state, pid, plan, opts) do
    steps = Enum.zip(plan.activations, plan.step_details)
    policy = Keyword.get(opts, :sources, :auto)
    # A deleted activation may have paid generic mana that can instead
    # come from a necessary enabler. Re-solve using only the remaining pool.
    with {:ok, ready, events} <- do_execute_steps(state, pid, steps, [], policy),
         {:ok, spec} <- PaymentSpec.from_state(ready, pid, opts),
         {:ok, payment, result} <- verify_remaining_pool(ready, pid, plan, spec, opts) do
      shorter = %{payment | activations: plan.activations, step_details: plan.step_details}
      {:ok, shorter, prepend_events(events, result)}
    end
  end

  defp verify_remaining_pool(state, pid, plan, spec, opts) do
    picks =
      for kind <- [:convoke, :improvise, :delve], id <- Map.get(plan, kind, []), do: {kind, id}

    if picks == [] do
      pool = state.players[pid].mana_pool
      mode = if ManaPool.has_bonus?(pool), do: :optimal, else: :witness
      try_d1_and_verify(state, pid, pool, [[]], spec, mode)
    else
      with [%{} = payment] <-
             Enum.take(Helpers.candidates(state, pid, spec, picks, opts[:prefer_pool] || %{}), 1) do
        verify_plan_through_engine(state, pid, payment, spec)
      end
    end
  end

  # Internal verification entry point shared with `Preme.PaymentPlanner.Search.attempt/3`
  # to replay a candidate plan and submit its explicit payment answer through `Engine`.
  @doc false
  def verify_plan_through_engine(state, pid, plan, spec) do
    steps = Enum.zip(plan.activations, plan.step_details)

    case do_execute_steps(state, pid, steps, [], Map.get(spec, :policy, :all_sources)) do
      {:ok, paid_state, act_events} ->
        # CR 106.6: activations may have created tags since the flow was built.
        plan = Map.merge(plan, Map.get(spec, :helper_payment, %{}))
        plan = select_tags(paid_state, pid, plan, spec)
        answer = build_payment_answer(spec.pay_kind, plan)
        target = StackContext.action_id(paid_state.pending_prompt)

        paid_state
        |> Engine.handle_action(pid, {:respond, answer})
        |> classify_verify_result(plan, act_events, target)

      {:error, _} ->
        :verify_failed
    end
  end

  defp classify_verify_result({:error, reason}, _plan, _act_events, _target) do
    if mana_payment_error?(reason), do: :verify_failed, else: {:engine_error, reason}
  end

  defp classify_verify_result(res, plan, act_events, target) do
    events =
      case res do
        {:ok, _, events} -> events
        {:awaiting_input, _, _, _, events} -> events
      end

    if Events.cancelled?(events, target),
      do: {:engine_error, :action_cancelled},
      else: {:ok, plan, prepend_events(act_events, res)}
  end

  defp mana_payment_error?(reason)
       when reason in [
              :insufficient_mana,
              :invalid_mana_allocation,
              :mana_allocation_wrong_total,
              :mana_allocation_does_not_satisfy_cost,
              :invalid_mana_tags,
              :invalid_mana_payment_response,
              :unsubstituted_x_in_cost
            ],
       do: true

  defp mana_payment_error?({:invalid_mana_cost, _}), do: true
  defp mana_payment_error?(_), do: false

  defp select_tags(state, pid, plan, spec) do
    pool = state.players[pid].mana_pool

    if ManaPool.tags(pool) == [] do
      plan
    else
      context = spec.spend_context
      Map.put(plan, :tags, ManaPool.automatic_tags(pool, context, matching_tags(state, context)))
    end
  end

  defp build_payment_answer({:pay_optional_x, x_val}, plan) do
    {:pay_x, x_val, build_payment_answer(:pay_optional, plan)}
  end

  defp build_payment_answer(_kind, plan) do
    plan
    |> Map.take([:convoke, :improvise, :delve, :tags])
    |> Map.put(:pay, plan_pay_allocation(plan))
  end

  defp plan_pay_allocation(%{unit_allocation: ua}) when is_map(ua) and map_size(ua) > 0, do: ua
  defp plan_pay_allocation(%{allocation: alloc}), do: alloc

  defp do_execute_steps(%GameState{} = state, _pid, [], acc_events, _policy) do
    {:ok, state, acc_events}
  end

  defp do_execute_steps(
         %GameState{pending_prompt: %Prompt{id: outer_id}} = state,
         pid,
         [{{oid, ab_id, chosen_mana}, detail} | rest],
         acc_events,
         policy
       ) do
    act_ctx = %{
      outer_id: outer_id,
      chosen_mana: chosen_mana,
      detail: detail
    }

    case state
         |> Stack.activate_mana_ability(pid, oid, ab_id)
         |> continue_planned_activation(pid, act_ctx, []) do
      {:ok, next_state, new_events} ->
        if Prober.safe_transition?(policy, state, next_state, pid, {oid, ab_id}, new_events) do
          do_execute_steps(next_state, pid, rest, acc_events ++ new_events, policy)
        else
          {:error, :unsafe_activation}
        end

      {:error, _} = err ->
        err
    end
  end

  defp do_execute_steps(_state, _pid, _steps, _acc, _policy) do
    {:error, :no_pending_payment}
  end

  defp continue_planned_activation(
         {:awaiting_input, pid, %Prompt{id: outer_id}, next_state, events},
         pid,
         %{outer_id: outer_id},
         acc_events
       ) do
    {:ok, next_state, acc_events ++ events}
  end

  defp continue_planned_activation(
         {:awaiting_input, pid, _, state, events},
         pid,
         %{detail: %{answers: [answer | rest]} = detail} = act_ctx,
         acc
       ) do
    next = %{act_ctx | detail: %{detail | answers: rest}}

    state
    |> Engine.handle_action(pid, Choices.action(answer))
    |> continue_planned_activation(pid, next, acc ++ events)
  end

  defp continue_planned_activation(
         {:awaiting_input, pid,
          %Prompt{kind: :choose_mana, options: %{allowed: allowed} = opts} = pr, mid_state,
          mid_events},
         pid,
         act_ctx,
         acc_events
       ) do
    default_choice =
      if Map.get(opts, :any_combination?, false) do
        List.duplicate(List.first(allowed), Map.get(opts, :count, Map.get(opts, :amount, 1)))
      else
        List.first(allowed)
      end

    choice = act_ctx.chosen_mana || default_choice

    mid_state
    |> Engine.handle_action(pid, {:respond, pr.id, choice})
    |> continue_planned_activation(pid, act_ctx, acc_events ++ mid_events)
  end

  defp continue_planned_activation(
         {:awaiting_input, pid,
          %Prompt{kind: :choose_hybrid, options: %{alternatives: alts}} = pr, mid_state,
          mid_events},
         pid,
         act_ctx,
         acc_events
       ) do
    choice = Map.get(act_ctx.detail, :hybrid_choice) || List.first(alts)

    mid_state
    |> Engine.handle_action(pid, {:respond, pr.id, choice})
    |> continue_planned_activation(pid, act_ctx, acc_events ++ mid_events)
  end

  defp continue_planned_activation(
         {:awaiting_input, pid, %Prompt{kind: :pay_mana} = inner_pr, mid_state, mid_events},
         pid,
         act_ctx,
         acc_events
       ) do
    case resolve_inner_mana_payment(act_ctx) do
      {:ok, pay_answer} ->
        mid_state
        |> Engine.handle_action(pid, {:respond, inner_pr.id, pay_answer})
        |> continue_planned_activation(pid, act_ctx, acc_events ++ mid_events)

      :cannot_pay ->
        {:error, :insufficient_mana}
    end
  end

  defp continue_planned_activation({:error, _} = err, _pid, _act_ctx, _acc), do: err

  defp continue_planned_activation(other, _pid, _act_ctx, _acc) do
    {:error, {:unexpected_mana_activation_result, other}}
  end

  defp resolve_inner_mana_payment(%{detail: %{inner_pay: %{} = inner_pay} = d}) do
    case Map.fetch(d, :inner_tags) do
      {:ok, tags} -> {:ok, %{pay: inner_pay, tags: tags}}
      :error -> {:ok, %{pay: inner_pay, tags: []}}
    end
  end

  defp resolve_inner_mana_payment(_act_ctx), do: :cannot_pay
end
