defmodule Preme.Prompt.PaymentSpec do
  @moduledoc """
  Read-only normalization of pending payment and `:choose_x` prompts for
  `Preme.PaymentPlanner` and `Preme.LegalActions`.

  Spell casts (`Preme.Stack`), activated and mana abilities (`Preme.Stack`), special
  actions (`Preme.SpecialActions`), and optional effect costs (`Preme.Effects.VM`) each
  store different continuation payloads. This module translates all four into a uniform
  constraint spec (`t:t/0`) covering CR 106.6 spending contexts, `mana_of_any_type?`,
  convoke/improvise/delve helpers, CR 605.3c mana-ability locks, source self-exclusions,
  pending life costs, and post-payment conflicts — without resuming or mutating the
  saved continuation.
  """

  alias Preme.Effects.VM
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.PaymentConstraints
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Prompt.ActionFacts
  alias Preme.Stack

  @optional_cost_funs [:handle_pay_optional_cost, :handle_may_pay_cost, :handle_may_pay_branch]

  @typedoc """
  Normalized payment constraints extracted from a pending `:pay_mana` or
  `:pay_optional_cost` prompt:

    * `:cost` — normalized mana cost map remaining to be paid.
    * `:spend_context` — CR 106.6 mana spending context passed to `Preme.ManaPool`.
    * `:any_type?` — whether mana may be spent as though it were mana of any type.
    * `:life_cost` — total life required by pending non-mana costs.
    * `:remaining_costs` — non-mana cost terms still due after mana payment.
    * `:helpers` — map of `:has_convoke?`, `:has_improvise?`, `:has_delve?` flags.
    * `:allow_mana_abilities?` — whether CR 605.3a mana abilities are open on the prompt.
    * `:locked_abilities` — CR 605.3c `MapSet` of `{object_id, ability_id}` locks.
    * `:self_tap_excluded` / `:self_leave_excluded` — source IDs that cannot be tapped or
      removed from the battlefield while generating mana for this payment.
    * `:self_counter_reqs` — counter counts that must remain on the source permanent.
    * `:post_conflicts` — conflict sets (`:tap_or_leave`, `:leave`, `:counter_or_leave`)
      computed by `Preme.PaymentConstraints` for subsequent non-mana costs.
    * `:pay_kind` — `:pay_mana`, `:pay_optional`, or `{:pay_optional_x, x_value}`.
    * `:snapshot` — evaluated layers snapshot used to derive the spec.
  """
  @type t :: %{
          cost: map(),
          spend_context: map(),
          any_type?: boolean(),
          life_cost: non_neg_integer(),
          remaining_costs: list(),
          helpers: map(),
          allow_mana_abilities?: boolean(),
          locked_abilities: MapSet.t(),
          self_tap_excluded: MapSet.t(),
          self_leave_excluded: MapSet.t(),
          self_counter_reqs: map(),
          post_conflicts: map(),
          pay_kind: :pay_mana | :pay_optional | {:pay_optional_x, non_neg_integer()},
          snapshot: map()
        }

  @doc """
  Extracts a normalized payment spec (`t:t/0`) from `state.pending_prompt` for `player_id`.

  ## Options

    * `:snapshot` — precomputed `Preme.Layers.evaluate_snapshot/1` result to reuse.
    * `:prompt_id` — optional positive integer; if provided and different from
      `state.pending_prompt.id`, returns `{:error, :prompt_id_mismatch}` (or
      `{:error, :invalid_prompt_id}` if malformed).
    * `:prompt_kind` — optional atom; if provided and different from
      `state.pending_prompt.kind`, returns `{:error, :prompt_kind_mismatch}`
      (or `{:error, :invalid_prompt_kind}` if malformed).
    * `:x_value` — non-negative integer required when `:pay_optional_cost` has
      `has_x?: true`; omitting it or supplying an invalid value returns
      `{:error, :cannot_pay}` (or `{:error, :invalid_x_value}` when
      `:require_optional_x?` is `true`).
    * `:require_optional_x?` — when `true`, requires `state.pending_prompt` to be a
      `has_x?: true` `:pay_optional_cost` prompt, returning
      `{:error, :not_optional_x_payment}` for `:pay_mana`, fixed optional costs, or
      other prompt kinds.

  ## Errors

    * `{:error, :game_finished}` — game has already finished.
    * `{:error, :no_pending_payment}` — no pending prompt, unsupported prompt kind, or
      unrecognized continuation MFA.
    * `{:error, :wrong_prompt_player}` — the pending prompt belongs to another player.
    * `{:error, {:unknown_player, player_id}}` / `{:error, :player_lost}` — the prompt's
      actor is missing or has already lost.
    * `{:error, :prompt_id_mismatch}` / `{:error, :invalid_prompt_id}` — supplied
      `:prompt_id` failed validation.
    * `{:error, :prompt_kind_mismatch}` / `{:error, :invalid_prompt_kind}` —
      supplied `:prompt_kind` failed validation.
    * `{:error, :not_optional_x_payment}` — `:require_optional_x?` was `true` on a
      non-optional-X prompt.
    * `{:error, :invalid_x_value}` — `:require_optional_x?` was `true` with a missing or
      malformed `:x_value`.
    * `{:error, :cannot_pay}` — an X optional cost prompt lacked a valid `:x_value`.
  """
  @spec from_state(GameState.t(), Player.id(), keyword()) ::
          {:ok, t()}
          | {:error,
             :game_finished
             | :no_pending_payment
             | :wrong_prompt_player
             | {:unknown_player, Player.id()}
             | :player_lost
             | :prompt_id_mismatch
             | :invalid_prompt_id
             | :prompt_kind_mismatch
             | :invalid_prompt_kind
             | :not_optional_x_payment
             | :invalid_x_value
             | :cannot_pay}
  def from_state(%GameState{} = state, player_id, opts) do
    with {:ok, prompt} <- validate_prompt_context(state, player_id, opts) do
      dispatch_prompt_spec(state, player_id, prompt, opts)
    end
  end

  @doc false
  def validate_prompt_context(state, player_id, opts \\ [])

  def validate_prompt_context(%GameState{status: :finished}, _player_id, _opts) do
    {:error, :game_finished}
  end

  def validate_prompt_context(%GameState{pending_prompt: nil}, _player_id, opts) do
    {:error, Keyword.get(opts, :missing_prompt_error, :no_pending_payment)}
  end

  def validate_prompt_context(
        %GameState{pending_prompt: %Prompt{player_id: expected}},
        player_id,
        _opts
      )
      when expected != player_id do
    {:error, :wrong_prompt_player}
  end

  def validate_prompt_context(
        %GameState{pending_prompt: %Prompt{} = prompt} = state,
        player_id,
        opts
      ) do
    with :ok <- validate_prompt_actor(state, player_id),
         :ok <- validate_prompt_id(prompt, opts),
         :ok <- validate_prompt_kind(prompt, opts) do
      {:ok, prompt}
    end
  end

  @doc false
  def optional_cost_info(%Prompt{
        kind: :pay_optional_cost,
        continuation: {VM, fun, meta},
        options: pr_opts
      })
      when fun in @optional_cost_funs do
    has_x? = Map.get(meta, :has_x?, Map.get(pr_opts || %{}, :has_x?, false))
    {:ok, %{has_x?: has_x?, mana_cost: Map.get(meta, :mana_cost) || %{}, meta: meta}}
  end

  def optional_cost_info(_prompt), do: :error

  @doc false
  def optional_x_prompt_info(prompt) do
    case optional_cost_info(prompt) do
      {:ok, %{has_x?: true} = info} -> {:ok, info}
      _ -> {:error, :not_optional_x_payment}
    end
  end

  @doc false
  def exclusion_opts(opts, mode \\ :query) when is_list(opts) and mode in [:execution, :query] do
    excluded_oid = Keyword.get(opts, :manland_exclude_oid)
    custom = Keyword.get(opts, :source_filter)

    cond do
      not is_nil(excluded_oid) and not is_integer(excluded_oid) ->
        {:error, :invalid_exclusion}

      mode == :execution and not is_nil(custom) ->
        {:error, :non_replayable_source_filter}

      not is_nil(custom) and not is_function(custom, 3) ->
        {:error, :invalid_source_filter}

      true ->
        filter_opts = compose_source_filter(excluded_oid, custom)

        {:ok,
         %{
           excluded_oid: excluded_oid,
           filter_applied?: filter_opts != [],
           filter_opts: filter_opts
         }}
    end
  end

  defp compose_source_filter(nil, nil), do: []

  defp compose_source_filter(excluded_oid, nil),
    do: [source_filter: fn obj, _chars, _ab -> obj.object_id != excluded_oid end]

  defp compose_source_filter(nil, custom), do: [source_filter: custom]

  defp compose_source_filter(excluded_oid, custom) do
    [
      source_filter: fn obj, chars, ab ->
        obj.object_id != excluded_oid and custom.(obj, chars, ab)
      end
    ]
  end

  defp validate_prompt_actor(state, player_id) do
    case GameState.fetch_player(state, player_id) do
      {:ok, %{lost?: true}} -> {:error, :player_lost}
      {:ok, _player} -> :ok
      {:error, _} = err -> err
    end
  end

  defp validate_prompt_id(prompt, opts) do
    case Keyword.fetch(opts, :prompt_id) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, id} when is_integer(id) and id > 0 and id == prompt.id -> :ok
      {:ok, id} when is_integer(id) and id > 0 -> {:error, :prompt_id_mismatch}
      {:ok, _} -> {:error, :invalid_prompt_id}
    end
  end

  defp validate_prompt_kind(prompt, opts) do
    case Keyword.fetch(opts, :prompt_kind) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, kind} when is_atom(kind) and kind == prompt.kind -> :ok
      {:ok, kind} when is_atom(kind) -> {:error, :prompt_kind_mismatch}
      {:ok, _} -> {:error, :invalid_prompt_kind}
    end
  end

  defp dispatch_prompt_spec(state, player_id, %Prompt{kind: :pay_mana} = prompt, opts) do
    if Keyword.get(opts, :require_optional_x?, false) do
      {:error, :not_optional_x_payment}
    else
      snapshot = Keyword.get(opts, :snapshot) || Layers.evaluate_snapshot(state)

      extract_pay_mana_spec(state, player_id, prompt, snapshot)
      |> with_permissions(prompt)
    end
  end

  defp dispatch_prompt_spec(state, _player_id, %Prompt{kind: :pay_optional_cost} = prompt, opts) do
    extract_optional_cost_spec(state, prompt, opts) |> with_permissions(prompt)
  end

  defp dispatch_prompt_spec(_state, _player_id, _prompt, opts) do
    if Keyword.get(opts, :require_optional_x?, false) do
      {:error, :not_optional_x_payment}
    else
      {:error, :no_pending_payment}
    end
  end

  defp with_permissions({:ok, spec}, prompt) do
    helpers = helper_permissions(spec.spend_context, prompt.options)

    {:ok,
     Map.merge(spec, %{helpers: helpers, allow_mana_abilities?: prompt.allow_mana_abilities?})}
  end

  defp with_permissions(error, _), do: error

  defp helper_permissions(%{kind: :spell, chars: %{keywords: kws}}, _) do
    %{
      has_convoke?: MapSet.member?(kws, :convoke),
      has_improvise?: MapSet.member?(kws, :improvise),
      has_delve?: MapSet.member?(kws, :delve)
    }
  end

  defp helper_permissions(_, opts),
    do: Map.take(opts || %{}, [:has_convoke?, :has_improvise?, :has_delve?])

  defp spell_permissions(state, pid, id, fallback, plan_any?, snapshot) do
    context = PaymentConstraints.spell_spend_context(state, pid, id, fallback, snapshot)
    any? = PaymentConstraints.live_spell_mana_of_any_type?(state, pid, id, plan_any?, snapshot)
    {context, any?}
  end

  defp extract_pay_mana_spec(
         state,
         player_id,
         %Prompt{continuation: {Stack, :handle_pay_mana, ctx}},
         snapshot
       ) do
    spell_id = Map.get(ctx, :spell_id)

    {spend_ctx, any_type?} =
      spell_permissions(
        state,
        player_id,
        spell_id,
        ctx[:spend_context],
        Map.get(ctx, :plan_mana_of_any_type?, false),
        snapshot
      )

    post_costs = get_in(ctx, [:cast_ctx, :non_mana_costs]) || []

    conflicts =
      PaymentConstraints.conflicts(
        state,
        player_id,
        spell_id,
        post_costs,
        snapshot
      )

    {:ok,
     %{
       cost: Map.get(ctx, :cost) || %{},
       spend_context: spend_ctx,
       any_type?: any_type?,
       life_cost: pending_life_cost(post_costs),
       locked_abilities: Map.get(ctx, :locked_abilities, MapSet.new()),
       self_tap_excluded: MapSet.new(),
       self_leave_excluded: MapSet.new(),
       self_counter_reqs: %{},
       post_conflicts: conflicts,
       remaining_costs: post_costs,
       pay_kind: :pay_mana,
       snapshot: snapshot
     }}
  end

  defp extract_pay_mana_spec(
         state,
         player_id,
         %Prompt{continuation: {Stack, fun, ctx}, options: pr_opts},
         snapshot
       )
       when fun in [:handle_activate_pay_mana, :handle_mana_ability_pay_mana] do
    src_oid = Map.get(ctx, :source_oid)
    spend_ctx = PaymentConstraints.ability_spend_context(state, player_id, src_oid, snapshot)
    ability = Map.get(ctx, :ability, %{})
    ab_cost = Map.get(ability, :cost, [])

    self_constraints =
      PaymentConstraints.source_constraints(src_oid, ability, ab_cost, pr_opts)

    post_costs = Enum.reject(ab_cost, &match?({:mana, _}, &1))

    conflicts =
      PaymentConstraints.conflicts(
        state,
        player_id,
        src_oid,
        post_costs,
        snapshot
      )

    {:ok,
     %{
       cost: Map.get(ctx, :cost) || %{},
       spend_context: spend_ctx,
       any_type?: false,
       life_cost: pending_life_cost(post_costs),
       locked_abilities: Map.get(ctx, :locked_abilities, MapSet.new()),
       self_tap_excluded: self_constraints.tap_excluded,
       self_leave_excluded: self_constraints.leave_excluded,
       self_counter_reqs: self_constraints.counter_reqs,
       post_conflicts: conflicts,
       remaining_costs: post_costs,
       pay_kind: :pay_mana,
       snapshot: snapshot
     }}
  end

  defp extract_pay_mana_spec(
         state,
         player_id,
         %Prompt{continuation: {Preme.SpecialActions, :handle_pay_mana, ctx}},
         snapshot
       ) do
    post_costs = get_in(ctx, [:action_ctx, :non_mana_costs]) || []
    conflicts = PaymentConstraints.special_action_conflicts(state, player_id, ctx, snapshot)

    {:ok,
     %{
       cost: Map.get(ctx, :cost) || %{},
       spend_context: Map.get(ctx, :spend_context, %{kind: :optional_cost, chars: nil}),
       any_type?: false,
       life_cost: pending_life_cost(post_costs),
       locked_abilities: Map.get(ctx, :locked_abilities, MapSet.new()),
       self_tap_excluded: MapSet.new(),
       self_leave_excluded: MapSet.new([ctx.object_id]),
       self_counter_reqs: %{},
       post_conflicts: conflicts,
       remaining_costs: post_costs,
       pay_kind: :pay_mana,
       snapshot: snapshot
     }}
  end

  defp extract_pay_mana_spec(_state, _player_id, _prompt, _snapshot) do
    {:error, :no_pending_payment}
  end

  defp extract_optional_cost_spec(state, prompt, opts) do
    require_x? = Keyword.get(opts, :require_optional_x?, false)

    case optional_cost_info(prompt) do
      {:ok, %{has_x?: has_x?, mana_cost: raw_mana, meta: meta}} ->
        resolved =
          cond do
            has_x? ->
              case Keyword.fetch(opts, :x_value) do
                {:ok, x_val} when is_integer(x_val) and x_val >= 0 ->
                  {:ok, ManaCost.substitute_x(raw_mana, x_val), {:pay_optional_x, x_val}}

                _ ->
                  if require_x?, do: {:error, :invalid_x_value}, else: {:error, :cannot_pay}
              end

            require_x? ->
              {:error, :not_optional_x_payment}

            true ->
              {:ok, raw_mana, :pay_optional}
          end

        case resolved do
          {:error, _} = err ->
            err

          {:ok, resolved_mana, pay_kind} ->
            snapshot = Keyword.get(opts, :snapshot) || Layers.evaluate_snapshot(state)

            {:ok,
             %{
               cost: resolved_mana,
               spend_context: %{kind: :optional_cost, chars: nil},
               any_type?: false,
               life_cost: Map.get(meta, :life_cost, 0),
               # CR 605.3c: the payment may belong to a mana ability that is still resolving.
               locked_abilities: ActionFacts.locked_abilities(prompt),
               self_tap_excluded: MapSet.new(),
               self_leave_excluded: MapSet.new(),
               self_counter_reqs: %{},
               post_conflicts: empty_conflicts(),
               remaining_costs: optional_demands(meta),
               pay_kind: pay_kind,
               snapshot: snapshot
             }}
        end

      :error ->
        if require_x?, do: {:error, :not_optional_x_payment}, else: {:error, :no_pending_payment}
    end
  end

  defp optional_demands(%{opt_costs: costs}) do
    life = if costs.life > 0, do: [{:pay_life, costs.life}], else: []
    energy = if costs.energy > 0, do: [{:pay_energy, costs.energy}], else: []
    discards = Enum.map(costs.discard_random, fn {pred, n} -> {:discard_random, pred, n} end)
    counters = Enum.map(costs.add_counters, fn {kind, n} -> {:add_counters, :self, kind, n} end)
    life ++ energy ++ discards ++ counters
  end

  defp optional_demands(meta), do: Enum.reject(Map.get(meta, :costs, []), &match?({:mana, _}, &1))

  @doc """
  Computes live spending context, helper permissions, CR 605.3c locks, life cost, and
  source exclusions for probing a hypothetical X cost.

  Reuses `from_state/3` (with `x_value: 0`) when a payment prompt is already open,
  otherwise inspects `:choose_x` announcement continuations (`Preme.Stack` and
  `Preme.SpecialActions`). Any matching keys supplied in `opts` override the derived
  defaults, and `snapshot` is attached under `:snapshot`.
  """
  def for_x(state, pid, snapshot, opts) do
    defaults = %{
      spend_context: %{kind: :optional_cost, chars: nil},
      any_type?: false,
      life_cost: 0,
      locked_abilities: ActionFacts.locked_abilities(state.pending_prompt),
      self_tap_excluded: MapSet.new(),
      self_leave_excluded: MapSet.new(),
      self_counter_reqs: %{},
      post_conflicts: empty_conflicts(),
      helpers: %{}
    }

    facts =
      case from_state(state, pid, snapshot: snapshot, x_value: 0) do
        {:ok, spec} -> spec
        _ -> announcement_facts(state, pid, snapshot, state.pending_prompt)
      end

    defaults
    |> Map.merge(facts)
    |> Map.merge(Map.take(Map.new(opts), Map.keys(defaults)))
    |> Map.put(:snapshot, snapshot)
  end

  defp announcement_facts(state, pid, snapshot, %Prompt{
         continuation: {Stack, fun, %{cast_ctx: cast}}
       })
       when fun in [:handle_cast_choose_x, :handle_choose_squad] do
    {context, any?} =
      spell_permissions(
        state,
        pid,
        cast.spell_id,
        nil,
        Map.get(cast, :mana_of_any_type?, false),
        snapshot
      )

    %{
      spend_context: context,
      any_type?: any?,
      helpers: helper_permissions(context, %{}),
      locked_abilities: Map.get(cast, :locked_abilities, MapSet.new())
    }
  end

  defp announcement_facts(state, pid, snapshot, %Prompt{
         continuation: {Stack, :handle_activate_choose_x, %{act_ctx: act}},
         options: opts
       }) do
    ability_x_facts(state, pid, snapshot, act, opts)
  end

  defp announcement_facts(state, pid, snapshot, %Prompt{
         continuation: {Stack, :handle_mana_ability_choose_x, %{mana_ctx: mana}},
         options: opts
       }) do
    ability_x_facts(state, pid, snapshot, mana, opts)
  end

  defp announcement_facts(state, pid, snapshot, %Prompt{
         continuation: {Preme.SpecialActions, :handle_choose_x, ctx}
       })
       when is_map(ctx) do
    post = Map.get(ctx, :non_mana_costs, [])
    oid = Map.get(ctx, :object_id)

    %{
      life_cost: pending_life_cost(post),
      self_leave_excluded: if(is_integer(oid), do: MapSet.new([oid]), else: MapSet.new()),
      post_conflicts:
        PaymentConstraints.special_action_conflicts(
          state,
          pid,
          %{object_id: oid, action_ctx: %{non_mana_costs: post}},
          snapshot
        )
    }
  end

  defp announcement_facts(_, _, _, _), do: %{}

  defp ability_x_facts(state, pid, snapshot, act, opts) do
    id = act.source_oid
    ab = act.ability
    constraints = PaymentConstraints.source_constraints(id, ab, ab.cost, opts)
    post = Enum.reject(ab.cost, &match?({:mana, _}, &1))

    %{
      spend_context: PaymentConstraints.ability_spend_context(state, pid, id, snapshot),
      life_cost: pending_life_cost(post),
      self_tap_excluded: constraints.tap_excluded,
      self_leave_excluded: constraints.leave_excluded,
      self_counter_reqs: constraints.counter_reqs,
      post_conflicts: PaymentConstraints.conflicts(state, pid, id, post, snapshot)
    }
  end

  defp pending_life_cost(costs) when is_list(costs) do
    Enum.reduce(costs, 0, fn
      {:pay_life, n}, acc when is_integer(n) and n > 0 -> acc + n
      _, acc -> acc
    end)
  end

  defp pending_life_cost(_), do: 0

  @doc """
  Returns an empty post-payment conflict map (`:tap_or_leave`, `:leave`, and
  `:counter_or_leave` set to empty `MapSet`s).
  """
  def empty_conflicts do
    %{
      tap_or_leave: MapSet.new(),
      leave: MapSet.new(),
      counter_or_leave: MapSet.new()
    }
  end
end
