defmodule Preme.Playtest.Attempt do
  @moduledoc """
  Single-operation playtest executor shared by live drivers
  (`Preme.Playtest.Session`, `Preme.Playtest.Auto`, `Preme.Playtest.Runner`)
  and deterministic replay (`Preme.Playtest.Reproducer`).

  Routing both live play and replay through `run/4` and `new_game/4` keeps
  initial game state, auto-payment planning, engine dispatch, result
  normalization, and crash capture identical across both paths. Rejected
  attempts and rescued crashes do not advance the completed-step count.
  """
  alias Preme.{CardStore, Engine, Events, GameState, PaymentPlanner, Player}
  alias Preme.Prompt.PaymentSpec

  @typedoc """
  Structured log entry emitted by `Preme.Playtest.Session.run/5` and persisted
  in version 4 reproducer bundles.

    * `:attempt_index` — 1-based monotonic attempt number within the session.
    * `:step_before` / `:step_after` — completed-step counter before and after
      the attempt (`step_after == step_before + 1` on `:ok` or `:cancelled`;
      unchanged on `:started`, `:error`, or `:crash`).
    * `:source` — origin tag such as `:policy`, `:auto_pass`, `:smart_pass`,
      `:auto_prompt`, `:auto_pay`, `:auto_cancel`, or `:fallback`.
    * `:player_id` — acting player ID.
    * `:decision_ref` — optional correlation reference linking follow-up
      automatic attempts to a policy decision.
    * `:recovery_of` — prior `attempt_index` when retrying immediately after an
      `{:error, _}` attempt, or `nil`.
    * `:prompt_id` / `:prompt_kind` — observed pending prompt identity before
      execution, or `nil` during priority actions.
    * `:expected_prompt_id` / `:expected_prompt_kind` — optional expected prompt
      identity or kind supplied by the caller as a guard; recorded separately
      from observed `:prompt_id` / `:prompt_kind` only when supplied so replay
      reproduces guarded rejections while keeping historical bundles readable.
    * `:confirmed_legal?` — whether `confirmed?/3` verified the action as
      definitely legal, or `nil` when not applicable.
    * `:manland_exclude_oid` — optional object ID excluded from automatic
      payment sources so replay reproduces the same source filter.
    * `:action` — engine action or auto-payment pseudo-action executed.
    * `:outcome` — `:started` (pre-execution sink record), `:ok`,
      `{:error, reason}`, `{:crash, exception_module, message}`, or
      `{:cancelled, %{root_attempt: ..., rolled_back_attempts: [...]}}`.
  """
  @type t :: %{
          optional(:expected_prompt_id) => term(),
          optional(:expected_prompt_kind) => term(),
          attempt_index: pos_integer(),
          step_before: non_neg_integer(),
          step_after: non_neg_integer(),
          source: atom(),
          player_id: Preme.Player.id(),
          decision_ref: term(),
          recovery_of: pos_integer() | nil,
          prompt_id: pos_integer() | nil,
          prompt_kind: atom() | nil,
          confirmed_legal?: boolean() | nil,
          manland_exclude_oid: integer() | nil,
          action: term(),
          outcome:
            :started
            | :ok
            | {:error, term()}
            | {:crash, String.t(), String.t()}
            | {:cancelled, map()}
        }

  @doc """
  Initializes a new game through `Preme.Engine.new_game/1` with uppercase
  player names derived from `turn_order` and predefined tokens from `store`.

  Shared by `Preme.Playtest.Runner` and `Preme.Playtest.Reproducer` so live
  games and replays start from the exact same initial state.
  """
  @spec new_game(CardStore.t(), map(), [Player.id()], GameState.seed()) :: Engine.result()
  def new_game(store, decks, turn_order, seed) do
    Engine.new_game(%{
      turn_order: turn_order,
      decks: decks,
      seed: seed,
      player_names: Map.new(turn_order, &{&1, &1 |> to_string() |> String.upcase()}),
      predefined_tokens: Preme.CardStore.predefined_tokens(store)
    })
  end

  @doc """
  Returns `true` when `action` is in `legal` and absent from
  `stats.unsure_actions` (from `Preme.Engine.legal_actions_with_stats/2`).
  """
  @spec confirmed?(term(), [term()], %{unsure_actions: [term()]}) :: boolean()
  def confirmed?(action, legal, stats), do: action in legal and action not in stats.unsure_actions

  @doc """
  Executes one engine action or auto-payment pseudo-action for `pid` on `state`.

  Auto-payment pseudo-actions delegate to `Preme.PaymentPlanner.auto_pay/3`:

    * `:auto_pay_mana` — uses `sources: :auto` on `:pay_mana` or fixed
      `:pay_optional_cost` prompts.
    * `:auto_pay_all_sources` — uses `sources: :all_sources` on `:pay_mana` or
      fixed `:pay_optional_cost` prompts.
    * `:auto_pay_optional` — uses `sources: :all_sources` specifically on
      `:pay_optional_cost` prompts (never paying `:pay_mana`).
    * `{:auto_pay_optional_x, x, policy}` — explicit opt-in replayable payment
      for a pending `has_x?: true` `:pay_optional_cost` prompt, validating
      non-negative integer `x` and `policy` (`:auto`, `:lands_only`, or
      `:all_sources`) through `Preme.Prompt.PaymentSpec` and `Preme.PaymentPlanner`
      while preserving reproducible `:manland_exclude_oid` exclusions (rejecting
      non-replayable `:source_filter` functions). Keeps `x = 0` distinct from
      declining, fails closed on `{:error, {:unsure, reason}}`, and never widens
      source permissions, substitutes another `x`, or declines on error.

  ## Prompt identity and kind guards

  When `opts` supplies a non-nil `:prompt_id` and/or `:prompt_kind`, `run/4`
  verifies the active prompt identity, owning seat, and prompt kind before any
  payment planning, mana activation, rollback, or engine transition runs:

    * `:prompt_id` — positive integer expected to match `state.pending_prompt.id`
      (`:prompt_id_mismatch` or `:invalid_prompt_id` on mismatch/malformed ID).
    * `:prompt_kind` — atom expected to match `state.pending_prompt.kind`
      (`:prompt_kind_mismatch` or `:invalid_prompt_kind` on mismatch/malformed kind).

  Omitting `:prompt_id` / `:prompt_kind` (or passing `nil`) preserves existing
  callers and historical recording replay.

  All other actions delegate to `Preme.Engine.handle_action/4`. Both
  `{:ok, next, events}` and `{:awaiting_input, _, _, next, events}` are
  normalized to `{:ok, next, events}`; raised exceptions are caught and
  returned as `{:crash, exception, stacktrace}`.
  """
  @spec run(GameState.t(), Player.id(), term(), keyword()) ::
          {:ok, GameState.t(), [Events.event()]}
          | {:error, term()}
          | {:crash, Exception.t(), Exception.stacktrace()}
  def run(state, pid, action, opts) do
    result =
      with :ok <- validate_prompt_guard(state, pid, action, opts) do
        dispatch(state, pid, action, opts)
      end

    case result do
      {:awaiting_input, _, _, next, events} -> {:ok, next, events}
      other -> other
    end
  rescue
    ex -> {:crash, ex, __STACKTRACE__}
  end

  defp dispatch(state, pid, :auto_pay_mana, opts), do: pay(state, pid, :auto, opts)

  defp dispatch(state, pid, :auto_pay_all_sources, opts),
    do: pay(state, pid, :all_sources, opts)

  defp dispatch(state, pid, :auto_pay_optional, opts),
    do: pay(state, pid, :all_sources, opts, prompt_kind: :pay_optional_cost)

  defp dispatch(state, pid, {:auto_pay_optional_x, x, policy}, opts),
    do: pay_optional_x(state, pid, x, policy, opts)

  defp dispatch(_state, _pid, bad, _opts)
       when is_tuple(bad) and tuple_size(bad) >= 1 and elem(bad, 0) == :auto_pay_optional_x,
       do: {:error, :invalid_optional_x_action}

  defp dispatch(state, pid, action, opts), do: Engine.handle_action(state, pid, action, opts)

  defp validate_prompt_guard(state, pid, action, opts) when is_list(opts) do
    prompt_id = Keyword.get(opts, :prompt_id)
    prompt_kind = Keyword.get(opts, :prompt_kind)

    if is_nil(prompt_id) and is_nil(prompt_kind) do
      :ok
    else
      missing_error =
        if payment_action?(action), do: :no_pending_payment, else: :no_pending_prompt

      case PaymentSpec.validate_prompt_context(state, pid,
             prompt_id: prompt_id,
             prompt_kind: prompt_kind,
             missing_prompt_error: missing_error
           ) do
        {:ok, _prompt} -> :ok
        {:error, _} = err -> err
      end
    end
  end

  defp validate_prompt_guard(_state, _pid, _action, _opts), do: :ok

  defp payment_action?(action)
       when action in [:auto_pay_mana, :auto_pay_all_sources, :auto_pay_optional],
       do: true

  defp payment_action?(action)
       when is_tuple(action) and tuple_size(action) >= 1 and
              elem(action, 0) == :auto_pay_optional_x,
       do: true

  defp payment_action?(_), do: false

  defp pay_optional_x(_state, _pid, x, _policy, _opts) when not (is_integer(x) and x >= 0),
    do: {:error, :invalid_x_value}

  defp pay_optional_x(state, pid, x, policy, opts) do
    pay(state, pid, policy, opts, x_value: x, require_optional_x?: true)
  end

  # Apply only reproducible exclusions (`:manland_exclude_oid`) and forward
  # supplied prompt identity into PaymentPlanner/PaymentSpec.
  defp pay(state, pid, sources, opts, extra_opts \\ []) do
    with {:ok, %{filter_opts: filter_opts}} <- PaymentSpec.exclusion_opts(opts, :execution) do
      planner_opts =
        opts
        |> Keyword.take([:prompt_id])
        |> Keyword.merge(extra_opts)
        |> Keyword.merge(filter_opts)
        |> Keyword.put(:sources, sources)

      PaymentPlanner.auto_pay(state, pid, planner_opts)
    end
  end

  @doc """
  Restores reproducible execution options (`:manland_exclude_oid`,
  `:prompt_id`, and `:prompt_kind`) from a recorded `t:t/0` attempt map onto
  `base_opts` for deterministic replay.
  """
  @spec replay_opts(map(), keyword()) :: keyword()
  def replay_opts(record, base_opts \\ []) when is_map(record) and is_list(base_opts) do
    base_opts
    |> Keyword.put(:manland_exclude_oid, record[:manland_exclude_oid])
    |> maybe_put_opt(:prompt_id, record[:expected_prompt_id])
    |> maybe_put_opt(:prompt_kind, record[:expected_prompt_kind])
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  @doc """
  Converts a `run/4` result tuple into a serializable outcome summary (`:ok`,
  `{:error, reason}`, or `{:crash, exception_module_string, message}`).
  """
  @spec outcome(
          {:ok, GameState.t(), [Events.event()]}
          | {:error, term()}
          | {:crash, Exception.t(), Exception.stacktrace()}
        ) :: :ok | {:error, term()} | {:crash, String.t(), String.t()}
  def outcome({:ok, _, _}), do: :ok
  def outcome({:error, reason}), do: {:error, reason}
  def outcome({:crash, e, _}), do: {:crash, inspect(e.__struct__), Exception.message(e)}

  @doc """
  Classifies an exception on `action` as `:payment_planner_crash` for
  auto-payment pseudo-actions or `:engine_crash` for engine actions.
  """
  @spec crash_kind(term()) :: :payment_planner_crash | :engine_crash
  def crash_kind(action)
      when action in [:auto_pay_mana, :auto_pay_all_sources, :auto_pay_optional],
      do: :payment_planner_crash

  def crash_kind({:auto_pay_optional_x, _, _}), do: :payment_planner_crash
  def crash_kind(_), do: :engine_crash
end
