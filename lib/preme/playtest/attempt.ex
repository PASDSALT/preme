defmodule Preme.Playtest.Attempt do
  @moduledoc """
  Execute one recorded operation identically in live play and replay.
  Rejected attempts and crashes do not advance the completed-step count.
  """
  alias Preme.{CardStore, Engine, Events, GameState, PaymentPlanner, Player}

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

  @spec confirmed?(term(), [term()], %{unsure_actions: [term()]}) :: boolean()
  def confirmed?(action, legal, stats), do: action in legal and action not in stats.unsure_actions

  @spec run(GameState.t(), Player.id(), term(), keyword()) ::
          {:ok, GameState.t(), [Events.event()]}
          | {:error, term()}
          | {:crash, Exception.t(), Exception.stacktrace()}
  def run(state, pid, action, opts) do
    {result, _} = run_with_activations(state, pid, action, opts)
    result
  end

  @doc false
  def run_with_activations(state, pid, action, opts) do
    {result, activations} =
      case action do
        :auto_pay_mana ->
          pay(state, pid, :auto, opts)

        mode when mode in [:auto_pay_all_sources, :auto_pay_optional] ->
          pay(state, pid, :all_sources, opts)

        _ ->
          {Engine.handle_action(state, pid, action, opts), []}
      end

    case result do
      {:awaiting_input, _, _, next, events} -> {{:ok, next, events}, activations}
      other -> {other, activations}
    end
  rescue
    ex -> {{:crash, ex, __STACKTRACE__}, []}
  end

  defp pay(state, pid, sources, opts) do
    excluded = opts[:manland_exclude_oid]

    PaymentPlanner.auto_pay_with_activations(state, pid,
      sources: sources,
      source_filter: fn obj, _, _ -> obj.object_id != excluded end
    )
  end

  @spec outcome(
          {:ok, GameState.t(), [Events.event()]}
          | {:error, term()}
          | {:crash, Exception.t(), Exception.stacktrace()}
        ) :: :ok | {:error, term()} | {:crash, String.t(), String.t()}
  def outcome({:ok, _, _}), do: :ok
  def outcome({:error, reason}), do: {:error, reason}
  def outcome({:crash, e, _}), do: {:crash, inspect(e.__struct__), Exception.message(e)}

  @spec crash_kind(term()) :: :payment_planner_crash | :engine_crash
  def crash_kind(action)
      when action in [:auto_pay_mana, :auto_pay_all_sources, :auto_pay_optional],
      do: :payment_planner_crash

  def crash_kind(_), do: :engine_crash
end
