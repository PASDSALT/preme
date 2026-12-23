defmodule Preme.Stack.TargetAnnouncement do
  @moduledoc """
  Handles target selection and division prompts during spell casting
  (CR 601.2c–d), activated ability announcement (CR 602.2b), and triggered
  ability placement (CR 603.3d).

  Every prompt and answer is evaluated against live board state. `choose/6` and
  `divide/6` build prompts for spells and activated abilities on behalf of
  `Preme.Stack`; `Preme.Triggers` uses `active_specs/2`, `choose_options/5`,
  `select/5`, and `divide_spec/3` while building its own trigger prompts; and
  `Preme.Prompt.Announcement` uses `valid_after_departure?/3` when a player
  leaves the game mid-announcement (CR 800.4a). Callers retain the serialized
  continuations and commit accepted choices to the stack object.
  """
  alias Preme.{Characteristics, GameState, Prompt, Targeting, TargetSpec}
  alias Preme.Stack.TargetPlan

  @doc """
  Filters `specs` to target slots whose effective `{min, max}` bounds in
  `context` are not `{0, 0}` (CR 601.2d, CR 702.33g).

  Callers replace the action's stored target specs with the returned list
  before prompting so slot indexing and incremental rechecks stay aligned.
  """
  def active_specs(specs, context) do
    Enum.reject(specs, &(Targeting.effective_count_bounds(&1, context) == {0, 0}))
  end

  @doc """
  Re-validates all previously chosen target slots on `action` after a player
  leaves the game while a targeting or division `prompt` is open (CR 800.4a).

  Walks `Preme.Stack.TargetPlan.rechecks/2` in declaration order, validating
  each slot against only the choices from earlier slots. Returns `true` when
  every already-chosen slot remains legal.
  """
  def valid_after_departure?(state, prompt, action) do
    Enum.all?(TargetPlan.rechecks(prompt.kind, action), fn {spec, refs, prior} ->
      ctx = %{TargetPlan.context(prompt.player_id, action) | chosen_targets: prior}
      match?({:ok, _}, Targeting.validate_slot_selection(state, spec, refs, ctx))
    end)
  end

  @doc """
  Validates `answer` for `meta.spec` via `Preme.Targeting.validate_slot_selection/4`
  and rejects choices that would make `meta.remaining_specs` unsatisfiable
  under cross-slot constraints (CR 601.2c).

  Returns `{:ok, updated_chosen_targets}` or `{:error, reason}` (including
  `{:error, :no_legal_targets}` when remaining slots cannot be satisfied).
  """
  def select(state, pid, action, %{spec: spec, remaining_specs: rest}, answer) do
    ctx = TargetPlan.context(pid, action)

    with {:ok, refs} <- Targeting.validate_slot_selection(state, spec, answer, ctx) do
      chosen = Map.put(ctx.chosen_targets, spec.id, refs)

      if rest == [] or Targeting.satisfiable?(state, rest, %{ctx | chosen_targets: chosen}),
        do: {:ok, chosen},
        else: {:error, :no_legal_targets}
    end
  end

  @doc """
  Computes the `:choose_targets` prompt options map for the leading `spec` in
  `[spec | rest]` against live `state` (accepting an optional precomputed
  `chars` map).

  Includes `slot_id`, `spec`, effective `min_targets`/`max_targets`,
  1-based `slot_index` and `total_slots` (derived from `TargetPlan.specs(action)`,
  which callers have already narrowed via `active_specs/2`), base bounds for
  remaining slots, and `legal_targets`.
  """
  def choose_options(state, pid, [spec | rest], action, chars \\ nil) do
    ctx = TargetPlan.context(pid, action)
    chars = chars || Characteristics.all(state)
    legal = Targeting.legal_targets(state, spec, ctx, chars)
    {min, max} = Targeting.prompt_count_bounds(state, spec, legal, ctx, rest, chars)
    count = length(TargetPlan.specs(action))

    bounds =
      Enum.map(rest, fn slot ->
        {lo, hi} = TargetSpec.count_bounds(slot)
        %{min: lo, max: hi}
      end)

    %{
      slot_id: spec.id,
      spec: spec,
      min_targets: min,
      max_targets: max,
      slot_index: count - length(rest),
      total_slots: count,
      remaining_slot_bounds: bounds,
      legal_targets: legal
    }
  end

  @doc """
  Computes the chosen targets and positive integer division total for `spec`
  on `action` (CR 601.2d).

  Returns `{:ok, refs, total}`, or `:skip` when the slot has no chosen targets
  or its division total is not a positive integer.
  """
  def divide_spec(pid, spec, action) do
    refs = Map.get(action.chosen_targets, spec.id, [])
    total = Targeting.divide_total(spec, TargetPlan.context(pid, action))

    if refs == [] or not is_integer(total) or total <= 0,
      do: :skip,
      else: {:ok, refs, total}
  end

  @doc """
  Builds and installs a `:choose_targets` `%Preme.Prompt{}` for a spell or
  activated ability (attaching `:face_slots` for spells), with continuation
  callback on `owner`.

  Returns `{:awaiting_input, pid, prompt, next_state, events}`.
  """
  def choose(state, pid, [spec | rest] = specs, action, owner, events) do
    options = choose_options(state, pid, specs, action)

    options =
      if Map.has_key?(action, :spell_id),
        do: Map.put(options, :face_slots, action[:face_slots]),
        else: options

    ask(
      state,
      pid,
      action,
      owner,
      :choose_targets,
      options,
      %{spec: spec, remaining_specs: rest},
      events
    )
  end

  @doc """
  Builds and installs a `:divide_among_targets` `%Preme.Prompt{}` for the
  leading `spec` of a spell or activated ability, or returns `:skip` if
  `divide_spec/3` indicates no division prompt is needed.
  """
  def divide(state, pid, [spec | rest], action, owner, events) do
    case divide_spec(pid, spec, action) do
      :skip ->
        :skip

      {:ok, refs, total} ->
        options = %{slot_id: spec.id, total: total, targets: refs}
        saved = %{spec: spec, remaining_specs: rest, total: total, targets: refs}
        ask(state, pid, action, owner, :divide_among_targets, options, saved, events)
    end
  end

  defp ask(state, pid, action, owner, kind, options, saved, events) do
    {source, label, key} = source(action)

    {callback, question} =
      case kind do
        :choose_targets -> {choose_callback(key), "Choose target"}
        :divide_among_targets -> {divide_callback(key), "Divide #{options.total} among targets"}
      end

    {id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: id,
      player_id: pid,
      kind: kind,
      message: "#{state.players[pid].name}: #{question} for #{label}.",
      allow_mana_abilities?: false,
      options: Map.merge(source, options),
      continuation: {owner, callback, Map.put(saved, key, action)}
    }

    {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     events}
  end

  defp source(%{spell_id: id} = cast) do
    {%{
       source_kind: :spell,
       spell_id: id,
       source_object_id: id,
       source_entity_id: cast.entity_id,
       source_name: cast.spell_name
     }, cast.spell_name, :cast_ctx}
  end

  defp source(act) do
    {%{
       source_kind: :activated_ability,
       ability_stack_id: act.stack_oid,
       source_object_id: act.source_oid,
       source_entity_id: act.source_entity_id,
       source_name: act.source_name,
       line: Map.get(act.ability, :line, 1)
     }, "#{act.source_name}'s ability", :act_ctx}
  end

  defp choose_callback(:cast_ctx), do: :handle_cast_choose_targets
  defp choose_callback(:act_ctx), do: :handle_activate_choose_targets
  defp divide_callback(:cast_ctx), do: :handle_cast_divide_among_targets
  defp divide_callback(:act_ctx), do: :handle_activate_divide_among_targets
end
