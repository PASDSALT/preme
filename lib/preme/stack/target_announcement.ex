defmodule Preme.Stack.TargetAnnouncement do
  @moduledoc """
  Target and division questions for spells, activated abilities, and triggered
  abilities. Read the current board for each question and answer. Callers retain
  the serialized callbacks and commit accepted choices to the stack object.
  """
  alias Preme.{Characteristics, GameState, Prompt, Targeting, TargetSpec}
  alias Preme.Stack.TargetPlan

  def active_specs(specs, context) do
    Enum.reject(specs, &(Targeting.effective_count_bounds(&1, context) == {0, 0}))
  end

  def valid_after_departure?(state, prompt, action) do
    Enum.all?(TargetPlan.rechecks(prompt.kind, action), fn {spec, refs, prior} ->
      ctx = %{TargetPlan.context(prompt.player_id, action) | chosen_targets: prior}
      match?({:ok, _}, Targeting.validate_slot_selection(state, spec, refs, ctx))
    end)
  end

  # Reject a choice that makes a later cross-slot constraint impossible.
  def select(state, pid, action, %{spec: spec, remaining_specs: rest}, answer) do
    ctx = TargetPlan.context(pid, action)

    with {:ok, refs} <- Targeting.validate_slot_selection(state, spec, answer, ctx) do
      chosen = Map.put(ctx.chosen_targets, spec.id, refs)

      if rest == [] or Targeting.satisfiable?(state, rest, %{ctx | chosen_targets: chosen}),
        do: {:ok, chosen},
        else: {:error, :no_legal_targets}
    end
  end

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

  def divide_spec(pid, spec, action) do
    refs = Map.get(action.chosen_targets, spec.id, [])
    total = Targeting.divide_total(spec, TargetPlan.context(pid, action))

    if refs == [] or not is_integer(total) or total <= 0,
      do: :skip,
      else: {:ok, refs, total}
  end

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
