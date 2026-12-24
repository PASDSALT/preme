defmodule Preme.Effects.EachPlayer.Unless do
  @moduledoc """
  Multi-player two-step choice for `{:unless_player_acts, ...}`
  (CR 118.12a / CR 101.4).

  Each live player first chooses either the default option or a legal
  sacrifice/discard alternative (`subject == nil`). Choosing an alternative
  transitions the same player to `subject == {:objects, alt}` to pick the
  permanents to sacrifice or cards to discard. Once every live player has
  decided, all sacrifices, discards, and default life losses execute together.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Characteristics
  alias Preme.Effects.ObjectChoices
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Player
  alias Preme.Prompt

  @impl true
  def ask(
        state,
        pid,
        nil,
        %{default_action: default_action, alternatives: alternatives},
        %{ctx: ctx}
      ) do
    legal_alts = legal_alternatives(state, pid, alternatives, ctx)
    legal_options = Enum.map(legal_alts, fn {alt, _} -> alt.option end) ++ [default_action.option]
    player = Map.fetch!(state.players, pid)

    {:ask,
     %{
       kind: :choose_option,
       message: "#{player.name}: Choose an option.",
       options: %{
         options: legal_options,
         reason: :unless_action,
         source_entity_id: Map.get(ctx, :source_entity_id)
       }
     }}
  end

  def ask(state, pid, {:objects, alt}, %{alternatives: alternatives}, %{ctx: ctx}) do
    legal_alts = legal_alternatives(state, pid, alternatives, ctx)

    case List.keyfind(legal_alts, alt, 0) do
      nil ->
        # A departure invalidated the chosen alternative; return to the top-level option choice.
        {:replace, nil}

      {^alt, candidates} ->
        player = Map.fetch!(state.players, pid)

        case alt.kind do
          :sacrifice ->
            {:ask,
             %{
               kind: :sacrifice_objects,
               message: "#{player.name}: Choose #{alt.count} permanent(s) to sacrifice.",
               options: %{
                 count: alt.count,
                 min: alt.count,
                 max: alt.count,
                 filter: alt.filter,
                 candidates: candidates,
                 source_entity_id: Map.get(ctx, :source_entity_id)
               }
             }}

          :discard ->
            {:ask,
             %{
               kind: :discard,
               message: "#{player.name}: Discard #{alt.count} card(s).",
               options: %{
                 hand: candidates,
                 count: alt.count,
                 source_entity_id: Map.get(ctx, :source_entity_id)
               }
             }}
        end
    end
  end

  @impl true
  def accept(
        _state,
        %Prompt{kind: :choose_option, options: %{options: legal_options}},
        choice,
        nil,
        %{default_action: default_action, alternatives: alternatives},
        _run_ctx
      )
      when is_atom(choice) do
    cond do
      choice not in legal_options ->
        {:error, :invalid_option_choice}

      choice == default_action.option ->
        {:ok, %{option: default_action.option}}

      true ->
        alt = Enum.find(alternatives, &(&1.option == choice))
        {:more, {:objects, alt}}
    end
  end

  def accept(_state, %Prompt{kind: :choose_option}, _answer, nil, _params, _run_ctx),
    do: {:error, :invalid_option_choice}

  def accept(
        _state,
        %Prompt{kind: :sacrifice_objects, options: %{candidates: candidates, count: count}},
        chosen_ids,
        {:objects, %{kind: :sacrifice, option: opt}},
        _params,
        _run_ctx
      ) do
    if is_list(chosen_ids) and Prompt.valid_selection?(chosen_ids, candidates, count, count),
      do: {:ok, %{option: opt, objects: chosen_ids}},
      else: {:error, :invalid_sacrifice_choice}
  end

  def accept(
        _state,
        %Prompt{kind: :discard, options: %{hand: candidates, count: count}},
        chosen_ids,
        {:objects, %{kind: :discard}},
        _params,
        _run_ctx
      ) do
    if is_list(chosen_ids) and Prompt.valid_selection?(chosen_ids, candidates, count, count),
      do: {:ok, {:discard, chosen_ids}},
      else: {:error, :invalid_discard_choice}
  end

  @impl true
  def finish(state, answers, %{default_action: default_action}, %{ctx: ctx, env: env}) do
    chars_map = Characteristics.all(state)

    batch =
      Enum.flat_map(answers, fn %{player_id: pid, value: value} ->
        decision_events(state, chars_map, default_action, pid, value, ctx, env)
      end)

    {:events, batch}
  end

  @impl true
  def public?({:discard, _oids}, _params), do: false

  def public?(:pending, %{alternatives: alternatives}),
    do: not Enum.any?(alternatives, &(&1.kind == :discard))

  def public?(_value, _params), do: true

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none

  defp legal_alternatives(state, pid, alternatives, ctx) do
    chars_map = Characteristics.all(state)

    Enum.flat_map(alternatives, fn alt ->
      cands = ObjectChoices.matching_unless_candidates(state, chars_map, pid, alt, ctx)
      if length(cands) >= alt.count, do: [{alt, cands}], else: []
    end)
  end

  defp decision_events(state, chars_map, _default_action, pid, %{objects: oids}, _ctx, _env) do
    Enum.flat_map(oids, &sacrifice_event(state, chars_map, pid, &1))
  end

  defp decision_events(state, _chars_map, _default_action, pid, {:discard, oids}, ctx, _env) do
    cause_ctrl = Map.get(ctx, :controller_id)
    Enum.flat_map(oids, &discard_event(state, pid, &1, cause_ctrl))
  end

  defp decision_events(state, _chars_map, default_action, pid, %{option: _}, ctx, env) do
    with {:ok, amt} when amt > 0 <- Eval.eval_int_checked(state, default_action.amount, ctx, env),
         %Player{life: life} <- Map.get(state.players, pid) do
      [
        %Events.LifeChange{
          player_id: pid,
          delta: -amt,
          new_life: life - amt,
          reason: :effect,
          source_id: Map.get(ctx, :source_object_id)
        }
      ]
    else
      _ -> []
    end
  end

  defp sacrifice_event(state, chars_map, pid, oid) do
    with %GameObject{zone: :battlefield, owner_id: owner_id} <- Map.get(state.objects, oid),
         %Characteristics{controller_id: ^pid} <- Map.get(chars_map, oid) do
      [
        %Events.MoveZone{
          object_id: oid,
          from: :battlefield,
          to: {:graveyard, owner_id},
          controller_id: owner_id,
          reason: :sacrifice,
          position: :top
        }
      ]
    else
      _ -> []
    end
  end

  defp discard_event(state, pid, oid, cause_ctrl) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: {:hand, ^pid}} ->
        [
          %Events.DiscardCard{
            player_id: pid,
            object_id: oid,
            reason: :effect,
            caused_by_controller_id: cause_ctrl
          }
        ]

      _ ->
        []
    end
  end
end
