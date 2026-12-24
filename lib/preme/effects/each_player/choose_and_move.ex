defmodule Preme.Effects.EachPlayer.ChooseAndMove do
  @moduledoc """
  Multi-player choose-and-move question for `{:choose_and_move, ...}`, including
  the named single-object `:confirm_may` form (CR 101.4, CR 603.5, CR 608.2d).

  Each resolved live player chooses matching objects in their source zone (or
  answers yes/no for a single named optional object), and all chosen objects
  move simultaneously in one batch.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.Movement
  alias Preme.Effects.OptionalAction
  alias Preme.Effects.VM
  alias Preme.Effects.ZoneMove
  alias Preme.Events
  alias Preme.Predicate
  alias Preme.Projection.Descriptions
  alias Preme.Prompt

  @impl true
  def ask(
        state,
        pid,
        _subject,
        %{from_zone: from_zone, pred: pred, dest: dest, opts: opts},
        %{ctx: ctx, env: env}
      ) do
    candidates = Movement.choose_and_move_candidates(state, pid, from_zone, pred, opts, ctx, env)
    eff = Movement.effective_choose_and_move_opts(opts)
    declared_min = eff.min
    declared_max = eff.max
    eff_max = Movement.resolve_choose_max(declared_max, length(candidates))
    min_n = min(declared_min, eff_max)
    reason = eff.prompt_reason
    named? = Predicate.names_single_object?(pred)

    cond do
      candidates == [] or eff_max == 0 ->
        # CR 608.2d: a named-object optional move whose object is absent or unmovable
        # offers only "no" — record the auto-decline so `may: false` can settle against it.
        if named? and declared_min == 0 do
          {:skip, [%Events.OptionalActionDeclined{player_id: pid, action: :move_zone}]}
        else
          :skip
        end

      named? and declared_min == 0 ->
        ask_optional_named_move(state, pid, hd(candidates), dest, opts, reason, ctx)

      named? and min_n == 1 and eff_max == 1 ->
        {:auto, [hd(candidates)]}

      true ->
        player = Map.fetch!(state.players, pid)
        suffix = move_reason_suffix(reason, dest)

        {:ask,
         %{
           kind: :choose_objects,
           message:
             "#{player.name}: Choose #{Descriptions.format_card_range(min_n, eff_max)}#{suffix}.",
           options: %{
             reason: reason,
             min: min_n,
             max: eff_max,
             candidates: candidates,
             destination: dest,
             source_entity_id: Map.get(ctx, :source_entity_id)
           }
         }}
    end
  end

  @impl true
  def accept(
        state,
        %Prompt{kind: :confirm_may, player_id: pid, options: %{object_id: oid}},
        true,
        _subject,
        %{from_zone: from_zone, pred: pred, dest: dest, opts: opts},
        %{ctx: ctx, env: env}
      ) do
    if named_move_still_legal?(state, pid, oid, {from_zone, pred, dest, opts}, ctx, env),
      do: {:ok, [oid]},
      else: {:error, :illegal_may_choice}
  end

  def accept(_state, %Prompt{kind: :confirm_may}, false, _subject, _params, _run_ctx),
    do: {:ok, []}

  def accept(_state, %Prompt{kind: :confirm_may}, _answer, _subject, _params, _run_ctx),
    do: {:error, :invalid_may_choice}

  def accept(
        _state,
        %Prompt{
          kind: :choose_objects,
          options: %{candidates: candidates, min: min_n, max: max_n}
        },
        answer,
        _subject,
        _params,
        _run_ctx
      ) do
    if Prompt.valid_selection?(answer, candidates, min_n, max_n),
      do: {:ok, answer},
      else: {:error, :invalid_object_choice}
  end

  @impl true
  def finish(state, answers, %{dest: :battlefield, opts: opts}, %{ctx: ctx, env: env}) do
    entries = for %{player_id: pid, value: oids} <- answers, oid <- oids, do: {pid, oid}
    {:events, VM.battlefield_move_events(state, entries, opts, ctx, env)}
  end

  def finish(state, answers, %{dest: dest, opts: opts}, _run_ctx) do
    entries = for %{player_id: pid, value: oids} <- answers, oid <- oids, do: {pid, oid}
    # A top-first answer is applied from the bottom up, since each move prepends.
    ordered = if dest == :library, do: Enum.reverse(entries), else: entries
    {:events, ZoneMove.chosen(state, ordered, dest, opts)}
  end

  @impl true
  def public?(_answer_or_pending, %{from_zone: from_zone}), do: from_zone != :your_hand

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none

  # CR 603.5 / CR 608.2d / CR 708.2: Keep the object ID in prompt options and refer
  # only to "it" in the message so face-down card identities are never leaked.
  defp ask_optional_named_move(state, pid, only_oid, dest, opts, reason, ctx) do
    if OptionalAction.may_move_object_legal?(state, only_oid, dest, opts, ctx) do
      player = Map.fetch!(state.players, pid)

      {:ask,
       %{
         kind: :confirm_may,
         message: "#{player.name}: Choose whether to #{named_move_verb(reason)} it.",
         options: %{
           action: :move_zone,
           object_id: only_oid,
           source_entity_id: Map.get(ctx, :source_entity_id)
         }
       }}
    else
      {:skip, [%Events.OptionalActionDeclined{player_id: pid, action: :move_zone}]}
    end
  end

  # CR 608.2d: re-verify at answer time that the named object is still a legal candidate
  # of the move and still movable to the destination.
  defp named_move_still_legal?(state, pid, oid, {from_zone, pred, dest, opts}, ctx, env) do
    oid in Movement.choose_and_move_candidates(state, pid, from_zone, pred, opts, ctx, env) and
      OptionalAction.may_move_object_legal?(state, oid, dest, opts, ctx)
  end

  defp named_move_verb(:return), do: "return"
  defp named_move_verb(_reason), do: "move"

  defp move_reason_suffix(_, :library), do: " to put on top of your library, top card first"
  defp move_reason_suffix(:return, _), do: " to return"
  defp move_reason_suffix(:choose, _), do: ""
end
