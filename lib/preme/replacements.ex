defmodule Preme.Replacements do
  @moduledoc """
  Stage 1 of `Preme.EventPipeline`: replacement and prevention effects
  (CR 614, CR 615, CR 616).

  All patterns, modifications, and paused batch plans are closed data terms
  (never function callbacks or MFA tuples), so in-progress plans remain pure
  and serializable inside prompt continuations.

  ## Stage 1 pipeline

  Each batch is planned against the pre-batch game state (CR 614.4, CR 615.4)
  before Stage 2 executes any event:

  1. **Lowering (`lower/3`).** Events that can't happen take no non-self
     replacement effects and are dropped upfront (CR 614.17c): destroying an
     indestructible permanent (CR 702.12b), countering an uncounterable spell
     (CR 101.2), moving a departed token (CR 111.8), life gain for a lost
     player or a player who can't gain life (CR 119.7), damage to a lost
     player, creating a token copy of an instant or sorcery (CR 111.5), and
     impossible counter moves (CR 122.5). Compound move events (`PlayLand`,
     `DiscardCard`, `CounterStackObject`, `SurveilCompleted`, two-phase
     `DestroyPermanent`, and `MoveCounter`) are lowered into their underlying
     replacement-bearing sub-events and reassembled on finalization.
  2. **APNAP batch ordering (`processing_order/3`).** Lowered items are
     processed in APNAP order of the player each event affects (CR 101.4,
     CR 616.1), preserving batch order within each player. Cross-item shield
     consumption, optional life payments, and leaving-battlefield reservations
     are tracked in `Preme.Replacements.Plan` so choices are gathered for the
     whole batch before anything mutates game state.
  3. **Multi-hit prevention rounds (`damage_round/5`).** When a finite damage
     prevention shield applies to multiple simultaneous hits for the same
     affected player (CR 615.7), competing damage effects are ordered together
     and `Preme.Replacements.PreventionSplit` decides whether a
     `:choose_prevention_split` allocation prompt is required.
  4. **Per-event CR 616.1 loop (`loop/3`).** Each event is repeatedly
     classified and matched against its own rules/keyword candidates plus
     global static abilities (battlefield/command) and floating
     `Preme.ReplacementEffect` records. Each effect applies at most once per
     event (CR 614.5). Among entering replacements, copy-as-entering effects
     apply first (CR 616.1c), followed by non-spell Aura attachment
     (CR 303.4f–g); self turn-face-up replacements precede external counter
     modifiers (CR 616.1a, CR 614.15). Outer events finish before expanding
     into inner events (CR 616.1g: token counts before individual token entry,
     and unreplaced destruction before graveyard zone moves). Proven-commuting
     entry orders (`Preme.Replacements.EntryOrder`), equivalent two-way entry
     orders, and interchangeable effects (same text and modification) apply
     automatically and emit `Preme.Events.ReplacementsOrdered`; otherwise Stage
     1 pauses with a player prompt.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Combat
  alias Preme.ContinuousEffect
  alias Preme.Effects.CounterMove
  alias Preme.Effects.Myriad
  alias Preme.EventPipeline.CompoundMove
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers

  use Preme.Templates.ClauseRecorder, functions: [:modify]
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.ReplacementEffect
  alias Preme.Replacements.PreventionSplit
  alias Preme.Replacements.Devour
  alias Preme.Replacements.Plan
  alias Preme.RuleEffects
  alias Preme.Targeting
  alias Preme.Templates.CreatureTypes
  alias Preme.Zones
  require Preme.ZoneEntry, as: ZoneEntry

  @valid_colors Preme.ManaTypes.colors()

  @typedoc """
  Plain, serializable Stage 1 batch state managed by `Preme.Replacements.Plan`,
  holding lowered items, APNAP order, cross-item shield/payment reservations,
  and an optional `:pending` cursor while paused for player input.
  """
  @type plan :: map()

  @typedoc """
  Outcome of Stage 1 planning (`plan_batch/2`, `resume/4`, or
  `handle_player_departed/3`):

  - `{:done, events}` — all replacement and prevention choices for the batch
    are complete and `events` are ready for Stage 2 execution.
  - `{:choose, player_id, prompt_kind, options, plan}` — planning paused for
    `player_id` to answer `prompt_kind` with `options`; pass `plan` back to
    `resume/4` with the player's answer.
  """
  @type result ::
          {:done, [Events.event()]}
          | {:choose, term(), atom(), map(), plan()}

  # --- Public API ---

  @doc """
  Runs Stage 1 replacement and prevention planning for a simultaneous `events`
  batch against the pre-batch `state` (CR 614.4, CR 615.4, CR 616.1).

  Returns `{:done, planned_events}` when all replacements resolve without
  player input, or `{:choose, player_id, prompt_kind, options, plan}` when a
  decision is required.
  """
  @spec plan_batch(GameState.t(), [Events.event()]) :: result()
  def plan_batch(%GameState{} = state, events) when is_list(events) do
    sctx = build_ctx(state)

    items =
      events
      |> Enum.with_index()
      |> Enum.map(fn {ev, idx} -> init_item(state, sctx, ev, idx) end)

    plan = Plan.new(state, items, processing_order(state, sctx, items))

    run(state, sctx, plan)
  end

  @doc """
  Resumes a paused Stage 1 `plan` with the affected player's `answer`.

  Accepted answer shapes depend on the active prompt kind:

  - `:choose_replacement` — a candidate key from `options.candidates` (both
    single-event ordering and multi-hit damage ordering).
  - `:choose_prevention_split` — a map `%{entry_index => prevented_amount}`
    validated by `Preme.Replacements.PreventionSplit.validate/2`.
  - `:choose_creature_type` — a valid creature type string (CR 205.3m).
  - `:choose_color` — one of the five color atoms (`:W`, `:U`, `:B`, `:R`, `:G`).
  - `:choose_card_name` — a card name string present in the `:valid_card_names`
    `MapSet` passed in `opts` (omitting `:valid_card_names` returns
    `{:error, :missing_valid_card_names}`).
  - `:choose_player` — a live opponent ID from the offered players.
  - `:choose_attach` — an object ID, `{:object, oid}`, or `{:player, pid}`
    from `options.legal_targets` (CR 303.4f).
  - `:confirm_may` — a boolean for optional entry choices such as riot or
    unleash.
  - `:pay_optional_cost` — `false`/`:decline` to decline or an accepted
    payment answer to pay an optional entry life cost.
  - `:choose_objects` — a list of object IDs for devour sacrifices, optional
    reveal/return entry costs, or enter-as-copy selection (`[]` or `[oid]`).
  - `:choose_option` — a chosen attack destination for mobilize or myriad
    tokens.

  Returns `t:result/0` on a valid answer, or `{:error, reason}` when the answer
  is invalid or required validation options are missing.
  """
  @spec resume(GameState.t(), plan(), term(), keyword()) :: result() | {:error, term()}
  def resume(state, plan, answer, opts \\ [])

  def resume(
        %GameState{} = state,
        %{pending: {:prevention_split, split_meta}} = plan,
        answer,
        opts
      ) do
    sctx =
      state
      |> build_ctx()
      |> Map.put(:valid_card_names, Keyword.get(opts, :valid_card_names))

    case PreventionSplit.validate(split_meta, answer) do
      {:error, _} = err ->
        err

      {:ok, shares} ->
        plan = consume_shield(Map.delete(plan, :pending), split_meta.eff_id, shares, 0)
        run(state, sctx, plan)
    end
  end

  def resume(state, %{pending: {:damage_order, idx, keys}} = plan, answer, _opts) do
    if answer in keys do
      damage_round(state, build_ctx(state), Map.delete(plan, :pending), idx, answer)
    else
      {:error, {:invalid_replacement_choice, answer}}
    end
  end

  def resume(%GameState{} = state, %{pending: idx} = plan, answer, opts) do
    sctx =
      state
      |> build_ctx()
      |> Map.put(:valid_card_names, Keyword.get(opts, :valid_card_names))
      |> Plan.item_context(plan, idx)

    item = Map.fetch!(plan.items, idx)
    {phase, sub, item_after_pop} = pop_active_sub(item)

    case answer_pending(state, sctx, sub, answer) do
      {:error, _} = err ->
        err

      {:ok, outcome} ->
        plan = Map.delete(plan, :pending)

        case continue_item(state, sctx, item_after_pop, phase, outcome) do
          {:choose, pid, kind, opts, paused_item} ->
            {:choose, pid, kind, opts, Plan.pause(plan, idx, paused_item)}

          {:done_item, done_item} ->
            next_plan = Plan.complete(plan, idx, done_item, :normal)

            run(state, sctx, next_plan)
        end
    end
  end

  @doc """
  Updates a paused Stage 1 replacement `plan` after `departed_pid` leaves the
  game (CR 800.4a, CR 101.4).

  Preserves surviving players' already-finished items, strips any uncommitted
  pause state from the active item, drops pending sub-events whose affected
  object or player is no longer in the game (including invalid counter moves),
  and re-evaluates remaining items against the updated `state`.
  """
  @spec handle_player_departed(GameState.t(), plan(), term()) :: result()
  def handle_player_departed(
        %GameState{} = state,
        %{pending: pending} = plan,
        departed_pid
      )
      when is_tuple(pending) do
    cleaned_items = drop_departed_plan_items(state, plan.items, departed_pid)

    next_plan =
      plan
      |> Map.put(:items, cleaned_items)
      |> Map.delete(:pending)

    run(state, build_ctx(state), next_plan)
  end

  def handle_player_departed(%GameState{} = state, %{pending: idx} = plan, departed_pid) do
    # A single choice may pause several expanded tokens or leave other
    # items waiting. Clear any uncommitted pause on the active sub, then remove
    # every outstanding event for the departed player before resuming.
    cleared_items = Map.update!(plan.items, idx, &clear_active_pending_sub/1)
    items = drop_departed_plan_items(state, cleared_items, departed_pid)

    plan =
      plan
      |> Map.put(:items, items)
      |> Map.delete(:pending)

    sctx = build_ctx(state)
    item = Map.fetch!(items, idx)

    if item.finished? do
      next_plan = Plan.complete(plan, idx, item, :departure)
      run(state, sctx, next_plan)
    else
      case resume_item_after_departure(state, Plan.item_context(sctx, plan, idx), item) do
        {:choose, pid, kind, opts, paused_item} ->
          {:choose, pid, kind, opts, Plan.pause(plan, idx, paused_item)}

        {:done_item, done_item} ->
          run(state, sctx, Plan.complete(plan, idx, done_item, :departure))
      end
    end
  end

  def handle_player_departed(%GameState{} = state, plan, _departed_pid) do
    run(state, build_ctx(state), plan)
  end

  defp clear_active_pending_sub(%{subs: [sub | rest]} = item) do
    %{item | subs: [%{strip_uncommitted_applied_key(sub) | pending: nil} | rest]}
  end

  defp clear_active_pending_sub(%{subs: [], side_subs: [sub | rest]} = item) do
    %{item | side_subs: [%{strip_uncommitted_applied_key(sub) | pending: nil} | rest]}
  end

  defp clear_active_pending_sub(item), do: item

  # Called by `Preme.EventPipeline` when another player leaves the game during an
  # active Stage 1 prompt that does not require a refresh: drops waiting items
  # and sub-events belonging to the departed player without disturbing `pending`.
  @doc false
  def prune_departed_non_active(%GameState{} = state, %{items: items} = plan, departed_pid) do
    active_idx = Map.get(plan, :pending)

    cleaned_items =
      Map.new(items, fn
        {^active_idx, item} ->
          {active_idx, item}

        {idx, item} ->
          {idx, drop_departed_single_item(state, item, departed_pid)}
      end)

    plan
    |> Map.put(:items, cleaned_items)
  end

  def prune_departed_non_active(_state, plan, _departed_pid), do: plan

  # Called by `Preme.EventPipeline` on player departure to check whether the
  # currently paused sub-event's subject or staged payment objects left the game,
  # forcing a prompt refresh via `handle_player_departed/3`.
  @doc false
  def active_sub_object_departed?(%GameState{} = state, %{pending: idx, items: items})
      when is_integer(idx) do
    case Map.get(items, idx) do
      %{subs: [sub | _]} -> active_object_missing?(state, sub)
      %{subs: [], side_subs: [sub | _]} -> active_object_missing?(state, sub)
      _ -> false
    end
  end

  def active_sub_object_departed?(_state, _plan), do: false

  defp active_object_missing?(state, sub) do
    case sub do
      %{event: %{object_id: oid}} when is_integer(oid) and not is_map_key(state.objects, oid) ->
        true

      # CR 800.4a. A later choice still depends on the uncommitted payment.
      %{pending: {:entry_value, _, %{payment_events: events}, _, _}} ->
        Enum.any?(events, fn
          %Events.MoveZone{object_id: oid} ->
            not Map.has_key?(state.objects, oid)

          %Events.CardsShown{entity_ids: ids} ->
            Enum.any?(ids, fn id ->
              not Enum.any?(state.objects, fn {_, o} -> o.entity_id == id end)
            end)

          _ ->
            false
        end)

      _ ->
        false
    end
  end

  defp sub_event_departed?(
         state,
         %Events.MoveZone{object_id: oid, to: to, controller_id: ctrl},
         _pid
       ) do
    (to == :battlefield and not is_nil(ctrl) and not Player.live?(state.players, ctrl)) or
      not Map.has_key?(state.objects, oid)
  end

  defp sub_event_departed?(state, %Events.CreateToken{controller_id: ctrl}, _pid),
    do: not Player.live?(state.players, ctrl)

  defp sub_event_departed?(state, %Events.LifeChange{player_id: p}, _pid),
    do: not Player.live?(state.players, p)

  defp sub_event_departed?(state, %Events.DrawCard{player_id: p}, _pid),
    do: not Player.live?(state.players, p)

  defp sub_event_departed?(state, %Events.DiscardCard{player_id: p}, _pid),
    do: not Player.live?(state.players, p)

  defp sub_event_departed?(state, %Events.DealDamage{target: {:player, p}}, _pid),
    do: not Player.live?(state.players, p)

  defp sub_event_departed?(state, %Events.DealDamage{target: {:object, oid}}, _pid),
    do: not Map.has_key?(state.objects, oid)

  defp sub_event_departed?(state, %Events.AddCounter{object_id: oid}, _pid),
    do: not Map.has_key?(state.objects, oid)

  defp sub_event_departed?(state, %Events.AddPlayerCounter{player_id: p}, _pid),
    do: not Player.live?(state.players, p)

  defp sub_event_departed?(_state, _ev, _pid), do: false

  # --- Plan execution ---

  defp run(state, sctx, plan) do
    case Enum.find(plan.order, &(not Map.fetch!(plan.items, &1).finished?)) do
      nil ->
        {:done, finalize(state, plan)}

      idx ->
        case plan.items[idx].subs do
          [%{event: %Events.DealDamage{unpreventable?: false}} | _] when plan.size > 1 ->
            damage_round(state, sctx, plan, idx, nil)

          _ ->
            run_item(state, sctx, Plan.item_context(sctx, plan, idx), plan, idx)
        end
    end
  end

  defp run_item(state, sctx, run_sctx, plan, idx) do
    case process_item(state, run_sctx, Map.fetch!(plan.items, idx)) do
      {:done_item, item} ->
        next_plan = Plan.complete(plan, idx, item, :normal)

        run(state, sctx, next_plan)

      {:choose, pid, kind, opts, item} ->
        {:choose, pid, kind, opts, Plan.pause(plan, idx, item)}
    end
  end

  defp drop_departed_plan_items(state, items, departed_pid) do
    Map.new(items, fn {idx, item} ->
      {idx, drop_departed_single_item(state, item, departed_pid)}
    end)
  end

  defp drop_departed_single_item(state, item, departed_pid) do
    item = recheck_counter_move(state, item)

    if item.finished? do
      item
    else
      surviving = Enum.reject(item.subs, &sub_event_departed?(state, &1.event, departed_pid))

      surviving_sides =
        item
        |> Map.get(:side_subs, [])
        |> Enum.reject(&sub_event_departed?(state, &1.event, departed_pid))

      %{
        item
        | subs: surviving,
          side_subs: surviving_sides,
          finished?: surviving == [] and surviving_sides == []
      }
    end
  end

  # A concession during replacement ordering can remove either permanent.
  # Losing the recipient must also cancel the pending source removal.
  defp recheck_counter_move(state, %{lower: {:counter_move, move}} = item) do
    if CounterMove.possible?(state, move) do
      item
    else
      %{item | lower: :dropped, subs: [], side_subs: [], finished?: true}
    end
  end

  defp recheck_counter_move(_state, item), do: item

  # CR 615.7, 616.1f. While a shield spans several hits, choose an
  # effect first. Apply it to the matching hits together, then reconsider
  # the live damage. No allocation survives into another round.
  defp damage_round(state, base, plan, idx, selected) do
    ctx = Plan.item_context(base, plan, idx)
    sub = hd(plan.items[idx].subs)
    pid = affected_player(state, ctx, :damage, sub.event)

    shields =
      for %{modification: {:prevent_up_to, _}} = c <- applicable(state, ctx, :damage, sub), do: c

    hits =
      Enum.find_value(shields, fn shield ->
        matches = matching_simultaneous_damage_items(state, ctx, plan, pid, shield)
        if length(matches) > 1, do: matches
      end)

    if hits do
      candidates = damage_candidates(hits)

      chosen =
        cond do
          selected -> Enum.find(candidates, &(&1.key == selected))
          length(candidates) == 1 or exhaust_all?(hits, candidates) -> hd(candidates)
          true -> nil
        end

      if chosen do
        {key, only} =
          case chosen.key do
            {:damage, _, j, key} -> {key, j}
            key -> {key, nil}
          end

        matching =
          for {j, hit, cs} <- hits,
              is_nil(only) or j == only,
              Enum.any?(cs, &(&1.key == key)),
              do: {j, hit, Enum.reject(cs, &(&1.key == key))}

        apply_damage_effect(state, base, plan, pid, %{chosen | key: key}, matching)
      else
        opts = %{
          event: %{
            kind: :damage,
            hits: Enum.map(hits, fn {_, hit, _} -> event_summary(hit.event) end)
          },
          candidates: Enum.map(candidates, &candidate_summary/1),
          round: sub.round
        }

        {:choose, pid, :choose_replacement, opts,
         Map.put(plan, :pending, {:damage_order, idx, Enum.map(candidates, & &1.key)})}
      end
    else
      run_item(state, base, ctx, plan, idx)
    end
  end

  # A multiplier changes one hit. A shared shield allocates points across
  # hits (CR 615.7). Per-source prevention (CR 615.10) is applied separately
  # to each matching hit by apply_damage_effect.
  defp damage_candidates(hits) do
    hits
    |> Enum.flat_map(fn {j, hit, cs} ->
      Enum.map(cs, fn
        %{modification: {:multiply_amount, _}} = c ->
          Map.put(
            %{c | key: {:damage, hit.event.source_id, j, c.key}},
            :hit,
            event_summary(hit.event)
          )

        c ->
          c
      end)
    end)
    |> Enum.uniq_by(& &1.key)
    |> Enum.sort_by(fn
      %{modification: {:prevent_up_to, n}} = c -> {1, -n, cand_order(c)}
      c -> {0, 0, cand_order(c)}
    end)
  end

  # Identical coverage and enough damage to exhaust all the shields:
  # only the distribution matters, never which shield goes first.
  defp exhaust_all?(hits, candidates) do
    Enum.all?(candidates, &match?(%{modification: {:prevent_up_to, _}}, &1)) and
      Enum.all?(hits, fn {_, _, cs} -> length(cs) == length(candidates) end) and
      Enum.sum_by(candidates, & &1.remaining) <=
        Enum.sum_by(hits, fn {_, sub, _} -> sub.event.amount end)
  end

  defp apply_damage_effect(
         state,
         ctx,
         plan,
         pid,
         %{key: {:floating, id}, modification: {:prevent_up_to, _}, remaining: rem} = shield,
         hits
       ) do
    sources = if length(hits) == map_size(plan.items), do: plain_damage_sources(state, ctx)

    damage = Enum.sum_by(hits, fn {_, sub, _} -> sub.event.amount end)
    [{_, _, others} | _] = hits

    forced =
      Enum.all?(others, &match?(%{modification: {:prevent_up_to, _}}, &1)) and
        Enum.all?(hits, fn {_, _, cs} -> cs == others end) and
        rem + Enum.sum_by(others, & &1.remaining) == damage

    if not forced and PreventionSplit.decision(hits, rem, sources) == :choose do
      build_prevention_split_prompt(state, ctx, plan, pid, shield, hits)
    else
      {shares, left} =
        Enum.map_reduce(hits, rem, fn {j, sub, _}, left ->
          used = min(left, sub.event.amount)
          {{{id, j}, used}, left - used}
        end)

      run(state, ctx, consume_shield(plan, id, shares, left))
    end
  end

  defp apply_damage_effect(state, ctx, plan, _, cand, hits) do
    plan =
      Enum.reduce(hits, plan, fn {j, sub, _}, acc ->
        update_hit(acc, j, cand.key, modify(state, :damage, sub.event, cand))
      end)

    run(state, ctx, plan)
  end

  defp consume_shield(plan, id, shares, left) do
    plan = put_in(plan.shield_remaining[id], left)

    Enum.reduce(shares, plan, fn {{^id, j}, used}, acc ->
      ev = hd(acc.items[j].subs).event

      change =
        if used == ev.amount, do: :prevented, else: {:event, %{ev | amount: ev.amount - used}}

      update_hit(acc, j, {:floating, id}, change)
    end)
  end

  defp update_hit(plan, idx, key, change) do
    item = plan.items[idx]
    [sub] = item.subs

    next =
      case change do
        :prevented ->
          %{item | subs: [], done: sub.notes, finished?: true}

        {:event, ev} ->
          %{item | subs: [%{sub | event: ev, applied: [key | sub.applied], round: sub.round + 1}]}
      end

    put_in(plan.items[idx], next)
  end

  # Only use public information to prove that there are no observers.
  # Hidden cards cannot affect whether a player gets a prompt.
  defp plain_damage_sources(%{delayed_triggers: []} = state, sctx) do
    Enum.reduce_while(state.objects, %{}, fn {id, obj}, acc ->
      case {obj.zone, Map.get(sctx.chars_map, id)} do
        {:battlefield, %{abilities: [], keywords: kws} = src} ->
          key = {src.controller_id, src.types, src.subtypes, src.colors}
          if MapSet.size(kws) == 0, do: {:cont, Map.put(acc, id, key)}, else: {:halt, nil}

        _ ->
          {:halt, nil}
      end
    end)
  end

  defp plain_damage_sources(_, _), do: nil

  defp matching_simultaneous_damage_items(state, sctx, plan, pid, shield) do
    Enum.flat_map(plan.order, &matching_damage_item(state, sctx, plan, pid, shield, &1))
  end

  defp matching_damage_item(state, sctx, plan, pid, shield, j) do
    case Map.fetch!(plan.items, j) do
      %{
        finished?: false,
        subs: [%{event: %Events.DealDamage{amount: amt, unpreventable?: false} = ev} = sub_j | _]
      }
      when amt > 0 ->
        if affected_player(state, sctx, :damage, ev) == pid do
          candidates = applicable(state, sctx, :damage, sub_j)

          if Enum.any?(candidates, &(&1.key == shield.key)),
            do: [{j, sub_j, candidates}],
            else: []
        else
          []
        end

      _ ->
        []
    end
  end

  defp source_characteristics_for_split(state, sctx, %Events.DealDamage{source_id: sid})
       when is_integer(sid) do
    case Map.get(sctx.chars_map, sid) do
      %{} = chars ->
        chars

      nil ->
        case Map.get(state.lki, sid) do
          %{characteristics: %{} = chars} -> chars
          _ -> nil
        end
    end
  end

  defp source_characteristics_for_split(_state, _sctx, _ev), do: nil

  defp build_prevention_split_prompt(
         state,
         sctx,
         plan,
         pid,
         %{key: {:floating, eff_id}, remaining: rem} = shield,
         matching
       ) do
    entries =
      matching
      |> Enum.sort_by(fn {_, hit, _} -> -hit.event.amount end)
      |> Enum.with_index()
      |> Enum.map(fn {{item_idx, %{event: ev}, _}, entry_idx} ->
        src = source_characteristics_for_split(state, sctx, ev)

        keywords =
          case src do
            %{keywords: %MapSet{} = kws} -> kws |> MapSet.to_list() |> Enum.sort()
            _ -> []
          end

        %{
          index: entry_idx,
          item_idx: item_idx,
          source_object_id: ev.source_id,
          source_name: src && src.name,
          target: ev.target,
          amount: ev.amount,
          combat?: ev.combat?,
          keywords: keywords
        }
      end)

    public_entries = Enum.map(entries, &Map.delete(&1, :item_idx))
    total_to_prevent = rem

    opts = %{
      shield: candidate_summary(shield),
      remaining: rem,
      total_to_prevent: total_to_prevent,
      entries: public_entries
    }

    split_meta = %{
      eff_id: eff_id,
      player_id: pid,
      total_to_prevent: total_to_prevent,
      entries: Enum.map(entries, &Map.take(&1, [:index, :item_idx, :amount]))
    }

    {:choose, pid, :choose_prevention_split, opts,
     Map.put(plan, :pending, {:prevention_split, split_meta})}
  end

  defp pop_active_sub(%{subs: [sub | rest]} = item), do: {:primary, sub, %{item | subs: rest}}

  defp pop_active_sub(%{subs: [], side_subs: [sub | rest]} = item),
    do: {:side, sub, %{item | side_subs: rest}}

  defp resume_item_after_departure(_state, _sctx, %{subs: [], side_subs: []} = item),
    do: {:done_item, %{item | finished?: true}}

  defp resume_item_after_departure(state, sctx, item) do
    {phase, sub, item_after_pop} = pop_active_sub(item)
    # Any paused candidate choice has not yet committed. Remove its key from
    # `sub.applied` so `loop/3` re-evaluates it cleanly against the surviving board
    # (CR 800.4a). Ordering and attacking-token prompts did not add a key.
    sub = strip_uncommitted_applied_key(sub)

    outcome = loop(state, sctx, %{sub | pending: nil})
    continue_item(state, sctx, item_after_pop, phase, outcome)
  end

  defp strip_uncommitted_applied_key(%{paused_key: key} = sub) when not is_nil(key) do
    sub
    |> Map.put(:applied, List.delete(sub.applied, key))
    |> Map.delete(:paused_key)
  end

  defp strip_uncommitted_applied_key(%{pending: {:devour, _, _, _, key}} = sub) do
    %{sub | applied: List.delete(sub.applied, key)}
  end

  defp strip_uncommitted_applied_key(%{pending: {:enter_as_copy, _, _, _, %{key: key}}} = sub) do
    %{sub | applied: List.delete(sub.applied, key)}
  end

  defp strip_uncommitted_applied_key(%{pending: pending, applied: [_ | rest]} = sub)
       when is_tuple(pending) and
              elem(pending, 0) not in [:order, :mobilize_attack, :myriad_attack] do
    %{sub | applied: rest}
  end

  defp strip_uncommitted_applied_key(sub), do: sub

  defp process_item(_state, _sctx, %{subs: [], side_subs: []} = item),
    do: {:done_item, %{item | finished?: true}}

  defp process_item(state, sctx, %{subs: [sub | rest]} = item) do
    sctx = Plan.reserve_sides(sctx, item)
    continue_item(state, sctx, %{item | subs: rest}, :primary, loop(state, sctx, sub))
  end

  defp process_item(state, sctx, %{subs: [], side_subs: [s_sub | s_rest]} = item) do
    continue_item(state, sctx, %{item | side_subs: s_rest}, :side, loop(state, sctx, s_sub))
  end

  # CR 702.89a / CR 614.5: Replace the host's destruction with clearing damage
  # from the host and destroying the aura instead. Carry `sub.applied` onto the
  # aura's destruction sub-event so already-applied replacements cannot apply
  # twice, and keep the host damage clear in `side_done` so it still happens
  # even if the aura is indestructible. Both changes remain pending until the
  # batch finishes choosing replacements.
  defp continue_item(state, sctx, item, :primary, {:destroy_instead, clear, destroy, sub}) do
    {subs, lower} = lower(state, sctx, destroy)
    subs = Enum.map(subs, &%{&1 | applied: sub.applied})

    process_item(state, sctx, %{
      item
      | lower: lower,
        subs: subs ++ item.subs,
        side_done: item.side_done ++ sub.notes ++ [clear]
    })
  end

  defp continue_item(state, sctx, item, :primary, outcome) do
    case outcome do
      {:final, evs} ->
        process_item(state, sctx, %{item | done: item.done ++ evs})

      {:final_with_sides, sides, evs} ->
        enqueued_sides = Enum.map(sides, &new_sub/1)

        process_item(state, sctx, %{
          item
          | done: item.done ++ evs,
            side_subs: Map.get(item, :side_subs, []) ++ enqueued_sides
        })

      {:expand, new_subs} ->
        process_item(state, sctx, %{item | subs: new_subs ++ item.subs})

      {:choose, pid, kind, opts, pending_sub} ->
        {:choose, pid, kind, opts, %{item | subs: [pending_sub | item.subs]}}
    end
  end

  defp continue_item(state, sctx, item, :side, outcome) do
    case outcome do
      {:final, evs} ->
        process_item(state, sctx, %{item | side_done: Map.get(item, :side_done, []) ++ evs})

      {:final_with_sides, sides, evs} ->
        enqueued_sides = Enum.map(sides, &new_sub/1)

        process_item(state, sctx, %{
          item
          | side_done: Map.get(item, :side_done, []) ++ evs,
            side_subs: Map.get(item, :side_subs, []) ++ enqueued_sides
        })

      {:expand, new_subs} ->
        process_item(state, sctx, %{item | side_subs: new_subs ++ Map.get(item, :side_subs, [])})

      {:choose, pid, kind, opts, pending_sub} ->
        {:choose, pid, kind, opts,
         %{item | side_subs: [pending_sub | Map.get(item, :side_subs, [])]}}
    end
  end

  defp finalize(_state, plan) do
    item_events =
      0..(plan.size - 1)//1
      |> Enum.flat_map(fn idx ->
        item = Map.fetch!(plan.items, idx)
        cleaned_done = Enum.reject(item.done, &match?(%Events.UpdatePreventionShield{}, &1))
        {notes, done} = Enum.split_with(cleaned_done, &match?(%Events.ReplacementsOrdered{}, &1))

        primary =
          case item.lower do
            {:counter_move, move} ->
              [
                %Events.RemoveCounter{object_id: move.from, kind: move.kind, amount: 1}
                | cleaned_done
              ]

            :none ->
              cleaned_done

            :dropped ->
              []

            {:compound, original} ->
              notes ++ attach_move(original, done)

            {:surveil, original} ->
              notes ++ [%{original | moves: done}]
          end

        side_done =
          item
          |> Map.get(:side_done, [])
          |> Enum.reject(&match?(%Events.UpdatePreventionShield{}, &1))

        side_done ++ primary
      end)

    # CR 615.7: Emit one canonical UpdatePreventionShield per touched shield from the
    # final APNAP-ordered `plan.shield_remaining` so batch-index order cannot restore capacity.
    shield_updates =
      plan
      |> Map.get(:shield_remaining, %{})
      |> Enum.sort()
      |> Enum.map(fn {eff_id, rem} ->
        %Events.UpdatePreventionShield{effect_id: eff_id, remaining: rem}
      end)

    item_events ++ shield_updates
  end

  defp attach_move(original, [%Events.MoveZone{} = move]), do: [%{original | move: move}]
  defp attach_move(_original, []), do: []

  defp attach_move(_original, replacement_events) when is_list(replacement_events),
    do: replacement_events

  # CR 616.1 / CR 101.4: Process (and so ask about) events in APNAP order of the
  # player each affects; within a player, in batch order.
  defp processing_order(state, sctx, items) do
    rank =
      state
      |> GameState.apnap_order(include_lost?: true)
      |> Enum.with_index()
      |> Map.new()

    items
    |> Enum.sort_by(fn item ->
      pid =
        case item.subs do
          [sub | _] ->
            affected_player(state, sctx, classify(state, sub.event, sub.phase), sub.event)

          [] ->
            nil
        end

      {Map.get(rank, pid, map_size(rank)), item.idx}
    end)
    |> Enum.map(& &1.idx)
  end

  # --- Items and lowering ---

  defp init_item(state, sctx, ev, idx) do
    {subs, lower} = lower(state, sctx, ev)

    %{
      idx: idx,
      subs: subs,
      lower: lower,
      done: [],
      side_subs: [],
      side_done: [],
      finished?: false
    }
  end

  defp new_sub(event, phase \\ :plain),
    do: %{
      event: event,
      applied: [],
      phase: phase,
      pending: nil,
      notes: [],
      side_events: [],
      round: 0
    }

  # CR 122.5. Apply placement replacements to the recipient first.
  # The single removal waits until all ordering choices are complete.
  defp lower(state, _sctx, %Events.MoveCounter{} = move) do
    if CounterMove.possible?(state, move) do
      add = %Events.AddCounter{
        object_id: move.to,
        kind: move.kind,
        amount: 1,
        by_player_id: move.by_player_id
      }

      {[new_sub(add)], {:counter_move, move}}
    else
      {[], :dropped}
    end
  end

  defp lower(state, _sctx, %Events.PlayLand{object_id: oid} = ev) do
    if Map.has_key?(state.objects, oid),
      do: {[new_sub(CompoundMove.for_play_land(ev))], {:compound, ev}},
      else: {[], :dropped}
  end

  # CR 701.8a / CR 702.12b / CR 701.19a / CR 614.8: Two-phase destroy lowering.
  # Indestructible permanents can't be destroyed and never consume regeneration shields;
  # otherwise run `:destroy` replacements (regeneration or umbra armor) before expanding to `:zone_move`.
  defp lower(state, sctx, %Events.DestroyPermanent{object_id: oid} = ev) do
    with %GameObject{zone: :battlefield} <- Map.get(state.objects, oid),
         %{keywords: kws} <- object_chars(state, sctx, oid),
         false <- MapSet.member?(kws, :indestructible) do
      {[new_sub(ev, :destroy)], {:compound, ev}}
    else
      # CR 702.12b / CR 614.17c: an indestructible permanent can't be destroyed.
      _ -> {[], :dropped}
    end
  end

  defp lower(state, _sctx, %Events.DiscardCard{object_id: oid} = ev) do
    if Map.has_key?(state.objects, oid) do
      {[new_sub(CompoundMove.for_discard(ev))], {:compound, ev}}
    else
      {[new_sub(ev)], :none}
    end
  end

  defp lower(state, sctx, %Events.CounterStackObject{object_id: oid} = ev) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :stack, kind: kind, owner_id: owner} = obj ->
        # CR 614.17c / CR 101.2: A spell that can't be countered can't be countered, so
        # no graveyard/exile replacement effects apply to it.
        chars = object_chars(state, sctx, oid)
        rules = Map.get(sctx, :rules) || Characteristics.rule_effects(state)

        cond do
          not is_nil(chars) and RuleEffects.cant_be_countered?(rules, obj, chars) ->
            {[], :dropped}

          kind == :card ->
            {[new_sub(CompoundMove.for_counter(ev, owner))], {:compound, ev}}

          true ->
            {[new_sub(ev)], :none}
        end

      _ ->
        {[new_sub(ev)], :none}
    end
  end

  # CR 701.25a / CR 614.6: the cards a surveil puts into the graveyard move here, so a
  # replacement choice for them is asked before anything executes.
  defp lower(state, _sctx, %Events.SurveilCompleted{player_id: pid, graveyard: gy_ids} = ev)
       when is_list(gy_ids) and gy_ids != [] do
    subs =
      for oid <- gy_ids, Map.has_key?(state.objects, oid) do
        new_sub(CompoundMove.for_surveil(pid, oid))
      end

    {subs, {:surveil, ev}}
  end

  defp lower(state, sctx, %Events.MoveZone{object_id: oid, to: to_zone} = ev) do
    case Map.get(state.objects, oid) do
      %GameObject{kind: kind, zone: from_zone, owner_id: owner_id} = obj ->
        norm_to = ZoneEntry.owner_zone(to_zone, owner_id)

        # CR 111.8: A token that has left the battlefield can't move to another zone.
        if ZoneEntry.departed_token(kind, from_zone, norm_to) do
          {[], :dropped}
        else
          normalized = %{ev | to: norm_to}

          case Preme.EventPipeline.Entry.check(
                 state,
                 obj,
                 normalized,
                 &object_chars(state, sctx, &1)
               ) do
            :drop -> {[], :dropped}
            move -> {[new_sub(move)], :none}
          end
        end

      _ ->
        {[new_sub(ev)], :none}
    end
  end

  defp lower(state, sctx, %Events.LifeChange{player_id: pid, delta: d} = ev)
       when is_integer(d) and d > 0 do
    # CR 119.7 / CR 614.17c / CR 800.4a: A lost player or a player who can't gain life
    # can't have non-self replacement effects replace a life-gain event.
    rules = Map.get(sctx, :rules) || Characteristics.rule_effects(state)

    if not player_lost?(state, pid) and RuleEffects.can_gain_life?(rules, pid) do
      {[new_sub(ev)], :none}
    else
      {[], :dropped}
    end
  end

  # CR 800.4a: A player who has left the game can't be dealt damage.
  defp lower(state, _sctx, %Events.DealDamage{target: {:player, pid}} = ev) do
    if player_lost?(state, pid) do
      {[], :dropped}
    else
      {[new_sub(ev)], :none}
    end
  end

  # CR 111.5 / CR 800.4a: A token copy of an instant/sorcery or a token for a lost player
  # can't be created.
  defp lower(state, _sctx, %Events.CreateToken{controller_id: ctrl, token_def: td} = ev) do
    types = if is_map(td), do: Map.get(td, :types, []), else: []

    if player_lost?(state, ctrl) or :instant in types or :sorcery in types do
      {[], :dropped}
    else
      {[new_sub(ev, :outer)], :none}
    end
  end

  defp lower(_state, _sctx, ev), do: {[new_sub(ev)], :none}

  defp player_lost?(state, pid) do
    Player.lost?(state.players, pid)
  end

  # --- The CR 616.1 loop for one event ---

  defp loop(state, sctx, sub) do
    sub = Map.delete(sub, :paused_key)

    case classify(state, sub.event, sub.phase) do
      :none -> {:final, sub.notes ++ [sub.event]}
      kind -> step_candidates(state, sctx, sub, kind, applicable(state, sctx, kind, sub))
    end
  end

  defp step_candidates(state, _sctx, sub, kind, []), do: finish_sub(state, sub, kind)

  defp step_candidates(state, sctx, sub, kind, [single]),
    do: apply_candidate(state, sctx, sub, kind, single)

  defp step_candidates(state, sctx, sub, :enter, many) do
    pid = affected_player(state, sctx, :enter, sub.event)
    # A counter addition can enable a third effect between two additions.
    # Probe applicability on the prospective entrant, not the whole board.
    # Supported counter filters test presence. A future threshold filter
    # needs the actual reachable counts instead of this presence probe.
    newly_enabled = fn kinds ->
      counters =
        Enum.reduce(kinds, sub.event.enters_with_counters || %{}, &Map.put_new(&2, &1, 1))

      probe = %{sub | event: %{sub.event | enters_with_counters: counters}}

      Enum.any?(applicable(state, sctx, :enter, probe), fn c ->
        not Enum.any?(many, &(&1.key == c.key))
      end)
    end

    case Preme.Replacements.EntryOrder.independent(
           # Put the entrant's own type choice before a commuting doubler.
           # Rechecking subtypes can enable another counter addition.
           Enum.sort_by(many, &cand_order/1),
           newly_enabled
         ) do
      nil ->
        if interchangeable?(many) or equivalent_final_orders?(state, sctx, sub, many) do
          apply_interchangeable_candidate(state, sctx, sub, :enter, pid, many)
        else
          prompt_replacement_order(sub, pid, many)
        end

      chosen ->
        apply_ordered(state, sctx, sub, :enter, pid, many, chosen)
    end
  end

  defp step_candidates(state, sctx, sub, kind, many) do
    pid = affected_player(state, sctx, kind, sub.event)

    if interchangeable?(many) do
      apply_interchangeable_candidate(state, sctx, sub, kind, pid, many)
    else
      prompt_replacement_order(sub, pid, many)
    end
  end

  # Two writes to the same counters can still agree for these amounts
  # (e.g. doubling and halving an even number). Compare actual transitions
  # only when both orders are forced after the first decision.
  defp equivalent_final_orders?(state, ctx, sub, [a, b]) do
    with {:ok, left} <- final_entry(state, ctx, sub, a, b),
         {:ok, ^left} <- final_entry(state, ctx, sub, b, a) do
      true
    else
      _ -> false
    end
  end

  defp equivalent_final_orders?(_, _, _, _), do: false

  defp final_entry(state, ctx, sub, first, second) do
    with {:event, ev} <- modify(state, :enter, sub.event, first),
         next = %{sub | event: ev, applied: [first.key | sub.applied]},
         [^second] <- applicable(state, ctx, :enter, next),
         {:event, final} <- modify(state, :enter, ev, second) do
      {:ok, final}
    else
      _ -> :unknown
    end
  end

  defp apply_interchangeable_candidate(state, sctx, sub, kind, pid, many) do
    apply_ordered(state, sctx, sub, kind, pid, many, Enum.min_by(many, &cand_order/1))
  end

  defp apply_ordered(state, sctx, sub, kind, pid, many, chosen) do
    note = %Events.ReplacementsOrdered{
      player_id: pid,
      event: event_summary(sub.event),
      candidates: Enum.map(many, &candidate_summary/1),
      applied: chosen.key
    }

    apply_candidate(state, sctx, %{sub | notes: sub.notes ++ [note]}, kind, chosen)
  end

  defp prompt_replacement_order(sub, pid, many) do
    ids = Enum.map(many, & &1.key)

    opts = %{
      event: event_summary(sub.event),
      candidates: Enum.map(many, &candidate_summary/1),
      round: sub.round
    }

    {:choose, pid, :choose_replacement, opts, %{sub | pending: {:order, ids}}}
  end

  # CR 616.1g: once the count of tokens is final, each token enters separately (so
  # each makes its own "as enters" choices).
  defp finish_sub(
         _state,
         %{phase: :outer, event: %Events.CreateToken{amount: n} = ev} = sub,
         :tokens
       ) do
    if is_integer(n) and n > 0 do
      [first | rest] = Enum.map(1..n, fn _ -> new_sub(%{ev | amount: 1}, :enter) end)
      {:expand, [%{first | notes: sub.notes} | rest]}
    else
      {:final, sub.notes}
    end
  end

  # CR 701.8a / CR 701.19a: An unreplaced destruction proceeds to move to owner's graveyard
  # (where `:zone_move` replacements, such as exile instead of the graveyard, apply).
  defp finish_sub(
         state,
         %{phase: :destroy, event: %Events.DestroyPermanent{object_id: oid} = ev} = sub,
         :destroy
       ) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield, owner_id: owner} ->
        move = CompoundMove.for_destroy(ev, owner)
        {:expand, [%{new_sub(move) | notes: sub.notes}]}

      _ ->
        {:final, sub.notes}
    end
  end

  # CR 508.4, CR 702.181: Choose each attacking token's defender independently,
  # including additional tokens created by a token multiplier.
  defp finish_sub(
         state,
         %{event: %Events.CreateToken{enters_attacking: :mobilize} = ev} = sub,
         :enter
       ) do
    case Combat.valid_attack_targets(state, ev.controller_id, Characteristics.all(state)) do
      [] ->
        finish_attacking_token(state, sub, nil, nil)

      [only] ->
        finish_mobilize(state, sub, only)

      choices ->
        opts = %{reason: :mobilize_attack, options: choices}

        {:choose, ev.controller_id, :choose_option, opts,
         %{sub | pending: {:mobilize_attack, choices}}}
    end
  end

  # CR 508.4, 702.116. The outer count has been replaced. Choose for
  # each resulting token here, before executing any part of the batch.
  defp finish_sub(
         state,
         %{event: %Events.CreateToken{enters_attacking: {:myriad, pid}} = ev} = sub,
         :enter
       ) do
    case Myriad.destinations(state, pid) do
      [] ->
        finish_attacking_token(state, sub, nil, pid)

      [only] ->
        finish_attacking_token(state, sub, only, pid)

      choices ->
        opts = %{reason: :myriad_attack, opponent_id: pid, options: choices}

        {:choose, ev.controller_id, :choose_option, opts,
         %{sub | pending: {:myriad_attack, pid, choices}}}
    end
  end

  defp finish_sub(_state, %{side_events: [_ | _] = sides} = sub, _kind),
    do: {:final_with_sides, sides, sub.notes ++ [sub.event]}

  defp finish_sub(_state, sub, _kind), do: {:final, sub.notes ++ [sub.event]}

  defp finish_mobilize(state, sub, target) do
    defender =
      case target do
        {:player, pid} -> pid
        {:object, oid} -> Characteristics.get!(state, oid).controller_id
      end

    finish_attacking_token(state, sub, target, defender)
  end

  defp finish_attacking_token(state, sub, target, defender) do
    event = %{sub.event | enters_attacking: {target, defender}}
    finish_sub(state, %{sub | event: event, pending: nil}, :enter)
  end

  defp answer_pending(state, sctx, %{pending: {:devour, _, _, _, _}} = sub, answer) do
    with {:ok, chosen} <- Devour.choose(state, sub, answer) do
      {:ok, loop(state, sctx, chosen)}
    end
  end

  defp answer_pending(state, _sctx, %{pending: {:mobilize_attack, choices}} = sub, answer) do
    if answer in choices do
      {:ok, finish_mobilize(state, sub, answer)}
    else
      {:error, :invalid_option_choice}
    end
  end

  defp answer_pending(state, _sctx, %{pending: {:myriad_attack, pid, choices}} = sub, answer) do
    if answer in choices do
      {:ok, finish_attacking_token(state, sub, answer, pid)}
    else
      {:error, :invalid_option_choice}
    end
  end

  defp answer_pending(state, sctx, %{pending: {:order, ids}} = sub, answer) do
    kind = classify(state, sub.event, sub.phase)

    with true <- answer in ids,
         %{} = cand <- Enum.find(applicable(state, sctx, kind, sub), &(&1.key == answer)) do
      {:ok, apply_candidate(state, sctx, %{sub | pending: nil, round: sub.round + 1}, kind, cand)}
    else
      _ -> {:error, {:invalid_replacement_choice, answer}}
    end
  end

  # CR 614.12a. Resume this paragraph before reconsidering other effects.
  defp answer_pending(state, ctx, %{pending: {:entry_value, kind, cand, ev, rest}} = sub, answer) do
    cond do
      kind == :creature_type and not (is_binary(answer) and CreatureTypes.member?(answer)) ->
        {:error, {:invalid_creature_type, answer}}

      kind == :color and answer not in @valid_colors ->
        {:error, {:invalid_color_choice, answer}}

      true ->
        chosen = %{ev | choices: Map.put(ev.choices || %{}, kind, answer)}
        resume_entry(state, ctx, sub, cand, chosen, rest)
    end
  end

  # CR 614.12a / CR 201.4a: Choose any valid traditional Magic card name.
  # Callers must pass `valid_card_names:` (or `card_store:`) to
  # `Engine.handle_action/4`; omitting it fails explicitly instead of silently
  # narrowing CR 201.4a to cards currently in `state.objects`.
  defp answer_pending(
         state,
         %{valid_card_names: %MapSet{} = names} = sctx,
         %{pending: {:value, :card_name}} = sub,
         answer
       ) do
    if is_binary(answer) and MapSet.member?(names, answer) do
      chosen = %{sub.event | choices: Map.put(sub.event.choices || %{}, :card_name, answer)}
      {:ok, loop(state, sctx, %{sub | event: chosen, pending: nil})}
    else
      {:error, {:invalid_card_name, answer}}
    end
  end

  defp answer_pending(_state, _sctx, %{pending: {:value, :card_name}}, _answer) do
    {:error, :missing_valid_card_names}
  end

  # Multiplayer opponent selection before looking at that opponent's hand and
  # choosing a card name.
  defp answer_pending(
         state,
         _sctx,
         %{pending: {:look_hand_opponent, ctrl, opponents, src_eid}} = sub,
         answer
       ) do
    if answer in opponents and match?(%{lost?: false}, Map.get(state.players, answer)) do
      {:ok, build_choose_card_name_prompt(state, sub, ctrl, answer, src_eid)}
    else
      {:error, {:invalid_player_choice, answer}}
    end
  end

  # CR 303.4f: Non-spell Aura attachment choice (bypasses hexproof/shroud, respects protection).
  defp answer_pending(state, sctx, %{pending: {:attach, candidates}} = sub, answer) do
    host_ref =
      case answer do
        {:object, oid} when is_integer(oid) -> {:object, oid}
        {:player, pid} -> {:player, pid}
        oid when is_integer(oid) -> {:object, oid}
        _ -> nil
      end

    if host_ref != nil and host_ref in candidates do
      attached_to =
        case host_ref do
          {:object, oid} -> oid
          {:player, pid} -> {:player, pid}
        end

      ev = %{sub.event | attached_to: attached_to}
      {:ok, loop(state, sctx, %{sub | event: ev, pending: nil})}
    else
      {:error, :illegal_attachment_target}
    end
  end

  defp answer_pending(state, ctx, %{pending: {:entry_offer, cand, ids}} = sub, answer) do
    {:optional, decision, yes, no} = cand.modification

    with {:ok, paid?, events} <- answer_entry_offer(state, cand, decision, ids, answer) do
      # A choice in the selected branch can still pause or be restarted
      # after a departure. Commit the payment only with the whole paragraph.
      cand = Map.put(cand, :payment_events, events)
      resume_entry(state, ctx, sub, cand, sub.event, if(paid?, do: yes, else: no))
    else
      :waived -> resume_entry(state, ctx, sub, cand, sub.event, [])
      {:error, _} = error -> error
    end
  end

  # CR 616.1c / CR 707.5 / CR 707.9: "You may have {SELF} enter as a copy of ..."
  defp answer_pending(
         state,
         sctx,
         %{pending: {:enter_as_copy, _pid, candidates, copy_exceptions, cand}} = sub,
         answer
       )
       when is_list(answer) do
    case answer do
      [] ->
        {:ok, loop(state, sctx, %{sub | pending: nil})}

      [chosen_oid] ->
        if chosen_oid in candidates do
          updated_ev =
            apply_chosen_copy_to_event(state, sub.event, chosen_oid, copy_exceptions, cand)

          {:ok, loop(state, sctx, %{sub | event: updated_ev, pending: nil})}
        else
          {:error, {:invalid_object_choice, answer}}
        end

      _ ->
        {:error, {:invalid_object_choice, answer}}
    end
  end

  defp answer_pending(
         _state,
         _sctx,
         %{pending: {:enter_as_copy, _, _, _, _}},
         answer
       ) do
    {:error, {:invalid_object_choice, answer}}
  end

  defp answer_pending(_state, _sctx, _sub, answer),
    do: {:error, {:no_pending_replacement, answer}}

  defp apply_chosen_copy_to_event(
         state,
         %Events.MoveZone{} = ev,
         chosen_oid,
         copy_exceptions,
         cand
       ) do
    final_base = chosen_copy_base(state, chosen_oid, copy_exceptions, cand)

    copy_gen = Events.MoveZone.meta(ev, :copy_generation, 0)

    next_meta =
      ev.meta
      |> Map.put(:copy_base, final_base)
      |> Map.put(:copy_generation, copy_gen + 1)

    # CR 107.3m. Copied entry abilities use X from the resolving spell.
    # CR 607.5, 707.7. Copied keyword instances are new abilities even
    # if their line numbers coincide with the original spell's payments.
    %{ev | meta: Map.delete(next_meta, :entry_copy_payments)}
  end

  defp apply_chosen_copy_to_event(
         state,
         %Events.CreateToken{} = ev,
         chosen_oid,
         copy_exceptions,
         cand
       ) do
    final_base = chosen_copy_base(state, chosen_oid, copy_exceptions, cand)

    %{ev | token_def: final_base, copy_generation: ev.copy_generation + 1}
  end

  defp chosen_copy_base(state, chosen_oid, copy_exceptions, cand) do
    copied = Layers.copiable_values(state, chosen_oid)

    if is_struct(copied, Preme.CardDefinition) do
      Layers.apply_copy_exceptions(copied, copy_exceptions,
        source_object_id: cand.source_object_id,
        source_entity_id: cand.source_entity_id,
        line: cand.line || 1
      )
    else
      copied
    end
  end

  defp build_replacement_return_event(state, ret_oid) do
    ret_obj = Map.fetch!(state.objects, ret_oid)

    %Events.MoveZone{
      object_id: ret_oid,
      to: {:hand, ret_obj.owner_id},
      controller_id: ret_obj.owner_id,
      reason: :replacement,
      position: :bottom
    }
  end

  defp resume_entry(state, ctx, sub, cand, ev, parts) do
    result = entry_parts(state, ev, cand, parts)

    sub =
      case result do
        {:event, _} -> %{sub | side_events: sub.side_events ++ Map.get(cand, :payment_events, [])}
        _ -> sub
      end

    {:ok, handle_modification(state, ctx, %{sub | pending: nil}, cand, result)}
  end

  defp answer_entry_offer(_, _, choice, _, answer) when choice in [:riot, :unleash] do
    if is_boolean(answer), do: {:ok, answer, []}, else: {:error, {:invalid_may_answer, answer}}
  end

  defp answer_entry_offer(state, %{controller_id: pid}, {:pay_life, n}, _, answer) do
    cond do
      answer in [false, :decline] ->
        {:ok, false, []}

      accept_optional_life_payment?(answer) ->
        life = state.players[pid].life

        {:ok, true,
         [%Events.LifeChange{player_id: pid, delta: -n, new_life: life - n, reason: :cost}]}

      true ->
        {:error, {:invalid_optional_cost_answer, answer}}
    end
  end

  defp answer_entry_offer(state, cand, {:reveal, _, control}, _, []) do
    if controls_matching_permanent?(state, cand.controller_id, control, cand.source_object_id),
      do: :waived,
      else: {:ok, false, []}
  end

  defp answer_entry_offer(_, _, {:return, _}, _, []), do: {:ok, false, []}

  defp answer_entry_offer(state, _, cost, ids, [oid] = answer) do
    if oid in ids do
      event =
        case cost do
          {:return, _} ->
            build_replacement_return_event(state, oid)

          {:reveal, _, _} ->
            %Events.CardsShown{
              entity_ids: [state.objects[oid].entity_id],
              viewers: state.turn_order,
              reason: :reveal,
              from_library?: false
            }
        end

      {:ok, true, [event]}
    else
      {:error, {:invalid_object_choice, answer}}
    end
  end

  defp answer_entry_offer(_, _, _, _, answer), do: {:error, {:invalid_object_choice, answer}}

  defp accept_optional_life_payment?(%{pay: pay}) when is_map(pay) and map_size(pay) == 0,
    do: true

  defp accept_optional_life_payment?(map) when is_map(map) and map_size(map) == 0, do: true

  defp accept_optional_life_payment?(answer),
    do: match?({:ok, _}, Preme.Stack.PaymentAnswer.auto_policy(answer, true))

  # Bind the haste grant to the entering object as a permanent Layer 6 effect.
  # It is neither copiable nor tied to control of the permanent or continued
  # presence of riot.
  defp grant_haste(ev) do
    haste = %ContinuousEffect{
      id: nil,
      timestamp: nil,
      controller_id: ev.controller_id,
      duration: :permanent,
      modifications: [{:layer6, {:grant_keyword, :haste}}]
    }

    Map.update(ev, :entering_effects, [haste], &(&1 ++ [haste]))
  end

  defp apply_candidate(state, sctx, sub, kind, cand) do
    sub = %{sub | applied: [cand.key | sub.applied]}

    cand =
      cand
      |> Map.put(:reserved_life_paid, Map.get(sctx, :reserved_life_paid, %{}))
      |> Map.put(
        :reserved_return_oids,
        Plan.reserve_moves(Map.get(sctx, :reserved_return_oids, MapSet.new()), sub.side_events)
      )

    case handle_modification(state, sctx, sub, cand, modify(state, kind, sub.event, cand)) do
      {:choose, pid, prompt_kind, opts, paused_sub} ->
        {:choose, pid, prompt_kind, opts, Map.put(paused_sub, :paused_key, cand.key)}

      other ->
        other
    end
  end

  defp handle_modification(state, sctx, sub, _cand, {:event, ev}),
    do: loop(state, sctx, %{sub | event: ev})

  defp handle_modification(_state, _sctx, sub, _cand, :prevented),
    do: {:final, sub.notes}

  defp handle_modification(_state, _sctx, sub, _cand, {:prevented_with_notes, extra_notes}),
    do: {:final, sub.notes ++ extra_notes}

  defp handle_modification(state, sctx, sub, _cand, {:event_with_notes, ev, extra_notes}),
    do: loop(state, sctx, %{sub | event: ev, notes: sub.notes ++ extra_notes})

  defp handle_modification(_state, _sctx, sub, _cand, {:destroy_instead, clear, destroy}),
    do: {:destroy_instead, clear, destroy, sub}

  defp handle_modification(_state, _sctx, sub, _cand, {:instead, evs}),
    do: {:final, sub.notes ++ evs}

  defp handle_modification(_, _, sub, cand, {:entry_value, kind, ev, rest}) do
    opts = %{object_id: entering_object_id(ev), source_entity_id: cand.source_entity_id}
    pending = {:entry_value, kind, cand, ev, rest}
    {:choose, cand.controller_id, value_prompt_kind(kind), opts, %{sub | pending: pending}}
  end

  defp handle_modification(_, _, sub, cand, {:entry_offer, kind, opts, ids}) do
    opts = Map.merge(opts, Map.take(cand, [:source_object_id, :source_entity_id, :source_name]))
    {:choose, cand.controller_id, kind, opts, %{sub | pending: {:entry_offer, cand, ids}}}
  end

  defp handle_modification(
         _state,
         _sctx,
         sub,
         cand,
         {:choose_enter_as_copy, pid, candidates, copy_exceptions}
       ) do
    opts = %{
      candidates: candidates,
      min: 0,
      max: 1,
      reason: :enter_as_copy,
      source_object_id: cand.source_object_id,
      source_entity_id: cand.source_entity_id,
      source_name: cand.source_name
    }

    {:choose, pid, :choose_objects, opts,
     %{sub | pending: {:enter_as_copy, pid, candidates, copy_exceptions, cand}}}
  end

  defp handle_modification(_state, _sctx, sub, cand, {:choose_devour, n, candidates}),
    do: Devour.prompt(sub, cand, n, candidates)

  defp handle_modification(_state, _sctx, sub, cand, {:choose_attach, pid, oid, eid, candidates}) do
    opts = %{
      aura_object_id: oid,
      aura_entity_id: eid,
      aura_name: cand.source_name || "",
      legal_targets: candidates
    }

    {:choose, pid, :choose_attach, opts, %{sub | pending: {:attach, candidates}}}
  end

  defp handle_modification(state, _sctx, sub, cand, {:look_hand_and_choose_name, pid, []}) do
    build_choose_card_name_prompt(state, sub, pid, nil, cand.source_entity_id)
  end

  defp handle_modification(state, _sctx, sub, cand, {:look_hand_and_choose_name, pid, [only_opp]}) do
    build_choose_card_name_prompt(state, sub, pid, only_opp, cand.source_entity_id)
  end

  defp handle_modification(_state, _sctx, sub, cand, {:look_hand_and_choose_name, pid, many}) do
    opts = %{players: many, reason: :look_hand}

    {:choose, pid, :choose_player, opts,
     %{sub | pending: {:look_hand_opponent, pid, many, cand.source_entity_id}}}
  end

  defp value_prompt_kind(:color), do: :choose_color
  defp value_prompt_kind(:creature_type), do: :choose_creature_type

  defp build_choose_card_name_prompt(state, sub, ctrl, opp_pid, src_eid) do
    {hand_oids, side_events} =
      if is_nil(opp_pid) do
        {[], []}
      else
        oids = Zones.ids(state, {:hand, opp_pid})
        eids = Enum.map(oids, &Map.fetch!(state.objects, &1).entity_id)

        evs =
          if eids != [] do
            [%Events.CardsShown{entity_ids: eids, viewers: [ctrl], reason: :look}]
          else
            []
          end

        {oids, evs}
      end

    opts = %{
      object_id: entering_object_id(sub.event),
      source_entity_id: src_eid,
      looked_hand: hand_oids,
      looked_player: opp_pid,
      side_events: side_events
    }

    {:choose, ctrl, :choose_card_name, opts, %{sub | pending: {:value, :card_name}}}
  end

  # --- Classification ---

  defp classify(_state, %Events.DealDamage{amount: amt}, _phase) when is_integer(amt) and amt > 0,
    do: :damage

  defp classify(_state, %Events.LifeChange{delta: d}, _phase) when is_integer(d) and d > 0,
    do: :life_gain

  defp classify(_state, %Events.CreateToken{}, :outer), do: :tokens
  defp classify(_state, %Events.CreateToken{}, :enter), do: :enter
  defp classify(_state, %Events.DestroyPermanent{}, :destroy), do: :destroy

  defp classify(state, %Events.MoveZone{object_id: oid, to: to}, _phase) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: zone} when zone != to and to == :battlefield -> :enter
      %GameObject{zone: zone} when zone != to -> :zone_move
      _ -> :none
    end
  end

  # CR 122.6: Classify all positive AddCounter events so both effect-only
  # (`{:put_counters, _}`) and any-source (`{:put_counters_by, _, _, _}`)
  # counter replacements can evaluate them.
  defp classify(_state, %Events.AddCounter{amount: amt}, _phase)
       when is_integer(amt) and amt > 0,
       do: :counters

  defp classify(_state, %Events.AddPlayerCounter{amount: amt}, _phase)
       when is_integer(amt) and amt > 0,
       do: :player_counters

  defp classify(_state, %Events.UntapPermanent{}, _phase), do: :untap

  defp classify(_state, %Events.Explore{count: c}, _phase) when is_integer(c) and c > 0,
    do: :explore

  defp classify(state, %Events.TurnedFaceUp{object_id: oid}, _phase) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield, face_down?: true} -> :turn_face_up
      _ -> :none
    end
  end

  defp classify(_state, _event, _phase), do: :none

  # --- Candidates ---

  # Static replacement abilities of permanents (from current characteristics, so a
  # permanent that lost its abilities has none) and floating effects. Entering
  # objects' own "enters" abilities and rules-defined effects are added per event.
  defp build_ctx(state) do
    if global_sources?(state) do
      %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)

      statics =
        for oid <- Zones.ids(state, :battlefield) ++ Zones.ids(state, :command),
            %GameObject{} = obj <- [Map.get(state.objects, oid)],
            zk = zone_kind(obj.zone),
            %{abilities: abilities} = chars <- [Map.get(chars_map, oid)],
            ab <- abilities,
            global_replacement?(ab),
            Characteristics.functions_in_zone?(ab, zk),
            not self_zone_move_replacement?(ab) do
          %{
            key: {:static, oid, ab.id},
            kind: ab.kind,
            controller_id: chars.controller_id,
            source_object_id: oid,
            source_entity_id: obj.entity_id,
            source_name: chars.name,
            line: Map.get(ab, :line),
            text: Map.get(ab, :text),
            timestamp: obj.timestamp,
            pattern: ab.pattern,
            modification: ab.modification,
            affected: nil
          }
        end

      floating =
        Enum.map(state.replacement_effects, fn %ReplacementEffect{} = eff ->
          %{
            key: {:floating, eff.id},
            kind: eff.kind,
            controller_id: eff.controller_id,
            source_object_id: eff.source_object_id,
            source_entity_id: eff.source_entity_id,
            source_name: eff.source_name,
            line: eff.line,
            text: eff.text,
            timestamp: eff.timestamp,
            pattern: eff.pattern,
            modification: eff.modification,
            remaining: eff.remaining,
            affected: eff.affected_object_ids
          }
        end)

      %{global: statics ++ floating, chars_map: chars_map, rules: rules}
    else
      %{global: [], chars_map: nil, rules: nil}
    end
  end

  defp umbra_armor_line(%{kind: :keyword, keywords: kws, line: line}) do
    if :umbra_armor in kws, do: line
  end

  defp umbra_armor_line(_), do: nil

  defp self_zone_move_replacement?(%{pattern: {:zone_move, %{object: :self}}}), do: true
  defp self_zone_move_replacement?(%{pattern: {:discard, %{object: :self}}}), do: true
  defp self_zone_move_replacement?(_), do: false

  defp global_sources?(%GameState{replacement_effects: [_ | _]}), do: true
  defp global_sources?(%GameState{continuous_effects: [_ | _]}), do: true

  defp global_sources?(state) do
    Enum.any?(
      Zones.ids(state, :battlefield) ++ Zones.ids(state, :command),
      &object_has_global_source?(Map.get(state.objects, &1))
    )
  end

  defp object_has_global_source?(%GameObject{} = obj) do
    case GameObject.effective_copy_base(obj) do
      %{abilities: abs} when is_list(abs) -> Enum.any?(abs, &global_replacement_or_grant?/1)
      _ -> false
    end
  end

  defp object_has_global_source?(_), do: false

  defp global_replacement_or_grant?(%{kind: :static, modifications: mods}) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer6, {:grant_ability, granted}} -> global_replacement?(granted)
      _ -> false
    end)
  end

  defp global_replacement_or_grant?(%{kind: :static_group, statics: statics})
       when is_list(statics) do
    Enum.any?(statics, &global_replacement_or_grant?/1)
  end

  defp global_replacement_or_grant?(ab), do: global_replacement?(ab)

  defp global_replacement?(%{kind: kind, pattern: _, modification: _})
       when kind in [:replacement, :prevention],
       do: true

  defp global_replacement?(_), do: false

  defp applicable(state, sctx, kind, sub) do
    cands =
      (own_candidates(state, kind, sub.event) ++ sctx.global)
      |> Enum.reject(&(&1.key in sub.applied))
      |> Enum.map(&refresh_shield_candidate(sctx, &1))
      |> Enum.filter(&matches?(state, sctx, &1, kind, sub.event))
      |> prepare_entry_choices(state, sctx, kind, sub)

    # CR 616.1c: Copy-as-entering replacement effects apply first among entering
    # replacements, before CR 303.4f–g Aura attachment and other ETB replacements.
    # CR 303.4f–g: Non-spell Aura attachment is decided next (if no legal host exists,
    # the Aura stays in its prior zone or, if on the stack, moves to owner's graveyard).
    # CR 616.1a / CR 614.15: Self-replacements on turning face up apply before external
    # counter replacements so effects that add or double counters see the combined counters once.
    copy_cands =
      if kind == :enter do
        Enum.filter(cands, &match?(%{modification: {:enter_as_copy, _, _, _}}, &1))
      else
        []
      end

    cond do
      copy_cands != [] ->
        copy_cands

      aura_cand = Enum.find(cands, &(&1.key == {:rule, :aura_attach})) ->
        [aura_cand]

      true ->
        prioritize_self_turn_face_up(kind, cands)
    end
  end

  # Do not ask the player to order a sacrifice that cannot happen.
  defp prepare_entry_choices(cands, state, sctx, :enter, sub) do
    Enum.flat_map(cands, fn
      %{modification: {:devour, _}, controller_id: pid} = cand ->
        reserved = Plan.reserve_moves(sctx.reserved_return_oids, sub.side_events)

        case Devour.candidates(state, pid, reserved) do
          [] -> []
          ids -> [Map.put(cand, :devour_candidates, ids)]
        end

      %{pattern: {:enters, pred}, modification: parts} = cand
      when pred != :self and is_list(parts) ->
        # Other permanents use the same amounts as self-entry effects.
        case resolve_parts(parts, state, sub.event, cand) do
          [] -> []
          resolved -> [%{cand | modification: resolved}]
        end

      cand ->
        [cand]
    end)
  end

  defp prepare_entry_choices(cands, _, _, _, _), do: cands

  defp prioritize_self_turn_face_up(:turn_face_up, cands) do
    case Enum.filter(cands, &(&1.pattern == {:turn_face_up, :self})) do
      [] -> cands
      self_cands -> self_cands
    end
  end

  defp prioritize_self_turn_face_up(_kind, cands), do: cands

  defp refresh_shield_candidate(
         sctx,
         %{key: {:floating, eff_id}, modification: {:prevent_up_to, _}} = cand
       ) do
    rem = Map.get(Map.get(sctx, :shield_remaining, %{}), eff_id, Map.get(cand, :remaining))

    if is_integer(rem) do
      %{cand | remaining: rem, modification: {:prevent_up_to, rem}}
    else
      cand
    end
  end

  defp refresh_shield_candidate(_sctx, cand), do: cand

  # CR 614.1c–d / CR 614.12 / CR 303.4f–g: entering object's own "enters" abilities,
  # planeswalker loyalty (CR 306.5b), battle defense (CR 310.4b), and non-spell Aura attachment.
  defp own_candidates(state, :enter, ev) do
    info = entering_info(state, ev)

    aura_attach_candidates(state, ev, info) ++
      entering_ability_candidates(state, ev, info) ++
      planeswalker_loyalty_candidates(info) ++
      battle_defense_candidates(info)
  end

  # CR 702.37b / CR 708.11: Megamorph's +1/+1 counter and "As {SELF} is turned face up"
  # self-replacements evaluated against the permanent's hypothetical face-up characteristics.
  defp own_candidates(state, :turn_face_up, %Events.TurnedFaceUp{} = ev) do
    case prospective_face_up(state, ev) do
      {hyp_state, hyp_obj, hyp_chars} ->
        megamorph_turn_face_up_candidates(ev, hyp_obj, hyp_chars) ++
          self_turn_face_up_ability_candidates(hyp_state, ev, hyp_obj, hyp_chars)

      nil ->
        []
    end
  end

  # CR 702.16e / CR 702.16j: Protection prevents all damage that would be dealt to the
  # protected permanent on the battlefield by sources with the protected quality
  # (competing in CR 616.1 replacement/prevention order).
  defp own_candidates(state, :damage, %Events.DealDamage{target: {:object, oid}}) do
    with %GameObject{zone: :battlefield} = obj <- Map.get(state.objects, oid),
         {:ok, chars} <- Characteristics.get(state, oid),
         true <- Characteristics.has_protection_keyword?(chars.keywords) do
      text =
        if MapSet.member?(chars.keywords, {:protection, :everything}),
          do: "Protection from everything",
          else: "Protection"

      [
        %{
          key: {:rule, {:protection, oid}},
          kind: :prevention,
          controller_id: chars.controller_id,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: chars.name,
          line: protection_from_everything_line(chars.abilities),
          text: text,
          timestamp: obj.timestamp,
          pattern: {:protection_damage, chars.keywords},
          modification: :prevent,
          affected: nil
        }
      ]
    else
      _ -> []
    end
  end

  # CR 702.16e: Protection on a player prevents damage from sources with the protected quality.
  defp own_candidates(state, :damage, %Events.DealDamage{target: {:player, pid}}) do
    rules = Characteristics.rule_effects(state)
    player_kws = Map.get(rules.player_keywords, pid, MapSet.new())

    if Characteristics.has_protection_keyword?(player_kws) do
      [
        %{
          key: {:rule, {:protection, pid}},
          kind: :prevention,
          controller_id: pid,
          source_object_id: nil,
          source_entity_id: nil,
          source_name: nil,
          line: nil,
          text: "Protection",
          timestamp: 0,
          pattern: {:protection_damage, player_kws},
          modification: :prevent,
          affected: nil
        }
      ]
    else
      []
    end
  end

  # CR 702.89a. Two Auras with identical text are distinct choices since
  # choosing one destroys that particular object. Use current attachments
  # and characteristics, including granted or removed keywords.
  defp own_candidates(state, :destroy, %Events.DestroyPermanent{object_id: host}) do
    for oid <- Zones.ids(state, :battlefield),
        %GameObject{attached_to: ^host} = aura <- [Map.get(state.objects, oid)],
        chars = Characteristics.get!(state, oid),
        :umbra_armor in chars.keywords do
      %{
        key: {:static, oid, :umbra_armor},
        kind: :replacement,
        controller_id: chars.controller_id,
        source_object_id: oid,
        source_entity_id: aura.entity_id,
        source_name: chars.name,
        line: Enum.find_value(chars.abilities, &umbra_armor_line/1),
        text: "Umbra armor",
        timestamp: aura.timestamp,
        pattern: :destroy,
        modification: {:umbra_armor, oid}
      }
    end
  end

  defp own_candidates(state, :untap, %Events.UntapPermanent{object_id: oid}) do
    with %GameObject{zone: :battlefield, tapped?: true, counters: %{} = counters} = obj <-
           Map.get(state.objects, oid),
         true <- Map.get(counters, "stun", 0) > 0 do
      [
        %{
          key: {:rule, :stun},
          kind: :replacement,
          controller_id: effective_controller_id(state, oid, obj.controller_id),
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: nil,
          line: nil,
          text: "CR 122.1d",
          timestamp: 0,
          pattern: {:untap, :self},
          modification: {:remove_counter_instead, "stun"},
          affected: nil
        }
      ]
    else
      _ -> []
    end
  end

  # CR 702.34a (flashback), CR 702.88a (rebound), CR 702.84a (unearth),
  # CR 716.3d (adventure), CR 702.27a (buyback), CR 702.35a (madness), and
  # CR 614.1a / CR 113.6b (the moving object's own `:zone_move` replacements,
  # read from `Characteristics` so ability removal suppresses them).
  defp own_candidates(state, :zone_move, %Events.MoveZone{object_id: oid, to: to_zone} = ev) do
    with %GameObject{} = obj <- Map.get(state.objects, oid),
         {:ok, %{abilities: abilities} = chars} <- Characteristics.get(state, oid) do
      stack_exile_candidates(obj, chars, oid, to_zone) ++
        rebound_zone_move_candidates(obj, chars, oid, to_zone, ev) ++
        adventure_zone_move_candidates(obj, chars, oid, to_zone, ev) ++
        buyback_zone_move_candidates(obj, chars, oid, to_zone, ev) ++
        madness_zone_move_candidates(obj, chars, oid, to_zone, ev) ++
        unearth_zone_move_candidates(obj, chars, oid, to_zone) ++
        self_zone_move_candidates(obj, chars, oid, abilities)
    else
      _ -> []
    end
  end

  defp own_candidates(_state, _kind, _ev), do: []

  # Flashback depends on the cost paid and jump-start on the permission used.
  # Aftermath depends on the chosen half and cast zone regardless of permission.
  defp stack_exile_candidates(%{zone: :stack, kind: :card} = obj, chars, oid, to_zone)
       when to_zone != :exile do
    flashback? = match?(%{leave_stack_replacement: :exile_always}, obj.stack_data)
    jump_start? = match?(%{leave_stack_replacement: :jump_start}, obj.stack_data)

    aftermath? =
      match?(%{cast_from_zone: :graveyard}, obj.stack_data) and :aftermath in chars.keywords

    for {true, rule, text} <- [
          {flashback?, :flashback, "CR 702.34a"},
          {jump_start?, :jump_start, "CR 702.133a"},
          {aftermath?, :aftermath, "CR 702.127a"}
        ] do
      %{
        key: {:rule, rule},
        kind: :replacement,
        controller_id: chars.controller_id,
        source_object_id: oid,
        source_entity_id: obj.entity_id,
        source_name: chars.name,
        line: nil,
        text: text,
        timestamp: 0,
        pattern: {:zone_move_stack_exile, :self},
        modification: {:redirect, :exile},
        affected: nil
      }
    end
  end

  defp stack_exile_candidates(_obj, _chars, _oid, _to_zone), do: []

  # CR 702.88a / CR 702.88c: Rebound self-replacement applies only when a card
  # spell cast from its controller's hand resolves normally
  # (`reason: :resolve_spell`, never countered, fizzled, a copy, or recast from
  # exile/graveyard). Multiple instances are deduplicated via `chars.keywords`.
  defp rebound_zone_move_candidates(obj, chars, oid, to_zone, ev) do
    if match?({:graveyard, _}, to_zone) and ev.reason == :resolve_spell and obj.zone == :stack and
         obj.kind == :card and Map.get(obj.stack_data || %{}, :cast_from_own_hand?, false) and
         MapSet.member?(chars.keywords, :rebound) do
      [
        %{
          key: {:rule, :rebound},
          kind: :replacement,
          controller_id: chars.controller_id,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: chars.name,
          line: nil,
          text: "CR 702.88a",
          timestamp: 0,
          pattern: {:zone_move_rebound, :self},
          modification: {:redirect_rebound, :exile},
          affected: nil
        }
      ]
    else
      []
    end
  end

  defp unearth_zone_move_candidates(obj, chars, oid, to_zone) do
    if to_zone != :exile and obj.zone == :battlefield and obj.unearthed? do
      [
        %{
          key: {:rule, :unearth},
          kind: :replacement,
          controller_id: chars.controller_id,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: chars.name,
          line: nil,
          text: "CR 702.84a",
          timestamp: 0,
          pattern: {:zone_move_unearth, :self},
          modification: {:redirect, :exile},
          affected: nil
        }
      ]
    else
      []
    end
  end

  # CR 716.3d: A resolving adventure spell exiles itself (allowing its
  # controller to cast the main card from exile) instead of going to its
  # owner's graveyard.
  defp adventure_zone_move_candidates(obj, chars, oid, to_zone, ev) do
    if match?({:graveyard, _}, to_zone) and ev.reason == :resolve_spell and obj.zone == :stack and
         obj.kind == :card and obj.active_face == 2 and CardDefinition.has_adventure?(obj.base) do
      [
        %{
          key: {:rule, :adventure},
          kind: :replacement,
          controller_id: chars.controller_id,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: chars.name,
          line: nil,
          text: "CR 716.3d",
          timestamp: 0,
          pattern: {:zone_move_adventure, :self},
          modification: {:redirect_adventure, :exile},
          affected: nil
        }
      ]
    else
      []
    end
  end

  # CR 702.27a: Resolving spell whose buyback cost was paid returns to its owner's hand
  # instead of going to its owner's graveyard.
  defp buyback_zone_move_candidates(obj, chars, oid, to_zone, ev) do
    if match?({:graveyard, _}, to_zone) and ev.reason == :resolve_spell and obj.zone == :stack and
         obj.kind == :card and Map.get(obj.stack_data || %{}, :buyback_paid?, false) do
      [
        %{
          key: {:rule, :buyback},
          kind: :replacement,
          controller_id: chars.controller_id,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: chars.name,
          line: nil,
          text: "CR 702.27a",
          timestamp: 0,
          pattern: {:zone_move_buyback, :self},
          modification: {:redirect, :hand},
          affected: nil
        }
      ]
    else
      []
    end
  end

  # CR 702.35a / CR 702.35c: Discarding a card with madness from hand exiles it
  # instead of putting it into its owner's graveyard (keeping `discard?: true`
  # on the move). Multiple madness instances produce distinct replacement effects.
  defp madness_zone_move_candidates(obj, chars, oid, to_zone, ev) do
    if ev.discard? and match?({:graveyard, _}, to_zone) and match?({:hand, _}, obj.zone) and
         obj.kind == :card do
      chars.abilities
      |> Enum.filter(&match?(%{kind: :madness}, &1))
      |> Enum.with_index()
      |> Enum.map(fn {madness_ab, idx} ->
        %{
          key: {:rule, :madness, Map.get(madness_ab, :id, idx)},
          kind: :replacement,
          controller_id: obj.owner_id,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          source_name: chars.name,
          line: Map.get(madness_ab, :line),
          text: "CR 702.35a",
          timestamp: 0,
          pattern: {:zone_move_madness, :self},
          modification:
            {:redirect_madness, normalize_madness_cost(madness_ab.cost, chars),
             %{
               line: Map.get(madness_ab, :line, 1),
               from_object_id: Map.get(madness_ab, :from_object_id),
               from_entity_id: Map.get(madness_ab, :from_entity_id),
               from_line: Map.get(madness_ab, :from_line)
             }},
          affected: nil
        }
      end)
    else
      []
    end
  end

  defp normalize_madness_cost(:mana_cost, %Characteristics{mana_cost: nil}), do: nil
  defp normalize_madness_cost(:mana_cost, %Characteristics{mana_cost: mc}), do: [{:mana, mc}]
  defp normalize_madness_cost(mc, _chars) when is_map(mc), do: [{:mana, mc}]
  defp normalize_madness_cost(costs, _chars) when is_list(costs), do: costs
  defp normalize_madness_cost(_, _chars), do: nil

  defp self_zone_move_candidates(obj, chars, oid, abilities) do
    zk = zone_kind(obj.zone)

    for %{kind: :replacement, pattern: pat, modification: mod} = ab <- abilities,
        match?({:zone_move, %{object: :self}}, pat) or
          match?({:discard, %{object: :self}}, pat),
        Characteristics.functions_in_zone?(ab, zk) do
      %{
        key: {:self_zone_move, oid, ab.id},
        kind: :replacement,
        controller_id: chars.controller_id,
        source_object_id: oid,
        source_entity_id: obj.entity_id,
        source_name: chars.name,
        line: Map.get(ab, :line),
        text: Map.get(ab, :text),
        timestamp: obj.timestamp,
        pattern: pat,
        modification: mod,
        affected: nil
      }
    end
  end

  defp aura_attach_candidates(state, ev, info) do
    if needs_non_spell_aura_attach?(state, ev, info.subtypes) do
      [
        %{
          key: {:rule, :aura_attach},
          kind: :replacement,
          controller_id: info.controller_id,
          source_object_id: info.source_object_id,
          source_entity_id: info.source_entity_id,
          source_name: info.name,
          source_chars: info.chars,
          line: nil,
          text: "CR 303.4f",
          timestamp: 0,
          pattern: {:aura_attach, :self},
          modification: {:aura_attach, aura_enchant_filter(info.types, info.abilities)},
          affected: nil
        }
      ]
    else
      []
    end
  end

  # CR 303.4f–g: Applies whenever an Aura enters the battlefield without an already-chosen
  # host (non-spell Aura entry OR a resolving permanent spell that became an Aura via copy).
  defp needs_non_spell_aura_attach?(
         _state,
         %Events.MoveZone{attached_to: nil},
         subtypes
       ) do
    "Aura" in subtypes
  end

  defp needs_non_spell_aura_attach?(_state, %Events.CreateToken{attached_to: nil}, subtypes),
    do: "Aura" in subtypes

  defp needs_non_spell_aura_attach?(_state, _ev, _subtypes), do: false

  # CR 303.4d / CR 310.10 / CR 702.5c: An Aura that's also a creature or battle can't enchant
  # anything; an Aura with multiple enchant abilities must satisfy all of them.
  defp aura_enchant_filter(types, abilities) do
    if Characteristics.unattachable?(types) do
      nil
    else
      combine_enchant_filters(abilities)
    end
  end

  defp combine_enchant_filters(abilities) do
    case for(%{kind: :enchant, filter: filter} <- abilities, do: filter) do
      [] -> nil
      [single] -> single
      many -> {:and, many}
    end
  end

  defp entering_ability_candidates(state, ev, info) do
    # Include `copy_gen` in candidate keys after entering as a copy so newly
    # copied entry abilities do not collide with earlier keys in `sub.applied`.
    copy_gen =
      case ev do
        %Events.MoveZone{} -> Events.MoveZone.meta(ev, :copy_generation, 0)
        %Events.CreateToken{copy_generation: gen} when is_integer(gen) -> gen
        _ -> 0
      end

    info.abilities
    |> Enum.filter(&matching_entering_ability?(state, ev, info, &1))
    |> Enum.map(fn ab ->
      key = if copy_gen == 0, do: {:etb, ab.id}, else: {:etb, ab.id, copy_gen}

      %{
        key: key,
        kind: :replacement,
        controller_id: info.controller_id,
        source_object_id: info.source_object_id,
        source_entity_id: info.source_entity_id,
        source_name: info.name,
        line: Map.get(ab, :line),
        text: Map.get(ab, :text),
        timestamp: 0,
        pattern: {:enters, :self},
        modification: entry_modification(ab.replace_with, state, ev, info),
        affected: nil
      }
    end)
    |> Enum.reject(&is_nil(&1.modification))
  end

  # CR 702.44a–b. Count actual payments, including additional costs, before
  # offering replacement choices. Zero counters give no replacement to order.
  defp entry_modification(parts, state, ev, info) when is_list(parts) do
    case resolve_parts(parts, state, ev, info) do
      [] -> nil
      resolved -> resolved
    end
  end

  defp entry_modification({:optional, cost, yes, no}, state, ev, info) do
    {:optional, cost, resolve_parts(yes, state, ev, info), resolve_parts(no, state, ev, info)}
  end

  defp entry_modification(mod, _, _, _), do: mod

  # Leave expressions reading earlier choices for execution in paragraph order.
  defp resolve_parts(parts, state, ev, info) do
    Enum.flat_map(parts, fn
      {:counters, kind, :colors_spent} ->
        case colors_spent_to_cast(ev) do
          0 -> []
          count -> [{:counters, entry_counter_kind(kind, info), count}]
        end

      {:counters, kind, :x} ->
        case Map.get(ev, :x_value) do
          n when is_integer(n) and n > 0 -> [{:counters, kind, n}]
          _ -> []
        end

      {:counters, kind, {:bloodthirst, spec}} ->
        damage =
          Preme.TurnHistory.damage_dealt_to_opponents(
            state.turn_history,
            state.turn_order,
            info.controller_id
          )

        # Keep the conditional amount distinct from a literal addition
        # until CR 616.1 has offered the original ordering choices.
        if damage > 0,
          do: [{:counters, kind, {:bloodthirst, if(spec == :x, do: damage, else: spec)}}],
          else: []

      part ->
        [part]
    end)
  end

  defp colors_spent_to_cast(%Events.MoveZone{reason: :resolve_spell, cast?: true} = ev) do
    types = Events.MoveZone.meta(ev, :mana_types_spent, [])
    Enum.count([:W, :U, :B, :R, :G], &(&1 in types))
  end

  defp colors_spent_to_cast(_ev), do: 0

  # Use the prospective copy, ignoring type-changing effects.
  defp entry_counter_kind(:sunburst, info) do
    if :creature in info.copiable_types, do: "+1/+1", else: "charge"
  end

  defp entry_counter_kind(kind, _info), do: kind

  @doc """
  Returns `true` when `ability` is a self-entering battlefield replacement
  ability (`applies_to: :self`, CR 614.12).

  Self-entering replacements bypass `Characteristics.functions_in_zone?/3` and
  apply as the object enters the battlefield from any zone.
  """
  @spec self_entering_replacement?(map()) :: boolean()
  def self_entering_replacement?(%{
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self
      }),
      do: true

  def self_entering_replacement?(_), do: false

  @doc """
  Normalizes runtime options for `{:redirect, :owner_library, opts}`
  replacement modifications into `%{reveal?: boolean(), shuffle_after?: boolean()}`.
  """
  @spec effective_owner_library_redirect_opts(map()) :: %{
          reveal?: boolean(),
          shuffle_after?: boolean()
        }
  def effective_owner_library_redirect_opts(opts) when is_map(opts) do
    %{
      reveal?: Map.get(opts, :reveal?, false),
      shuffle_after?: Map.get(opts, :shuffle?, false)
    }
  end

  defp matching_entering_ability?(state, ev, info, ab) do
    if self_entering_replacement?(ab) do
      Eval.eval_bool(state, Map.get(ab, :condition), %{
        controller_id: info.controller_id,
        source_object_id: info.source_object_id,
        kicked?: Map.get(ev, :kicked?, false),
        cast?: Map.get(ev, :cast?, false),
        cast_from_own_hand?: Map.get(ev, :cast_from_own_hand?, false),
        choices: Map.get(ev, :choices) || %{},
        x_value: Map.get(ev, :x_value)
      })
    else
      false
    end
  end

  defp planeswalker_loyalty_candidates(%{loyalty: loyalty, types: types} = info)
       when is_integer(loyalty) and loyalty > 0 do
    if :planeswalker in types do
      [
        %{
          key: {:rule, :loyalty},
          kind: :replacement,
          controller_id: info.controller_id,
          source_object_id: info.source_object_id,
          source_entity_id: info.source_entity_id,
          source_name: info.name,
          line: nil,
          text: "CR 306.5b",
          timestamp: 0,
          pattern: {:enters, :self},
          modification: [{:counters, "loyalty", loyalty}],
          affected: nil
        }
      ]
    else
      []
    end
  end

  defp planeswalker_loyalty_candidates(_info), do: []

  # CR 310.4b: A battle enters with a number of defense counters equal to its printed defense.
  defp battle_defense_candidates(%{defense: defense, types: types} = info)
       when is_integer(defense) and defense > 0 do
    if :battle in types do
      [
        %{
          key: {:rule, :defense},
          kind: :replacement,
          controller_id: info.controller_id,
          source_object_id: info.source_object_id,
          source_entity_id: info.source_entity_id,
          source_name: info.name,
          line: nil,
          text: "CR 310.4b",
          timestamp: 0,
          pattern: {:enters, :self},
          modification: [{:counters, "defense", defense}],
          affected: nil
        }
      ]
    else
      []
    end
  end

  defp battle_defense_candidates(_info), do: []

  defp protection_from_everything_line(abilities) do
    Enum.find_value(abilities, 1, &protection_keyword_line/1)
  end

  defp protection_keyword_line(%{kind: :keyword, keywords: kws, line: line}) when is_list(kws) do
    if Characteristics.has_protection_keyword?(kws), do: line, else: nil
  end

  defp protection_keyword_line(_), do: nil

  defp effective_controller_id(state, oid, fallback) do
    case Characteristics.get(state, oid) do
      {:ok, %{controller_id: c}} -> c
      _ -> fallback
    end
  end

  # CR 614.12 / CR 306.5b: Read entering abilities, types, and subtypes from prospective
  # battlefield characteristics, and starting loyalty from copiable values (since on the
  # battlefield CR 306.5c defines loyalty as current loyalty counters, which is 0 before entry).
  defp entering_info(state, %Events.CreateToken{token_def: td} = ev) do
    {chars, _} = prospective(state, ev)
    loyalty = if :planeswalker in chars.types and td, do: td.loyalty, else: nil
    defense = if :battle in chars.types and td, do: Map.get(td, :defense), else: nil

    %{
      abilities: chars.abilities,
      types: chars.types,
      subtypes: chars.subtypes,
      loyalty: loyalty,
      defense: defense,
      controller_id: chars.controller_id,
      source_object_id: nil,
      source_entity_id: nil,
      name: chars.name,
      chars: chars
    }
  end

  defp entering_info(state, %Events.MoveZone{object_id: oid} = ev) do
    obj = Map.fetch!(state.objects, oid)
    {chars, template} = prospective(state, ev)
    # CR 306.5b / CR 310.4b / CR 707.5: Read starting loyalty/defense from the
    # prospective (possibly copied) template so an entering copy of a
    # planeswalker or battle enters with its copied starting counters.
    copiable = Layers.copiable_values(state, template)
    loyalty = if :planeswalker in chars.types and copiable, do: copiable.loyalty, else: nil
    defense = if :battle in chars.types and copiable, do: copiable.defense, else: nil

    %{
      abilities: chars.abilities,
      types: chars.types,
      subtypes: chars.subtypes,
      loyalty: loyalty,
      defense: defense,
      controller_id: chars.controller_id,
      source_object_id: oid,
      source_entity_id: obj.entity_id,
      copiable_types: if(copiable, do: copiable.types, else: []),
      name: chars.name,
      chars: chars
    }
  end

  defp entering_object_id(%Events.MoveZone{object_id: oid}), do: oid
  defp entering_object_id(_), do: nil

  # --- Matching ---

  defp matches?(_state, _sctx, %{pattern: {:enters, :self}}, :enter, _ev), do: true
  defp matches?(_state, _sctx, %{pattern: {:aura_attach, :self}}, :enter, _ev), do: true

  defp matches?(
         state,
         sctx,
         %{pattern: {:protection_damage, keywords}},
         :damage,
         %Events.DealDamage{source_id: src_oid}
       ) do
    if MapSet.member?(keywords, {:protection, :everything}) do
      true
    else
      case source_chars(state, sctx, src_oid) do
        {src_chars, src_meta} ->
          src_ctx = Predicate.context_for_object(src_meta, %{})
          Characteristics.protected_from?(keywords, src_chars, src_ctx, nil)

        nil ->
          false
      end
    end
  end

  defp matches?(_state, _sctx, %{pattern: {:untap, :self}}, :untap, _ev), do: true

  defp matches?(state, _sctx, %{pattern: {:enters, pred}} = cand, :enter, ev) do
    {chars, meta} = prospective(state, ev)
    object_matches?(state, chars, meta, pred, cand)
  end

  defp matches?(_state, _sctx, %{pattern: {:zone_move_stack_exile, :self}}, :zone_move, ev),
    do: ev.to != :exile

  defp matches?(_state, _sctx, %{pattern: {:zone_move_rebound, :self}}, :zone_move, ev),
    do: match?({:graveyard, _}, ev.to) and ev.reason == :resolve_spell

  defp matches?(_state, _sctx, %{pattern: {:zone_move_unearth, :self}}, :zone_move, ev),
    do: ev.to != :exile

  defp matches?(_state, _sctx, %{pattern: {:zone_move_adventure, :self}}, :zone_move, ev),
    do: match?({:graveyard, _}, ev.to) and ev.reason == :resolve_spell

  defp matches?(_state, _sctx, %{pattern: {:zone_move_buyback, :self}}, :zone_move, ev),
    do: match?({:graveyard, _}, ev.to) and ev.reason == :resolve_spell

  defp matches?(_state, _sctx, %{pattern: {:zone_move_madness, :self}}, :zone_move, ev),
    do: match?({:graveyard, _}, ev.to) and ev.discard?

  # CR 701.44a–c / CR 614.5: Explore replacement checks live battlefield characteristics
  # with fallback to `state.lki[oid]` if the permanent left before resolving.
  defp matches?(state, sctx, %{pattern: {:explore, pred}} = cand, :explore, %Events.Explore{
         object_id: oid
       }) do
    case explore_object_chars_and_meta(state, sctx, oid) do
      {chars, meta} -> object_matches?(state, chars, meta, pred, cand)
      nil -> false
    end
  end

  defp matches?(state, sctx, %{pattern: {:damage, spec}} = cand, :damage, ev) do
    combat_ok? =
      case Map.get(spec, :combat, :any) do
        :any -> true
        flag -> ev.combat? == flag
      end

    finite_shield_active?(cand) and combat_ok? and
      damage_parties_match?(state, sctx, cand, spec, ev)
  end

  defp matches?(_state, _sctx, %{pattern: {:gain_life, :you}} = cand, :life_gain, ev),
    do: ev.player_id == cand.controller_id

  defp matches?(
         _state,
         _sctx,
         %{pattern: :destroy, modification: {:umbra_armor, _}},
         :destroy,
         _ev
       ),
       do: true

  defp matches?(state, sctx, %{pattern: :destroy, modification: :regenerate} = cand, :destroy, ev) do
    rules = Map.get(sctx, :rules) || Characteristics.rule_effects(state)
    consumed = Map.get(sctx, :consumed_shields, MapSet.new())

    not ev.cant_be_regenerated? and
      not RuleEffects.cant_be_regenerated?(rules, ev.object_id) and
      not MapSet.member?(consumed, cand.key) and
      MapSet.member?(cand.affected || MapSet.new(), ev.object_id)
  end

  defp matches?(_state, _sctx, %{pattern: {:create_tokens, :you}} = cand, :tokens, ev),
    do: ev.controller_id == cand.controller_id

  defp matches?(state, sctx, %{pattern: {:put_counters, pred}} = cand, :counters, ev) do
    ev.from_effect? == true and
      battlefield_object_matches_pred?(state, sctx, ev.object_id, pred, cand)
  end

  # CR 122.6 / CR 614.1: Any counter placement by `actor` on a permanent or player matching
  # `recipient` and `counter_kind` (effects, costs, ETB, damage, turning face up).
  defp matches?(
         state,
         sctx,
         %{pattern: {:put_counters_by, actor, recipient, kind}} = cand,
         :counters,
         %Events.AddCounter{object_id: oid, kind: ev_kind, amount: amt, by_player_id: by_pid}
       )
       when is_integer(amt) and amt > 0 do
    counter_kind_matches?(kind, ev_kind) and
      actor_matches?(actor, by_pid, cand.controller_id) and
      battlefield_recipient_matches?(state, sctx, oid, recipient, cand)
  end

  defp matches?(
         _state,
         _sctx,
         %{pattern: {:put_counters_by, actor, recipient, kind}} = cand,
         :player_counters,
         %Events.AddPlayerCounter{
           player_id: target_pid,
           kind: ev_kind,
           amount: amt,
           by_player_id: by_pid
         }
       )
       when is_integer(amt) and amt > 0 do
    counter_kind_matches?(kind, ev_kind) and
      actor_matches?(actor, by_pid, cand.controller_id) and
      (recipient == :permanent_or_player or
         Predicate.matches_player?(target_pid, Predicate.normalize(recipient), %{
           controller_id: cand.controller_id
         }))
  end

  # CR 122.6a: Counters an entering permanent enters with are placed by its controller.
  defp matches?(
         state,
         _sctx,
         %{pattern: {:put_counters_by, actor, recipient, kind}} = cand,
         :enter,
         ev
       ) do
    counters = ev.enters_with_counters || %{}

    if Enum.any?(counters, fn {k, v} -> v > 0 and counter_kind_matches?(kind, k) end) do
      {chars, meta} = prospective(state, ev)

      actor_matches?(actor, chars.controller_id, cand.controller_id) and
        (recipient == :permanent_or_player or object_matches?(state, chars, meta, recipient, cand))
    else
      false
    end
  end

  defp matches?(
         state,
         _sctx,
         %{pattern: {:put_counters_by, actor, recipient, kind}} = cand,
         :turn_face_up,
         ev
       ) do
    counters = ev.counters || %{}

    if Enum.any?(counters, fn {k, v} -> v > 0 and counter_kind_matches?(kind, k) end) and
         actor_matches?(actor, ev.player_id, cand.controller_id) do
      case prospective_face_up(state, ev) do
        {hyp_state, hyp_obj, hyp_chars} ->
          recipient == :permanent_or_player or
            object_matches?(hyp_state, hyp_chars, hyp_obj, recipient, cand)

        nil ->
          false
      end
    else
      false
    end
  end

  # CR 614.16 / CR 614.12: counters an entering permanent enters with are put on it by
  # an effect; the permanent is seen as it would exist on the battlefield.
  defp matches?(state, _sctx, %{pattern: {:put_counters, pred}} = cand, :enter, ev) do
    if map_size(ev.enters_with_counters || %{}) > 0 do
      {chars, meta} = prospective(state, ev)
      object_matches?(state, chars, meta, pred, cand)
    else
      false
    end
  end

  defp matches?(_state, _sctx, %{pattern: {:turn_face_up, :self}}, :turn_face_up, _ev), do: true

  # CR 702.37b / CR 708.11 / CR 122.6: Counters placed as a permanent is turned face up
  # are modified against its hypothetical face-up characteristics.
  defp matches?(state, _sctx, %{pattern: {:put_counters, pred}} = cand, :turn_face_up, ev) do
    if map_size(ev.counters || %{}) > 0 do
      case prospective_face_up(state, ev) do
        {hyp_state, hyp_obj, hyp_chars} ->
          object_matches?(hyp_state, hyp_chars, hyp_obj, pred, cand)

        nil ->
          false
      end
    else
      false
    end
  end

  defp matches?(state, sctx, %{pattern: {:zone_move, spec}} = cand, :zone_move, ev) do
    obj = Map.fetch!(state.objects, ev.object_id)
    from_ok? = from_zone_matches?(Map.get(spec, :from, :any), obj.zone)
    to_ok? = zone_kind(ev.to) == Map.fetch!(spec, :to)

    from_ok? and to_ok? and
      zone_move_object_matches?(
        state,
        sctx,
        cand,
        obj,
        Map.get(spec, :object, :any),
        ev.object_id
      )
  end

  # CR 614.1a / CR 113.6b / CR 616.1f / CR 701.9a: "If a spell or ability an opponent
  # controls causes you to discard this card, put it onto the battlefield instead of
  # putting it into your graveyard."
  defp matches?(
         state,
         _sctx,
         %{pattern: {:discard, %{object: :self, by: :opponent}}, source_object_id: src_oid},
         :zone_move,
         %Events.MoveZone{
           object_id: oid,
           to: to_zone,
           discard?: true,
           reason: reason,
           caused_by_controller_id: cause_ctrl
         }
       )
       when src_oid == oid and reason != :cleanup and not is_nil(cause_ctrl) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: {:hand, discarder_pid}} ->
        zone_kind(to_zone) == :graveyard and cause_ctrl != discarder_pid

      _ ->
        false
    end
  end

  defp matches?(_state, _sctx, _cand, _kind, _ev), do: false

  defp finite_shield_active?(%{modification: {:prevent_up_to, _}, remaining: rem}),
    do: is_integer(rem) and rem > 0

  defp finite_shield_active?(_cand), do: true

  defp from_zone_matches?(:any, _obj_zone), do: true
  defp from_zone_matches?(expected_zone, obj_zone), do: zone_kind(obj_zone) == expected_zone

  defp zone_move_object_matches?(_state, _sctx, cand, _obj, :affected, oid) do
    MapSet.member?(cand.affected || MapSet.new(), oid)
  end

  defp zone_move_object_matches?(state, sctx, cand, obj, pred, oid) do
    case object_chars(state, sctx, oid) do
      nil -> false
      chars -> object_matches?(state, chars, obj, pred, cand)
    end
  end

  defp damage_parties_match?(state, sctx, cand, spec, ev) do
    case Map.get(spec, :source_or_recipient) do
      :self ->
        ev.source_id == cand.source_object_id or ev.target == {:object, cand.source_object_id}

      nil ->
        source_matches?(state, sctx, cand, Map.get(spec, :source, :any), ev.source_id) and
          recipient_matches?(state, sctx, cand, Map.get(spec, :recipient, :any), ev.target)
    end
  end

  defp source_matches?(_state, _sctx, _cand, :any, _src), do: true

  defp source_matches?(_state, _sctx, cand, :affected, src_oid),
    do: MapSet.member?(cand.affected || MapSet.new(), src_oid)

  defp source_matches?(state, sctx, cand, pred, src_oid) do
    case source_chars(state, sctx, src_oid) do
      {chars, meta} -> object_matches?(state, chars, meta, pred, cand)
      nil -> false
    end
  end

  defp recipient_matches?(_state, _sctx, _cand, :any, _target), do: true

  defp recipient_matches?(_state, _sctx, cand, :affected, target) do
    case target do
      {:object, oid} -> MapSet.member?(cand.affected || MapSet.new(), oid)
      _ -> false
    end
  end

  defp recipient_matches?(_state, _sctx, _cand, {:player, pid}, {:player, target_pid}),
    do: pid == target_pid

  defp recipient_matches?(_state, _sctx, _cand, {:player, _pid}, _target), do: false

  defp recipient_matches?(_state, _sctx, cand, pred, {:player, pid}) do
    Predicate.matches_player?(pid, Predicate.normalize(pred), %{controller_id: cand.controller_id})
  end

  defp recipient_matches?(state, sctx, cand, pred, {:object, oid}) do
    case {Map.get(state.objects, oid), object_chars(state, sctx, oid)} do
      {%GameObject{} = obj, %{} = chars} -> object_matches?(state, chars, obj, pred, cand)
      _ -> false
    end
  end

  defp object_matches?(state, chars, meta, pred, cand) do
    src_obj =
      case cand.source_object_id do
        nil -> nil
        oid -> Map.get(state.objects, oid) || Map.get(state.lki, oid)
      end

    src_choices =
      case src_obj do
        %{choices: c} when is_map(c) -> c
        _ -> %{}
      end

    host_oid =
      case src_obj do
        %{attached_to: h} -> h
        _ -> nil
      end

    target_oid = Map.get(meta, :object_id)

    ctx =
      Predicate.context_for_object(meta, %{
        controller_id: cand.controller_id,
        source_object_id: cand.source_object_id,
        attached_to_source?: not is_nil(host_oid) and target_oid == host_oid,
        choices: src_choices
      })

    Predicate.matches_object?(chars, Predicate.normalize(pred), ctx)
  end

  defp source_object_choices(_state, nil), do: %{}

  defp source_object_choices(state, oid) do
    case Map.get(state.objects, oid) || Map.get(state.lki, oid) do
      %{choices: c} when is_map(c) -> c
      _ -> %{}
    end
  end

  # CR 113.7a / CR 608.2h: a damage source that has left uses its last-known information.
  defp source_chars(state, sctx, src_oid) do
    case Map.get(state.objects, src_oid) do
      %GameObject{} = obj ->
        case object_chars(state, sctx, src_oid) do
          nil -> nil
          chars -> {chars, obj}
        end

      nil ->
        case Map.get(state.lki, src_oid) do
          %{characteristics: chars} = lki -> {chars, lki}
          _ -> nil
        end
    end
  end

  defp object_chars(state, sctx, oid) do
    case sctx do
      %{chars_map: %{^oid => chars}} ->
        chars

      _ ->
        case Characteristics.get(state, oid) do
          {:ok, chars} -> chars
          _ -> nil
        end
    end
  end

  # CR 614.12 / CR 613.7d / CR 611.2e: the entering object as it would exist on the
  # battlefield, under the controller it will enter under, with a new battlefield
  # timestamp, attachment, choices, counters so far, and simultaneous entering effects.
  defp prospective(state, %Events.MoveZone{object_id: oid} = ev) do
    obj = Map.fetch!(state.objects, oid)
    template = prospective_template(state, obj, ev)
    probe_state = prospective_probe_state(state, ev.entering_effects)
    chars = Layers.prospective(probe_state, template)
    {chars, %{template | zone: :battlefield}}
  end

  defp prospective(state, %Events.CreateToken{controller_id: ctrl, token_def: d} = ev) do
    template = %GameObject{
      object_id: state.counters.next_object_id,
      entity_id: nil,
      kind: :token,
      definition_id: d.oracle_id,
      owner_id: ctrl,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: :battlefield,
      base: d,
      timestamp: state.counters.next_timestamp,
      attached_to: ev.attached_to,
      tapped?: ev.enters_tapped?,
      choices: ev.choices || %{},
      counters: ev.enters_with_counters || %{}
    }

    probe_state = prospective_probe_state(state, Map.get(ev, :entering_effects))
    chars = Layers.prospective(probe_state, template)
    {chars, template}
  end

  defp prospective_template(state, obj, ev) do
    ctrl = ev.controller_id || obj.owner_id
    ev_meta = ev.meta || %{}

    %{
      obj
      | kind: prospective_kind(obj.kind, ev.reason),
        controller_id: ctrl,
        observed_controller_id: ctrl,
        timestamp: state.counters.next_timestamp,
        attached_to: ev.attached_to,
        tapped?: ev.enters_tapped?,
        kicked?: ev.kicked?,
        choices: ev.choices || %{},
        counters: ev.enters_with_counters || %{},
        active_face: Map.get(ev_meta, :active_face, 1) || 1,
        face_down?: Map.get(ev_meta, :face_down?, false),
        meta: %{
          obj.meta
          | convoked_by: Map.get(ev_meta, :convoked_by, []),
            dashed?: Map.get(ev_meta, :dashed?, false),
            face_down_kind: Map.get(ev_meta, :face_down_kind),
            copy_base: Map.get(ev_meta, :copy_base)
        }
    }
  end

  defp prospective_kind(:copy, :resolve_spell), do: :token
  defp prospective_kind(kind, _reason), do: kind

  # `Layers.prospective/2` assigns `state.counters.next_object_id` to the
  # prospective permanent, so simultaneous entering effects are bound to that
  # object ID for the duration of the probe.
  defp prospective_probe_state(state, [_ | _] = effs) do
    prospective_oid = state.counters.next_object_id

    bound =
      effs
      |> Enum.with_index()
      |> Enum.map(fn {%Preme.ContinuousEffect{} = eff, idx} ->
        %{
          eff
          | id: state.counters.next_effect_id + idx,
            timestamp: state.counters.next_timestamp + 1 + idx,
            affected_object_ids: MapSet.new([prospective_oid])
        }
      end)

    %{state | continuous_effects: state.continuous_effects ++ bound}
  end

  defp prospective_probe_state(state, _), do: state

  # --- Modifications ---

  defp modify(_state, :damage, ev, %{modification: {:multiply_amount, n}}),
    do: {:event, %{ev | amount: ev.amount * n}}

  defp modify(_state, :explore, %Events.Explore{count: c} = ev, %{
         modification: {:multiply_amount, n}
       }),
       do: {:event, %{ev | count: c * n}}

  # CR 615.12 / CR 615.12a: Unpreventable damage is not prevented and does not reduce
  # remaining shield capacity, though the prevention effect still counts as applied once.
  defp modify(_state, :damage, %Events.DealDamage{unpreventable?: true} = ev, %{kind: :prevention}),
       do: {:event, ev}

  defp modify(_state, :damage, _ev, %{modification: :prevent}), do: :prevented

  # CR 615.1 / CR 615.6: Static per-event fixed-amount damage prevention ("prevent 2 of that damage").
  defp modify(_state, :damage, %Events.DealDamage{amount: amt} = ev, %{
         modification: {:prevent_amount, n}
       })
       when is_integer(n) and n > 0 do
    if amt <= n, do: :prevented, else: {:event, %{ev | amount: amt - n}}
  end

  # CR 615.6. A shield matching only a single hit needs no allocation.
  defp modify(
         _state,
         :damage,
         %Events.DealDamage{amount: amt} = ev,
         %{key: {:floating, eff_id}, modification: {:prevent_up_to, _}, remaining: rem}
       )
       when is_integer(rem) and rem > 0 do
    used = min(amt, rem)

    if used <= 0 do
      {:event, ev}
    else
      new_rem = rem - used
      update_ev = %Events.UpdatePreventionShield{effect_id: eff_id, remaining: new_rem}

      if amt - used <= 0 do
        {:prevented_with_notes, [update_ev]}
      else
        {:event_with_notes, %{ev | amount: amt - used}, [update_ev]}
      end
    end
  end

  defp modify(_state, :life_gain, ev, %{modification: {:add_amount, n}}),
    do: {:event, %{ev | delta: ev.delta + n}}

  defp modify(_state, :tokens, ev, %{modification: {:multiply_amount, n}}),
    do: {:event, %{ev | amount: ev.amount * n}}

  defp modify(_state, :counters, ev, %{modification: {:multiply_amount, n}}),
    do: {:event, %{ev | amount: ev.amount * n}}

  defp modify(_state, :counters, ev, %{modification: :halve_floor}) do
    halved = div(ev.amount, 2)
    if halved <= 0, do: :prevented, else: {:event, %{ev | amount: halved}}
  end

  defp modify(_state, :player_counters, ev, %{modification: {:multiply_amount, n}}),
    do: {:event, %{ev | amount: ev.amount * n}}

  defp modify(_state, :player_counters, ev, %{modification: :halve_floor}) do
    halved = div(ev.amount, 2)
    if halved <= 0, do: :prevented, else: {:event, %{ev | amount: halved}}
  end

  defp modify(_state, :enter, ev, %{modification: {:multiply_amount, n}} = cand) do
    kind_filter = pattern_counter_kind(cand)

    scaled =
      Map.new(ev.enters_with_counters || %{}, fn {k, v} ->
        if counter_kind_matches?(kind_filter, k), do: {k, v * n}, else: {k, v}
      end)

    {:event, %{ev | enters_with_counters: scaled}}
  end

  defp modify(_state, :enter, ev, %{modification: :halve_floor} = cand) do
    kind_filter = pattern_counter_kind(cand)

    halved =
      Enum.reduce(ev.enters_with_counters || %{}, %{}, fn {k, v}, acc ->
        new_v = if counter_kind_matches?(kind_filter, k), do: div(v, 2), else: v
        if new_v > 0, do: Map.put(acc, k, new_v), else: acc
      end)

    {:event, %{ev | enters_with_counters: halved}}
  end

  defp modify(_state, :turn_face_up, ev, %{modification: {:multiply_amount, n}} = cand) do
    kind_filter = pattern_counter_kind(cand)

    scaled =
      Map.new(ev.counters || %{}, fn {k, v} ->
        if counter_kind_matches?(kind_filter, k), do: {k, v * n}, else: {k, v}
      end)

    {:event, %{ev | counters: scaled}}
  end

  defp modify(_state, :turn_face_up, ev, %{modification: :halve_floor} = cand) do
    kind_filter = pattern_counter_kind(cand)

    halved =
      Enum.reduce(ev.counters || %{}, %{}, fn {k, v}, acc ->
        new_v = if counter_kind_matches?(kind_filter, k), do: div(v, 2), else: v
        if new_v > 0, do: Map.put(acc, k, new_v), else: acc
      end)

    {:event, %{ev | counters: halved}}
  end

  defp modify(_state, :turn_face_up, ev, %{modification: {:add_amount, n}}) do
    bumped = Map.new(ev.counters || %{}, fn {k, v} -> {k, v + n} end)
    {:event, %{ev | counters: bumped}}
  end

  defp modify(
         state,
         :turn_face_up,
         ev,
         %{modification: {:enters_with_counters, kind, count_expr}} = cand
       )
       when is_binary(kind) do
    count =
      Eval.eval_int(state, count_expr, %{
        controller_id: cand.controller_id,
        source_object_id: cand.source_object_id,
        x_value: Map.get(ev, :x_value) || 0
      })

    if count > 0 do
      updated = Map.update(ev.counters || %{}, kind, count, &(&1 + count))
      {:event, %{ev | counters: updated}}
    else
      {:event, ev}
    end
  end

  defp modify(state, :enter, ev, %{modification: parts} = cand) when is_list(parts),
    do: entry_parts(state, ev, cand, parts)

  defp modify(state, :enter, ev, %{modification: {:optional, decision, _yes, no}} = cand) do
    case entry_offer(state, ev, cand, decision) do
      :waived -> {:event, ev}
      :unpaid -> entry_parts(state, ev, cand, no)
      prompt -> prompt
    end
  end

  # CR 616.1c / CR 707.5: "You may have {SELF} enter as a copy of <filter> [exceptions]."
  defp modify(
         state,
         :enter,
         ev,
         %{
           modification: {:enter_as_copy, filter_pred, copy_exceptions, cond_expr},
           controller_id: pid,
           source_object_id: src_oid
         }
       ) do
    cond_ok? =
      is_nil(cond_expr) or
        Eval.eval_bool(state, cond_expr, %{
          controller_id: pid,
          source_object_id: src_oid,
          kicked?: Map.get(ev, :kicked?, false),
          cast?: Map.get(ev, :cast?, false),
          cast_from_own_hand?: Map.get(ev, :cast_from_own_hand?, false),
          choices: Map.get(ev, :choices) || %{},
          x_value: Map.get(ev, :x_value)
        })

    if cond_ok? do
      entering_oid = entering_object_id(ev)
      chars_map = Characteristics.all(state)
      norm = Predicate.normalize(filter_pred)
      base_ctx = %{controller_id: pid, source_object_id: src_oid}

      candidates =
        state
        |> Zones.ids(:battlefield)
        |> Enum.sort()
        |> Enum.reject(&(&1 == entering_oid))
        |> Enum.filter(&copy_candidate_matches?(state, chars_map, &1, norm, base_ctx))

      case candidates do
        [] -> {:event, ev}
        _ -> {:choose_enter_as_copy, pid, candidates, copy_exceptions || %{}}
      end
    else
      {:event, ev}
    end
  end

  defp modify(
         state,
         :enter,
         _ev,
         %{
           modification: {:aura_attach, filter},
           controller_id: pid,
           source_object_id: oid,
           source_entity_id: eid
         } = cand
       ) do
    if is_nil(filter) do
      :prevented
    else
      chars_map = Characteristics.all(state)

      ctx =
        %{controller_id: pid, source_object_id: oid, attachment?: true}
        |> maybe_put_source_chars(cand)

      norm = Predicate.normalize(filter)

      bf_refs =
        state
        |> Zones.ids(:battlefield)
        |> Enum.sort()
        |> Enum.map(&{:object, &1})

      player_refs =
        state
        |> GameState.active_players()
        |> Enum.map(&{:player, &1})

      candidates =
        Enum.filter(
          player_refs ++ bf_refs,
          &Targeting.matches_filter?(state, norm, &1, ctx, chars_map)
        )

      case candidates do
        [] -> :prevented
        _ -> {:choose_attach, pid, oid, eid, candidates}
      end
    end
  end

  defp modify(_state, :enter, _ev, %{modification: {:devour, n}, devour_candidates: ids}),
    do: {:choose_devour, n, ids}

  defp modify(
         state,
         :enter,
         _ev,
         %{modification: {:look_hand_and_choose_name, pred}, controller_id: pid}
       ) do
    opponents =
      state
      |> GameState.active_players()
      |> Enum.filter(
        &Predicate.matches_player?(&1, Predicate.normalize(pred), %{controller_id: pid})
      )

    {:look_hand_and_choose_name, pid, opponents}
  end

  defp modify(state, :zone_move, ev, %{modification: {:redirect, :owner_library, opts}}) do
    obj = Map.fetch!(state.objects, ev.object_id)
    eff = effective_owner_library_redirect_opts(opts)

    {:event,
     %{
       ev
       | to: {:library, obj.owner_id},
         reveal?: eff.reveal?,
         shuffle_after?: eff.shuffle_after?
     }}
  end

  defp modify(state, :zone_move, ev, %{
         modification: {:redirect, :battlefield, %{controller: :owner}}
       }) do
    obj = Map.fetch!(state.objects, ev.object_id)
    {:event, %{ev | to: :battlefield, controller_id: obj.owner_id, discard?: false}}
  end

  defp modify(_state, :zone_move, ev, %{
         modification: {:redirect_rebound, :exile},
         controller_id: ctrl
       }) do
    {:event, %{ev | to: :exile, rebound_controller_id: ctrl}}
  end

  defp modify(_state, :zone_move, ev, %{
         modification: {:redirect_adventure, :exile},
         controller_id: ctrl
       }) do
    {:event, Events.MoveZone.put_meta(%{ev | to: :exile}, %{on_adventure_for: ctrl})}
  end

  defp modify(_state, :zone_move, ev, %{modification: {:redirect_madness, cost, src_info}}) do
    {:event,
     Events.MoveZone.put_meta(%{ev | to: :exile, reason: :madness_exile}, %{
       madness_cost: cost,
       madness_source: src_info
     })}
  end

  defp modify(state, :zone_move, ev, %{modification: {:redirect, zone}}) do
    obj = Map.fetch!(state.objects, ev.object_id)
    {:event, %{ev | to: zone_key(zone, obj)}}
  end

  defp modify(_state, :untap, %Events.UntapPermanent{object_id: oid}, %{
         modification: {:remove_counter_instead, kind}
       }),
       do: {:instead, [%Events.RemoveCounter{object_id: oid, kind: kind, amount: 1}]}

  defp modify(_state, :destroy, %Events.DestroyPermanent{object_id: host}, %{
         modification: {:umbra_armor, aura}
       }) do
    {:destroy_instead, %Events.ClearDamage{object_id: host},
     %Events.DestroyPermanent{object_id: aura}}
  end

  defp modify(state, :destroy, %Events.DestroyPermanent{object_id: oid}, %{
         key: {:floating, shield_id},
         modification: :regenerate
       }) do
    ctrl =
      case Map.get(state.objects, oid) do
        %GameObject{controller_id: fallback} -> effective_controller_id(state, oid, fallback)
        _ -> nil
      end

    {:instead,
     [
       %Events.RegeneratePermanent{
         object_id: oid,
         shield_effect_id: shield_id,
         controller_id: ctrl
       }
     ]}
  end

  defp modify(_state, _kind, ev, _cand), do: {:event, ev}

  # All parts share the same applied key. A paused choice carries the staged
  # event and the tail, leaving the original event intact until commit.
  defp entry_parts(_, ev, _, []), do: {:event, ev}

  defp entry_parts(state, ev, cand, [:tapped | rest]),
    do: entry_parts(state, %{ev | enters_tapped?: true}, cand, rest)

  defp entry_parts(state, ev, cand, [{:grant, :haste} | rest]),
    do: entry_parts(state, grant_haste(ev), cand, rest)

  defp entry_parts(state, ev, cand, [{:choose, kind} | rest]) do
    if Map.has_key?(ev.choices || %{}, kind),
      do: entry_parts(state, ev, cand, rest),
      else: {:entry_value, kind, ev, rest}
  end

  defp entry_parts(state, ev, cand, [{:counters, kind, expr} | rest]),
    do: entry_parts(state, add_entry_counters(state, ev, cand, kind, expr), cand, rest)

  defp add_entry_counters(state, ev, cand, kind, {:bloodthirst, amount}),
    do: add_entry_counters(state, ev, cand, kind, amount)

  defp add_entry_counters(state, ev, cand, kind, count_expr) do
    choices =
      if cand.pattern == {:enters, :self} or
           (not is_nil(cand.source_object_id) and cand.source_object_id == entering_object_id(ev)) do
        Map.merge(source_object_choices(state, cand.source_object_id), ev.choices || %{})
      else
        source_object_choices(state, cand.source_object_id)
      end

    count =
      Eval.eval_int(state, count_expr, %{
        controller_id: cand.controller_id,
        source_object_id: cand.source_object_id,
        x_value: Map.get(ev, :x_value) || 0,
        convoked_by: event_convoked_by(ev),
        choices: choices
      })

    if count > 0 do
      updated = Map.update(ev.enters_with_counters || %{}, kind, count, &(&1 + count))
      %{ev | enters_with_counters: updated}
    else
      ev
    end
  end

  defp entry_offer(_, _, cand, choice) when choice in [:riot, :unleash] do
    name = cand.source_name || "this permanent"

    action =
      case choice do
        :riot -> "have #{name} enter with an additional +1/+1 counter instead of gaining haste"
        :unleash -> "have #{name} enter with a +1/+1 counter on it"
      end

    {:entry_offer, :confirm_may, %{action: action}, []}
  end

  defp entry_offer(state, _, cand, {:pay_life, n}) do
    player = state.players[cand.controller_id]
    reserved = Map.get(Map.get(cand, :reserved_life_paid, %{}), cand.controller_id, 0)

    if player != nil and not player.lost? and
         Preme.LifePayment.payable?(player.life - reserved, n) do
      opts = %{
        allow_mana_abilities?: false,
        has_x?: false,
        mana_cost: %{},
        life_cost: n,
        energy_cost: 0,
        cost: [{:pay_life, n}],
        non_mana_payable?: true,
        pool: %{},
        usable_pool: %{}
      }

      {:entry_offer, :pay_optional_cost, opts, []}
    else
      :unpaid
    end
  end

  defp entry_offer(
         state,
         ev,
         %{controller_id: pid, source_object_id: src_oid},
         {:reveal, reveal_pred, control}
       ) do
    entering_oid = entering_object_id(ev)
    norm_reveal = Predicate.normalize(reveal_pred)

    candidates =
      state
      |> Zones.ids({:hand, pid})
      |> Enum.reject(&(&1 == entering_oid))
      |> Enum.filter(fn oid ->
        with %GameObject{} = obj <- Map.get(state.objects, oid),
             {:ok, chars} <- Characteristics.get(state, oid) do
          ctx =
            Predicate.context_for_object(obj, %{controller_id: pid, source_object_id: src_oid})

          Predicate.matches_object?(chars, norm_reveal, ctx)
        else
          _ -> false
        end
      end)

    cond do
      candidates != [] -> object_offer(:reveal, candidates)
      controls_matching_permanent?(state, pid, control, src_oid) -> :waived
      true -> :unpaid
    end
  end

  defp entry_offer(
         state,
         ev,
         %{controller_id: pid, source_object_id: src_oid} = cand,
         {:return, perm_pred}
       ) do
    reserved = Map.get(cand, :reserved_return_oids, MapSet.new())
    chars_map = Characteristics.all(state)
    norm_pred = Predicate.normalize({:and, [:permanent, {:controller, :you}, perm_pred]})

    candidates =
      state
      |> Zones.ids(:battlefield)
      |> Enum.reject(&(&1 == Map.get(ev, :object_id) or MapSet.member?(reserved, &1)))
      |> Enum.filter(fn oid ->
        with %GameObject{} = obj <- Map.get(state.objects, oid),
             %{} = chars <- Map.get(chars_map, oid) do
          ctx =
            Predicate.context_for_object(obj, %{controller_id: pid, source_object_id: src_oid})

          Predicate.matches_object?(chars, norm_pred, ctx)
        else
          _ -> false
        end
      end)

    if candidates == [], do: :unpaid, else: object_offer(:return, candidates)
  end

  defp object_offer(reason, ids) do
    {:entry_offer, :choose_objects, %{candidates: ids, min: 0, max: 1, reason: reason}, ids}
  end

  defp event_convoked_by(%Events.MoveZone{} = ev), do: Events.MoveZone.meta(ev, :convoked_by)
  defp event_convoked_by(_ev), do: nil

  defp zone_key(:exile, _obj), do: :exile
  defp zone_key(:graveyard, obj), do: {:graveyard, obj.owner_id}
  defp zone_key(:hand, obj), do: {:hand, obj.owner_id}
  defp zone_key(:battlefield, _obj), do: :battlefield

  defp zone_kind({kind, _pid}), do: kind
  defp zone_kind(kind), do: kind

  # --- Choice helpers ---

  # CR 616.1: the affected player, or the affected object's controller (its owner if it
  # has none).
  defp affected_player(state, sctx, :damage, %Events.DealDamage{target: target}) do
    case target do
      {:player, pid} ->
        pid

      {:object, oid} ->
        case object_chars(state, sctx, oid) do
          %{controller_id: c} -> c
          _ -> nil
        end
    end
  end

  defp affected_player(_state, _sctx, :life_gain, ev), do: ev.player_id
  defp affected_player(_state, _sctx, :player_counters, ev), do: ev.player_id
  defp affected_player(_state, _sctx, :tokens, ev), do: ev.controller_id
  defp affected_player(_state, _sctx, :explore, %Events.Explore{controller_id: c}), do: c
  defp affected_player(_state, _sctx, :enter, %Events.CreateToken{controller_id: c}), do: c

  defp affected_player(state, _sctx, :enter, %Events.MoveZone{object_id: oid} = ev) do
    ev.controller_id || Map.fetch!(state.objects, oid).owner_id
  end

  defp affected_player(state, sctx, kind, %{object_id: oid})
       when kind in [:counters, :zone_move, :untap, :destroy, :turn_face_up] do
    case Map.get(state.objects, oid) do
      %GameObject{zone: zone, owner_id: owner} when zone in [:battlefield, :stack] ->
        case object_chars(state, sctx, oid) do
          %{controller_id: c} -> c
          _ -> owner
        end

      %GameObject{owner_id: owner} ->
        owner

      _ ->
        nil
    end
  end

  defp affected_player(_state, _sctx, _kind, _ev), do: nil

  defp interchangeable?([first | rest]) do
    not is_nil(first.text) and
      Enum.all?(rest, &(&1.text == first.text and &1.modification == first.modification))
  end

  defp pattern_counter_kind(%{pattern: {:put_counters_by, _, _, kind}}), do: kind
  defp pattern_counter_kind(_), do: :any

  defp counter_kind_matches?(:any, _ev_kind), do: true
  defp counter_kind_matches?(kind, ev_kind), do: kind == ev_kind

  defp actor_matches?(:any, _by_pid, _ctrl), do: true
  defp actor_matches?(:you, by_pid, ctrl), do: not is_nil(ctrl) and by_pid == ctrl
  defp actor_matches?(:opponent, by_pid, ctrl), do: not is_nil(by_pid) and by_pid != ctrl
  defp actor_matches?(_other, _by_pid, _ctrl), do: false

  defp controls_matching_permanent?(_state, _pid, nil, _src_oid), do: false

  defp controls_matching_permanent?(state, pid, pred, src_oid) do
    chars_map = Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)

    state
    |> Zones.ids(:battlefield)
    |> Enum.any?(fn oid ->
      with %GameObject{} = obj <- Map.get(state.objects, oid),
           %{} = chars <- Map.get(chars_map, oid) do
        ctx = Predicate.context_for_object(obj, %{controller_id: pid, source_object_id: src_oid})
        Predicate.matches_object?(chars, norm_pred, ctx)
      else
        _ -> false
      end
    end)
  end

  defp cand_order(cand), do: {cand.timestamp || 0, inspect(cand.key)}

  defp candidate_summary(cand) do
    cand
    |> Map.take([:kind, :source_object_id, :source_entity_id, :source_name, :line, :text, :hit])
    |> Map.put(:id, cand.key)
  end

  defp event_summary(%Events.DealDamage{} = ev),
    do: %{
      kind: :damage,
      source_id: ev.source_id,
      target: ev.target,
      amount: ev.amount,
      combat?: ev.combat?
    }

  defp event_summary(%Events.MoveZone{} = ev),
    do: %{kind: :zone_move, object_id: ev.object_id, to: ev.to}

  defp event_summary(%Events.LifeChange{} = ev),
    do: %{kind: :life_gain, player_id: ev.player_id, amount: ev.delta}

  defp event_summary(%Events.CreateToken{} = ev),
    do: %{kind: :create_tokens, controller_id: ev.controller_id}

  defp event_summary(%Events.AddCounter{} = ev), do: %{kind: :counters, object_id: ev.object_id}

  defp event_summary(%Events.AddPlayerCounter{} = ev),
    do: %{kind: :player_counters, player_id: ev.player_id}

  defp event_summary(%Events.DestroyPermanent{} = ev),
    do: %{kind: :destroy, object_id: ev.object_id}

  defp event_summary(%Events.Explore{} = ev),
    do: %{kind: :explore, object_id: ev.object_id, count: ev.count}

  defp event_summary(%Events.TurnedFaceUp{} = ev),
    do: %{kind: :turn_face_up, object_id: ev.object_id}

  defp event_summary(other), do: %{kind: other.__struct__}

  defp prospective_face_up(state, %Events.TurnedFaceUp{object_id: oid}) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield, face_down?: true} = obj ->
        hyp_obj = %{obj | face_down?: false, meta: %{obj.meta | face_down_kind: nil}}
        hyp_state = %{state | objects: Map.put(state.objects, oid, hyp_obj)}
        hyp_chars = Layers.evaluate_object(hyp_state, oid)
        {hyp_state, hyp_obj, hyp_chars}

      _ ->
        nil
    end
  end

  defp megamorph_turn_face_up_candidates(
         %Events.TurnedFaceUp{object_id: oid, method: :megamorph},
         hyp_obj,
         hyp_chars
       ) do
    [
      %{
        key: {:rule, :megamorph, oid},
        kind: :replacement,
        controller_id: hyp_chars.controller_id,
        source_object_id: oid,
        source_entity_id: hyp_obj.entity_id,
        source_name: hyp_chars.name,
        line: nil,
        text: "CR 702.37b",
        timestamp: 0,
        pattern: {:turn_face_up, :self},
        modification: {:enters_with_counters, "+1/+1", 1},
        affected: nil
      }
    ]
  end

  defp megamorph_turn_face_up_candidates(_ev, _hyp_obj, _hyp_chars), do: []

  defp self_turn_face_up_ability_candidates(hyp_state, ev, hyp_obj, hyp_chars) do
    oid = ev.object_id

    hyp_chars.abilities
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{
         kind: :replacement,
         event: :turned_face_up,
         applies_to: :self,
         replace_with: {:enters_with_counters, kind, count_expr}
       } = ab, idx}
      when is_binary(kind) ->
        cond_expr = Map.get(ab, :condition)

        cond_ok? =
          is_nil(cond_expr) or
            Eval.eval_bool(
              hyp_state,
              cond_expr,
              %{
                controller_id: hyp_chars.controller_id,
                source_object_id: oid,
                x_value: ev.x_value || 0
              },
              %{}
            )

        if cond_ok? do
          [
            %{
              key: {:turn_face_up, oid, Map.get(ab, :id, idx)},
              kind: :replacement,
              controller_id: hyp_chars.controller_id,
              source_object_id: oid,
              source_entity_id: hyp_obj.entity_id,
              source_name: hyp_chars.name,
              line: Map.get(ab, :line),
              text: Map.get(ab, :text),
              timestamp: hyp_obj.timestamp,
              pattern: {:turn_face_up, :self},
              modification: {:enters_with_counters, kind, count_expr},
              affected: nil
            }
          ]
        else
          []
        end

      _ ->
        []
    end)
  end

  defp explore_object_chars_and_meta(state, sctx, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield} = obj ->
        case object_chars(state, sctx, oid) do
          %{} = chars -> {chars, obj}
          _ -> nil
        end

      _ ->
        case Map.get(state.lki, oid) do
          %Preme.LKI{characteristics: %{} = chars} = lki -> {chars, lki}
          _ -> nil
        end
    end
  end

  defp battlefield_recipient_matches?(state, _sctx, oid, :permanent_or_player, _cand) do
    match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid))
  end

  defp battlefield_recipient_matches?(state, sctx, oid, pred, cand) do
    battlefield_object_matches_pred?(state, sctx, oid, pred, cand)
  end

  defp battlefield_object_matches_pred?(state, sctx, oid, pred, cand) do
    with %GameObject{zone: :battlefield} = obj <- Map.get(state.objects, oid),
         %{} = chars <- object_chars(state, sctx, oid) do
      object_matches?(state, chars, obj, pred, cand)
    else
      _ -> false
    end
  end

  defp copy_candidate_matches?(state, chars_map, oid, norm, base_ctx) do
    with %GameObject{} = obj <- Map.get(state.objects, oid),
         %{} = chars <- Map.get(chars_map, oid) do
      Predicate.matches_object?(chars, norm, Predicate.context_for_object(obj, base_ctx))
    else
      _ -> false
    end
  end

  defp maybe_put_source_chars(ctx, %{source_chars: %{} = sc}), do: Map.put(ctx, :source_chars, sc)
  defp maybe_put_source_chars(ctx, _cand), do: ctx
end
