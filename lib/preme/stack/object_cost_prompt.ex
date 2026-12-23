defmodule Preme.Stack.ObjectCostPrompt do
  @moduledoc """
  Identifies interactive object-selection costs for activated and mana
  abilities (CR 602.2b, CR 605.3a) and builds `:pay_cost_objects` prompts for
  `Preme.Stack`.

  Supports counted selections (sacrifice, return to hand, exile permanent,
  exile from graveyard, reveal from hand, discard, tap permanents, put counters
  on permanents, return unblocked attackers) as well as variable-count crew
  tapping (`:tap_creatures_total_power`, CR 702.122a). `Preme.Stack` supplies
  the continuation callback and resumes payment after each answer. Also
  provides `verb/1` for formatting object-selection prompt messages across
  `Preme.Stack` and `Preme.SpecialActions`.
  """

  alias Preme.GameState
  alias Preme.Prompt
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.TapPlan
  alias Preme.Stack.CostEvents

  @doc """
  Filters an ability `costs` list to elements requiring interactive object
  selection prompts, preserving printed order.

  Includes positive-count `:sacrifice`, `:return_to_hand`, `:exile_permanent`,
  `:exile_from_graveyard`, `:reveal_from_hand`, `:discard`, `:tap_objects`,
  `:add_counters_other`, and `:return_unblocked_attacker`, plus non-negative
  `:tap_creatures_total_power` (since crew 0 still allows choosing creatures to
  tap under CR 702.122a). Fixed costs (`:tap`, self-costs, mana, life, energy,
  random/whole-hand discards, loyalty) are excluded.
  """
  def interactive(costs) do
    Enum.filter(costs, fn
      {kind, _, count}
      when kind in [
             :sacrifice,
             :return_to_hand,
             :exile_permanent,
             :exile_from_graveyard,
             :reveal_from_hand,
             :discard,
             :tap_objects
           ] ->
        is_integer(count) and count > 0

      {:add_counters_other, _, kind, count} ->
        is_binary(kind) and is_integer(count) and count > 0

      {:tap_creatures_total_power, n} ->
        is_integer(n) and n >= 0

      {:return_unblocked_attacker, n} ->
        is_integer(n) and n > 0

      _ ->
        false
    end)
  end

  @doc """
  Builds and installs a `:pay_cost_objects` `%Preme.Prompt{}` for the next
  interactive `cost` in `[cost | rest]`, with `mode` set to `:ordinary`
  (attaching `ctx.stack_oid`) or `:mana` (`ability_stack_id: nil`).

  Returns `{:awaiting_input, player_id, prompt, next_state, events}`, or
  `{:error, :unpayable_cost}` if insufficient candidates or crew power are
  available on the current board.
  """
  def request(state, player_id, [cost | rest], ctx, mode, {module, callback}, events) do
    {stack_id, label} =
      case mode do
        :ordinary -> {ctx.stack_oid, "ability"}
        :mana -> {nil, "mana ability"}
      end

    with {:ok, message, options, meta} <- choice(state, player_id, cost, ctx, label) do
      player = Map.fetch!(state.players, player_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      source = %{
        source_kind: :activated_ability,
        ability_stack_id: stack_id,
        source_object_id: ctx.source_oid,
        source_entity_id: ctx.source_entity_id,
        source_name: ctx.source_name
      }

      prompt = %Prompt{
        id: prompt_id,
        player_id: player_id,
        kind: :pay_cost_objects,
        message: "#{player.name}: #{message}",
        allow_mana_abilities?: false,
        options: Map.merge(source, options),
        continuation: {module, callback, Map.merge(meta, %{pay_ctx: ctx, remaining_costs: rest})}
      }

      {:awaiting_input, player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  # CR 702.122a: Crew permits tapping any number of distinct eligible creatures
  # whose total power meets or exceeds `min_power` (using `mode: :min_total_power`
  # instead of fixed `min`/`max` counts).
  defp choice(state, player_id, {:tap_creatures_total_power, min_power}, ctx, _label) do
    excluded = Map.get(ctx, :selected_tap_oids, MapSet.new())

    crew =
      state |> CostCandidates.crew(player_id, ctx.source_oid, excluded) |> TapPlan.crew(min_power)

    with :ok <- TapPlan.check_crew(crew) do
      fields = Map.merge(crew, %{cost_kind: :tap, mode: :min_total_power})
      message = "Tap creatures with total power #{min_power} or greater for #{ctx.source_name}."
      {:ok, message, fields, fields}
    end
  end

  defp choice(state, player_id, {:return_unblocked_attacker, count}, ctx, label) do
    ids = CostCandidates.unblocked_attackers(state, player_id, ctx.selected_cost_oids)

    message =
      "Choose #{count} unblocked attacking creature(s) to return for #{ctx.source_name}'s #{label}."

    counted(:return, ids, count, message, %{}, %{})
  end

  defp choice(state, player_id, {:add_counters_other, pred, kind, count}, ctx, label) do
    source = CostCandidates.source(state, ctx.source_oid)
    ids = CostCandidates.controlled_permanents(state, player_id, source, pred, MapSet.new())

    message =
      "Choose #{count} object(s) to put a #{kind} counter on for #{ctx.source_name}'s #{label}."

    counted(:add_counters_other, ids, count, message, %{filter: pred, counter_kind: kind}, %{
      counter_kind: kind
    })
  end

  defp choice(state, player_id, {:discard, pred, count}, ctx, label) do
    source = CostCandidates.source(state, ctx.source_oid)
    ids = CostCandidates.discard(state, player_id, source, pred, ctx.selected_cost_oids)
    message = "Choose #{count} card(s) to discard for #{ctx.source_name}'s #{label}."

    counted(:discard, ids, count, message, %{filter: pred}, %{
      filtered_cost?: CostEvents.filtered_discard?(pred)
    })
  end

  defp choice(state, player_id, {:tap_objects, pred, count}, ctx, label) do
    source = CostCandidates.source(state, ctx.source_oid)
    excluded = Map.get(ctx, :selected_tap_oids, MapSet.new())
    ids = CostCandidates.tap(state, player_id, source, pred, excluded)
    message = "Choose #{count} object(s) to tap for #{ctx.source_name}'s #{label}."
    counted(:tap, ids, count, message, %{filter: pred}, %{})
  end

  defp choice(state, player_id, {kind, pred, count}, ctx, label) do
    source = CostCandidates.source(state, ctx.source_oid)
    ids = CostCandidates.activation(state, player_id, source, kind, pred, ctx.selected_cost_oids)
    cost = if kind == :return_to_hand, do: :return, else: kind
    message = "Choose #{count} object(s) to #{verb(cost)} for #{ctx.source_name}'s #{label}."
    counted(cost, ids, count, message, %{filter: pred}, %{})
  end

  defp counted(kind, ids, count, message, options, meta) do
    if length(ids) < count do
      {:error, :unpayable_cost}
    else
      shared = %{cost_kind: kind, count: count, candidates: ids}
      options = Map.merge(shared, Map.merge(options, %{min: count, max: count}))
      {:ok, message, options, Map.merge(shared, meta)}
    end
  end

  @doc """
  Returns the imperative phrase used in prompt messages for a prompt
  `cost_kind` atom (`:tap`, `:sacrifice`, `:discard`, `:return`,
  `:exile_from_graveyard`, `:exile_permanent`, or `:reveal_from_hand`).
  """
  def verb(:tap), do: "tap"
  def verb(:sacrifice), do: "sacrifice"
  def verb(:discard), do: "discard"
  def verb(:return), do: "return to its owner's hand"
  def verb(:exile_from_graveyard), do: "exile from your graveyard"
  def verb(:exile_permanent), do: "exile"
  def verb(:reveal_from_hand), do: "reveal from your hand"
end
