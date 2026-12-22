defmodule Preme.PartialUndoTest do
  use ExUnit.Case, async: true

  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.GameState
  alias Preme.ManaPool
  alias Preme.Projection
  alias Preme.Prompt.ActionFacts
  alias Preme.Prompt.PaymentSpec
  alias Preme.Stack.UndoDiff
  alias Preme.Templates
  alias Preme.TestCardStore

  test "partial cancellation identifies the first Crawler activation even inside a retained payment" do
    {state, ids} =
      game(
        [witch: "Bog Witch", crawler: "Crystalline Crawler"],
        [dragon: "Shivan Dragon", colossus: "Darksteel Colossus"],
        %{library: entries(land: "Forest")}
      )

    state = put_in(state.objects[ids.crawler].counters, %{"+1/+1" => 3})
    crawler = {:activate_mana_ability, ids.crawler, {:line, 2}}
    witch = {:activate_mana_ability, ids.witch, {:line, 1}}

    for payment <- [[crawler, {:respond, :B}, witch], [witch, crawler, {:respond, :B}]] do
      actions =
        [{:cast_spell, ids.dragon}, crawler, {:respond, :W}] ++
          payment ++
          [{:respond, %{pay: %{B: 1}}}, {:respond, [ids.colossus]}, {:respond, :cancel}]

      {final, _, result} =
        Enum.reduce(actions, {state, Preme.Playtest.Session.new(), nil}, fn action,
                                                                            {s, session, _} ->
          {{:ok, next, _}, record, session} =
            Preme.Playtest.Session.run(session, s, :alice, action,
              card_store: TestCardStore.default!()
            )

          {next, session, record.outcome}
        end)

      assert final.players.alice.mana_pool.mana[:B] == 3
      assert result == {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3]}}
    end
  end

  test "seeded partial rollback matches manual attempts around retained manual and automatic activations" do
    # Only black can pay the Witch. Discarding Colossus makes that payment
    # irreversible. Every white activation, on either side of black, is undone.
    {state, ids} =
      game(
        [witch: "Bog Witch", crawler: "Crystalline Crawler"],
        [dragon: "Shivan Dragon", colossus: "Darksteel Colossus"],
        %{library: entries(land: "Forest")}
      )

    state = put_in(state.objects[ids.crawler].counters, %{"+1/+1" => 9})
    crawler = {:activate_mana_ability, ids.crawler, {:line, 2}}
    witch = {:activate_mana_ability, ids.witch, {:line, 1}}
    :rand.seed(:exsss, {7, 11, 13})

    for mode <- [:automatic, :nested, :sibling], _ <- 1..12 do
      before = List.duplicate(:W, :rand.uniform(3))
      later = List.duplicate(:W, :rand.uniform(4) - 1)

      white = fn colors ->
        Enum.flat_map(colors, fn color -> [{crawler, true}, {{:respond, color}, true}] end)
      end

      black = [{crawler, false}, {{:respond, :B}, false}]
      pay = {{:respond, %{pay: %{B: 1}}}, false}

      payment =
        case mode do
          :automatic -> [{witch, false}, {:auto_pay_all_sources, false}]
          :nested -> [{witch, false}] ++ black ++ white.(later) ++ [pay]
          :sibling -> black ++ white.(later) ++ [{witch, false}, pay]
        end

      steps =
        [{{:cast_spell, ids.dragon}, true}] ++
          white.(before) ++
          payment ++
          [{{:respond, [ids.colossus]}, false}, {{:respond, :cancel}, false}]

      expected = for {{_, true}, i} <- Enum.with_index(steps, 1), do: i

      {final, session} =
        Enum.reduce(steps, {state, Preme.Playtest.Session.new()}, fn {action, _}, {s, t} ->
          {{:ok, next, _}, _, updated} =
            Preme.Playtest.Session.run(t, s, :alice, action, card_store: TestCardStore.default!())

          {next, updated}
        end)

      assert final.objects[ids.crawler].counters == %{"+1/+1" => 8}

      assert session.last.outcome ==
               {:cancelled, %{root_attempt: 1, rolled_back_attempts: expected}}
    end
  end

  test "a nested snapshot restore cannot reuse a completed activation ID or expose it" do
    {s, i} = game([witch: "Bog Witch", land: "Forest"], spell: "Shivan Dragon", discard: "Island")
    outer = act(s, {:cast_spell, i.spell})
    inner = act(outer, {:activate_mana_ability, i.witch, {:line, 1}})
    paid = forest(inner, i.land)

    assert {:awaiting_input, :alice, _, resumed, [cancel]} =
             Engine.handle_action(paid, :alice, {:respond, :cancel})

    assert [%{activation_id: first}] = cancel.reversed_mana_abilities

    for viewer <- [:alice, :bob, :spectator] do
      assert Projection.for_player(resumed, viewer) == Projection.for_player(outer, viewer)

      assert Projection.describe_prompt(resumed, viewer) ==
               Projection.describe_prompt(outer, viewer)

      assert Projection.filter_events([cancel], paid, resumed, viewer) ==
               [
                 %{
                   type: :action_cancelled,
                   player_id: :alice,
                   actor_player_id: :alice,
                   reason: :cancelled
                 }
               ]
    end

    again = forest(resumed, i.land)
    assert {:ok, ^s, [last]} = Engine.handle_action(again, :alice, {:respond, :cancel})
    assert [%{activation_id: second}] = last.reversed_mana_abilities
    assert second > first
  end

  test "nested auto-payment cannot take credit for an earlier manual discard" do
    :rand.seed(:exsss, {701, 6, 11})

    for _ <- 1..8 do
      {state, i} =
        game(
          [elf: "Skyshroud Elf", fam: "Skirge Familiar"],
          [
            spell: "Big Score",
            dc: "Darksteel Colossus",
            dc2: "Darksteel Colossus",
            one: "Island",
            two: "Island"
          ],
          %{library: entries(top: "Forest", other: "Island", last: "Forest")}
        )

      fam = {:activate_mana_ability, i.fam, {:line, 2}}
      land = Enum.random([i.one, i.two])
      colossus = Enum.random([i.dc, i.dc2])

      steps = [
        {:cast_spell, i.spell},
        fam,
        {:respond, [land]},
        fam,
        {:respond, [colossus]},
        :auto_pay_all_sources,
        {:respond, :cancel}
      ]

      {final, session} =
        Enum.reduce(steps, {state, Preme.Playtest.Session.new()}, fn action, {s, t} ->
          {{:ok, next, _}, _, updated} =
            Preme.Playtest.Session.run(t, s, :alice, action, card_store: TestCardStore.default!())

          {next, updated}
        end)

      assert land in final.zones[{:hand, :alice}]
      refute colossus in final.zones[{:hand, :alice}]

      assert session.last.outcome ==
               {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3, 6]}}
    end
  end

  defp entries(cards) do
    store = TestCardStore.default!()

    Enum.map(cards, fn {label, card} ->
      defn = if is_binary(card), do: Map.fetch!(store.by_name, card), else: card
      %{label: Atom.to_string(label), card_def: defn}
    end)
  end

  defp game(battlefield, hand, extra \\ %{}, bob \\ [island: "Island"]) do
    alice = Map.merge(%{battlefield: entries(battlefield), hand: entries(hand)}, extra)

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: alice,
          bob: %{
            battlefield: entries(bob),
            library: entries(bob_card: "Island", bob_next: "Forest")
          },
          carol: %{}
        }
      })

    objects = Projection.omniscient(state).entity_to_object

    {state,
     Map.new(labels, fn {name, eid} ->
       {String.to_existing_atom(name), Map.fetch!(objects, eid)}
     end)}
  end

  defp act(state, action, player \\ :alice) do
    case Engine.handle_action(state, player, action) do
      {:ok, next, _} -> next
      {:awaiting_input, _, _, next, _} -> next
      {:error, reason} -> flunk("#{inspect(action)} failed: #{inspect(reason)}")
    end
  end

  defp forest(state, oid),
    do: act(state, {:activate_mana_ability, oid, {:intrinsic_mana, "Forest"}})

  defp shuffle(state, ids) do
    state
    |> act({:activate_mana_ability, ids.familiar, {:line, 2}})
    |> act({:respond, [ids.discard]})
  end

  for zone <- [:hand, :graveyard, :battlefield] do
    test "battle defense in #{zone} is visible and effective", do: check_defense(unquote(zone))
  end

  defp check_defense(zone) do
    {state, ids} =
      game([], [bear: "Bear Cub"], %{zone => entries(battle: "Occupation of Kulrath")})

    state =
      if zone == :battlefield,
        do: put_in(state.objects[ids.battle].counters, %{"defense" => 1}),
        else: state

    expected = if zone == :battlefield, do: 1, else: 2
    assert Characteristics.get!(state, ids.battle).defense == expected
    view = Projection.for_player(state, :alice)
    objects = view.battlefield ++ view.players.alice.hand ++ view.players.alice.graveyard
    assert Enum.find(objects, &(&1.object_id == ids.battle)).defense == expected
    assert Characteristics.get!(state, ids.island).defense == nil
    if zone == :hand, do: refute(is_list(Projection.for_player(state, :bob).players.alice.hand))
  end

  defp mana(state, oid) do
    ability =
      Enum.find(Characteristics.get!(state, oid).abilities, &Characteristics.mana_ability?/1)

    act(state, {:activate_mana_ability, oid, ability.id})
  end

  defp keep(state, oid), do: act(state, {:respond, {:cancel, keep: [oid]}})
  defp pay(state, color), do: act(state, {:respond, %{pay: %{color => 1}}})

  defp sacrifice(state, ids),
    do: state |> mana(ids.altar) |> act({:respond, [ids.priest]}) |> act({:respond, :G})

  test "a reversed sacrifice reinstates the exile until the priest next leaves" do
    {state, ids} =
      game(
        [priest: "Banisher Priest", altar: "Phyrexian Altar", land: "Mountain"],
        [spell: "Shivan Dragon"],
        %{exile: entries(cub: "Bear Cub")}
      )

    state = put_in(state.objects[ids.cub].owner_id, :bob)
    state = %{state | exile_links: [%{source_object_id: ids.priest, exiled_object_id: ids.cub}]}

    restored =
      state |> act({:cast_spell, ids.spell}) |> sacrifice(ids) |> mana(ids.land) |> keep(ids.land)

    assert restored.zones.exile == [ids.cub]
    assert restored.exile_links == state.exile_links
    assert sacrifice(restored, ids).zones.exile == []
  end

  for filter <- ["Prophetic Prism", "Shimmering Grotto"] do
    test "reversing #{filter} restores the delayed copy with its mana" do
      {state, ids} =
        game([source: "Pyromancer's Goggles", filter: unquote(filter), land: "Forest"],
          spell: "Shivan Dragon",
          bolt: "Lightning Bolt"
        )

      ready = mana(state, ids.source)

      choosing =
        ready
        |> act({:cast_spell, ids.spell})
        |> act({:activate_mana_ability, ids.filter, {:line, 2}})
        |> pay(:R)
        |> act({:respond, :U})

      assert choosing.delayed_triggers == []
      assert keep(choosing, ids.filter).delayed_triggers == []
      restored = choosing |> forest(ids.land) |> keep(ids.land)
      assert restored.delayed_triggers == ready.delayed_triggers

      cast =
        restored |> act({:cast_spell, ids.bolt}) |> act({:respond, {:player, :bob}}) |> pay(:R)

      assert length(cast.zones.stack) == 2
    end
  end

  test "a retained sacrifice stays above a cancelled flashback even without a surviving neighbor" do
    for below <- [[], [cub: "Bear Cub"]] do
      {state, ids} =
        game([pet: "Blood Pet"], [], %{graveyard: entries([spell: "Think Twice"] ++ below)})

      paying = state |> act({:cast_spell, ids.spell, %{using: :flashback}}) |> mana(ids.pet)
      zone = {:graveyard, :alice}
      assert act(paying, {:respond, :cancel}) == state
      assert keep(paying, ids.pet).zones[zone] == [hd(paying.zones[zone]) | state.zones[zone]]
    end
  end

  test "a retained graveyard insertion stays above a returned middle card" do
    {state, ids} =
      game([pet: "Blood Pet"], [], %{
        graveyard: entries(top: "Island", spell: "Think Twice", cub: "Bear Cub")
      })

    paying = state |> act({:cast_spell, ids.spell, %{using: :flashback}}) |> mana(ids.pet)
    zone = {:graveyard, :alice}
    assert keep(paying, ids.pet).zones[zone] == [hd(paying.zones[zone]) | state.zones[zone]]
  end

  test "a retained discard stays out of hand when the spell and another discard return" do
    {state, ids} =
      game(
        [first: "Skirge Familiar", second: "Skirge Familiar"],
        [spell: "Hill Giant", one: "Forest", two: "Island"],
        %{graveyard: entries(cub: "Bear Cub")}
      )

    paying = act(state, {:cast_spell, ids.spell})
    # Restore both a discarded hand card and the spell relative to surviving cards.
    restored =
      paying
      |> mana(ids.first)
      |> act({:respond, [ids.one]})
      |> mana(ids.second)
      |> act({:respond, [ids.two]})
      |> keep(ids.second)

    assert restored.zones[{:hand, :alice}] == [ids.spell, ids.one]
    assert length(restored.zones[{:graveyard, :alice}]) == 2
  end

  for {filter, line, kind} <- [
        {"Crystal Grotto", 3, :snow},
        {"Prophetic Prism", 2, :persistent},
        {"Shimmering Grotto", 2, :restricted},
        {"Shimmering Grotto", 2, :plain}
      ] do
    test "keeping #{filter} respects #{kind} mana already floating" do
      {state, ids} = game([land: "Mountain", filter: unquote(filter)], spell: "Shivan Dragon")
      pool = floating(unquote(kind))
      state = put_in(state.players.alice.mana_pool, pool)

      paid =
        state
        |> act({:cast_spell, ids.spell})
        |> mana(ids.land)
        |> act({:activate_mana_ability, ids.filter, {:line, unquote(line)}})
        |> pay(:R)
        |> act({:respond, :U})

      assert paid.players.alice.mana_pool.units == expected_remaining(unquote(kind), pool)
      restored = keep(paid, ids.filter)
      assert restored.players.alice.mana_pool.units == paid.players.alice.mana_pool.units
      assert restored.objects[ids.land].tapped? == unquote(kind) in [:snow, :persistent]
    end
  end

  defp expected_remaining(:restricted, _pool), do: []
  defp expected_remaining(_, pool), do: pool.units

  defp floating(:snow), do: ManaPool.add_special(ManaPool.new(), :R, 1, snow_source?: true)
  defp floating(:persistent), do: ManaPool.add_persistent(ManaPool.new(), :R)

  defp floating(:restricted),
    do: ManaPool.add_restricted(ManaPool.new(), :R, {:forbid_spell, :any})

  defp floating(:plain), do: ManaPool.add(ManaPool.new(), :R)

  @optional {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
             %{if_paid: {:add_mana, :G, 2}, if_not_paid: nil}}
  @choose {:add_mana_choice, [:C, :U], 1}
  @add {:add_mana, :C, 1}
  defp rig(ops) do
    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      source_zones: [:battlefield],
      cost: [:tap],
      targets: [],
      effect: {:seq, ops}
    }

    %{TestCardStore.default!().by_name["Jayemdae Tome"] | abilities: [ability]}
  end

  defp sacrifice_created_token(land_order) do
    copy =
      {:create_token, :controller,
       {:copy_of, {:objects_in, :battlefield, {:type, :creature}}, %{}}, 1, %{}}

    {initial, ids} =
      game(
        [maker: rig([@add, copy]), bear: "Bear Cub", altar: "Ashnod's Altar", land: "Mountain"],
        spell: "Shivan Dragon"
      )

    pending = act(initial, {:cast_spell, ids.spell})
    first = if land_order == :first, do: mana(pending, ids.land), else: pending
    made = mana(first, ids.maker)
    [token] = made.zones.battlefield -- first.zones.battlefield
    paid = made |> mana(ids.altar) |> act({:respond, [token]})
    last = if land_order == :last, do: mana(paid, ids.land), else: paid
    {initial, ids, token, last}
  end

  for order <- [:first, :last] do
    test "reversing a sacrifice releases the token creator with the retained land tapped #{order}" do
      {initial, ids, token, paid} = sacrifice_created_token(unquote(order))
      result = keep(paid, ids.land)
      assert result.objects[ids.land].tapped?
      refute result.objects[ids.maker].tapped?
      refute Map.has_key?(result.objects, token)
      assert result.zones.battlefield == initial.zones.battlefield
      assert result.players.alice.mana_pool == ManaPool.add(ManaPool.new(), :R)
    end
  end

  test "retaining the sacrifice keeps the token creator's activation" do
    {_, ids, token, paid} = sacrifice_created_token(:none)
    result = keep(paid, ids.altar)
    assert result.objects[ids.maker].tapped?
    refute Map.has_key?(result.objects, token)
    assert result.players.alice.mana_pool.mana[:C] == 3
  end

  for {ops, answers, expected} <- [
        {[@optional, @add], [:R], %{G: 2, C: 1}},
        {[@optional, @choose], [:R, :U], %{G: 2, U: 1}},
        {[@optional, @optional, @add], [:R, :G], %{G: 3, C: 1}},
        {[@optional, @add], [false], %{R: 1, C: 1}}
      ] do
    test "resolution payments replay in order for #{inspect(answers)}" do
      {state, ids} =
        game([rig: rig(unquote(Macro.escape(ops))), land: "Forest"], spell: "Shivan Dragon")

      state = put_in(state.players.alice.mana_pool, floating(:plain))
      prompt = state |> act({:cast_spell, ids.spell}) |> mana(ids.rig)

      paid =
        Enum.reduce(unquote(answers), prompt, fn
          color, s when color in [:R, :G] -> pay(s, color)
          answer, s -> act(s, {:respond, answer})
        end)

      assert ManaPool.non_zero_map(keep(paid, ids.rig).players.alice.mana_pool) ==
               unquote(Macro.escape(expected))

      restored = paid |> forest(ids.land) |> keep(ids.land)
      refute restored.objects[ids.rig].tapped?
      assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{R: 1, G: 1}
    end
  end

  for answer <- [:pay, :decline] do
    test "an irreversible activation inside a resolution survives #{answer}" do
      {state, ids} =
        game(
          [rig: rig([@optional, @choose]), familiar: "Skirge Familiar"],
          [spell: "Shivan Dragon", discard: "Progenitus"],
          %{library: entries(a: "Island", b: "Mountain")}
        )

      prompt = state |> act({:cast_spell, ids.spell}) |> mana(ids.rig) |> shuffle(ids)

      choice =
        if unquote(answer) == :pay, do: pay(prompt, :B), else: act(prompt, {:respond, false})

      assert Preme.Prompt.cancellable?(choice.pending_prompt)
      cancelled = act(choice, {:respond, :cancel})
      refute cancelled.objects[ids.rig].tapped?
      assert cancelled.rng == prompt.rng
      assert ManaPool.non_zero_map(cancelled.players.alice.mana_pool) == %{B: 1}
      assert cancelled.pending_prompt.kind == :pay_mana
      assert act(cancelled, {:respond, :cancel}).rng == prompt.rng

      restored = choice |> act({:respond, :C}) |> act({:respond, :cancel})
      assert restored.rng == prompt.rng
      refute Map.has_key?(restored.objects, ids.discard)
    end
  end

  test "a reversible nested activation can be kept alone at the color choice or after completion" do
    {state, ids} = game([rig: rig([@optional, @choose]), land: "Forest"], spell: "Shivan Dragon")

    choice =
      state |> act({:cast_spell, ids.spell}) |> mana(ids.rig) |> forest(ids.land) |> pay(:G)

    assert Preme.Prompt.cancellable?(choice.pending_prompt)
    assert act(choice, {:respond, :cancel}).objects[ids.land].tapped? == false

    for prompt <- [choice, act(choice, {:respond, :U})] do
      restored = keep(prompt, ids.land)
      assert restored.objects[ids.land].tapped?
      refute restored.objects[ids.rig].tapped?
      assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{G: 1}
    end
  end

  test "an undone death restores the one-shot trigger and unblocked status" do
    {state, ids} = game([pet: "Blood Pet", land: "Forest"], spell: "Shivan Dragon")

    trigger = %Preme.DelayedTrigger{
      controller_id: :alice,
      event: :dies,
      tracked_object_ids: [ids.pet],
      effect: nil,
      id: 1
    }

    combat = %Preme.CombatState{
      attackers: %{ids.pet => {:player, :bob}},
      attacker_defenders: %{ids.pet => :bob},
      unblocked_attackers: MapSet.new([ids.pet])
    }

    state = %{state | delayed_triggers: [trigger], combat: combat}

    restored =
      state |> act({:cast_spell, ids.spell}) |> mana(ids.pet) |> mana(ids.land) |> keep(ids.land)

    assert restored.delayed_triggers == [trigger]
    assert restored.combat == combat
    assert restored.pending_triggers == []
  end

  test "a moved card returns between its surviving neighbors after later zone changes" do
    for zone <- [:library, :graveyard, :hand] do
      {state, ids} =
        game([], [], %{zone => entries(top: "Mountain", middle: "Island", bottom: "Forest")})

      key = {zone, :alice}

      moved = %{
        state
        | objects: Map.delete(state.objects, ids.middle),
          zones: Map.put(state.zones, key, [ids.top, ids.bottom])
      }

      diff = UndoDiff.between(state, moved)
      assert UndoDiff.restore(moved, diff) == state
      later = put_in(moved.zones[key], [ids.island, ids.top, ids.bottom])

      assert UndoDiff.restore(later, diff).zones[key] == [
               ids.island,
               ids.top,
               ids.middle,
               ids.bottom
             ]

      later = put_in(moved.zones[key], [ids.bottom])
      assert UndoDiff.restore(later, diff).zones[key] == [ids.middle, ids.bottom]
    end
  end

  defp stolen_creature(extra, spell \\ "Village Rites") do
    {state, ids} =
      game(
        [swamp: "Swamp", altar: "Phyrexian Altar"] ++ extra,
        [steal: "Act of Treason", spell: spell],
        %{},
        cub: "Bear Cub"
      )

    state = put_in(state.players.alice.mana_pool, ManaPool.from_map(%{R: 3}))

    cast =
      state
      |> act({:cast_spell, ids.steal})
      |> act({:respond, {:object, ids.cub}})
      |> act({:respond, %{pay: %{R: 3}}})

    {Enum.reduce(state.turn_order, cast, &act(&2, :pass_priority, &1)), ids}
  end

  defp rites(state, ids) do
    state |> act({:cast_spell, ids.spell}) |> mana(ids.swamp) |> pay(:B)
  end

  test "losing the only sacrifice cancels the spell and reverses its mana" do
    {state, ids} = stolen_creature([])
    choosing = rites(state, ids)
    assert choosing.pending_prompt.options.candidates == [ids.cub]
    restored = act(choosing, :concede, :bob)
    assert restored.players.bob.lost?
    refute Map.has_key?(restored.objects, ids.cub)
    assert is_nil(restored.pending_prompt)
    assert restored.zones[{:hand, :alice}] == [ids.spell]
    refute restored.objects[ids.swamp].tapped?
    assert restored.priority_player_id == :alice
  end

  test "a surviving spell or mana activation offers and accepts only the remaining sacrifice" do
    {state, ids} = stolen_creature(bear: "Grizzly Bears")

    for prompt <- [rites(state, ids), mana(state, ids.altar)] do
      assert ids.cub in prompt.pending_prompt.options.candidates
      refreshed = act(prompt, :concede, :bob)
      assert refreshed.pending_prompt.options.candidates == [ids.bear]
      assert {:error, _} = Engine.handle_action(refreshed, :alice, {:respond, [ids.cub]})
      paid = act(refreshed, {:respond, [ids.bear]})
      refute Map.has_key?(paid.objects, ids.bear)
    end
  end

  test "a departure during a nested mana cost restores the surviving outer payment" do
    {state, ids} = stolen_creature([], "Dark Ritual")
    paying = act(state, {:cast_spell, ids.spell})
    refreshed = paying |> mana(ids.altar) |> act(:concede, :bob)
    assert refreshed.pending_prompt.kind == :pay_mana
    assert refreshed.pending_prompt.id == paying.pending_prompt.id
    assert refreshed.players.bob.lost?
  end

  defp crew(extra) do
    {state, ids} =
      game([vehicle: "Cultivator's Caravan", fish: "Coral Merfolk"] ++ extra, [], %{},
        lord: "Lord of Atlantis"
      )

    ab =
      Enum.find(
        Characteristics.get!(state, ids.vehicle).abilities,
        &Enum.member?(Map.get(&1, :cost, []), {:tap_creatures_total_power, 3})
      )

    choosing = act(state, {:activate_ability, ids.vehicle, ab.id})
    assert choosing.pending_prompt.options.candidate_powers[ids.fish] == 3
    {choosing, ids}
  end

  test "crew checks live powers both in options and when answering" do
    {choosing, ids} = crew(bear: "Bear Cub")
    refreshed = act(choosing, :concede, :bob)
    assert refreshed.pending_prompt.options.candidate_powers[ids.fish] == 2
    assert {:error, _} = Engine.handle_action(refreshed, :alice, {:respond, [ids.fish]})
    assert act(refreshed, {:respond, [ids.fish, ids.bear]}).objects[ids.fish].tapped?
  end

  test "crew is undone if the lord's departure leaves insufficient power" do
    {choosing, ids} = crew([])
    restored = act(choosing, :concede, :bob)
    assert restored.zones.stack == []
    assert is_nil(restored.pending_prompt)
    refute restored.objects[ids.fish].tapped?
  end

  test "an unrelated departure leaves the crew choice payable" do
    {choosing, ids} = crew([])
    refreshed = act(choosing, :concede, :carol)
    assert refreshed.pending_prompt.options == choosing.pending_prompt.options
    assert act(refreshed, {:respond, [ids.fish]}).objects[ids.fish].tapped?
  end

  test "departing players and permanents leave target choices" do
    {state, ids} = game([land: "Mountain"], [bolt: "Lightning Bolt"], %{}, cub: "Bear Cub")
    refreshed = state |> act({:cast_spell, ids.bolt}) |> act(:concede, :bob)

    assert Enum.sort(refreshed.pending_prompt.options.legal_targets) == [
             player: :alice,
             player: :carol
           ]

    assert act(refreshed, {:respond, {:player, :carol}}).pending_prompt.kind == :pay_mana
  end

  test "choosing a target cannot continue after its only candidate leaves" do
    {state, ids} = game([land: "Forest"], [grow: "Giant Growth"], %{}, cub: "Bear Cub")
    restored = state |> act({:cast_spell, ids.grow}) |> act(:concede, :bob)
    assert is_nil(restored.pending_prompt)
    assert restored.zones[{:hand, :alice}] == [ids.grow]
  end

  test "losing an additional cost also ends an earlier mana window" do
    {state, ids} = stolen_creature([])
    paying = act(state, {:cast_spell, ids.spell})

    for step <- [paying, mana(paying, ids.altar)] do
      restored = act(step, :concede, :bob)
      assert restored.zones.stack == []
      assert is_nil(restored.pending_prompt)
      assert restored.players.bob.lost?
    end
  end

  test "a concession at a nested color choice rechecks the spell when it resumes" do
    {state, ids} = stolen_creature(coast: "Yavimaya Coast")

    choice =
      state
      |> act({:cast_spell, ids.spell})
      |> act({:activate_mana_ability, ids.coast, {:line, 2}})
      |> act(:concede, :bob)

    for answer <- [:G, :cancel] do
      restored = act(choice, {:respond, answer})
      assert restored.zones.stack == []
      refute restored.objects[ids.coast].tapped?
      assert restored.players.bob.lost?
    end
  end

  test "an optional payment keeps its source when it spends and replaces the same color" do
    {state, ids} = game([rig: rig([@optional, @add]), land: "Forest"], spell: "Shivan Dragon")
    paid = state |> act({:cast_spell, ids.spell}) |> mana(ids.rig) |> forest(ids.land) |> pay(:G)
    restored = keep(paid, ids.rig)
    assert restored.objects[ids.land].tapped?
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{G: 2, C: 1}
  end

  test "a parent can retain the second nested source and undo an unused first one" do
    {state, ids} =
      game([rig: rig([@optional, @optional, @add]), one: "Forest", two: "Mountain"],
        spell: "Shivan Dragon"
      )

    paid =
      state
      |> act({:cast_spell, ids.spell})
      |> mana(ids.rig)
      |> mana(ids.one)
      |> act({:respond, false})
      |> mana(ids.two)
      |> pay(:R)

    assert {:ok, restored, [cancelled]} =
             Engine.handle_action(paid, :alice, {:respond, {:cancel, keep: [ids.rig]}})

    refute restored.objects[ids.one].tapped?
    assert restored.objects[ids.two].tapped?
    assert Enum.map(cancelled.reversed_mana_abilities, & &1.object_id) == [ids.one]
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{G: 2, C: 1}
    assert {:ok, ^state, [all]} = Engine.handle_action(paid, :alice, {:respond, :cancel})
    assert Enum.map(all.reversed_mana_abilities, & &1.object_id) == [ids.one, ids.two, ids.rig]
  end

  test "partially cancelling a filter inside a resolving payment keeps its input in the log" do
    {state, ids} =
      game([rig: rig([@optional, @choose]), land: "Forest", filter: "Shimmering Grotto"],
        spell: "Shivan Dragon"
      )

    paid =
      state
      |> act({:cast_spell, ids.spell})
      |> mana(ids.rig)
      |> act({:activate_mana_ability, ids.filter, {:line, 2}})
      |> forest(ids.land)
      |> pay(:G)
      |> keep(ids.land)
      |> act({:respond, false})

    restored = keep(paid, ids.land)
    assert restored.objects[ids.land].tapped?
    refute restored.objects[ids.filter].tapped?
    refute restored.objects[ids.rig].tapped?
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{G: 1}
  end

  test "a filter spends restricted red before plain red and rollback keeps that source" do
    source = rig([{:add_mana, :R, 1, %{only_for: {:forbid_spell, :any}}}])
    {state, ids} = game([rig: source, filter: "Shimmering Grotto"], spell: "Shivan Dragon")
    state = put_in(state.players.alice.mana_pool, floating(:plain))

    paid =
      state
      |> act({:cast_spell, ids.spell})
      |> mana(ids.rig)
      |> act({:activate_mana_ability, ids.filter, {:line, 2}})
      |> pay(:R)
      |> act({:respond, :G})

    assert paid.players.alice.mana_pool.units == []
    assert keep(paid, ids.filter).objects[ids.rig].tapped?
  end

  test "partial undo leaves later exile links and delayed triggers intact" do
    {state, ids} =
      game(
        [
          priest: "Banisher Priest",
          altar: "Phyrexian Altar",
          source: "Pyromancer's Goggles",
          other: "Brain Maggot"
        ],
        [spell: "Shivan Dragon"],
        %{exile: entries(cub: "Bear Cub", card: "Island")}
      )

    links = [
      %{source_object_id: ids.priest, exiled_object_id: ids.cub},
      %{source_object_id: ids.other, exiled_object_id: ids.card}
    ]

    state = %{state | exile_links: links}

    restored =
      state
      |> act({:cast_spell, ids.spell})
      |> sacrifice(ids)
      |> mana(ids.source)
      |> keep(ids.source)

    assert restored.exile_links == links
    assert [%{event: {:mana_spent, tag}}] = restored.delayed_triggers
    assert [tag] == ManaPool.tags(restored.players.alice.mana_pool)
  end

  test "visible battle values survive full layers and face-down exile hides them" do
    {state, ids} =
      game([lord: "Lord of Atlantis"], [], %{exile: entries(battle: "Occupation of Kulrath")})

    assert Characteristics.get!(state, ids.battle).defense == 2
    hidden = put_in(state.objects[ids.battle].face_down?, true)
    hidden = put_in(hidden.objects[ids.battle].meta.face_down_kind, :foretold)
    assert [visible] = Projection.for_player(hidden, :alice).exile
    assert visible.defense == 2
    assert [redacted] = Projection.for_player(hidden, :bob).exile
    assert redacted.defense == nil
  end

  test "a cancelled cast from linked exile restores the link only while its source remains" do
    {state, ids} =
      game([priest: "Banisher Priest", land: "Forest", altar: "Phyrexian Altar"], [], %{
        exile: entries(spell: "Behold the Multiverse")
      })

    state = put_in(state.objects[ids.spell].meta.foretold_turn, 0)
    state = put_in(state.objects[ids.spell].meta.foretold_cost, %{U: 1, generic: 1})
    state = %{state | exile_links: [%{source_object_id: ids.priest, exiled_object_id: ids.spell}]}
    paying = act(state, {:cast_spell, ids.spell, %{using: :foretell}})
    assert paying.exile_links == []
    restored = paying |> mana(ids.land) |> keep(ids.land)
    assert restored.exile_links == state.exile_links
    assert paying |> sacrifice(ids) |> keep(ids.altar) |> Map.fetch!(:exile_links) == []
  end

  test "a reversed move through an intermediate zone leaves no extra LKI" do
    {state, ids} = game([bear: "Bear Cub"], [])

    move = fn state, id, dest ->
      {next, [ev | _]} =
        Preme.EventPipeline.apply_event(state, %Preme.Events.MoveZone{
          object_id: id,
          to: dest,
          reason: :effect,
          controller_id: :alice,
          position: :bottom
        })

      {next, ev.new_object_id}
    end

    {exiled, temp} = move.(state, ids.bear, :exile)
    {returned, _} = move.(exiled, temp, :battlefield)
    restored = UndoDiff.restore(returned, UndoDiff.between(state, returned))
    assert restored.objects == state.objects
    assert restored.lki == state.lki
  end

  test "an undo preserves independent later links and reinstates a changed effect in place" do
    {state, ids} = game([one: "Island", two: "Forest"], [])

    effect = %Preme.ContinuousEffect{
      id: 1,
      controller_id: :alice,
      timestamp: 1,
      modifications: [],
      affected_object_ids: MapSet.new([ids.one])
    }

    state = %{state | continuous_effects: [effect]}

    changed = %{
      state
      | continuous_effects: [%{effect | affected_object_ids: MapSet.new([ids.two])}]
    }

    changed = put_in(changed.turn_history.madness_graveyard_links[ids.one], ids.two)
    later = put_in(changed.turn_history.madness_graveyard_links[ids.two], ids.island)
    restored = UndoDiff.restore(later, UndoDiff.between(state, changed))
    assert restored.continuous_effects == [effect]
    assert restored.turn_history.madness_graveyard_links == %{ids.two => ids.island}
  end

  test "a departure removes only the mode with no legal targets" do
    {state, ids} =
      game([rock: "Mind Stone", one: "Mountain", two: "Mountain"], [spell: "Abrade"], %{},
        cub: "Bear Cub"
      )

    choosing = act(state, {:cast_spell, ids.spell})
    assert length(choosing.pending_prompt.options.legal_modes) == 2
    refreshed = act(choosing, :concede, :bob)
    assert [only] = refreshed.pending_prompt.options.legal_modes
    target = act(refreshed, {:respond, [only]})
    assert target.pending_prompt.options.legal_targets == [object: ids.rock]
  end

  test "a land permission choice loses the departed player's source" do
    {state, ids} =
      game([first: "Crucible of Worlds", second: "Muldrotha, the Gravetide"], [], %{
        graveyard: entries(land: "Forest")
      })

    state = put_in(state.objects[ids.first].owner_id, :bob)
    choosing = act(state, {:play_land, ids.land})
    assert length(choosing.pending_prompt.options.permissions) == 2
    refreshed = act(choosing, :concede, :bob)
    assert [only] = refreshed.pending_prompt.options.permissions
    assert only.source_object_id == ids.second
    assert {:error, _} = Engine.handle_action(refreshed, :alice, {:respond, {:with, ids.first}})
    assert act(refreshed, {:respond, 0}).zones[{:graveyard, :alice}] == []
  end

  test "departure during an optional payment is independent of later color cancellation" do
    {state, ids} = game([rig: rig([@optional, @choose]), land: "Swamp"], spell: "Dark Ritual")

    choice =
      state
      |> act({:cast_spell, ids.spell})
      |> mana(ids.rig)
      |> act(:concede, :bob)
      |> act({:respond, false})

    assert {:ok, ^choice} = choice |> GameState.to_binary() |> GameState.from_binary()

    for answer <- [:U, :cancel] do
      restored = choice |> act({:respond, answer}) |> act({:respond, :cancel})
      assert restored.players.bob.lost?
      assert restored.zones[{:library, :bob}] == []
      refute restored.objects[ids.rig].tapped?
    end
  end

  @strong {:stat_cmp, :power, :gte, 3}
  test "a resolving optional sacrifice refreshes the filter after a lord leaves" do
    {state, ids} =
      game([fish: "Coral Merfolk", giant: "Hill Giant"], [], %{}, lord: "Lord of Atlantis")

    op =
      {:may_pay_cost, :controller, [{:sacrifice, @strong, 1}], %{if_paid: nil, if_not_paid: nil}}

    {:awaiting_input, :alice, prompt, choosing, _} =
      VM.run(state, op, %{controller_id: :alice, source_object_id: nil})

    assert ids.fish in prompt.options.candidates
    refreshed = act(choosing, :concede, :bob)
    assert refreshed.pending_prompt.options.candidates == [ids.giant]
    assert {:error, _} = Engine.handle_action(refreshed, :alice, {:respond, [ids.fish]})
  end

  test "an unless choice refreshes before and after choosing sacrifice" do
    {state, ids} = game([fish: "Coral Merfolk"], [], %{}, lord: "Lord of Atlantis")

    op =
      {:unless_player_acts, :controller, %{option: :lose_life, kind: :lose_life, amount: 3},
       [%{option: :sacrifice, kind: :sacrifice, filter: @strong, count: 1}]}

    {:awaiting_input, :alice, prompt, choosing, _} =
      VM.run(state, op, %{controller_id: :alice, source_object_id: nil})

    assert :sacrifice in prompt.options.options

    for step <- [choosing, act(choosing, {:respond, :sacrifice})] do
      refreshed = act(step, :concede, :bob)
      assert refreshed.pending_prompt.options.options == [:lose_life]
      assert act(refreshed, {:respond, :lose_life}).players.alice.life == 17
      assert ids.fish in refreshed.zones.battlefield
    end
  end

  test "a previous target leaves while choosing a later slot" do
    {state, ids} = stolen_creature([forest: "Forest", bear: "Bear Cub"], "Primal Might")
    first = state |> act({:cast_spell, ids.spell}) |> act({:respond, 0})
    second = act(first, {:respond, {:object, ids.cub}})
    assert second.pending_prompt.options.slot_index == 2
    assert act(second, :concede, :carol).pending_prompt.kind == :choose_targets
    restored = act(second, :concede, :bob)
    assert is_nil(restored.pending_prompt)
    assert restored.zones[{:hand, :alice}] == [ids.spell]
  end

  test "sampling rejects an optional counter payment while another seat is still to answer" do
    {state, ids} = game([], spell: "Dark Ritual")
    state = put_in(state.players.alice.mana_pool, ManaPool.from_map(%{B: 1}))
    cast = state |> act({:cast_spell, ids.spell}) |> pay(:B)

    op =
      {:counter_unless_pays, :each_player, [{:mana, %{generic: 1}}], {:objects_in, :stack, :any}}

    {:awaiting_input, :alice, prompt, next, _} =
      VM.run(cast, op, %{controller_id: :alice, source_object_id: nil})

    assert {VM, :handle_pay_optional_cost, _} = prompt.continuation
    assert {:error, :batched_private_choices} = Preme.Determinize.sample(next, :alice, 42)
  end

  test "last optional payer cannot sample after either payments or declines" do
    {state, ids} = game([], spell: "Dark Ritual")
    state = put_in(state.players.alice.mana_pool, ManaPool.from_map(%{B: 1}))
    cast = state |> act({:cast_spell, ids.spell}) |> pay(:B)
    op = {:counter_unless_pays, :each_player, [{:pay_life, 1}], {:objects_in, :stack, :any}}

    {:awaiting_input, :alice, _, first, _} =
      VM.run(cast, op, %{controller_id: :alice, source_object_id: nil})

    for answer <- [:decline, %{pay: %{}}] do
      last = first |> act({:respond, answer}) |> act({:respond, answer}, :bob)
      assert {VM, :handle_pay_optional_cost, %{gather: gather}} = last.pending_prompt.continuation
      assert gather.remaining_pids == []
      assert gather.any_declined? == (answer == :decline)
      assert length(gather.payments) == if(answer == :decline, do: 0, else: 2)
      assert {:error, :batched_private_choices} = Preme.Determinize.sample(last, :carol, 42)
    end
  end

  test "turning face up rechecks the sacrifice before paying mana" do
    {state, ids} = game([bear: "Bear Cub", forest: "Forest"], [])

    morph = %{
      id: {:line, 1},
      line: 1,
      kind: :morph,
      megamorph?: false,
      cost: [{:mana, %{generic: 1}}, {:sacrifice, {:type, :land}, 1}]
    }

    hidden =
      update_in(state.objects[ids.bear], fn obj ->
        %{
          obj
          | base: %{obj.base | abilities: [morph]},
            face_down?: true,
            meta: %{obj.meta | face_down_kind: :morph}
        }
      end)

    paying = act(hidden, {:special_action, ids.bear, :turn_face_up})
    prompt = paying.pending_prompt
    assert {Preme.SpecialActions, :handle_pay_mana, _} = prompt.continuation
    assert :ok = Preme.Stack.CostFeasibility.before_mana(paying, :alice, prompt, nil)
    {gone, _} = Preme.Phasing.phase_out(paying, %Preme.Events.PhaseOut{object_id: ids.forest})

    assert {:error, :unpayable_cost} =
             Preme.Stack.CostFeasibility.before_mana(gone, :alice, prompt, nil)
  end

  test "a mana prompt rechecks additional counter costs after the only recipient leaves" do
    {state, ids} = game([bear: "Bear Cub"], spell: "Shivan Dragon")
    paying = act(state, {:cast_spell, ids.spell})
    {mod, fun, ctx} = paying.pending_prompt.continuation
    costs = [{:add_counters_other, {:type, :creature}, "+1/+1", 1}]
    ctx = put_in(ctx.cast_ctx.non_mana_costs, costs)
    prompt = %{paying.pending_prompt | continuation: {mod, fun, ctx}}
    assert :ok = Preme.Stack.CostFeasibility.before_mana(paying, :alice, prompt, nil)
    {gone, _} = Preme.Phasing.phase_out(paying, %Preme.Events.PhaseOut{object_id: ids.bear})

    assert {:error, :unpayable_cost} =
             Preme.Stack.CostFeasibility.before_mana(gone, :alice, prompt, nil)
  end

  test "an effect choice on the way to finish_mana_ability belongs to its activation" do
    {state, ids} = game([crawler: "Crystalline Crawler"], spell: "Shivan Dragon")
    ready = put_in(state.objects[ids.crawler].counters, %{"+1/+1" => 1})

    choosing =
      ready
      |> act({:cast_spell, ids.spell})
      |> act({:activate_mana_ability, ids.crawler, {:line, 2}})

    {_, _, ctx} = choosing.pending_prompt.continuation
    assert Preme.Prompt.StackContext.action_id(ctx) == {:mana_ability, ids.crawler, {:line, 2}}
  end

  test "a payment to prevent countering a departed spell closes when it leaves" do
    {state, ids} = game([], spell: "Dark Ritual")
    state = put_in(state.players.alice.mana_pool, ManaPool.from_map(%{B: 1}))
    cast = state |> act({:cast_spell, ids.spell}) |> pay(:B)
    [spell] = cast.zones.stack
    cast = put_in(cast.objects[spell].owner_id, :bob)

    op =
      {:counter_unless_pays, :controller, [{:mana, %{generic: 1}}], {:objects_in, :stack, :any}}

    {:awaiting_input, :alice, prompt, choosing, _} =
      VM.run(cast, op, %{controller_id: :alice, source_object_id: nil})

    assert prompt.options.stack_object_ids == [spell]
    assert act(choosing, :concede, :carol).pending_prompt.options.stack_object_ids == [spell]
    restored = act(choosing, :concede, :bob)
    assert is_nil(restored.pending_prompt)
    assert restored.zones.stack == []
  end

  test "the card's own graveyard permission survives while a different permission leaves" do
    permission = %{
      id: {:line, 1},
      line: 1,
      kind: :cast_permission,
      from: :your_graveyard,
      additional_cost: []
    }

    card = %{TestCardStore.default!().by_name["Bear Cub"] | abilities: [permission]}

    {state, ids} =
      game([first: "Muldrotha, the Gravetide", a: "Forest", b: "Forest"], [], %{
        graveyard: entries(spell: card)
      })

    state = put_in(state.objects[ids.first].owner_id, :bob)
    choosing = act(state, {:cast_spell, ids.spell})
    assert length(choosing.pending_prompt.options.plans) == 2

    assert act(choosing, :concede, :carol).pending_prompt.options ==
             choosing.pending_prompt.options

    refreshed = act(choosing, :concede, :bob)
    assert [plan] = refreshed.pending_prompt.options.plans
    assert plan.permission_source.object_id == ids.spell
    assert act(refreshed, {:respond, 0}).pending_prompt.kind == :pay_mana
  end

  test "explicit unit keys replay the same spend as the event pipeline" do
    {state, _} = game([], [])
    pool = ManaPool.add(floating(:snow), :R)
    state = put_in(state.players.alice.mana_pool, pool)

    for snow? <- [true, false] do
      event = %Preme.Events.SpendMana{player_id: :alice, allocation: %{{:R, nil, snow?} => 1}}
      {paid, [spend]} = Preme.EventPipeline.apply_event(state, event)

      assert ManaPool.replay_spend(pool, spend.allocation, spend.spent_units) ==
               {:ok, paid.players.alice.mana_pool}
    end
  end

  defp priced(cost, ops) do
    card = rig(ops)
    [ab] = card.abilities
    %{card | abilities: [%{ab | cost: cost}]}
  end

  defp token_payment(tapper, nested?) do
    copy =
      {:create_token, :controller,
       {:copy_of, {:objects_in, :battlefield, {:type, :creature}}, %{}}, 1, %{}}

    maker = if nested?, do: rig([copy, @optional, @add]), else: rig([@add, copy])

    {state, ids} =
      game(
        [
          maker: maker,
          bear: "Bear Cub",
          altar: "Ashnod's Altar",
          land: "Mountain",
          tapper: tapper
        ],
        spell: "Shivan Dragon"
      )

    made = state |> act({:cast_spell, ids.spell}) |> mana(ids.maker)
    [token] = made.zones.battlefield -- state.zones.battlefield
    {made, ids, token}
  end

  test "keeping a different source that tapped the token preserves its creator after undoing sacrifice" do
    tapper = priced([{:tap_objects, {:type, :creature}, 1}], [@add])
    {made, ids, token} = token_payment(tapper, false)
    tapped = made |> mana(ids.tapper) |> act({:respond, [token]})
    paid = tapped |> mana(ids.altar) |> act({:respond, [token]})
    result = keep(paid, ids.tapper)
    assert result.objects[ids.maker].tapped?
    assert result.objects[token].tapped?
    refute result.objects[ids.bear].tapped?
    assert ManaPool.non_zero_map(result.players.alice.mana_pool) == %{C: 2}
  end

  test "reversing a nested sacrifice releases the interrupted creator" do
    {made, ids, token} = token_payment("Island", true)
    paid = made |> mana(ids.altar) |> act({:respond, [token]}) |> act({:respond, false})
    result = paid |> mana(ids.land) |> keep(ids.land)
    refute result.objects[ids.maker].tapped?
    refute Map.has_key?(result.objects, token)
    assert ManaPool.non_zero_map(result.players.alice.mana_pool) == %{R: 1}
  end

  test "reversing deathtouch damage restores the prior flag even with no damage marks" do
    {state, ids} = game([victim: "Hill Giant"], [])

    for initial <- [false, true], marks <- [0, 1] do
      before = put_in(state.objects[ids.victim].damaged_by_deathtouch?, initial)
      hit = put_in(before.objects[ids.victim].damaged_by_deathtouch?, true)
      hit = put_in(hit.objects[ids.victim].damage_marked, marks)
      assert UndoDiff.restore(hit, UndoDiff.between(before, hit)) == before
    end
  end

  test "a reversed deathtouch hit does not destroy its victim at the next SBA" do
    card = rig([{:deal_damage, :self, 1}, @add])
    bear = TestCardStore.default!().by_name["Bear Cub"]
    ability = %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:deathtouch]}
    source = %{bear | abilities: card.abilities ++ [ability]}
    {state, ids} = game([source: source, land: "Forest"], spell: "Shivan Dragon")
    hit = state |> act({:cast_spell, ids.spell}) |> mana(ids.source)
    assert hit.objects[ids.source].damaged_by_deathtouch?
    restored = hit |> forest(ids.land) |> keep(ids.land)
    refute restored.objects[ids.source].damaged_by_deathtouch?
    assert restored.objects[ids.source].damage_marked == 0
  end

  test "paying three life keeps a life source only when needed, even with a later refund" do
    # Compile the actual mana ability separately because the unrelated
    # dethrone line is outside this card store's supported templates.
    card = TestCardStore.default!().by_name["Treasonous Ogre"]
    line = card.oracle_text |> String.split("\n") |> List.last()
    {:ok, library} = Templates.load(Templates.default_dir(File.cwd!()))
    {:ok, [ability]} = Templates.compile(line, card, library)

    ogre = %{
      card
      | abilities: [%{ability | id: {:line, 2}, line: 2}],
        supported?: true,
        unsupported_reason: nil
    }

    for life <- [2, 3], refund <- [false, true] do
      {state, ids} =
        game([gain: "Pristine Talisman", spend: ogre, later: "Pristine Talisman"],
          spell: "Shivan Dragon"
        )

      state = put_in(state.players.alice.life, life)
      paid = state |> act({:cast_spell, ids.spell}) |> mana(ids.gain) |> mana(ids.spend)
      assert paid.players.alice.life == life - 2
      paid = if refund, do: mana(paid, ids.later), else: paid
      kept = if refund, do: [ids.spend, ids.later], else: [ids.spend]
      # At zero life SBAs remove the owner's permanents after rollback.
      {_, _, ctx} = paid.pending_prompt.continuation

      {:partial_rollback, before_sba, _, _} =
        Preme.Stack.reverse_mana_activations(paid, state, Map.put(ctx, :keep_mana, kept))

      assert before_sba.objects[ids.gain].tapped? == (life == 2)
      restored = act(paid, {:respond, {:cancel, keep: kept}})
      assert restored.players.alice.life == if(refund, do: 1, else: 0)
    end
  end

  @energy {:modify_player_counters, :add, :controller, "energy", 1}
  for {kind, gain, cost} <- [
        {:energy, @energy, {:pay_energy, 1}},
        {:life, {:change_life, :gain, :controller, 1}, {:pay_life, 3}}
      ] do
    test "a kept optional #{kind} payment needs its earlier source even if immediately refunded" do
      gain = unquote(Macro.escape(gain))

      optional =
        {:may_pay_cost, :controller, [unquote(Macro.escape(cost))],
         %{if_paid: gain, if_not_paid: nil}}

      {state, ids} =
        game([gain: rig([gain, @add]), spend: rig([optional, @add])], spell: "Shivan Dragon")

      state = put_in(state.players.alice.life, 2)
      prompt = state |> act({:cast_spell, ids.spell}) |> mana(ids.gain) |> mana(ids.spend)
      paid = act(prompt, {:respond, true})
      assert keep(paid, ids.spend).objects[ids.gain].tapped?

      declined = prompt |> act({:respond, false}) |> keep(ids.spend)
      refute declined.objects[ids.gain].tapped?
    end
  end

  test "paying energy keeps the producer only if the starting balance cannot cover the cost" do
    for energy <- [0, 1] do
      {state, ids} =
        game([gain: rig([@energy, @add]), spend: priced([{:pay_energy, 1}], [@add])],
          spell: "Shivan Dragon"
        )

      state =
        if energy == 1, do: put_in(state.players.alice.counters, %{"energy" => 1}), else: state

      paid = state |> act({:cast_spell, ids.spell}) |> mana(ids.gain) |> mana(ids.spend)
      restored = keep(paid, ids.spend)
      assert restored.objects[ids.gain].tapped? == (energy == 0)
      assert restored.players.alice.counters == %{}
    end
  end

  defp suspending do
    card = TestCardStore.default!().by_name["Bear Cub"]
    ab = %{id: {:line, 1}, line: 1, kind: :suspend, count: :x_nonzero, cost: %{X: 1}}

    {state, ids} =
      game([land: "Forest"], [spell: %{card | abilities: [ab]}], %{},
        viewer: "Vizier of the Menagerie"
      )

    {act(state, {:special_action, ids.spell, :suspend}), ids}
  end

  test "departing during suspend X and its payment releases the top card snapshot" do
    {choice, ids} = suspending()
    pay = act(choice, {:respond, 1})

    for question <- [choice, pay, forest(pay, ids.land)] do
      assert question.frozen_library_tops != %{}
      restored = act(question, :concede)
      assert restored.frozen_library_tops == %{}
      assert restored.players.alice.lost?
      assert restored.priority_player_id == :bob
    end

    assert act(choice, :concede, :carol).pending_prompt.kind == :choose_x
  end

  test "the surviving player can see the new library top after the actor leaves" do
    {choice, ids} = suspending()
    restored = act(choice, :concede)
    assert Projection.for_player(restored, :bob).players.bob.library.top.object_id == ids.bob_card

    {changed, _} =
      Preme.EventPipeline.apply_event(restored, %Preme.Events.MoveZone{
        object_id: ids.bob_card,
        to: {:hand, :bob},
        reason: :effect,
        position: :bottom
      })

    assert Projection.for_player(changed, :bob).players.bob.library.top.object_id == ids.bob_next
  end

  test "a vanished special action object closes the question despite an existing shortage" do
    {state, ids} = game([bear: "Bear Cub"], [])
    hidden = put_in(state.objects[ids.bear].face_down?, true)
    hidden = put_in(hidden.objects[ids.bear].meta.face_down_kind, :manifest)
    hidden = put_in(hidden.objects[ids.bear].owner_id, :bob)
    payment = act(hidden, {:special_action, ids.bear, :turn_face_up})
    assert act(payment, :concede, :carol).pending_prompt.kind == :pay_mana
    restored = act(payment, :concede, :bob)
    assert is_nil(restored.pending_prompt)
    refute Map.has_key?(restored.objects, ids.bear)
  end

  @cast_exile {:cast_from_objects, :controller, {:objects_in, :exile, :card},
               %{from_zone: :exile, without_paying?: false, max_casts: 1}}

  test "a spell from the departing owner's exile cannot be paid for or offered again" do
    for others <- [[], [other: "Dark Ritual"]] do
      {state, ids} =
        game([land: "Swamp"], [], %{exile: entries([spell: "Dark Ritual"] ++ others)})

      state = put_in(state.objects[ids.spell].owner_id, :bob)

      {:awaiting_input, :alice, _, choosing, _} =
        VM.run(state, @cast_exile, %{controller_id: :alice, source_object_id: nil})

      payment = act(choosing, {:respond, {:cast, ids.spell}})
      assert payment.pending_prompt.kind == :pay_mana
      restored = payment |> mana(ids.land) |> act(:concede, :bob)
      refute restored.objects[ids.land].tapped?
      assert restored.zones.stack == []

      if others == [] do
        assert is_nil(restored.pending_prompt)
      else
        assert restored.pending_prompt.options.cards == [ids.other]
        assert act(restored, {:respond, {:cast, ids.other}}).pending_prompt.kind == :pay_mana
      end
    end
  end

  test "cancelling a filter inside a spell preserves the nested shuffle, discard and mana" do
    {state, ids} =
      game(
        [filter: "Prophetic Prism", familiar: "Skirge Familiar"],
        [spell: "Shivan Dragon", discard: "Progenitus"],
        %{library: entries(a: "Forest", b: "Island")}
      )

    inner = state |> act({:cast_spell, ids.spell}) |> mana(ids.filter) |> shuffle(ids)
    choice = pay(inner, :B)
    assert Projection.for_player(choice, :alice).pending_prompt.cancellable?
    paying = act(choice, {:respond, :cancel})
    assert paying.pending_prompt.kind == :pay_mana

    for s <- [paying, act(paying, {:respond, :cancel})] do
      assert s.rng == inner.rng
      refute s.objects[ids.filter].tapped?
      assert ManaPool.non_zero_map(s.players.alice.mana_pool) == %{B: 1}
      refute Map.has_key?(s.objects, ids.discard)
    end
  end

  test "an irreversible cost of the choosing ability still forbids cancellation" do
    card = priced([{:discard, :any, 1}], [@choose])
    {state, ids} = game([filter: card], discard: "Progenitus")
    choice = state |> mana(ids.filter) |> act({:respond, [ids.discard]})
    refute Preme.Prompt.cancellable?(choice.pending_prompt)

    assert {:error, :cannot_cancel_non_reversible} =
             Engine.handle_action(choice, :alice, {:respond, :cancel})
  end

  for {cost, kind} <- [{%{X: 1}, :choose_x}, {%{{:hybrid, :W, :G} => 1}, :choose_hybrid}] do
    test "nested mana #{kind} sees both locks" do
      card = priced([{:mana, unquote(Macro.escape(cost))}], [@add])
      {state, ids} = game([outer: rig([@optional, @add]), inner: card], [])
      outer = mana(state, ids.outer)

      assert ActionFacts.locked_abilities(outer.pending_prompt) ==
               MapSet.new([{ids.outer, {:line, 1}}])

      inner = mana(outer, ids.inner)
      assert inner.pending_prompt.kind == unquote(kind)

      assert ActionFacts.locked_abilities(inner.pending_prompt) ==
               MapSet.new([{ids.outer, {:line, 1}}, {ids.inner, {:line, 1}}])

      assert act(inner, {:respond, :cancel}) == outer
    end
  end

  test "a cast target prompt carries the resolving source's lock" do
    op =
      {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
       %{from_zone: :hand, without_paying?: true, max_casts: 1}}

    {state, ids} = game([outer: rig([op, @add])], spell: "Lightning Bolt")
    assert ActionFacts.unlocked?(act(state, {:cast_spell, ids.spell}).pending_prompt)
    choosing = state |> mana(ids.outer) |> act({:respond, {:cast, ids.spell}})
    assert choosing.pending_prompt.kind == :choose_targets

    assert ActionFacts.locked_abilities(choosing.pending_prompt) ==
             MapSet.new([{ids.outer, {:line, 1}}])
  end

  for types <- [[:artifact], [:planeswalker], [:land, :creature], [:artifact, :battle]] do
    test "a copy with types #{inspect(types)} has only the appropriate defense" do
      battle = TestCardStore.default!().by_name["Occupation of Kulrath"]
      {:ok, front} = Preme.CardDefinition.face_at(battle, 1)
      multi = %{battle | faces: [front, front]}
      copy = Preme.Layers.apply_copy_exceptions(multi, %{replace_types: unquote(types)})
      expected = if :battle in unquote(types), do: 2
      assert copy.defense == expected
      assert hd(copy.faces).defense == expected
      assert List.last(copy.faces).defense == 2
      assert Preme.Layers.apply_copy_exceptions(battle, %{add_types: [:artifact]}).defense == 2
    end
  end

  test "ordinary loss can take a player below zero, unlike a payment" do
    card = rig([{:change_life, :lose, :controller, 3}, @add])
    {state, ids} = game([gain: "Pristine Talisman", loss: card], spell: "Shivan Dragon")
    state = put_in(state.players.alice.life, 2)

    restored =
      state |> act({:cast_spell, ids.spell}) |> mana(ids.gain) |> mana(ids.loss) |> keep(ids.loss)

    assert restored.players.alice.life == -1
  end

  test "the top-card freeze is restored to its enclosing value when the acting player leaves" do
    {choice, ids} = suspending()
    {mod, fun, ctx} = choice.pending_prompt.continuation
    previous = %{bob: ids.bob_card}
    ctx = put_in(ctx.pre_action_state.frozen_library_tops, previous)
    nested = put_in(choice.pending_prompt.continuation, {mod, fun, ctx})
    assert act(nested, :concede).frozen_library_tops == previous
  end

  test "a lost card cancels suspension before X or mana payment" do
    {choice, ids} = suspending()

    for step <- [choice, act(choice, {:respond, 1})] do
      foreign = put_in(step.objects[ids.spell].owner_id, :bob)
      restored = act(foreign, :concede, :bob)
      assert is_nil(restored.pending_prompt)
      assert restored.frozen_library_tops == %{}
    end
  end

  test "an object cost still belongs to its mana ability with and without a preceding mana cost" do
    for cost <- [[], [{:mana, %{generic: 1}}]] do
      card = priced(cost ++ [{:discard, :any, 1}], [@add])
      {state, ids} = game([filter: card], discard: "Island")
      state = put_in(state.players.alice.mana_pool, floating(:plain))
      first = mana(state, ids.filter)
      objects = if cost == [], do: first, else: pay(first, :R)
      assert objects.pending_prompt.kind == :pay_cost_objects

      assert ActionFacts.locked_abilities(objects.pending_prompt) ==
               MapSet.new([{ids.filter, {:line, 1}}])
    end
  end

  test "X in an exile spell inherits the resolving ability lock" do
    {state, ids} =
      game([outer: rig([@cast_exile, @add]), bear: "Bear Cub"], [], %{
        exile: entries(spell: "Primal Might")
      })

    choice = state |> mana(ids.outer) |> act({:respond, {:cast, ids.spell}})
    assert choice.pending_prompt.kind == :choose_x

    locks = MapSet.new([{ids.outer, {:line, 1}}])
    assert ActionFacts.locked_abilities(choice.pending_prompt) == locks

    snapshot = Preme.Layers.evaluate_snapshot(choice)
    assert PaymentSpec.for_x(choice, :alice, snapshot, []).locked_abilities == locks
  end

  test "a retained second deathtouch hit still kills even if the first hit reverses" do
    card = rig([{:deal_damage, {:objects_in, :battlefield, {:type, :creature}}, 1}, @add])
    ability = %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:deathtouch]}
    deadly = %{card | abilities: card.abilities ++ [ability]}

    for second <- [card, deadly] do
      {state, ids} =
        game([first: deadly, second: second, victim: "Hill Giant"], spell: "Shivan Dragon")

      hit = state |> act({:cast_spell, ids.spell}) |> mana(ids.first) |> mana(ids.second)
      assert hit.objects[ids.victim].damage_marked == 2
      restored = keep(hit, ids.second)
      assert Map.has_key?(restored.objects, ids.victim) == (second == card)
    end
  end

  test "suspending with X already supplied also freezes the top card until completion" do
    {choice, ids} = suspending()
    state = act(choice, {:respond, :cancel})
    payment = act(state, {:special_action, ids.spell, :suspend, %{x: 1}})
    assert payment.frozen_library_tops == choice.frozen_library_tops
    assert act(payment, :concede).frozen_library_tops == %{}
  end

  test "a kept color choice preserves energy from an earlier source" do
    {state, ids} = game([source: rig([@energy, @add]), hub: "Aether Hub"], spell: "Shivan Dragon")

    paid =
      state
      |> act({:cast_spell, ids.spell})
      |> mana(ids.source)
      |> act({:activate_mana_ability, ids.hub, {:line, 3}})
      |> act({:respond, :R})

    restored = keep(paid, ids.hub)
    assert restored.objects[ids.source].tapped?
    assert restored.players.alice.counters == %{}
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{C: 1, R: 1}
  end

  test "restoring one attacker preserves combat status without unblocking another" do
    {state, ids} =
      game([first: "Blood Pet", second: "Blood Pet", land: "Forest"], spell: "Shivan Dragon")

    combat = %Preme.CombatState{
      attackers: %{ids.first => {:player, :bob}, ids.second => {:player, :carol}},
      attacker_defenders: %{ids.first => :bob, ids.second => :carol},
      unblocked_attackers: MapSet.new([ids.first]),
      blocked_attackers: MapSet.new([ids.second])
    }

    paying = act(%{state | combat: combat}, {:cast_spell, ids.spell})
    both = paying |> mana(ids.first) |> mana(ids.second)

    for {kept, returned, key} <- [
          {ids.first, ids.second, :blocked_attackers},
          {ids.second, ids.first, :unblocked_attackers}
        ] do
      restored = keep(both, kept)
      assert Map.fetch!(restored.combat, key) == MapSet.new([returned])
      refute Map.has_key?(restored.combat.attackers, kept)
    end

    assert both |> mana(ids.land) |> keep(ids.land) |> Map.fetch!(:combat) == combat
  end

  test "UndoDiff restores phased-in permanents back to phased_out without resurrecting departed owners" do
    {state, ids} = game([bear: "Hill Giant"], [])
    {phased_s, _} = Preme.Phasing.phase_out(state, %Preme.Events.PhaseOut{object_id: ids.bear})
    assert Map.has_key?(phased_s.phased_out, ids.bear)
    refute Map.has_key?(phased_s.objects, ids.bear)

    {phased_in_s, _} =
      Preme.Phasing.phase_in(phased_s, %Preme.Events.PhaseIn{object_id: ids.bear})

    assert Map.has_key?(phased_in_s.objects, ids.bear)
    refute Map.has_key?(phased_in_s.phased_out, ids.bear)

    diff = Preme.Stack.UndoDiff.between(phased_s, phased_in_s)
    assert length(diff.phased_in_objects) == 1
    assert diff.created_objects == []

    # Live owner: restores back into phased_out and removes from battlefield/objects
    restored = Preme.Stack.UndoDiff.restore(phased_in_s, diff)
    refute Map.has_key?(restored.objects, ids.bear)
    refute ids.bear in restored.zones[:battlefield]
    assert {:alice, _obj} = restored.phased_out[ids.bear]

    # Departed owner: removes from battlefield/objects without resurrecting into phased_out
    departed_s = put_in(phased_in_s.players.alice.lost?, true)
    restored_departed = Preme.Stack.UndoDiff.restore(departed_s, diff)
    refute Map.has_key?(restored_departed.objects, ids.bear)
    refute Map.has_key?(restored_departed.phased_out, ids.bear)
  end

  test "cancelling after the shield controller leaves refunds a painland hit" do
    {s, ids} = game([pain: "Karplusan Forest", mountain: "Mountain"], bolt: "Lightning Bolt")

    shield = %Preme.ReplacementEffect{
      id: 101,
      controller_id: :bob,
      kind: :prevention,
      pattern: {:damage, %{recipient: {:player, :alice}}},
      modification: {:prevent_up_to, 3},
      remaining: 3
    }

    casting =
      %{s | replacement_effects: [shield]}
      |> act({:cast_spell, ids.bolt})
      |> act({:respond, [{:player, :carol}]})
      |> act({:activate_mana_ability, ids.pain, {:line, 2}})

    paid =
      if casting.pending_prompt.kind == :choose_mana,
        do: act(casting, {:respond, :R}),
        else: casting

    assert [%{remaining: 2}] = paid.replacement_effects
    restored = paid |> act(:concede, :bob) |> act({:respond, :cancel})
    assert [^shield] = restored.replacement_effects
    refute restored.objects[ids.pain].tapped?
  end

  test "UndoDiff refunds prevention after the controller leaves and preserves non-prevent_up_to modifications" do
    {state, _ids} = game([], [])

    bob_shield = %Preme.ReplacementEffect{
      id: 101,
      controller_id: :bob,
      kind: :prevention,
      pattern: :damage,
      modification: {:prevent_up_to, 3},
      remaining: 3
    }

    alice_custom = %Preme.ReplacementEffect{
      id: 102,
      controller_id: :alice,
      kind: :prevention,
      pattern: :damage,
      modification: {:prevent_and_gain_life, :amount},
      remaining: 4
    }

    before_s = %{state | replacement_effects: [bob_shield, alice_custom]}

    # Both shields consumed (bob's removed completely, alice's decremented to 1)
    after_s = %{state | replacement_effects: [%{alice_custom | remaining: 1}]}
    diff = Preme.Stack.UndoDiff.between(before_s, after_s)

    # Bob concedes before rollback
    post_concede = put_in(after_s.players.bob.lost?, true)
    restored = Preme.Stack.UndoDiff.restore(post_concede, diff)

    assert [
             ^bob_shield,
             %{id: 102, remaining: 4, modification: {:prevent_and_gain_life, :amount}}
           ] =
             restored.replacement_effects
  end

  defp activation(before, after_state, oid) do
    Preme.Stack.ManaRollback.entry(
      after_state,
      oid,
      {:line, 1},
      %{before_self_state: before, after_cost_pools: nil, player_id: :alice},
      []
    )
  end

  test "a retained source cannot have its phase-in undone" do
    {state, ids} = game([land: "Forest", bear: "Hill Giant"], [])
    {before, _} = Preme.Phasing.phase_out(state, %Preme.Events.PhaseOut{object_id: ids.bear})
    {live, _} = Preme.Phasing.phase_in(before, %Preme.Events.PhaseIn{object_id: ids.bear})
    entries = [activation(live, live, ids.bear), activation(before, live, ids.land)]

    assert {:partial_rollback, restored, [], [_, _]} =
             Preme.Stack.ManaRollback.reverse(live, before, %{
               mana_abilities_activated: entries,
               keep_mana: [ids.bear]
             })

    assert ids.bear in restored.zones.battlefield
  end

  test "UndoDiff.transfer_field_changes rebases later retained field writes across partial rollback" do
    {s0, ids} = game([bear: "Hill Giant"], [])
    orig_ts = s0.objects[ids.bear].timestamp

    s1 =
      s0
      |> put_in([Access.key(:objects), ids.bear, Access.key(:choices)], %{color: :R})
      |> put_in([Access.key(:objects), ids.bear, Access.key(:timestamp)], orig_ts + 10)

    s2 =
      s1
      |> put_in([Access.key(:objects), ids.bear, Access.key(:choices)], %{color: :G})
      |> put_in([Access.key(:objects), ids.bear, Access.key(:timestamp)], orig_ts + 20)

    diff1 = UndoDiff.between(s0, s1)
    diff2 = UndoDiff.between(s1, s2)

    entries = [activation(s1, s2, 102), activation(s0, s1, 101)]

    assert {:partial_rollback, partial, [_], [kept]} =
             Preme.Stack.ManaRollback.reverse(s2, s0, %{
               mana_abilities_activated: entries,
               keep_mana: [102]
             })

    assert partial.objects[ids.bear].choices == %{color: :G}
    assert UndoDiff.restore(partial, kept.undo_diff).objects[ids.bear].choices == %{}

    # Undoing diff1 while keeping entry2 rebases entry2's original values to s0
    {rebased_diff1, [rebased_entry2]} =
      UndoDiff.transfer_field_changes(diff1, [%{undo_diff: diff2}])

    after_undo1 = UndoDiff.restore(s2, rebased_diff1)
    assert after_undo1.objects[ids.bear].choices == %{color: :G}
    assert after_undo1.objects[ids.bear].timestamp == orig_ts + 20

    # Subsequently undoing entry2 restores s0's original choices and timestamp cleanly
    after_undo2 = UndoDiff.restore(after_undo1, rebased_entry2.undo_diff)
    assert after_undo2.objects[ids.bear].choices == %{}
    assert after_undo2.objects[ids.bear].timestamp == orig_ts
  end

  test "UndoDiff handles phased-in plus zone-moved object and does not duplicate exiled phased-in object" do
    {state, ids} = game([bear: "Hill Giant"], [])
    {phased_s, _} = Preme.Phasing.phase_out(state, %Preme.Events.PhaseOut{object_id: ids.bear})

    {phased_in_s, _} =
      Preme.Phasing.phase_in(phased_s, %Preme.Events.PhaseIn{object_id: ids.bear})

    {moved_s, [move_ev | _]} =
      Preme.EventPipeline.apply_event(phased_in_s, %Preme.Events.MoveZone{
        object_id: ids.bear,
        to: {:graveyard, :alice},
        controller_id: :alice,
        reason: :effect,
        position: :top
      })

    new_oid = move_ev.new_object_id

    # Case 1: Phase-in + zone move in one activation restores back to phased_out and removes new_oid
    diff_move = UndoDiff.between(phased_s, moved_s)
    restored_move = UndoDiff.restore(moved_s, diff_move)
    refute Map.has_key?(restored_move.objects, new_oid)
    refute new_oid in restored_move.zones[{:graveyard, :alice}]
    assert {:alice, _} = restored_move.phased_out[ids.bear]

    # Case 2: Phased-in object already absent from live objects (e.g., exiled by controller departure)
    # must NOT be duplicated back into phased_out!
    diff_in = UndoDiff.between(phased_s, phased_in_s)

    exiled_out = %{
      phased_in_s
      | objects: Map.delete(phased_in_s.objects, ids.bear),
        zones: Map.update!(phased_in_s.zones, :battlefield, &List.delete(&1, ids.bear))
    }

    restored_absent = UndoDiff.restore(exiled_out, diff_in)
    refute Map.has_key?(restored_absent.phased_out, ids.bear)
    refute Map.has_key?(restored_absent.objects, ids.bear)
  end
end
