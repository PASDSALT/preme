defmodule Preme.Effects.EachPlayer.May do
  @moduledoc """
  Multi-player `:confirm_may` question for `{:may, subj, inner_op}`
  (CR 603.5 / CR 608.2d / CR 101.4).

  Each resolved live player decides whether to take the optional action.
  Impossible or illegal choices are not offered and instead emit
  `%Preme.Events.OptionalActionDeclined{}` automatically (CR 608.2d / CR 701.17b).
  Once every live player has answered, consenting players execute the bound
  inner effect simultaneously.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.OptionalAction
  alias Preme.Effects.VM
  alias Preme.Events
  alias Preme.Projection.Descriptions
  alias Preme.Prompt

  @impl true
  def ask(
        state,
        pid,
        _subject,
        %{inner_op: inner_op, bind_players?: bind_players?},
        %{ctx: ctx, env: env}
      ) do
    if OptionalAction.may_option_legal?(state, pid, inner_op, bind_players?, ctx, env) do
      player = Map.fetch!(state.players, pid)
      options = OptionalAction.prompt_options(inner_op)

      description =
        Descriptions.describe_may_action(Map.get(options, :action_steps, options.action))

      {:ask,
       %{
         kind: :confirm_may,
         message: "#{player.name}: Choose whether to #{description}.",
         options: options
       }}
    else
      # CR 608.2d / CR 701.17b: A player can't choose an illegal or impossible optional action;
      # do not offer the choice (automatically decline, record `OptionalActionDeclined`, and continue).
      {:skip,
       [%Events.OptionalActionDeclined{player_id: pid, action: VM.may_action_tag(inner_op)}]}
    end
  end

  @impl true
  def accept(
        state,
        %Prompt{kind: :confirm_may, player_id: pid},
        true,
        _subject,
        %{inner_op: inner_op, bind_players?: bind_players?},
        %{ctx: ctx, env: env}
      ) do
    if OptionalAction.may_option_legal?(state, pid, inner_op, bind_players?, ctx, env),
      do: {:ok, true},
      else: {:error, :illegal_may_choice}
  end

  def accept(_state, %Prompt{kind: :confirm_may}, false, _subject, _params, _run_ctx),
    do: {:ok, false}

  def accept(_state, %Prompt{kind: :confirm_may}, _answer, _subject, _params, _run_ctx),
    do: {:error, :invalid_may_choice}

  @impl true
  def finish(_state, answers, %{inner_op: inner_op, bind_players?: bind_spec}, %{ctx: ctx}) do
    case for(%{player_id: pid, value: true} <- answers, do: pid) do
      [] ->
        :noop

      players ->
        # CR 101.4 / CR 608.2d: consenting players act simultaneously.
        {:effect, OptionalAction.bind_consent(inner_op, players, bind_spec, ctx)}
    end
  end

  @impl true
  def public?(_answer_or_pending, _params), do: true

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none
end
