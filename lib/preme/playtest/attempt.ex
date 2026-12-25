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
    * `:prompt_id` / `:prompt_kind` — pending prompt identity before execution,
      or `nil` during priority actions.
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

    * `:auto_pay_mana` — uses `sources: :auto`.
    * `:auto_pay_all_sources` and `:auto_pay_optional` — use
      `sources: :all_sources`.
    * `{:auto_pay_optional_x, x, policy}` — explicit opt-in replayable payment
      for a pending `has_x?: true` `:pay_optional_cost` prompt, validating
      non-negative integer `x` and `policy` (`:auto`, `:lands_only`, or
      `:all_sources`) through `Preme.Prompt.PaymentSpec` and `Preme.PaymentPlanner`
      while preserving `:manland_exclude_oid` exclusions. Keeps `x = 0` distinct
      from declining, fails closed on `{:error, {:unsure, reason}}`, and never
      widens source permissions, substitutes another `x`, or declines on error.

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
      case action do
        :auto_pay_mana ->
          pay(state, pid, :auto, opts)

        mode when mode in [:auto_pay_all_sources, :auto_pay_optional] ->
          pay(state, pid, :all_sources, opts)

        {:auto_pay_optional_x, x, policy} ->
          pay_optional_x(state, pid, x, policy, opts)

        bad when is_tuple(bad) and elem(bad, 0) == :auto_pay_optional_x ->
          {:error, :invalid_optional_x_action}

        _ ->
          Engine.handle_action(state, pid, action, opts)
      end

    case result do
      {:awaiting_input, _, _, next, events} -> {:ok, next, events}
      other -> other
    end
  rescue
    ex -> {:crash, ex, __STACKTRACE__}
  end

  defp pay_optional_x(_state, _pid, x, _policy, _opts) when not (is_integer(x) and x >= 0),
    do: {:error, :invalid_x_value}

  defp pay_optional_x(state, pid, x, policy, opts) do
    pay(state, pid, policy, opts, x_value: x, require_optional_x?: true)
  end

  # Optionally exclude one permanent from auto-payment sources (recorded in the
  # attempt entry so replay reproduces the exact same planner filter).
  defp pay(state, pid, sources, opts, extra_opts \\ []) do
    excluded = opts[:manland_exclude_oid]

    PaymentPlanner.auto_pay(
      state,
      pid,
      Keyword.merge(extra_opts,
        sources: sources,
        source_filter: fn obj, _, _ -> obj.object_id != excluded end
      )
    )
  end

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
