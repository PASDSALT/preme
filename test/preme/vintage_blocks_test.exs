defmodule Preme.VintageBlocksTest do
  use ExUnit.Case, async: true

  alias Preme.{Characteristics, Engine, Events}
  import Preme.Test.Vintage

  @limits [
    {"Amrou Kithkin", 3},
    {"April O'Neil, Kunoichi Trainee", 3},
    {"Beloved Princess", 3},
    {"Duskmantle Operative", 4},
    {"Exit Specialist", 3},
    {"Fleet-Footed Monk", 2},
    {"Goldmeadow Dodger", 4},
    {"Hedgewitch's Mask", 4}
  ]

  @attacking [
    {"Chambered Nautilus", {:may, {:draw, 1}}},
    {"Deeproot Warrior", {:pt, 1, 1}},
    {"Deepwood Tantiv", {:life, 2}},
    {"Deepwood Wolverine", {:pt, 2, 0}},
    {"Drelnoch", {:may, {:draw, 2}}},
    {"Duskworker", :regenerate},
    {"Dwarven Berserker", {:keyword, 3, 0, :trample}},
    {"Goblin Swine-Rider", :sweep},
    {"Ichorclaw Myr", {:pt, 2, 2}},
    {"Karplusan Wolverine", {:may, :ping}},
    {"Norwood Warrior", {:pt, 1, 1}},
    {"Razorclaw Bear", {:pt, 2, 2}},
    {"Sacred Prey", {:life, 1}},
    {"Saprazzan Heir", {:may, {:draw, 3}}},
    {"Silkenfist Fighter", :untap},
    {"Silkenfist Order", :untap},
    {"Slashing Tiger", {:pt, 2, 2}},
    {"Slith Strider", {:draw, 1}},
    {"Snorting Gahr", {:pt, 2, 2}},
    {"Trained Cheetah", {:pt, 1, 1}}
  ]
  @defending [
    {"Elite Javelineer", :javelineer},
    {"Folk of An-Havva", {:pt, 2, 0}},
    {"Fortress Cyclops", {:pt, 0, 3}},
    {"Giant Badger", {:pt, 2, 2}},
    {"Goldenglow Moth", {:may, {:life, 4}}},
    {"Horde Ambusher", {:life, -1}},
    {"Jareth, Leonine Titan", {:pt, 7, 7}},
    {"Kangee, Sky Warden", {:pt, 0, 2}},
    {"Pride Guardian", {:life, 3}},
    {"Psychic Membrane", {:may, {:draw, 1}}},
    {"Root Spider", {:keyword, 1, 0, :first_strike}},
    {"Royal Trooper", {:pt, 2, 2}},
    {"Shield Sphere", {:counter, "-0/-1"}},
    {"Shielded Aether Thief", :energy},
    {"Shu Defender", {:pt, 0, 2}},
    {"Spincrusher", {:counter, "+1/+1"}},
    {"Sustainer of the Realm", {:pt, 0, 2}},
    {"Town Sentry", {:pt, 0, 2}},
    {"Zhao Zilong, Tiger General", {:pt, 1, 1}}
  ]

  for {name, limit} <- @limits do
    test "#{name} checks the blocker's power at declaration" do
      name = unquote(name)
      limit = unquote(limit)

      for power <- 0..5 do
        blocker = %{card("Hill Giant") | power: power}

        attackers =
          if name == "Hedgewitch's Mask" do
            [
              %{card_def: card("Bear Cub"), label: :wearer},
              %{card_def: card(name), attached_to_label: :wearer}
            ]
          else
            [entry(name)]
          end

        {s, [a | _], [b]} = combat(attackers, [%{card_def: blocker}])
        result = Engine.handle_action(s, :b, {:respond, %{b => a}})

        if power < limit do
          assert {:ok, out, _} = result
          assert MapSet.member?(out.combat.blocked_attackers, a)
        else
          assert {:error, {:cant_be_blocked_by, ^b, ^a}} = result
          assert {:ok, open, _} = Engine.handle_action(s, :b, {:respond, %{}})
          refute MapSet.member?(open.combat.blocked_attackers, a)
        end
      end
    end
  end

  for {side, cases} <- [a: @attacking, b: @defending], {name, expected} <- cases do
    test "#{name} resolves its own combat trigger exactly once" do
      check_trigger(unquote(name), unquote(side), unquote(Macro.escape(expected)))
    end
  end

  test "both sides trigger in active-player order and resolve in reverse order" do
    {s, [a], [b]} = combat([entry("Deeproot Warrior")], [entry("Giant Badger")])
    {:ok, stacked, events} = Engine.handle_action(s, :b, {:respond, %{b => a}})
    assert for(%Events.TriggerStacked{source_object_id: id} <- events, do: id) == [a, b]
    assert length(stacked.zones.stack) == 2
    assert Characteristics.get!(stacked, a).power == 2
    assert Characteristics.get!(stacked, b).power == 2
    {first, _} = pass_round(stacked)
    assert Characteristics.get!(first, b).power == 4
    assert Characteristics.get!(first, a).power == 2
    {second, _} = pass_round(first)
    assert Characteristics.get!(second, a).power == 3
    {damage, _} = pass_round(second)
    refute a in damage.zones.battlefield
    assert damage.objects[b].damage_marked == 3
  end

  test "one blocker assigned to two attackers gets its bonus once" do
    badger = card("Giant Badger")

    extra = %{
      id: {:line, 2},
      line: 2,
      kind: :static,
      filter: :self,
      modifications: [{:rule, {:block_additional, 1}}]
    }

    guard = %{card_def: %{badger | abilities: badger.abilities ++ [extra]}}
    {s, [a, c], [b]} = combat([entry("Bear Cub"), entry("Hill Giant")], [guard], 2)
    {out, events} = resolve_blocks(s, %{b => [a, c]}, true)
    single_event!(events, Events.TriggerQueued)
    assert Characteristics.get!(out, b).power == 4
  end

  test "a mixed declaration is rejected if one blocker crosses the threshold after counters" do
    large = Map.put(entry("Bear Cub"), :counters, %{"+1/+1" => 1})
    {s, [a], [b, c]} = combat([entry("Amrou Kithkin")], [entry("Bear Cub"), large])

    assert {:error, {:cant_be_blocked_by, ^c, ^a}} =
             Engine.handle_action(s, :b, {:respond, %{b => a, c => a}})

    assert {:ok, out, _} = Engine.handle_action(s, :b, {:respond, %{b => a}})
    assert MapSet.member?(out.combat.blocked_attackers, a)
  end

  test "a legal block persists when the blocking trigger raises power above the limit" do
    {s, [a], [b]} = combat([entry("Amrou Kithkin")], [entry("Giant Badger")])
    assert Characteristics.get!(s, b).power == 2
    {out, _} = resolve_blocks(s, %{b => a}, true)
    assert Characteristics.get!(out, b).power == 4
    assert out.combat.blockers[b] == [a]
    {damage, _} = pass_round(out)
    refute a in damage.zones.battlefield
    assert damage.objects[b].damage_marked == 1
    assert damage.players.b.life == 20
  end

  test "Swine-Rider hits the other combat pair and spares idle creatures" do
    attackers = [entry("Goblin Swine-Rider"), entry("Hill Giant"), entry("Hill Giant")]
    defenders = List.duplicate(entry("Hill Giant"), 3)
    {s, [rider, other, idle], [first, second, spare]} = combat(attackers, defenders, 2)
    {out, events} = resolve_blocks(s, %{first => rider, second => other}, true)

    hits =
      for %Events.DealDamage{source_id: ^rider, target: {:object, id}, amount: 2} <- events,
          do: id

    assert Enum.sort(hits) == Enum.sort([rider, other, first, second])
    assert out.objects[other].damage_marked == 2
    assert out.objects[second].damage_marked == 2
    assert out.objects[idle].damage_marked == 0
    assert out.objects[spare].damage_marked == 0
  end

  test "Duskworker consumes its shield on lethal combat damage" do
    {s, [a], [b]} = combat([entry("Duskworker")], [entry("Hill Giant")])
    {out, _} = resolve_blocks(s, %{b => a}, true)
    {damage, events} = pass_round(out)
    assert a in damage.zones.battlefield
    assert damage.objects[a].damage_marked == 0
    assert [_] = Enum.filter(events, &is_struct(&1, Events.RegeneratePermanent))
  end

  test "a returned attacker is no longer a legal target for Elite Javelineer" do
    {s, [a], [b]} =
      combat([entry("Hill Giant")], [entry("Elite Javelineer")], 1, [entry("Unsummon")])

    s = put_in(s.players.a.mana_pool, Preme.ManaPool.add(Preme.ManaPool.new(), :U, 1))
    [spell] = s.zones[{:hand, :a}]

    assert {:awaiting_input, :b, %{kind: :choose_targets}, targeting, _} =
             Engine.handle_action(s, :b, {:respond, %{b => a}})

    {:ok, stacked, _} = Engine.handle_action(targeting, :b, {:respond, [{:object, a}]})

    {:awaiting_input, :a, %{kind: :choose_targets}, cast, _} =
      Engine.handle_action(stacked, :a, {:cast_spell, spell})

    {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
      Engine.handle_action(cast, :a, {:respond, [{:object, a}]})

    {:ok, paid, _} = Preme.PaymentPlanner.auto_pay(pay, :a, [])
    {returned, _} = pass_round(paid)
    [new_id] = returned.zones[{:hand, :a}]
    assert returned.objects[new_id].entity_id == s.objects[a].entity_id
    assert new_id != a
    {out, events} = pass_round(returned)
    assert out.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.DealDamage))
    assert out.objects[new_id].damage_marked == 0
  end

  test "Kangee affects only flying creatures that actually block, through end of turn" do
    {s, [a], [k, flying, ground, idle]} =
      combat(
        [entry("Hill Giant")],
        Enum.map(["Kangee, Sky Warden", "Suntail Hawk", "Bear Cub", "Suntail Hawk"], &entry/1)
      )

    {out, _} = resolve_blocks(s, %{k => a, flying => a, ground => a}, true)

    {expired, _} =
      Preme.EventPipeline.apply_event(out, %Events.ExpireContinuousEffects{
        duration: :until_end_of_turn
      })

    for id <- [k, flying, ground, idle] do
      base = Characteristics.get!(s, id).toughness

      assert Characteristics.get!(out, id).toughness ==
               base + if(id in [k, flying], do: 2, else: 0)

      assert Characteristics.get!(expired, id).toughness == base
    end
  end

  test "the Mask only restricts blocks against its wearer" do
    attackers = [
      %{card_def: card("Bear Cub"), label: :wearer},
      entry("Bear Cub"),
      %{card_def: card("Hedgewitch's Mask"), attached_to_label: :wearer}
    ]

    {s, [wearer, other, _], [b]} = combat(attackers, [entry("Craw Wurm")], 2)

    assert {:error, {:cant_be_blocked_by, ^b, ^wearer}} =
             Engine.handle_action(s, :b, {:respond, %{b => wearer}})

    assert {:ok, out, _} = Engine.handle_action(s, :b, {:respond, %{b => other}})
    assert out.combat.blocked_attackers == MapSet.new([other])
  end

  defp pass_round(s) do
    {:ok, s, _} = Engine.handle_action(s, :a, :pass_priority)
    {:ok, out, events} = Engine.handle_action(s, :b, :pass_priority)
    {out, events}
  end

  defp check_trigger(name, side, expected) do
    {s, [a], bs} =
      case side do
        :a -> combat([entry(name)], [entry("Hill Giant"), entry("Bear Cub")])
        :b -> combat([entry("Hill Giant")], [entry(name)])
      end

    id = if side == :a, do: a, else: hd(bs)
    {:ok, unblocked, empty_events} = Engine.handle_action(s, :b, {:respond, %{}})
    assert unblocked.zones.stack == []
    refute Enum.any?(empty_events, &is_struct(&1, Events.TriggerQueued))
    blocks = Map.new(bs, &{&1, a})

    for accept <- choices(expected) do
      {out, events} = resolve_blocks(s, blocks, accept)

      assert [%Events.TriggerQueued{source_object_id: ^id, controller_id: ^side}] =
               Enum.filter(events, &is_struct(&1, Events.TriggerQueued))

      assert [_] = Enum.filter(events, &is_struct(&1, Events.TriggerStacked))

      effect =
        case expected do
          {:may, inner} when accept -> inner
          {:may, _} -> :declined
          other -> other
        end

      verify(effect, %{
        before: s,
        out: out,
        events: events,
        id: id,
        side: side,
        attacker: a,
        blockers: bs
      })
    end
  end

  defp choices({:may, _}), do: [false, true]
  defp choices(_), do: [true]

  defp verify({:pt, p, t}, c) do
    before = Characteristics.get!(c.before, c.id)
    after_c = Characteristics.get!(c.out, c.id)
    assert {after_c.power, after_c.toughness} == {before.power + p, before.toughness + t}
  end

  defp verify({:keyword, p, t, k}, c) do
    verify({:pt, p, t}, c)
    assert k in Characteristics.get!(c.out, c.id).keywords
  end

  defp verify({:draw, n}, c) do
    ids = Enum.take(c.before.zones[{:library, c.side}], n)
    assert for(%Events.DrawCard{object_id: id} <- c.events, do: id) == ids
    assert length(c.out.zones[{:hand, c.side}]) == n
  end

  defp verify({:life, n}, c) do
    assert c.out.players[c.side].life == 20 + n

    assert for(%Events.LifeChange{player_id: pid, delta: d} <- c.events, do: {pid, d}) == [
             {c.side, n}
           ]
  end

  defp verify({:counter, k}, c), do: assert(c.out.objects[c.id].counters[k] == 1)
  defp verify(:energy, c), do: assert(c.out.players.b.counters["energy"] == 1)

  defp verify(:untap, c) do
    assert c.before.objects[c.id].tapped?
    refute c.out.objects[c.id].tapped?
    assert Map.has_key?(c.out.combat.attackers, c.id)
  end

  defp verify(:regenerate, c) do
    assert [%{modification: :regenerate, one_shot?: true, affected_object_ids: ids}] =
             for(%Events.RegisterReplacementEffect{effect: eff} <- c.events, do: eff)

    assert ids == MapSet.new([c.id])
  end

  defp verify(:ping, c) do
    assert c.out.players.b.life == 19
    assert [%Events.DealDamage{target: {:player, :b}, amount: 1}] = damage(c)
  end

  defp verify(:javelineer, c) do
    assert c.out.objects[c.attacker].damage_marked == 1
    assert [%Events.DealDamage{amount: 1}] = damage(c)
  end

  defp verify(:sweep, c) do
    hits = for %Events.DealDamage{target: {:object, id}, amount: n} <- damage(c), do: {id, n}
    assert Enum.sort(hits) == Enum.sort(for id <- [c.id | c.blockers], do: {id, 2})
  end

  defp verify(:declined, c) do
    refute Enum.any?(
             c.events,
             &(&1.__struct__ in [Events.DrawCard, Events.LifeChange, Events.DealDamage])
           )
  end

  defp damage(c), do: for(%Events.DealDamage{source_id: id} = e <- c.events, id == c.id, do: e)

  defp resolve_blocks(s, blocks, accept), do: step(s, :b, {:respond, blocks}, accept, [], 0)

  defp step(s, pid, action, accept, history, i) do
    assert i < 15

    {next, events} =
      case checked_action(s, pid, action, i) do
        {:ok, ns, evs} -> {ns, evs}
        {:awaiting_input, _, _, ns, evs} -> {ns, evs}
        err -> flunk(inspect({action, err}, limit: 6))
      end

    # These single-source fixtures must queue one trigger at declaration,
    # before any target or optional effect prompt is answered.
    if i == 0 do
      single_event!(events, Events.TriggerQueued)
    end

    continue(next, next.pending_prompt, accept, history ++ events, i + 1)
  end

  defp continue(%{zones: %{stack: []}} = s, nil, _, events, _), do: {s, events}

  defp continue(s, nil, accept, events, i),
    do: step(s, s.priority_player_id, :pass_priority, accept, events, i)

  defp continue(s, p, accept, events, i) do
    answer =
      case p.kind do
        :confirm_may ->
          accept

        :choose_targets ->
          if p.player_id == :a, do: [{:player, :b}], else: [hd(p.options.legal_targets)]
      end

    step(s, p.player_id, {:respond, answer}, accept, events, i)
  end
end
