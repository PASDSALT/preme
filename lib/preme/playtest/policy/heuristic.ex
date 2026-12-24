defmodule Preme.Playtest.Policy.Heuristic do
  @moduledoc """
  Fast, deterministic, zero-API `Preme.Playtest.Policy` baseline for playtesting
  and universal valid-answer fallback (`default_prompt_answer/3`) covering all
  `Preme.Prompt` kinds.

  During priority windows, plays lands first, then casts the highest-scoring
  spell (weighting mana value plus a creature bonus), takes special actions,
  activates non-mana abilities while under a per-turn step threshold, and
  otherwise passes priority.
  """

  @behaviour Preme.Playtest.Policy

  alias Preme.Playtest.Policy
  alias Preme.Playtest.StateFormatter
  alias Preme.Projection
  alias Preme.Prompt.Choices
  alias Preme.Templates.CreatureTypes

  @doc """
  Deterministically selects a priority action from `legal_actions`.

  Ignores `:concede` and mana abilities, preferring land plays, then spells
  (maximizing `mana_value + 2` for creatures), then special actions, then
  non-mana activated abilities (suppressed once `ctx[:steps_this_turn] > 20` to
  avoid activation loops), and otherwise `:pass_priority`.
  """
  @impl true
  def choose_action(proj, legal_actions, _recent_events, ctx) do
    actionable =
      Enum.reject(legal_actions, fn
        :concede -> true
        {:activate_mana_ability, _, _} -> true
        _ -> false
      end)

    lands =
      Enum.filter(actionable, &(match?({:play_land, _}, &1) or match?({:play_land, _, _}, &1)))

    spells =
      Enum.filter(actionable, &(match?({:cast_spell, _, _}, &1) or match?({:cast_spell, _}, &1)))

    abilities = Enum.filter(actionable, &match?({:activate_ability, _, _}, &1))
    specials = Enum.filter(actionable, &match?({:special_action, _, _, _}, &1))

    # Deterministic priority preference: lands -> spells -> special actions ->
    # bounded non-mana activations -> pass priority.
    chosen =
      cond do
        lands != [] ->
          hd(lands)

        spells != [] ->
          pick_best_spell(spells, proj, ctx)

        specials != [] ->
          hd(specials)

        abilities != [] and not repeated_too_often?(abilities, ctx) ->
          hd(abilities)

        :pass_priority in legal_actions ->
          :pass_priority

        true ->
          hd(legal_actions)
      end

    {chosen, ctx}
  end

  defp pick_best_spell(spells, proj, _ctx) do
    by_id = StateFormatter.index_objects(proj)

    Enum.max_by(spells, fn action ->
      oid = elem(action, 1)
      obj = Map.get(by_id, oid, %{})
      mv = Map.get(obj, :mana_value, 0)
      creature_bonus = if :creature in Map.get(obj, :types, []), do: 2, else: 0

      # Prefer casting creatures over similarly costed non-creatures.
      mv + creature_bonus
    end)
  end

  defp repeated_too_often?(_abilities, %{steps_this_turn: n}) when is_integer(n) and n > 20,
    do: true

  defp repeated_too_often?(_abilities, _ctx), do: false

  @doc """
  Delegates to `default_prompt_answer/3` to return a valid deterministic answer
  for `prompt`.
  """
  @impl true
  def answer_prompt(proj, prompt, _recent_events, ctx) do
    {answer, next_ctx} = default_prompt_answer(proj, prompt, ctx)
    {answer, next_ctx}
  end

  @doc """
  Computes a deterministic valid heuristic answer for any projected
  `Preme.Prompt` kind (including squad, proliferate, mulligans, modal/target,
  cost, mana, replacement, exile, library, counter, naming, combat declaration,
  and combat damage assignment prompts).

  Unknown prompt kinds return `:cancel` when `prompt[:cancellable?]` is `true`
  or `[]` otherwise.
  """
  @spec default_prompt_answer(map(), map(), map()) :: {term(), map()}
  def default_prompt_answer(proj, %{kind: :choose_squad, options: opts}, ctx) do
    spare =
      Projection.mana_summary(proj, proj.viewer_id).floating_plus_untapped_sources -
        opts.base_mana_value

    count = div(max(spare, 0), max(Preme.ManaCost.mana_value(opts.squad_cost), 1))
    {count, ctx}
  end

  def default_prompt_answer(_proj, %{kind: :proliferate, options: opts}, ctx),
    do: {Enum.take(opts.candidates, 1), ctx}

  def default_prompt_answer(proj, %{kind: kind, options: opts} = prompt, ctx) do
    ans =
      case kind do
        :choose_starting_player ->
          players = Map.get(opts, :players, [])
          if proj.viewer_id in players, do: proj.viewer_id, else: List.first(players)

        :mulligan_decision ->
          hand = Map.get(opts, :hand, [])
          choices = Map.get(opts, :choices, [:keep, :mulligan])
          lands = Enum.count(hand, &(:land in Map.get(&1, :types, [])))

          if :mulligan in choices and length(hand) >= 6 and (lands < 2 or lands > 5) do
            :mulligan
          else
            :keep
          end

        :mulligan_bottom ->
          hand = Map.get(opts, :hand, [])
          count = Map.get(opts, :count, 1)

          hand
          |> Enum.sort_by(fn c -> -Map.get(c, :mana_value, 0) end)
          |> Enum.take(count)
          |> Enum.map(&card_id/1)

        :opening_hand ->
          opts |> Map.get(:candidates, []) |> Enum.map(&card_id/1)

        :confirm_may ->
          true

        :choose_kicker ->
          false

        :choose_buyback ->
          false

        :pay_optional_cost ->
          false

        :choose_color ->
          :white

        :choose_mana ->
          first = opts |> Map.get(:allowed, [:W]) |> List.first()

          if Map.get(opts, :any_combination?, false) do
            List.duplicate(first, Map.get(opts, :amount, 1))
          else
            first
          end

        :choose_player ->
          players = Map.get(opts, :players, [])
          Enum.find(players, &(&1 != proj.viewer_id)) || List.first(players)

        :choose_option ->
          opts |> Map.get(:options, []) |> List.first()

        :choose_pile ->
          opts |> Map.get(:piles, [:face_up, :face_down]) |> List.first()

        :choose_cast_plan ->
          opts |> Map.get(:plans, []) |> List.first() |> Map.get(:id)

        :choose_additional_cost ->
          choose_additional_cost(proj, opts)

        :choose_play_permission ->
          opts |> Map.get(:permissions, []) |> List.first() |> Map.get(:id)

        :choose_replacement ->
          opts |> Map.get(:candidates, []) |> List.first() |> Map.get(:id)

        :choose_hybrid ->
          opts |> Map.get(:alternatives, []) |> List.first()

        :choose_cast_from_exile ->
          case Map.get(opts, :cards, []) do
            [first | _] -> {:cast, card_id(first)}
            [] -> :done
          end

        :legend_rule ->
          opts |> Map.get(:candidates, []) |> List.first() |> card_id()

        :choose_attach ->
          opts |> Map.get(:legal_targets, []) |> List.first()

        :choose_x ->
          min_x = Map.get(opts, :min, 0)
          max_x = Map.get(opts, :max) || min_x + 3
          min(max(min_x, 2), max_x)

        :choose_modes ->
          choose_heuristic_modes(prompt, opts)

        :choose_targets ->
          choose_heuristic_targets(proj, opts)

        :choose_new_targets ->
          :keep

        :retarget_stack_object ->
          opts
          |> Map.get(:slots, [])
          |> Enum.flat_map(fn slot ->
            current = Map.get(slot, :current, [])

            others =
              Map.get(slot, :other_legal_targets) ||
                Enum.reject(Map.get(slot, :legal_targets, []), &(&1 in current))

            Enum.take(others, length(current))
          end)

        :divide_among_targets ->
          targets = Map.get(opts, :targets, [])
          total = Map.get(opts, :total, 0)
          even_divide(targets, total)

        :choose_prevention_split ->
          entries = Map.get(opts, :entries, [])

          avail =
            Map.get(opts, :remaining) || get_in(opts, [:shield, :remaining]) ||
              get_in(opts, [:shield, :amount]) || Map.get(opts, :amount, 0)

          split_prevention(entries, avail)

        :discard ->
          if Map.get(opts, :optional?, false) do
            []
          else
            pick_worst_cards(Map.get(opts, :hand, []), Map.get(opts, :count, 1))
          end

        :cleanup_discard ->
          pick_worst_cards(Map.get(opts, :hand, []), Map.get(opts, :count, 1))

        :sacrifice_objects ->
          if Map.get(opts, :optional?, false) do
            []
          else
            cands = Map.get(opts, :candidates, [])
            k = Map.get(opts, :count) || Map.get(opts, :min, 1)
            cands |> Enum.take(k) |> Enum.map(&card_id/1)
          end

        :pay_cost_objects ->
          cands = Map.get(opts, :candidates, [])

          if Map.get(opts, :mode) == :min_total_power do
            min_p = Map.get(opts, :min_power, 0)
            powers = Map.get(opts, :candidate_powers, %{})
            pick_min_total_power(cands, powers, min_p)
          else
            k = Map.get(opts, :count, 1)
            cands |> Enum.take(k) |> Enum.map(&card_id/1)
          end

        :choose_objects ->
          cands = Map.get(opts, :candidates) || Map.get(opts, :cards, [])
          min_n = Map.get(opts, :min, 0)
          max_n = Map.get(opts, :max, length(cands))
          want = min(max(min_n, min(1, max_n)), length(cands))
          cands |> Enum.take(want) |> Enum.map(&card_id/1)

        :search_library ->
          cands = Map.get(opts, :candidates, [])
          max_n = Map.get(opts, :max, 1)
          min_n = Map.get(opts, :min, 0)
          want = min(max(min_n, min(1, max_n)), length(cands))
          cands |> Enum.take(want) |> Enum.map(&card_id/1)

        :choose_keep_per_type ->
          types = Map.get(opts, :types, [])
          cbt = Map.get(opts, :candidates_by_type, %{})
          Map.new(types, fn t -> {t, cbt |> Map.get(t, []) |> List.first()} end)

        :scry ->
          ids = opts |> Map.get(:cards, []) |> Enum.map(&card_id/1)
          %{top: ids, bottom: []}

        :surveil ->
          ids = opts |> Map.get(:cards, []) |> Enum.map(&card_id/1)
          %{top: ids, graveyard: []}

        :separate_piles ->
          ids = opts |> Map.get(:cards, []) |> Enum.map(&card_id/1)
          half = div(length(ids), 2)
          {fu, fd} = Enum.split(ids, half)
          %{face_up: fu, face_down: fd}

        :order_triggers ->
          Map.get(opts, :trigger_ids, [])

        :order_library_cards ->
          opts |> Map.get(:cards, []) |> Enum.map(&card_id/1)

        :order_graveyard_cards ->
          opts |> Map.get(:cards, []) |> Enum.map(&card_id/1)

        :remove_counters ->
          pick_counter_removals(Map.get(opts, :candidates, []), Map.get(opts, :total, 1))

        :choose_creature_type ->
          pick_relevant_creature_type(proj)

        :choose_card_name ->
          pick_relevant_card_name(proj, opts, ctx)

        :declare_attackers ->
          choose_heuristic_attackers(proj, opts)

        :declare_blockers ->
          choose_heuristic_blockers(proj, opts)

        :assign_combat_damage ->
          assign_heuristic_combat_damage(Map.get(opts, :attackers, %{}))

        _other ->
          if Map.get(prompt, :cancellable?, false), do: :cancel, else: []
      end

    {ans, ctx}
  end

  defp choose_additional_cost(proj, %{choices: [%{id: :offspring} = pay, decline]} = opts) do
    available = Projection.mana_summary(proj, proj.viewer_id).floating_plus_untapped_sources
    if available >= opts.base_mana_value + pay.mana_value, do: pay.index, else: decline.index
  end

  defp choose_additional_cost(_, %{choices: [first | _]}), do: first.index

  defp choose_heuristic_modes(prompt, opts) do
    case Choices.trivial_answer(prompt) do
      {:ok, forced} ->
        forced

      :none ->
        legal = Map.get(opts, :legal_modes, [])
        min_m = Map.get(opts, :min, 1)
        allow_repeat? = Map.get(opts, :allow_repeat?, false)
        picked = Enum.take(legal, min_m)

        if allow_repeat? and length(picked) < min_m and legal != [] do
          List.duplicate(hd(legal), min_m - length(picked)) ++ picked
        else
          picked
        end
    end
  end

  defp card_id(%{object_id: oid}), do: oid
  defp card_id(oid) when is_integer(oid), do: oid

  defp choose_heuristic_targets(proj, opts) do
    legal = Map.get(opts, :legal_targets, [])
    min_t = Map.get(opts, :min_targets) || get_in(opts, [:spec, :min]) || 1
    max_t = Map.get(opts, :max_targets) || get_in(opts, [:spec, :max]) || min_t
    want = min(max(min_t, min(1, max_t)), length(legal))

    # Prefer opponent players and permanents for targeting prompts; otherwise
    # fall back to the first legal target.
    by_id = StateFormatter.index_objects(proj)
    me = proj.viewer_id

    sorted =
      Enum.sort_by(legal, fn
        {:player, pid} ->
          if pid != me, do: 0, else: 2

        {:object, oid} ->
          case Map.get(by_id, oid) do
            %{controller_id: ctrl} when ctrl != me -> 0
            _ -> 1
          end

        _ ->
          1
      end)

    Enum.take(sorted, want)
  end

  defp pick_worst_cards(cards, count) do
    cards
    |> Enum.sort_by(fn c ->
      if :land in Map.get(c, :types, []), do: 0, else: 10 - min(Map.get(c, :mana_value, 0), 9)
    end)
    |> Enum.take(count)
    |> Enum.map(&card_id/1)
  end

  defp pick_min_total_power(cands, powers, min_power) do
    cands
    |> Enum.map(&card_id/1)
    |> Enum.sort_by(&(-Map.get(powers, &1, 0)))
    |> Enum.reduce_while({[], 0}, fn oid, {acc, sum} ->
      next_acc = [oid | acc]
      next_sum = sum + Map.get(powers, oid, 0)

      if next_sum >= min_power,
        do: {:halt, {next_acc, next_sum}},
        else: {:cont, {next_acc, next_sum}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp even_divide([], _total), do: %{}

  defp even_divide(targets, total) do
    n = length(targets)
    base = div(total, n)
    rem_n = rem(total, n)

    targets
    |> Enum.with_index()
    |> Map.new(fn {t, idx} -> {t, base + if(idx < rem_n, do: 1, else: 0)} end)
  end

  defp split_prevention(entries, avail) do
    {map, _rem} =
      Enum.reduce(entries, {%{}, avail}, fn entry, {acc, left} ->
        idx = Map.get(entry, :index) || Map.get(entry, :id)
        dmg = Map.get(entry, :amount, 0)
        give = min(left, dmg)
        {Map.put(acc, idx, give), left - give}
      end)

    map
  end

  defp pick_counter_removals(cands, total) do
    {acc, _rem} =
      Enum.reduce(cands, {%{}, total}, fn cand, {acc, left} ->
        if left <= 0 do
          {acc, 0}
        else
          oid = card_id(cand)
          counters = Map.get(cand, :counters, %{})

          Enum.reduce(counters, {acc, left}, fn {kind, avail}, {a2, l2} ->
            if l2 <= 0 or avail <= 0 do
              {a2, l2}
            else
              take = min(l2, avail)
              inner = Map.get(a2, oid, %{})
              {Map.put(a2, oid, Map.put(inner, kind, take)), l2 - take}
            end
          end)
        end
      end)

    acc
  end

  defp pick_relevant_creature_type(proj) do
    present =
      proj.battlefield
      |> Enum.flat_map(&Map.get(&1, :subtypes, []))
      |> Enum.find(&CreatureTypes.member?/1)

    present || "Human"
  end

  defp pick_relevant_card_name(proj, opts, ctx) do
    from_looked =
      opts
      |> Map.get(:looked_hand, [])
      |> Enum.map(&Map.get(&1, :name))
      |> Enum.find(&is_binary/1)

    from_bf =
      proj.battlefield
      |> Enum.map(& &1.name)
      |> Enum.find(&is_binary/1)

    from_store =
      case ctx do
        %{card_store: %{valid_card_names: names}} -> Enum.at(names, 0)
        _ -> nil
      end

    from_looked || from_bf || from_store || "Plains"
  end

  defp choose_heuristic_attackers(proj, opts) do
    candidates = Map.get(opts, :candidates, [])
    valid_targets = Map.get(opts, :valid_targets, [])

    case valid_targets do
      [] ->
        %{}

      [_ | _] ->
        by_id = StateFormatter.index_objects(proj)

        opp_blockers =
          Enum.filter(proj.battlefield, fn o ->
            o.controller_id != proj.viewer_id and :creature in o.types and not o.tapped?
          end)

        max_opp_power =
          opp_blockers
          |> Enum.map(&(Map.get(&1, :power) || 0))
          |> Enum.max(fn -> 0 end)

        candidates
        |> Enum.filter(fn oid ->
          obj = Map.get(by_id, oid, %{})
          p = Map.get(obj, :power) || 0
          t = Map.get(obj, :toughness) || 0
          flying? = :flying in Map.get(obj, :keywords, [])
          p > 0 and (opp_blockers == [] or flying? or t > max_opp_power or p >= max_opp_power)
        end)
        |> Policy.default_attacks(opts)
    end
  end

  defp choose_heuristic_blockers(proj, opts) do
    candidates = Map.get(opts, :candidates, [])
    attackers = Map.get(opts, :attackers, [])
    by_id = StateFormatter.index_objects(proj)

    sorted_attackers =
      Enum.sort_by(attackers, fn aid ->
        -(Map.get(Map.get(by_id, aid, %{}), :power) || 0)
      end)

    # Greedily match blockers that survive or trade with the highest-power
    # incoming attackers while respecting flying/reach.
    {blocks, _used} =
      Enum.reduce(sorted_attackers, {%{}, MapSet.new()}, fn aid, {acc, used} ->
        atk = Map.get(by_id, aid, %{})
        atk_p = Map.get(atk, :power) || 0
        atk_t = Map.get(atk, :toughness) || 1
        atk_flying? = :flying in Map.get(atk, :keywords, [])

        eligible =
          opts
          |> Map.get(:eligible_blockers, %{})
          |> Map.get(aid, candidates)
          |> Enum.filter(fn bid ->
            not MapSet.member?(used, bid) and
              can_likely_block?(Map.get(by_id, bid, %{}), atk_flying?)
          end)

        best =
          Enum.find(eligible, fn bid ->
            b = Map.get(by_id, bid, %{})
            bp = Map.get(b, :power) || 0
            bt = Map.get(b, :toughness) || 0
            bt > atk_p or bp >= atk_t
          end)

        if best do
          {Map.put(acc, best, [aid]), MapSet.put(used, best)}
        else
          {acc, used}
        end
      end)

    check_blocking_company(blocks, opts)
  end

  defp check_blocking_company(blocks, opts) do
    fallback = Map.get(opts, :compulsory_pair, %{})

    case Map.keys(blocks) do
      [] -> fallback
      [id] -> if id in Map.get(opts, :needs_company, []), do: fallback, else: blocks
      _ -> blocks
    end
  end

  defp can_likely_block?(blocker, true) do
    kws = Map.get(blocker, :keywords, [])
    :flying in kws or :reach in kws
  end

  defp can_likely_block?(_blocker, false), do: true

  defp assign_heuristic_combat_damage(attackers) do
    Map.new(attackers, fn {aid, spec} ->
      power = Map.get(spec, :power, 0)
      blockers = Map.get(spec, :blockers, [])
      trample? = Map.get(spec, :trample?, false) == true
      attack_target = Map.get(spec, :attack_target)

      dist =
        case blockers do
          [] ->
            if attack_target, do: %{attack_target => power}, else: %{}

          [first | rest] ->
            base = Map.new(blockers, &{&1, 0})

            if trample? and not is_nil(attack_target) do
              # Assign all damage to the first blocker (always legal without
              # needing to compute lethal damage under prevention/deathtouch).
              base |> Map.put(first, power) |> Map.put(attack_target, 0)
            else
              _ = rest
              Map.put(base, first, power)
            end
        end

      {aid, dist}
    end)
  end
end
