defmodule Preme.Playtest.Auto do
  @moduledoc """
  Advance automatic transitions with a finite budget (default 900).
  Use advance/3 with a Session to retain numbering and rollback attribution
  across policy calls. Only the decision map belongs in policy code.
  """
  alias Preme.{Engine, Events, GameState, Player, Projection, Prompt}
  alias Preme.Playtest.{Attempt, Session}

  @type decision :: %{
          kind: :priority | :prompt,
          player_id: Player.id(),
          step: non_neg_integer(),
          legal_actions: [Engine.legal_action()] | nil,
          unsure_actions: [Engine.legal_action()],
          prompt: map() | nil,
          prompt_spec: map() | nil
        }

  @type stop ::
          {:decision_needed, decision(), GameState.t(), [Attempt.t()], [Events.event()]}
          | {:finished, GameState.t(), [Attempt.t()], [Events.event()]}
          | {:stalled, term(), GameState.t(), [Attempt.t()], [Events.event()]}
          | {:crashed, term(), GameState.t(), [Attempt.t()], [Events.event()]}

  @spec advance(GameState.t(), keyword()) :: stop()
  def advance(state, opts \\ []), do: elem(advance(state, Session.new(opts), opts), 0)

  @spec advance(GameState.t(), Session.t(), keyword()) :: {stop(), Session.t()}
  def advance(state, %Session{} = session, opts) do
    loop(state, session, opts, Keyword.get(opts, :max_steps, 900), [], [])
  end

  defp loop(%{status: :finished} = s, t, _, _, rs, es),
    do: {{:finished, s, Enum.reverse(rs), Enum.reverse(es)}, t}

  defp loop(s, t, _, n, rs, es) when n <= 0, do: stop(:stalled, :step_limit, s, t, rs, es)

  defp loop(s, t, opts, n, rs, es) do
    case next(s, t, opts) do
      {:decision, d} ->
        {{:decision_needed, d, s, Enum.reverse(rs), Enum.reverse(es)}, t}

      :no_priority ->
        stop(:stalled, :no_priority, s, t, rs, es)

      {result, records, t} ->
        rs = Enum.reverse(records, rs)

        case result do
          {:ok, next, events} -> loop(next, t, opts, n - 1, rs, Enum.reverse(events, es))
          {:error, reason} -> stop(:stalled, reason, s, t, rs, es)
          {:crash, _, _} -> stop(:crashed, t.last.outcome, s, t, rs, es)
        end
    end
  end

  defp stop(status, reason, s, t, rs, es),
    do: {{status, reason, s, Enum.reverse(rs), Enum.reverse(es)}, t}

  @doc false
  @spec prompt_action(Prompt.t(), boolean()) :: :payment | {:ok, term()} | :none
  def prompt_action(%Prompt{kind: :pay_mana}, true), do: :payment
  def prompt_action(p, _), do: Prompt.Choices.trivial_answer(p)

  defp next(%{pending_prompt: %Prompt{} = p} = s, t, opts) do
    case prompt_action(p, Keyword.get(opts, :auto_pay?, true)) do
      :payment ->
        payment(t, s, opts)

      {:ok, value} ->
        run(t, s, p.player_id, {:respond, p.id, value}, :auto_prompt, opts)

      :none ->
        spec = Projection.describe_prompt(s, p.player_id)

        {:decision,
         %{
           kind: :prompt,
           player_id: p.player_id,
           step: t.step,
           legal_actions: nil,
           unsure_actions: [],
           prompt: Map.drop(spec, [:choice_spec, :stage, :trivial_answer]),
           prompt_spec: spec
         }}
    end
  end

  defp next(%{priority_player_id: nil}, _, _), do: :no_priority

  defp next(s, t, opts) do
    pid = s.priority_player_id
    {actions, stats} = Engine.legal_actions_with_stats(s, pid)
    exclude = MapSet.union(t.cancelled, MapSet.new(opts[:cancelled_actions] || []))
    legal = Enum.reject(actions, &(&1 in exclude))

    if source = pass_source(s, pid, legal, opts[:smart_pass?]) do
      run(t, s, pid, :pass_priority, source, Keyword.put(opts, :confirmed_legal?, true))
    else
      {:decision,
       %{
         kind: :priority,
         player_id: pid,
         step: t.step,
         legal_actions: legal,
         unsure_actions: Enum.filter(legal, &(&1 in stats.unsure_actions)),
         prompt: nil,
         prompt_spec: nil
       }}
    end
  end

  @doc false
  @spec payment(Session.t(), GameState.t(), keyword()) :: {term(), [Attempt.t()], Session.t()}
  def payment(t, %{pending_prompt: p} = s, opts) do
    actions =
      [:auto_pay_mana, :auto_pay_all_sources] ++
        if(Prompt.cancellable?(p), do: [{:respond, p.id, :cancel}], else: [])

    Enum.reduce_while(actions, {nil, [], t}, fn action, {_, records, t} ->
      source = if is_tuple(action), do: :auto_cancel, else: :auto_pay
      {result, rs, t} = run(t, s, p.player_id, action, source, opts)
      {if(match?({:error, _}, result), do: :cont, else: :halt), {result, records ++ rs, t}}
    end)
  end

  defp run(t, s, pid, action, source, opts) do
    opts =
      opts
      |> Keyword.put(:source, source)
      |> Keyword.put_new(:decision_ref, t.last && t.last.decision_ref)

    {result, r, t} = Session.run(t, s, pid, action, opts)
    {result, [r], t}
  end

  @doc false
  @spec pass_source(GameState.t(), Player.id(), [Engine.legal_action()], boolean() | nil) ::
          :auto_pass | :smart_pass | nil
  def pass_source(state, pid, legal, smart) do
    cond do
      should_auto_pass?(legal) -> :auto_pass
      should_smart_pass?(state, pid, legal, %{smart_pass?: smart}) -> :smart_pass
      true -> nil
    end
  end

  defp should_auto_pass?(legal) do
    :pass_priority in legal and
      Enum.all?(legal, fn
        :pass_priority -> true
        :concede -> true
        {:activate_mana_ability, _, _} -> true
        _ -> false
      end)
  end

  # MTG Arena-style default priority stops: when the stack is empty, auto-pass
  # dead windows (upkeep, draw, beginning_of_combat, combat_damage, end_of_combat,
  # and your own end_step) instead of burning API calls while holding instants.
  defp should_smart_pass?(%GameState{} = state, pid, legal, %{smart_pass?: true}) do
    stack_empty? = Preme.Zones.ids(state, :stack) == []

    if stack_empty? and :pass_priority in legal do
      state.step in [:upkeep, :draw, :beginning_of_combat, :combat_damage, :end_of_combat] or
        (state.step == :end_step and state.active_player_id == pid)
    else
      false
    end
  end

  defp should_smart_pass?(_state, _pid, _legal, _acc), do: false
end
