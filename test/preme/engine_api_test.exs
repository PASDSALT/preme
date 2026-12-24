defmodule Preme.EngineApiTest do
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    CardStore,
    Combat,
    CombatState,
    Determinize,
    Engine,
    Projection,
    Zones
  }

  alias Preme.Playtest.{Auto, Session, Attempt, Runner, Reproducer}
  alias Preme.Effects.VM
  alias Preme.Oracle.Setup

  defp card(name, attrs) do
    struct!(
      CardDefinition,
      [oracle_id: name, name: name, layout: "normal", supported?: true] ++ attrs
    )
  end

  defp creature(name, keys) do
    card(name,
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [%{kind: :keyword, keywords: keys, id: {:line, 1}, line: 1}]
    )
  end

  defp game(keys \\ [:menace], lands \\ 1) do
    cards = [
      card("Land", types: [:land], subtypes: ["Forest"]),
      card("Spell", types: [:artifact], mana_cost: %{generic: 7}, mana_value: 7),
      creature("Attacker", keys),
      creature("Blocker", [:reach])
    ]

    store = CardStore.new(cards)

    common = %{
      "library" => ~w(Land Spell Attacker Blocker Land Spell),
      "hand" => ["Spell"],
      "filler" => 0
    }

    alice = Map.put(common, "battlefield", ["Attacker" | List.duplicate("Land", lands)])
    bob = Map.put(common, "battlefield", ["Blocker", "Blocker", "Land"])
    {:ok, s, _} = Setup.build(%{"setup" => %{"alice" => alice, "bob" => bob}}, store)
    s
  end

  test "one snapshot, independent seat visibility and quiet positions" do
    s = game([{:ward, [mana: %{generic: 2}]}, {:protection, {:color, :black}}])
    views = Projection.for_players(s, [:alice, :bob, :spectator])

    for {id, v} <- views do
      assert v == Projection.for_player(s, id)
      assert %{total_lands: 1, untapped_sources: 1, G: 1} = v.players.alice.mana_supply
      assert Enum.any?(v.battlefield, &(&1.repeatable_mana_colors == [:G]))
      assert Enum.any?(v.battlefield, &(length(&1.keyword_spec) == 2))
    end

    assert Engine.quiescent?(s)
    refute Engine.quiescent?(%{s | status: :finished})
    refute Engine.quiescent?(%{s | phase: :combat})
    refute Engine.quiescent?(put_in(s.zones[:stack], [1]))
    refute Engine.quiescent?(%{s | pending_prompt: %{}})
  end

  test "hidden hand/library permutation disappears, visible hands and zone counts stay fixed" do
    s = game()
    [h] = Zones.ids(s, {:hand, :bob})
    [l | rest] = Zones.ids(s, {:library, :bob})

    swapped =
      s
      |> put_in([Access.key(:zones), {:hand, :bob}], [l])
      |> put_in([Access.key(:zones), {:library, :bob}], Enum.reverse([h | rest]))
      |> put_in([Access.key(:objects), l, Access.key(:zone)], {:hand, :bob})
      |> put_in([Access.key(:objects), h, Access.key(:zone)], {:library, :bob})

    assert Projection.for_player(s, :alice) == Projection.for_player(swapped, :alice)
    assert {:ok, w} = Determinize.sample(s, :alice, 17)
    assert {:ok, ^w} = Determinize.sample(swapped, :alice, 17)
    assert {:ok, w2} = Determinize.sample(s, :alice, 18)
    refute w.zones == w2.zones
    assert Projection.for_player(w, :alice) == Projection.for_player(s, :alice)

    for {zone, ids} <- w.zones do
      assert length(ids) == length(s.zones[zone])
      for id <- ids, do: assert(w.objects[id].zone == zone)
    end
  end

  test "private library prompts remain answerable in the sampled world" do
    for op <- [
          {:scry, :controller, 2},
          {:surveil, :controller, 2},
          {:look_top_and_pick, :controller, 2, :card,
           %{max: 1, destination: :hand, reveal?: false, rest_destination: :graveyard}},
          {:search_library, :controller, :card,
           %{
             max: 1,
             up_to?: false,
             destination: :hand,
             tapped?: false,
             reveal?: false,
             shuffle?: true
           }}
        ] do
      {:awaiting_input, :alice, p, s, _} =
        VM.run(game(), op, %{controller_id: :alice, source_object_id: nil})

      assert nil == Projection.describe_prompt(s, :bob)
      assert {:ok, w} = Determinize.sample(s, :alice, 11)
      assert Projection.for_player(w, :alice) == Projection.for_player(s, :alice)
      spec = Projection.describe_prompt(w, :alice)
      refute Map.has_key?(spec, :continuation)
      assert spec.revealed_cards != []

      answer =
        case spec.choice_spec do
          {:partition, %{items: xs, buckets: [:top, key]}} -> %{key => [], top: xs}
          {:subset, %{candidates: [first | _]}} -> [first.value]
        end

      assert {:ok, _, _} = Attempt.run(w, :alice, {:respond, p.id, answer}, [])
    end
  end

  test "the first scry or surveil choice samples future seats without retaining their hidden order" do
    for kind <- [:scry, :surveil] do
      base = game()
      reversed = update_in(base.zones[{:library, :bob}], &Enum.reverse/1)

      begin = fn state ->
        {:awaiting_input, :alice, _, paused, _} =
          VM.run(state, {kind, :each_player, 2}, %{controller_id: :alice, source_object_id: nil})

        paused
      end

      original = begin.(base)
      other = begin.(reversed)

      assert Projection.describe_prompt(original, :alice) ==
               Projection.describe_prompt(other, :alice)

      assert {:error, :other_player_choice} = Determinize.sample(original, :bob, 1)

      stale = update_in(original.zones[{:library, :bob}], &Enum.reverse/1)
      assert {:error, :incompatible_checkpoint} = Determinize.sample(stale, :alice, 1)

      for seed <- 1..4 do
        assert {:ok, world} = Determinize.sample(original, :alice, seed)
        assert {:ok, ^world} = Determinize.sample(other, :alice, seed)

        assert Projection.describe_prompt(world, :alice) ==
                 Projection.describe_prompt(original, :alice)

        {alice_id, alice_reply} = split_library(world, :alice)

        assert {:awaiting_input, :bob, _, bob, _} =
                 Engine.handle_action(world, :alice, {:respond, alice_id, alice_reply})

        assert {:error, :batched_private_choices} = Determinize.sample(bob, :bob, seed)
        assert nil == Projection.describe_prompt(bob, :alice)
        {bob_id, bob_reply} = split_library(bob, :bob)
        assert {:ok, done, _} = Engine.handle_action(bob, :bob, {:respond, bob_id, bob_reply})

        for pid <- [:alice, :bob] do
          [first, second | rest] = Zones.ids(world, {:library, pid})
          expected = if kind == :scry, do: [second | rest] ++ [first], else: [second | rest]
          assert Zones.ids(done, {:library, pid}) == expected

          if kind == :surveil do
            assert [grave] = Zones.ids(done, {:graveyard, pid})
            assert done.objects[grave].entity_id == world.objects[first].entity_id
          end
        end
      end
    end
  end

  test "an automatic empty completion allows the first actual respondent to sample" do
    library = for id <- 1..4, do: %{card_def: creature("Creature #{id}", [])}

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 17,
        players: %{alice: %{}, bob: %{library: library}, carol: %{library: library}}
      })

    for kind <- [:scry, :surveil] do
      {:awaiting_input, :bob, _, before, _} =
        VM.run(state, {kind, :each_player, 2}, %{controller_id: :alice, source_object_id: nil})

      assert {:ok, world} = Determinize.sample(before, :bob, 9)
      {id, reply} = split_library(world, :bob)

      assert {:awaiting_input, :carol, _, after_bob, _} =
               Engine.handle_action(world, :bob, {:respond, id, reply})

      assert {:error, :batched_private_choices} = Determinize.sample(after_bob, :carol, 9)
      {id, reply} = split_library(after_bob, :carol)
      assert {:ok, _, _} = Engine.handle_action(after_bob, :carol, {:respond, id, reply})
    end
  end

  test "unknown library batch formats cannot silently retain real hidden slots" do
    for kind <- [:scry, :surveil] do
      {:awaiting_input, :alice, prompt, state, _} =
        VM.run(game(), {kind, :each_player, 2}, %{controller_id: :alice, source_object_id: nil})

      {owner, fun, ctx} = prompt.continuation
      renamed = ctx |> Map.put(:next_seats, ctx.waiting) |> Map.delete(:waiting)

      for continuation <- [
            {owner, fun, renamed},
            {owner, fun, %{ctx | waiting: [:bob]}},
            {owner, fun, %{ctx | waiting: [{:bob, :bad}]}},
            {owner, fun, Map.put(ctx, :next_seats, ctx.waiting)},
            {owner, :unknown, ctx},
            {__MODULE__, fun, ctx}
          ] do
        changed = put_in(state.pending_prompt.continuation, continuation)
        assert {:error, :incompatible_checkpoint} = Determinize.sample(changed, :alice, 9)
      end
    end
  end

  defp split_library(state, pid) do
    %{id: id, choice_spec: {:partition, %{items: [first, second], buckets: [:top, other]}}} =
      Projection.describe_prompt(state, pid)

    assert [first, second] == Enum.take(Zones.ids(state, {:library, pid}), 2)
    {id, %{other => [first], top: [second]}}
  end

  test "partial cancellation preserves the sampled world and exactly the retained mana" do
    s = game([], 2)
    [spell] = Zones.ids(s, {:hand, :alice})

    [a, b] =
      for oid <- s.zones.battlefield,
          s.objects[oid].controller_id == :alice,
          s.objects[oid].base.name == "Land",
          do: oid

    {:awaiting_input, :alice, _, paying, _} =
      Engine.handle_action(s, :alice, {:cast_spell, spell})

    pending =
      Enum.reduce([a, b], paying, fn oid, state ->
        {:awaiting_input, :alice, _, next, _} =
          Engine.handle_action(
            state,
            :alice,
            {:activate_mana_ability, oid, {:intrinsic_mana, "Forest"}}
          )

        next
      end)

    id = pending.pending_prompt.id

    for seed <- [7, 42], keep <- [[], [a], [b], [a, b]] do
      assert {:ok, sampled} = Determinize.sample(pending, :alice, seed)
      action = {:respond, id, {:cancel, keep: keep}}
      assert {:ok, live, events} = Engine.handle_action(pending, :alice, action)
      assert {:ok, branch, ^events} = Engine.handle_action(sampled, :alice, action)
      assert {:ok, expected} = Determinize.sample(live, :alice, seed)
      assert branch == expected
      assert Enum.filter([a, b], &branch.objects[&1].tapped?) == keep

      assert Preme.ManaPool.non_zero_map(branch.players.alice.mana_pool) ==
               if(keep == [], do: %{}, else: %{G: length(keep)})
    end
  end

  test "automatic payment records both failures, then rolls back the sampled cast" do
    s = game()
    [oid] = Zones.ids(s, {:hand, :alice})
    action = {:cast_spell, oid}
    {{:ok, pending, _}, r, t} = Session.run(Session.new(), s, :alice, action, decision_ref: :cast)
    assert r.attempt_index == 1
    assert {:ok, w} = Determinize.sample(pending, :alice, 55)
    assert {:ok, expected} = Determinize.sample(s, :alice, 55)

    assert {{:stalled, :step_limit, restored, [first, retry, cancel], _}, _} =
             Auto.advance(w, t, max_steps: 1)

    assert first.outcome == {:error, :insufficient_mana}
    assert retry.recovery_of == 2
    assert cancel.recovery_of == 3
    assert cancel.outcome == {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1]}}
    assert restored.zones == expected.zones
    assert restored.rng == expected.rng
  end

  defmodule RecordingPolicy do
    alias Preme.Playtest.Policy.Heuristic
    defdelegate choose_action(view, legal, events, ctx), to: Heuristic

    def answer_prompt(view, prompt, events, ctx) do
      send(self(), {:policy_prompt, prompt})
      Heuristic.answer_prompt(view, prompt, events, ctx)
    end
  end

  test "the shared driver matches Runner on a seeded game" do
    land = card("Forest", types: [:land], subtypes: ["Forest"])
    bear = %{creature("Bear", [:vigilance]) | mana_cost: %{G: 1}, mana_value: 1}
    deck = List.duplicate(land, 8) ++ List.duplicate(bear, 9)
    decks = %{"seat1" => deck, "seat2" => deck}
    store = CardStore.new([land, bear])
    result = Runner.play_game(%{store: store}, decks, seed: 12, policy_mod: RecordingPolicy)
    {:awaiting_input, _, _, s, _} = Attempt.new_game(store, decks, result.turn_order, 12)
    {records, final} = drive(s, Session.new(), result.attempts, [])
    assert result.auto_pays > 0 and result.auto_passes > 0
    refute_received {:policy_prompt, _}
    assert final.outcome == result.outcome
    assert records == result.attempts
  end

  defp drive(s, t, expected, acc) do
    case Auto.advance(s, t, []) do
      {{:finished, final, rs, _}, _} ->
        {acc ++ rs, final}

      {{:decision_needed, d, state, rs, _}, session} ->
        record = Enum.at(expected, session.index)
        assert d.player_id == record.player_id

        if state.pending_prompt do
          expected_prompt = Projection.describe_prompt(state, d.player_id)
          assert_received {:policy_prompt, ^expected_prompt}
        end

        {{:ok, next, _}, r, t} =
          Session.run(session, state, d.player_id, record.action,
            decision_ref: record.decision_ref,
            confirmed_legal?: record.confirmed_legal?
          )

        drive(next, t, expected, acc ++ rs ++ [r])
    end
  end

  test "sampling rejects unfinished multi-player reflexive payments and hidden choices, allows public choices" do
    state = game()
    [source | _] = state.zones.battlefield
    ctx = %{controller_id: :alice, source_object_id: source}
    body = %{targets: [], effect: {:change_life, :gain, :controller, 1}}

    for {expected_mod, expected_fun, op} <- [
          {VM, :handle_may_pay_cost,
           {:may_pay_cost, :each_player, [{:mana, %{X: 1}}, {:pay_life, 2}],
            {:reflexive_trigger, body}}},
          {Preme.Effects.EachPlayer, :handle_answer, {:discard_cards, :each_player, 1}}
        ] do
      assert {:awaiting_input, :alice, prompt, next, _} = VM.run(state, op, ctx)
      assert {^expected_mod, ^expected_fun, _} = prompt.continuation
      assert {:error, :batched_private_choices} = Determinize.sample(next, :alice, 41)
    end

    # Public multi-player permanent choices (CR 101.4b) allow simulation before and after
    # an earlier player's public answer.
    assert {:awaiting_input, :alice, p_keep, keep_first, _} =
             VM.run(state, {:choose_keep_per_type_and_sacrifice, :each_player}, ctx)

    assert {:ok, _sampled_before} = Determinize.sample(keep_first, :alice, 41)
    answer = Map.new(p_keep.options.candidates_by_type, fn {type, [oid | _]} -> {type, oid} end)

    {:awaiting_input, :bob, p_bob, keep_last, _} =
      Engine.handle_action(keep_first, :alice, {:respond, answer})

    assert p_bob.options.earlier_choices == [%{player_id: :alice, choice: answer}]
    assert {:ok, sampled_after} = Determinize.sample(keep_last, :bob, 41)

    bob_answer =
      Map.new(p_bob.options.candidates_by_type, fn {type, [oid | _]} -> {type, oid} end)

    assert {:ok, _, _} = Engine.handle_action(sampled_after, :bob, {:respond, bob_answer})
  end

  test "the last seat cannot sample earlier reflexive payments or hidden discards, but can sample public sacrifices" do
    state = game([], 2)
    [source | _] = state.zones.battlefield
    ctx = %{controller_id: :alice, source_object_id: source}
    body = %{targets: [], effect: {:change_life, :gain, :controller, 1}}

    op =
      {:may_pay_cost, :each_player, [{:mana, %{X: 1}}, {:pay_life, 2}],
       {:reflexive_trigger, body}}

    {:awaiting_input, :alice, _, first, _} = VM.run(state, op, ctx)

    {:awaiting_input, :bob, p, last, _} =
      Engine.handle_action(first, :alice, {:respond, {:pay_x, 0}})

    assert {VM, :handle_may_pay_cost, %{more_pids: [], paid_entries: [_]}} = p.continuation
    assert {:error, :batched_private_choices} = Determinize.sample(last, :bob, 41)

    # Hidden discard choice: neither the card nor its ID appears in Bob's view, Bob's
    # entire view is independent of Alice's choice, and simulating after it is refused.
    {:awaiting_input, :alice, pd, disc_first, _} =
      VM.run(state, {:discard_cards, :each_player, 1}, ctx)

    [alice_card | _] = pd.options.hand

    {:awaiting_input, :bob, pd_bob, disc_last, _} =
      Engine.handle_action(disc_first, :alice, {:respond, [alice_card]})

    bob_view = Projection.for_player(disc_last, :bob)
    assert bob_view.pending_prompt.options.earlier_choices == []
    refute alice_card in collect_object_ids(bob_view)
    refute inspect(bob_view) =~ state.objects[alice_card].base.name
    assert pd_bob.options.earlier_choices == []
    assert {:error, :batched_private_choices} = Determinize.sample(disc_last, :bob, 41)

    # Public sacrifice choice (Innocent Blood style): Bob sees Alice's chosen permanent in
    # `earlier_choices`, and simulating after Alice's public answer succeeds.
    {:awaiting_input, :alice, ps, sac_first, _} =
      VM.run(state, {:choose_and_sacrifice, :each_player, {:type, :creature}, 1}, ctx)

    [alice_creature | _] = ps.options.candidates

    {:awaiting_input, :bob, ps_bob, sac_last, _} =
      Engine.handle_action(sac_first, :alice, {:respond, [alice_creature]})

    assert Projection.for_player(sac_last, :bob).pending_prompt.options.earlier_choices == [
             %{player_id: :alice, choice: [alice_creature]}
           ]

    assert {:ok, sampled_sac} = Determinize.sample(sac_last, :bob, 41)
    [bob_creature | _] = ps_bob.options.candidates
    assert {:ok, _, _} = Engine.handle_action(sampled_sac, :bob, {:respond, [bob_creature]})
  end

  test "attempt failures stay linked without consuming steps" do
    s = game()

    {:awaiting_input, pid, p, s, _} =
      Combat.enter_declare_attackers(%{s | phase: :combat, step: :declare_attackers}, [])

    {{:error, _}, r, t} =
      Session.run(Session.new(), s, pid, {:respond, p.id, :bad}, decision_ref: 18)

    {{:ok, _, _}, f, _} =
      Session.run(t, s, pid, {:respond, p.id, %{}}, decision_ref: 18, source: :fallback)

    assert f.recovery_of == r.attempt_index
    assert f.step_before == r.step_after and r.step_after == 0
    assert Reproducer.classify_finding(r) == :policy_mistake
    assert Reproducer.classify_finding(%{r | prompt_id: nil, confirmed_legal?: false}) == :unknown

    assert Reproducer.classify_finding(%{r | prompt_id: nil, confirmed_legal?: true}) ==
             :engine_defect
  end

  test "block prefixes admit exactly the engine's legal completions" do
    for keys <- [
          [:menace],
          [:flying],
          [:shadow],
          [:horsemanship],
          [:intimidate],
          [:fear],
          [:forestwalk],
          [{:protection, {:type, :creature}}]
        ] do
      s = game(keys)

      a =
        Enum.find(Projection.for_player(s, :alice).battlefield, &(&1.name == "Attacker")).object_id

      c = %CombatState{
        attacker_defenders: %{a => :bob},
        attackers: %{a => {:player, :bob}},
        attackers_declared?: true
      }

      {:awaiting_input, :bob, p, s, _} =
        Combat.enter_declare_blockers(
          %{s | combat: c, phase: :combat, step: :declare_blockers},
          []
        )

      assert {:ok, _} = Determinize.sample(s, :bob, 1)
      %{choice_spec: {:combat_assign, o}} = Projection.describe_prompt(s, :bob)
      [x, y] = o.candidates
      values = [:skip, [a]]

      valid =
        for u <- values,
            v <- values,
            plan = Map.reject(%{x => u, y => v}, fn {_, w} -> w == :skip end),
            match?({:ok, _, _}, Attempt.run(s, :bob, {:respond, p.id, plan}, [])),
            do: {u, v}

      assert Combat.legal_next_assignments(o, %{}, x) == Enum.uniq(Enum.map(valid, &elem(&1, 0)))

      for u <- values do
        assert Combat.legal_next_assignments(o, %{x => u}, y) == for({^u, v} <- valid, do: v)
      end

      repaired = Combat.repair_partial_plan(o, %{x => [a]})
      assert {:ok, _, _} = Attempt.run(s, :bob, {:respond, p.id, repaired}, [])
    end
  end

  test "mode and target choices roll back with their own root and no planner failures" do
    s = game()
    [id] = Zones.ids(s, {:hand, :alice})
    target = %Preme.TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}}

    modes =
      for i <- 1..2,
          do: %Preme.ModeSpec{
            id: i,
            label: "Pick",
            targets: [target],
            effect: {:destroy, {:slot, :t1}}
          }

    ab = %{
      kind: :spell,
      line: 1,
      id: {:line, 1},
      modes: modes,
      mode_count: 1,
      targets: [],
      effect: nil
    }

    spell = %{s.objects[id].base | types: [:sorcery], abilities: [ab]}
    s = put_in(s.objects[id].base, spell)
    {{:ok, s, _}, _, t} = Session.run(Session.new(), s, :alice, {:cast_spell, id})

    {s, t} =
      Enum.reduce([:choose_modes, :choose_targets], {s, t}, fn kind, {s, t} ->
        %{
          kind: ^kind,
          stage: :announcement,
          id: p,
          choice_spec: {:subset, %{candidates: [x | _]}}
        } = Projection.describe_prompt(s, :alice)

        {{:ok, next, _}, _, t} = Session.run(t, s, :alice, {:respond, p, [x.value]})
        {next, t}
      end)

    assert {{:stalled, :step_limit, _, [_, _, cancel], _}, _} = Auto.advance(s, t, max_steps: 1)
    assert cancel.outcome == {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3]}}
  end

  test "passed seats exclude departures and a land changes supply immediately on animation, haste and control change" do
    s = game()
    s = %{s | passed_priority: MapSet.new([:bob, :alice])}
    assert Projection.for_player(s, :alice).passed_priority == [:alice, :bob]

    assert Projection.for_player(put_in(s.players.bob.lost?, true), :alice).passed_priority == [
             :alice
           ]

    id =
      Enum.find(
        Projection.for_player(s, :alice).battlefield,
        &(&1.controller_id == :alice and :land in &1.types)
      ).object_id

    animated = %{
      s.objects[id].base
      | types: [:land, :creature],
        power: 1,
        toughness: 1,
        subtypes: ["Island"]
    }

    s = put_in(s.objects[id].base, animated)
    s = put_in(s.objects[id].controlled_since_turn_start, nil)
    view = Projection.for_player(s, :alice)
    assert view.players.alice.mana_supply.untapped_sources == 0
    assert Enum.find(view.battlefield, &(&1.object_id == id)).summoning_sick?
    s = put_in(s.objects[id].base.abilities, creature("H", [:haste]).abilities)
    assert Projection.for_player(s, :alice).players.alice.mana_supply[:U] == 1
    s = put_in(s.objects[id].controller_id, :bob)
    assert Projection.for_player(s, :alice).players.bob.mana_supply[:U] == 1
  end

  test "opponent hand choices keep projected identities and resume" do
    op = {:reveal_hand_and_choose_discard, :controller, :each_opponent, :any}

    {:awaiting_input, :alice, p, s, _} =
      VM.run(game(), op, %{controller_id: :alice, source_object_id: nil})

    %{revealed_cards: [%{object_id: id}]} = Projection.describe_prompt(s, :alice)
    assert {:ok, w} = Determinize.sample(s, :alice, 11)
    assert {:ok, next, _} = Attempt.run(w, :alice, {:respond, p.id, [id]}, [])
    assert [] == Zones.ids(next, {:hand, :bob})
  end

  test "a sampled morph and foretold card stay private, then drawing consumes the sample" do
    s = game()

    morph =
      Enum.find(Projection.for_player(s, :bob).battlefield, &(&1.name == "Blocker")).object_id

    [foretold] = Zones.ids(s, {:hand, :bob})
    s = put_in(s.zones[{:hand, :bob}], [])
    s = put_in(s.zones[:exile], [foretold])
    s = put_in(s.objects[foretold].zone, :exile)

    s =
      Enum.reduce([{morph, :morph}, {foretold, :foretold}], s, fn {id, kind}, state ->
        update_in(state.objects[id], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: kind}}
        end)
      end)

    assert {:ok, w} = Determinize.sample(s, :alice, :draw)

    for id <- [morph, foretold] do
      assert w.objects[id] == s.objects[id]
      assert Projection.visible_to(w, id) == [:bob]
    end

    [first | _] = Zones.ids(w, {:library, :alice})

    assert {:ok, next, _} =
             VM.run(w, {:draw_cards, :controller, 1}, %{
               controller_id: :alice,
               source_object_id: nil
             })

    assert Enum.any?(
             Zones.ids(next, {:hand, :alice}),
             &(next.objects[&1].entity_id == w.objects[first].entity_id)
           )
  end

  test "attack choices match the declaration callback after serialization" do
    {:awaiting_input, :alice, p, s, _} =
      Combat.enter_declare_attackers(%{game() | phase: :combat, step: :declare_attackers}, [])

    {:ok, s} = Preme.GameState.from_binary(Preme.GameState.to_binary(s))
    %{choice_spec: {:combat_assign, o}} = Projection.describe_prompt(s, :alice)
    [a] = o.candidates
    assert [:skip, {:player, :bob}] == Combat.legal_next_assignments(o, %{}, a)

    for plan <- [%{}, %{a => {:player, :bob}}],
        do: assert({:ok, _, _} = Attempt.run(s, :alice, {:respond, p.id, plan}, []))
  end

  test "proliferate prompt descriptors distinguish permanent and player recipients" do
    s = game()
    attacker = Enum.find(s.zones.battlefield, &(s.objects[&1].base.name == "Attacker"))
    s = put_in(s.objects[attacker].counters, %{"+1/+1" => 1})
    s = put_in(s.players.bob.counters, %{"poison" => 1})

    {:awaiting_input, :alice, p, paused, _} =
      VM.run(s, {:proliferate}, %{controller_id: :alice, source_object_id: nil})

    %{choice_spec: {:subset, %{candidates: candidates, min: 0, max: 2}}} =
      Projection.describe_prompt(paused, :alice)

    assert Enum.any?(
             candidates,
             &(&1.value == {:object, attacker} and &1.role == :object and &1.object_id == attacker and
                 is_nil(&1.player_id))
           )

    assert Enum.any?(
             candidates,
             &(&1.value == {:player, :bob} and &1.role == :player and &1.player_id == :bob and
                 is_nil(&1.object_id))
           )

    assert {:ok, done, _} =
             Attempt.run(
               paused,
               :alice,
               {:respond, p.id, [{:object, attacker}, {:player, :bob}]},
               []
             )

    assert done.objects[attacker].counters["+1/+1"] == 2
    assert done.players.bob.counters["poison"] == 2
  end

  test "determinization fails closed on batched discards, unless-choices, hand moves and unknown owners" do
    s = game()

    # 1. Simultaneous discard: after Alice chooses privately, Bob must not sample
    {:awaiting_input, :alice, p1, after_start, _} =
      VM.run(s, {:discard_cards, :each_player, 1}, %{controller_id: :alice, source_object_id: nil})

    assert {:error, :batched_private_choices} = Determinize.sample(after_start, :alice, 1)

    [alice_card | _] = Zones.ids(after_start, {:hand, :alice})

    {:awaiting_input, :bob, _, bob_turn, _} =
      Engine.handle_action(after_start, :alice, {:respond, p1.id, [alice_card]})

    assert {:error, :batched_private_choices} = Determinize.sample(bob_turn, :bob, 1)

    # 2. Simultaneous choose-and-move from hand: after Alice picks, Bob must not sample
    move_op = {:choose_and_move, :each_player, :your_hand, :any, :exile, %{count: 1}}

    {:awaiting_input, :alice, mp1, move_start, _} =
      VM.run(s, move_op, %{controller_id: :alice, source_object_id: nil})

    assert {:error, :batched_private_choices} = Determinize.sample(move_start, :alice, 1)
    [mc | _] = Zones.ids(move_start, {:hand, :alice})

    {:awaiting_input, :bob, _, move_bob, _} =
      Engine.handle_action(move_start, :alice, {:respond, mp1.id, [mc]})

    assert {:error, :batched_private_choices} = Determinize.sample(move_bob, :bob, 1)

    # 3. Simultaneous unless-discard: after Alice picks discard, Bob must not sample
    unless_op =
      {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 2},
       [%{kind: :discard, count: 1, filter: :any, option: :discard}]}

    {:awaiting_input, :alice, up1, u_start, _} =
      VM.run(s, unless_op, %{controller_id: :alice, source_object_id: nil})

    assert {:error, :batched_private_choices} = Determinize.sample(u_start, :alice, 1)

    {:awaiting_input, :alice, up2, u_alice_pick, _} =
      Engine.handle_action(u_start, :alice, {:respond, up1.id, :discard})

    [uc | _] = Zones.ids(u_alice_pick, {:hand, :alice})

    {:awaiting_input, :bob, _, u_bob, _} =
      Engine.handle_action(u_alice_pick, :alice, {:respond, up2.id, [uc]})

    assert {:error, :batched_private_choices} = Determinize.sample(u_bob, :bob, 1)

    # 4. Unknown prompt continuation module or handler fails closed
    {:awaiting_input, :alice, _, pro_state, _} =
      VM.run(
        put_in(s.players.bob.counters, %{"poison" => 1}),
        {:proliferate},
        %{controller_id: :alice, source_object_id: nil}
      )

    bad_mod =
      put_in(pro_state.pending_prompt.continuation, {__MODULE__, :handle_proliferate, %{}})

    bad_fun = put_in(pro_state.pending_prompt.continuation, {VM, :unknown_handler, %{}})
    assert {:error, :incompatible_checkpoint} = Determinize.sample(bad_mod, :alice, 1)
    assert {:error, :incompatible_checkpoint} = Determinize.sample(bad_fun, :alice, 1)
  end

  test "determinization supports SpecialActions and rejects multi-seat VM, nested-mana, and batched replacement prompts" do
    s = game()
    forest = fn name -> card(name, types: [:land], subtypes: ["Forest"]) end

    # 1. SpecialActions (:foretell :pay_mana) determinizes cleanly and commits
    foretell_card = %CardDefinition{
      oracle_id: "foretell-det",
      name: "Foretold Bolt",
      layout: "normal",
      types: [:sorcery],
      mana_cost: %{R: 1},
      mana_value: 1,
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :foretell, cost: [{:mana, %{R: 1}}]},
        %{
          id: {:line, 2},
          line: 2,
          kind: :spell,
          targets: [],
          effect: {:change_life, :gain, :controller, 1}
        }
      ],
      supported?: true
    }

    {:ok, sf, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        phase: :precombat_main,
        players: %{
          alice: %{
            hand: [%{card_def: foretell_card}],
            battlefield: [%{card_def: forest.("F1")}, %{card_def: forest.("F2")}],
            library: [%{card_def: forest.("L1")}, %{card_def: forest.("L2")}]
          },
          bob: %{
            hand: [%{card_def: forest.("B1")}],
            library: [%{card_def: forest.("B2")}, %{card_def: forest.("B3")}]
          }
        },
        seed: 13
      })

    [f_oid] = Zones.ids(sf, {:hand, :alice})

    {:awaiting_input, :alice, fp, sf_paying, _} =
      Engine.handle_action(sf, :alice, {:special_action, f_oid, :foretell})

    assert {:ok, sampled_sf} = Determinize.sample(sf_paying, :alice, 99)
    assert {:ok, _, _} = Engine.handle_action(sampled_sf, :alice, {:respond, fp.id, :auto_pay})

    # 2. Multi-seat VM :handle_may_pay_branch and :handle_confirm_may (consenting != []) reject
    branch_op =
      {:may_pay_cost, :each_player, [{:mana, %{generic: 1}}],
       %{if_paid: {:change_life, :gain, :controller, 1}, if_not_paid: nil}}

    {:awaiting_input, :alice, bp1, b_start, _} =
      VM.run(s, branch_op, %{controller_id: :alice, source_object_id: nil})

    assert {:error, :batched_private_choices} = Determinize.sample(b_start, :alice, 1)

    {:awaiting_input, :bob, _, b_bob, _} =
      Engine.handle_action(b_start, :alice, {:respond, bp1.id, false})

    assert {:error, :batched_private_choices} = Determinize.sample(b_bob, :bob, 1)

    # Multi-seat public :may exposes Alice's answer in earlier_choices and allows simulation
    may_op = {:may, :each_player, {:draw_cards, :controller, 1}}

    {:awaiting_input, :alice, mp1, m_start, _} =
      VM.run(s, may_op, %{controller_id: :alice, source_object_id: nil})

    assert {:ok, _} = Determinize.sample(m_start, :alice, 1)

    {:awaiting_input, :bob, mp2, m_bob, _} =
      Engine.handle_action(m_start, :alice, {:respond, mp1.id, true})

    assert mp2.options.earlier_choices == [%{player_id: :alice, choice: true}]
    assert {:ok, sampled_may} = Determinize.sample(m_bob, :bob, 1)
    assert {:ok, _, _} = Engine.handle_action(sampled_may, :bob, {:respond, mp2.id, false})

    # 3. Nested Stack mana ability prompt opened on top of a batched VM prompt rejects
    mana_rig = %CardDefinition{
      oracle_id: "nested-rig",
      name: "Nested Rig",
      layout: "normal",
      types: [:artifact],
      mana_cost: %{},
      mana_value: 0,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [{:mana, %{generic: 1}}, :tap],
          targets: [],
          effect: {:add_mana, :C, 2}
        }
      ],
      supported?: true
    }

    {:ok, sn, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        phase: :precombat_main,
        players: %{
          alice: %{
            battlefield: [%{card_def: mana_rig}],
            library: [%{card_def: forest.("N1")}, %{card_def: forest.("N2")}]
          },
          bob: %{
            hand: [%{card_def: forest.("NB1")}],
            library: [%{card_def: forest.("NB2")}, %{card_def: forest.("NB3")}]
          }
        },
        seed: 19
      })

    [rig_oid] = Zones.ids(sn, :battlefield)

    {:awaiting_input, :alice, _, sn_branch, _} =
      VM.run(sn, branch_op, %{controller_id: :alice, source_object_id: nil})

    {:awaiting_input, :alice, %{kind: :pay_mana}, sn_nested, _} =
      Engine.handle_action(sn_branch, :alice, {:activate_mana_ability, rig_oid, {:line, 1}})

    assert {:error, :batched_private_choices} = Determinize.sample(sn_nested, :alice, 1)

    # 4. EventPipeline multi-item replacement plan with prior item choices rejects
    fake_plan = %{
      pending: 1,
      items: %{
        0 => %{
          finished?: true,
          side_done: [],
          side_subs: [],
          subs: [%{applied: MapSet.new([:r1])}]
        },
        1 => %{finished?: false, side_done: [], side_subs: [], subs: [%{applied: MapSet.new()}]}
      }
    }

    rep_prompt = %Preme.Prompt{
      id: 99,
      player_id: :alice,
      kind: :choose_replacement,
      message: "Choose",
      options: %{choices: []},
      continuation: {Preme.EventPipeline, :handle_replacement_choice, %{plan: fake_plan}}
    }

    assert {:error, :batched_private_choices} ==
             Preme.EventPipeline.determinize_prompt(s, rep_prompt, %{})

    # 5. EventPipeline.determinize_prompt catches entry reveal candidates, SurveilCompleted moved OIDs, and prior prevention splits
    reveal_plan = %{
      pending: 0,
      items: %{
        0 => %{
          finished?: false,
          side_done: [],
          side_subs: [],
          subs: [
            %{applied: MapSet.new(), pending: {:entry_offer, %{controller_id: :bob}, [42]}}
          ]
        }
      }
    }

    reveal_prompt = %{
      rep_prompt
      | continuation: {Preme.EventPipeline, :handle_replacement_choice, %{plan: reveal_plan}}
    }

    assert {:error, :batched_private_choices} ==
             Preme.EventPipeline.determinize_prompt(s, reveal_prompt, %{42 => 43, 43 => 42})

    surveil_plan = %{
      pending: 0,
      items: %{
        0 => %{
          finished?: false,
          side_done: [],
          side_subs: [],
          lower: %Preme.Events.SurveilCompleted{player_id: :bob, top: [42], graveyard: []},
          subs: [%{applied: MapSet.new()}]
        }
      }
    }

    surveil_prompt = %{
      rep_prompt
      | continuation: {Preme.EventPipeline, :handle_replacement_choice, %{plan: surveil_plan}}
    }

    assert {:error, :batched_private_choices} ==
             Preme.EventPipeline.determinize_prompt(s, surveil_prompt, %{42 => 43, 43 => 42})

    split_plan = %{
      pending: {:prevention_split, %{}},
      shield_splits: %{1 => %{0 => 1}},
      split_decided: MapSet.new([1]),
      items: %{
        0 => %{finished?: false, side_done: [], side_subs: [], subs: [%{applied: MapSet.new()}]}
      }
    }

    split_prompt = %{
      rep_prompt
      | continuation: {Preme.EventPipeline, :handle_replacement_choice, %{plan: split_plan}}
    }

    assert {:error, :batched_private_choices} ==
             Preme.EventPipeline.determinize_prompt(s, split_prompt, %{})

    # 6. EventPipeline prompt pausing via :k over a batched VM prompt rejects in Determinize.sample
    k_prompt = %Preme.Prompt{
      id: 100,
      player_id: :alice,
      kind: :choose_replacement,
      message: "Choose",
      options: %{choices: []},
      continuation:
        {Preme.EventPipeline, :handle_replacement_choice,
         %{
           plan: %{
             pending: 0,
             items: %{
               0 => %{
                 finished?: false,
                 side_done: [],
                 side_subs: [],
                 subs: [%{applied: MapSet.new()}]
               }
             }
           },
           k:
             {Preme.Stack, :after_mana_ability_costs,
              %{mode: {:prompt, sn_branch.pending_prompt}}}
         }}
    }

    assert {:error, :batched_private_choices} =
             Determinize.sample(%{sn | pending_prompt: k_prompt}, :alice, 1)

    # 7. Non-foretold face-down exiled cards are hidden even from owner/controller in Details.object_visible_to_viewer?
    [exile_oid | _] = Zones.ids(s, {:hand, :alice})

    s_exiled =
      s
      |> put_in([Access.key(:zones), {:hand, :alice}], tl(Zones.ids(s, {:hand, :alice})))
      |> put_in([Access.key(:zones), :exile], [exile_oid])
      |> update_in([Access.key(:objects), exile_oid], fn obj ->
        %{obj | zone: :exile, face_down?: true, meta: %{obj.meta | face_down_kind: :exile}}
      end)

    rules = Preme.Characteristics.rule_effects(s_exiled)
    refute Preme.Projection.Details.object_visible_to_viewer?(s_exiled, rules, exile_oid, :alice)
    refute Preme.Projection.Details.object_visible_to_viewer?(s_exiled, rules, exile_oid, :bob)

    s_foretold = put_in(s_exiled.objects[exile_oid].meta.face_down_kind, :foretold)

    assert Preme.Projection.Details.object_visible_to_viewer?(
             s_foretold,
             rules,
             exile_oid,
             :alice
           )

    refute Preme.Projection.Details.object_visible_to_viewer?(s_foretold, rules, exile_oid, :bob)

    # 8. EventPipeline.determinize_prompt checks ctx[:batch] and ctx[:draw_completion] with real list applied: []
    [lib_top | _] = Zones.ids(s, {:library, :alice})
    moved = %{lib_top => lib_top + 1000}

    clean_plan = %{
      pending: 0,
      items: %{
        0 => %{finished?: false, side_done: [], side_subs: [], subs: [%{applied: []}]},
        1 => %{finished?: false, side_done: [], side_subs: [], subs: [%{applied: []}]}
      }
    }

    batch_ref_prompt = %Preme.Prompt{
      id: 101,
      player_id: :alice,
      kind: :choose_replacement,
      message: "Choose",
      options: %{},
      continuation:
        {Preme.EventPipeline, :handle_replacement_choice,
         %{
           plan: clean_plan,
           batch:
             Preme.EventPipeline.Batch.new(
               s,
               %{},
               [],
               [{:draw, %Preme.Events.DrawCard{player_id: :alice, object_id: lib_top}}],
               1
             )
         }}
    }

    assert {:ok, ^batch_ref_prompt} =
             Preme.EventPipeline.determinize_prompt(s, batch_ref_prompt, %{})

    assert {:error, :batched_private_choices} =
             Preme.EventPipeline.determinize_prompt(s, batch_ref_prompt, moved)

    draw_comp_prompt = %Preme.Prompt{
      id: 102,
      player_id: :alice,
      kind: :choose_replacement,
      message: "Choose",
      options: %{},
      continuation:
        {Preme.EventPipeline, :handle_replacement_choice,
         %{
           plan: clean_plan,
           draw_completion: %Preme.Events.DrawCard{player_id: :alice, object_id: lib_top}
         }}
    }

    assert {:error, :batched_private_choices} =
             Preme.EventPipeline.determinize_prompt(s, draw_comp_prompt, moved)

    # 9. Paused Cascade stores only prev_top + prev_lib_len (no hidden prev_lib order leak)
    repl = fn name, dest ->
      struct!(Preme.CardDefinition,
        oracle_id: name,
        name: name,
        layout: "normal",
        types: [:enchantment],
        supported?: true,
        abilities: [
          %{
            kind: :replacement,
            id: {:line, 1},
            line: 1,
            pattern: {:zone_move, %{object: :any, from: :library, to: :exile}},
            modification: {:redirect, dest},
            text: name
          }
        ]
      )
    end

    bear =
      struct!(Preme.CardDefinition,
        oracle_id: "bear",
        name: "Bear",
        layout: "normal",
        types: [:creature],
        mana_cost: %{generic: 2},
        mana_value: 2,
        power: 2,
        toughness: 2,
        supported?: true
      )

    {:ok, cas_s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: repl.("ToGY", :owner_graveyard)},
              %{card_def: repl.("ToHand", :hand)}
            ],
            library: [%{card_def: bear}, %{card_def: bear}, %{card_def: bear}]
          },
          bob: %{}
        }
      })

    [c_top, c2, c3] = Zones.ids(cas_s, {:library, :alice})

    assert {:awaiting_input, :alice, cas_p, _cas_paused, _} =
             Preme.Effects.VM.run(
               %{cas_s | lki: Map.put(cas_s.lki, 99999, %{characteristics: %{mana_value: 3}})},
               {:cascade, :self},
               %{
                 controller_id: :alice,
                 source_object_id: 99999
               },
               {Preme.Turn, :grant_priority_with_sba, %{player_id: :alice}}
             )

    {Preme.EventPipeline, :handle_replacement_choice,
     %{k: {Preme.Effects.VM, :resume_cascade_exile_step, cas_meta}}} = cas_p.continuation

    assert cas_meta.prev_top == c_top
    assert cas_meta.prev_lib_len == 3
    refute Map.has_key?(cas_meta, :prev_lib)
    refute c2 in Map.values(cas_meta)
    refute c3 in Map.values(cas_meta)
  end

  defp collect_object_ids(map) when is_map(map) do
    Enum.flat_map(map, fn
      {:object_id, id} when is_integer(id) -> [id]
      {:earlier_choices, v} -> collect_all_ints(v)
      {_k, v} -> collect_object_ids(v)
    end)
  end

  defp collect_object_ids(list) when is_list(list), do: Enum.flat_map(list, &collect_object_ids/1)

  defp collect_object_ids(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.flat_map(&collect_object_ids/1)

  defp collect_object_ids(_), do: []

  defp collect_all_ints(n) when is_integer(n), do: [n]
  defp collect_all_ints(list) when is_list(list), do: Enum.flat_map(list, &collect_all_ints/1)

  defp collect_all_ints(map) when is_map(map),
    do: Enum.flat_map(map, fn {k, v} -> collect_all_ints(k) ++ collect_all_ints(v) end)

  defp collect_all_ints(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.flat_map(&collect_all_ints/1)

  defp collect_all_ints(_), do: []
end
