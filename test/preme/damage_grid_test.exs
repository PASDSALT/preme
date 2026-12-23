defmodule Preme.DamageGridTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, Events, Characteristics, Projection}

  defp simultaneous(shields, extra, second) do
    {s, ids} =
      game(%{alice: %{battlefield: [a1: "Hill Giant", a2: "Hill Giant"] ++ extra}}, [:alice, :bob])

    effects =
      for {id, n} <- shields do
        %Preme.ReplacementEffect{
          id: id,
          timestamp: id,
          controller_id: :bob,
          source_name: "shield",
          kind: :prevention,
          duration: :until_end_of_turn,
          pattern: {:damage, %{combat: :any, recipient: {:player, :bob}}},
          modification: {:prevent_up_to, n},
          remaining: n
        }
      end

    hits =
      for {source, n} <- [{ids.a1, 3}, {ids.a2, second}] do
        %Events.DealDamage{source_id: source, target: {:player, :bob}, amount: n, combat?: true}
      end

    {%{s | replacement_effects: effects}, ids, hits}
  end

  test "a face-down blocker exposes only its public id to the attacker" do
    {s, ids} =
      game(
        %{
          alice: %{battlefield: [a: "Hill Giant"]},
          bob: %{battlefield: [b: "Bear Cub"]}
        },
        [:alice, :bob]
      )

    s = put_in(s.objects[ids.b].face_down?, true)
    event = %Events.DeclareBlockers{player_id: :bob, blockers: %{ids.b => [ids.a]}}
    assert [%{blockers: [pair]}] = Projection.filter_events([event], s, s, :alice)
    assert pair.blocker == %{object_id: ids.b, name: nil}
    assert pair.attacker == %{object_id: ids.a, name: "Hill Giant"}
  end

  test "a face-down attacker exposes only its public id in both declarations" do
    {s, ids} =
      game(%{alice: %{battlefield: [a: "Hill Giant"]}, bob: %{battlefield: [b: "Bear Cub"]}}, [
        :alice,
        :bob
      ])

    s = put_in(s.objects[ids.a].face_down?, true)
    attack = %Events.DeclareAttackers{player_id: :alice, attackers: %{ids.a => {:player, :bob}}}
    block = %Events.DeclareBlockers{player_id: :bob, blockers: %{ids.b => [ids.a]}}

    assert [%{attackers: [entry]}, %{blockers: [pair]}] =
             Projection.filter_events([attack, block], s, s, :bob)

    assert entry.attacker == %{object_id: ids.a, name: nil}
    assert pair.attacker == entry.attacker
    assert pair.blocker == %{object_id: ids.b, name: "Bear Cub"}
  end

  test "excess prevention leaves a choice of shield" do
    {s, _, hits} = simultaneous([{9001, 3}, {9002, 3}], [], 2)
    assert {:choose, :bob, :choose_replacement, _, _} = Preme.Replacements.plan_batch(s, hits)
  end

  test "damage options redact a hidden source from the hit" do
    {s, ids, hits} = simultaneous([{9001, 3}], [f: "Furnace of Rath"], 3)

    {:awaiting_input, :bob, _, first, _} =
      Preme.EventPipeline.apply_all_and_continue(s, hits, {__MODULE__, :done, %{}}, [])

    hidden =
      first
      |> put_in([Access.key(:objects), ids.a1, Access.key(:zone)], {:hand, :alice})
      |> update_in([Access.key(:zones), :battlefield], &List.delete(&1, ids.a1))
      |> put_in([Access.key(:zones), {:hand, :alice}], [ids.a1])

    options = Projection.describe_prompt(hidden, :bob).options
    assert [x, y] = Enum.filter(options.candidates, &(&1.source_object_id == ids.f))
    assert x.hit.source_id == nil
    assert y.hit.source_id == ids.a2
  end

  test "E23 both shields must be spent whichever source deals the last point" do
    {s, ids, hits} = simultaneous([{9001, 3}, {9002, 1}], [], 2)
    results = shield_results(s, Preme.Replacements.plan_batch(s, hits))

    assert MapSet.new(results) ==
             MapSet.new(for id <- [ids.a1, ids.a2], do: {[{id, 1}], %{9001 => 0, 9002 => 0}})
  end

  defp shield_results(s, {:done, events}) do
    damage = for %Events.DealDamage{source_id: id, amount: n} <- events, n > 0, do: {id, n}
    initial = Map.new(s.replacement_effects, &{&1.id, &1.remaining})

    left =
      for %Events.UpdatePreventionShield{effect_id: id, remaining: n} <- events,
          into: initial,
          do: {id, n}

    [{damage, left}]
  end

  defp shield_results(s, {:choose, :bob, kind, opts, plan}) do
    for answer <- answers(s, %{kind: kind, options: opts}, %{cell: %{}}),
        result <- shield_results(s, Preme.Replacements.resume(s, plan, answer)),
        do: result
  end

  test "Furnace options identify their live hits in both described rounds" do
    {s, ids, hits} = simultaneous([{9001, 3}], [f: "Furnace of Rath"], 3)

    {:awaiting_input, :bob, _, first, _} =
      Preme.EventPipeline.apply_all_and_continue(s, hits, {__MODULE__, :done, %{}}, [])

    one = Projection.describe_prompt(first, :bob).options
    a = %{kind: :damage, source_id: ids.a1, target: {:player, :bob}, amount: 3, combat?: true}
    b = %{a | source_id: ids.a2}
    assert one.event == %{kind: :damage, hits: [a, b]}
    assert [x, y] = Enum.filter(one.candidates, &(&1.source_object_id == ids.f))
    assert [x.hit, y.hit] == [a, b]
    second = r(first, x.id, :bob)
    two = Projection.describe_prompt(second, :bob).options
    assert two.event == %{kind: :damage, hits: [%{a | amount: 6}, b]}
    assert [z] = Enum.filter(two.candidates, &(&1.source_object_id == ids.f))
    assert z.hit == b
  end

  def done(s, _, events), do: {:ok, s, events}

  test "protection removes one source before the recipient total is recorded" do
    target =
      body(
        %{"name" => "x", "kw" => [], "toxic" => 0, "p" => 1, "t" => 8, "pro" => "red"},
        [],
        nil
      )

    {s, l} =
      game(
        %{
          alice: %{battlefield: [x: target]},
          bob: %{battlefield: [red: "Hill Giant", green: "Bear Cub"]}
        },
        [:alice, :bob]
      )

    hits =
      for {src, n} <- [{l.red, 4}, {l.green, 2}],
          do: %Events.DealDamage{source_id: src, target: {:object, l.x}, amount: n}

    {u, _} = Preme.EventPipeline.apply_all(s, hits)
    assert u.objects[l.x].damage_marked == 2
    assert [%{text: "is dealt", triggering_event: %{amount: 2}}] = u.pending_triggers
  end

  test "dealing and receiving in one batch queue independent totals in order" do
    watcher = %{card("Hill Giant") | abilities: [watch("deals", 1), watch("is dealt", 2)]}

    {s, l} =
      game(%{alice: %{battlefield: [x: watcher]}, bob: %{battlefield: [y: "Bear Cub"]}}, [
        :alice,
        :bob
      ])

    hits =
      for {src, to, n} <- [{l.x, l.y, 3}, {l.y, l.x, 2}],
          do: %Events.DealDamage{source_id: src, target: {:object, to}, amount: n}

    {u, _} = Preme.EventPipeline.apply_all(s, hits)

    assert Enum.map(u.pending_triggers, &{&1.text, &1.triggering_event.amount}) == [
             {"is dealt", 2},
             {"deals", 3}
           ]
  end

  defp unblocked(keywords, changes) do
    attacker = %{"name" => "a1", "p" => 2, "t" => 4, "kw" => keywords, "toxic" => 0}

    [result] =
      run(%{"a" => [attacker], "b" => [], "attacks" => [["a1", "B", []]], "changes" => changes})

    result
  end

  test "a creature you control triggers once in each double strike damage step" do
    assert %{steps: [first, second]} = unblocked(["double strike"], [])

    for step <- [first, second] do
      assert Enum.filter(step.triggers, &(hd(&1) == "side")) ==
               [["side", "yours combat", 2], ["side", "yours to player", 2]]
    end
  end

  test "Furnace doubles infect damage before poison and damage triggers" do
    result = unblocked(["infect"], [["furnace"]])
    assert result.poison == %{"B" => 4}
    assert result.life["B"] == 60
    assert [step] = result.steps
    assert ["a1", "deals", 4] in step.triggers
  end

  # Generated with scripts/damage_fixture.py from an independent model.
  test "all and only the predicted damage outcomes are reachable" do
    for line <- File.stream!(Path.expand("../fixtures/damage.jsonl", __DIR__)) do
      [cell, expected] = JSON.decode!(line)
      actual = run(cell) |> JSON.encode!() |> JSON.decode!()
      assert MapSet.new(actual) == MapSet.new(expected), cell["id"]
    end
  end

  defp store, do: Preme.TestCardStore.default!()
  defp card(n) when is_binary(n), do: Map.fetch!(store().by_name, n)
  defp card(c), do: c

  defp entries(list),
    do:
      Enum.map(list, fn {l, c} ->
        {c, x} = if is_tuple(c), do: c, else: {c, %{}}
        Map.merge(%{label: Atom.to_string(l), card_def: card(c)}, x)
      end)

  defp game(players, order, opts \\ %{}) do
    ps =
      Map.new(order, fn p ->
        {p,
         Map.new(players[p] || %{}, fn
           {z, v} when is_list(v) -> {z, entries(v)}
           kv -> kv
         end)}
      end)

    {:ok, s, labels} =
      Engine.from_setup(
        Map.merge(
          %{
            turn_order: order,
            active_player_id: hd(order),
            step: :precombat_main,
            players: ps,
            predefined_tokens: Preme.CardStore.predefined_tokens(store())
          },
          opts
        )
      )

    o = Projection.omniscient(s).entity_to_object
    {s, Map.new(labels, fn {n, eid} -> {String.to_atom(n), Map.fetch!(o, eid)} end)}
  end

  defp act(s, a, p \\ :alice) do
    case Engine.handle_action(s, p, a, card_store: store()) do
      {:ok, n, _} ->
        n

      {:awaiting_input, _, _, n, _} ->
        n

      {:error, r} ->
        raise "#{inspect(a)} -> #{inspect(r, limit: 20)} at #{inspect(s.pending_prompt && {s.pending_prompt.kind, Map.delete(s.pending_prompt.options, :spec)}, limit: 30)}"
    end
  end

  defp r(s, a, p \\ :alice), do: act(s, {:respond, a}, p)
  @limit 3000

  # Real trigger conditions, taken from compiled cards, with an effect that changes nothing.
  @watch %{
    "deals" => "Exalted Angel",
    "combat" => "Leyline Phantom",
    "combat to player" => "Slith Ascendant",
    "combat to creature" => "Dripping Dead",
    "is dealt" => "Ripjaw Raptor",
    "yours to player" => "Larceny",
    "yours combat" => "Quilled Greatwurm",
    "noncombat to opponent" => "Chandra's Pyreling"
  }
  @body ["deals", "combat", "combat to player", "combat to creature", "is dealt"]
  @side ["yours to player", "yours combat", "noncombat to opponent"]
  @perm %{
    "furnace" => {:alice, "Furnace of Rath"},
    "dictate" => {:alice, "Dictate of the Twin Gods"},
    "violence" => {:alice, "Gratuitous Violence"},
    "tyrant" => {:alice, "Twinflame Tyrant"},
    "armor" => {:bob, "Urza's Armor"},
    "hekma" => {:bob, "Protection of the Hekma"},
    "sphere" => {:bob, "Sphere of Law"},
    "defender" => {:bob, "Daunting Defender"}
  }
  @carry %{
    "chomanno" => {"Cho-Manno, Revolutionary", 1},
    "everdawn" => {"Everdawn Champion", 1},
    "fogbank" => {"Fog Bank", 3}
  }
  @spell %{
    "fog" => {"Holy Day", nil},
    "next1" => {"Bandage", 1},
    "next3" => {"Shieldmate's Blessing", 3},
    "next4" => {"Mending Hands", 4},
    "split" => {"Embolden", 4},
    "aura" => {"Indestructible Aura", nil}
  }

  defp watch(name, line) do
    ab = Enum.find(card(@watch[name]).abilities, &match?({:damage, _}, &1[:event]))

    %{
      ab
      | id: {:line, line},
        line: line,
        effect: {:change_life, :gain, :controller, 0},
        targets: []
    }
    |> Map.put(:text, name)
  end

  defp body(o, changes, shot) do
    kws = Enum.map(o["kw"], &(&1 |> String.replace(" ", "_") |> String.to_atom()))
    kws = if o["toxic"] > 0, do: [{:toxic, o["toxic"]} | kws], else: kws
    kws = if o["pro"], do: [{:protection, {:color, String.to_atom(o["pro"])}} | kws], else: kws
    kw = if kws == [], do: [], else: [%{id: {:line, 20}, line: 20, keywords: kws, kind: :keyword}]
    ws = @body |> Enum.with_index(1) |> Enum.map(fn {n, i} -> watch(n, i) end)

    carried =
      if o["name"] == "b1",
        do:
          for(
            c <- changes,
            {n, l} <- [@carry[c]],
            a <- card(n).abilities,
            a.line == l,
            do: %{a | id: {:line, 21}, line: 21}
          ),
        else: []

    shoot =
      if o["name"] == "a1" and shot,
        do: [
          %{
            id: {:line, 22},
            line: 22,
            text: "shot",
            kind: :activated,
            cost: [],
            source_zones: [:battlefield],
            effect:
              {:deal_damage_batch,
               for({[_, n], i} <- Enum.with_index(shot), do: {{:slot, :"t#{i}"}, n})},
            targets:
              for(
                {_, i} <- Enum.with_index(shot),
                do: %Preme.TargetSpec{id: :"t#{i}", filter: :any_target, count: 1}
              )
          }
        ],
        else: []

    %{
      card("Grizzly Bears")
      | name: o["name"],
        oracle_id: "probe-" <> o["name"],
        power: o["p"],
        toughness: o["t"],
        subtypes: ["Cleric"],
        colors: if(o["color"], do: [String.to_atom(o["color"])], else: []),
        abilities: kw ++ ws ++ carried ++ shoot
    }
  end

  defp target_ref("A", _), do: {:player, :alice}
  defp target_ref("B", _), do: {:player, :bob}
  defp target_ref(n, ids), do: {:object, ids[String.to_atom(n)]}
  defp name({:player, :alice}, _), do: "A"
  defp name({:player, :bob}, _), do: "B"
  defp name({:object, id}, rev), do: Map.get(rev, id, "?#{id}")

  defp run(cell) do
    ch = cell["changes"]
    kinds = Enum.map(ch, &hd/1)

    perm = fn who ->
      for {k, i} <- Enum.with_index(kinds), {^who, n} <- [@perm[k]], do: {:"c#{i}", n}
    end

    side =
      card("Grizzly Bears")
      |> Map.merge(%{
        name: "side",
        oracle_id: "probe-side",
        types: [:enchantment],
        subtypes: [],
        power: nil,
        toughness: nil,
        colors: [],
        abilities: @side |> Enum.with_index(1) |> Enum.map(fn {n, i} -> watch(n, i) end)
      })

    land = card("Island")
    lib = for i <- 1..8, do: {:"l#{i}", land}

    pw =
      if cell["loyalty"],
        do: [w: {card("Jace Beleren"), %{counters: %{"loyalty" => cell["loyalty"]}}}],
        else: []

    spells =
      for {[k | to], i} <- Enum.with_index(ch), {n, _} <- [@spell[k]], do: {:"s#{i}", n, k, to}

    hand =
      for({l, n, _, _} <- spells, do: {l, n}) ++
        if(cell["fight"], do: [fight: "Prey Upon"], else: [])

    {s, ids} =
      game(
        %{
          alice: %{
            life: 60,
            battlefield:
              for(o <- cell["a"], do: {String.to_atom(o["name"]), body(o, kinds, cell["shot"])}) ++
                [side: side] ++ perm.(:alice),
            hand: hand,
            library: lib
          },
          bob: %{
            life: 60,
            battlefield:
              for(o <- cell["b"], do: {String.to_atom(o["name"]), body(o, kinds, nil)}) ++
                pw ++ perm.(:bob),
            library: lib
          }
        },
        [:alice, :bob]
      )

    pool = Enum.reduce([:W, :U, :B, :R, :G], Preme.ManaPool.new(), &Preme.ManaPool.add(&2, &1, 9))
    s = put_in(s.players.alice.mana_pool, pool)
    rev = Map.new(ids, fn {k, v} -> {v, Atom.to_string(k)} end)

    s =
      Enum.reduce(spells, s, fn {l, _, k, to}, s ->
        s = act(s, {:cast_spell, ids[l]})

        s =
          settle(s, fn
            %{kind: :pay_mana} -> :auto_pay
            %{kind: :divide_among_targets} -> Map.new(to, &{target_ref(&1, ids), 2})
            _ when to != [] -> Enum.map(to, &target_ref(&1, ids))
          end)

        if s.pending_prompt, do: raise("#{k}: #{inspect(s.pending_prompt, limit: 30)}")
        pass_out(s)
      end)

    ctx = %{
      ids: ids,
      rev: rev,
      cell: cell,
      ents:
        Map.new(ids, fn {k, id} ->
          {Atom.to_string(k), s.objects[id] && s.objects[id].entity_id}
        end),
      count: :counters.new(1, [])
    }

    acc = []

    outs =
      cond do
        cell["shot"] ->
          s =
            act(s, {:activate_ability, ids.a1, {:line, 22}})
            |> targets(Enum.map(cell["shot"], &target_ref(hd(&1), ids)))

          walk(s, acc, ctx)

        cell["fight"] ->
          s =
            act(s, {:cast_spell, ids.fight})
            |> targets([target_ref("a1", ids), target_ref("b1", ids)])
            |> r(:auto_pay)

          walk(s, acc, ctx)

        true ->
          walk(s, acc, ctx)
      end

    Enum.uniq(outs)
  end

  defp targets(s, refs), do: Enum.reduce(refs, s, &r(&2, [&1]))
  defp settle(%{pending_prompt: nil} = s, _), do: s
  defp settle(%{pending_prompt: p} = s, f), do: settle(r(s, f.(p), p.player_id), f)

  defp pass_out(s),
    do:
      if(s.zones.stack == [], do: s, else: pass_out(act(s, :pass_priority, s.priority_player_id)))

  defp done?(s, %{cell: c}),
    do:
      s.pending_prompt == nil and s.zones.stack == [] and
        if(c["attacks"], do: s.step in [:end_of_combat, :postcombat_main], else: true)

  # Depth-first over every replacement choice.
  defp walk(s, acc, ctx) do
    cond do
      :counters.get(ctx.count, 1) > @limit ->
        raise "too many branches"

      done?(s, ctx) and (ctx.cell["attacks"] || acc != :start) ->
        :counters.add(ctx.count, 1, 1)
        [final(s, acc, ctx)]

      s.pending_prompt ->
        for a <- answers(s, s.pending_prompt, ctx),
            o <- step(s, s.pending_prompt.player_id, {:respond, a}, acc, ctx),
            do: o

      true ->
        step(s, s.priority_player_id, :pass_priority, acc, ctx)
    end
  end

  defp step(s, pid, action, acc, ctx) do
    case Engine.handle_action(s, pid, action, card_store: store()) do
      {:ok, n, ev} ->
        walk(n, record(ev, acc, ctx), ctx)

      {:awaiting_input, _, _, n, ev} ->
        walk(n, record(ev, acc, ctx), ctx)

      {:error, r} ->
        raise "#{inspect(action)} -> #{inspect(r, limit: 20)} at #{inspect(s.pending_prompt && {s.pending_prompt.kind, s.pending_prompt.options}, limit: 40)}"
    end
  end

  defp record(ev, acc, ctx) do
    hits =
      for %Events.DealDamage{amount: n} = h when n > 0 <- ev,
          do: [name({:object, h.source_id}, ctx.rev), name(h.target, ctx.rev), n]

    acc =
      if hits == [],
        do: acc,
        else: [
          %{
            dealt: Enum.sort(hits),
            triggers: [],
            gains:
              for(
                %Events.LifeChange{reason: :lifelink} = l <- ev,
                do: [name({:player, l.player_id}, %{}), l.delta]
              )
              |> Enum.sort(),
            excess:
              Enum.reduce(
                for(
                  %Events.DealDamage{excess: x} = h when x > 0 <- ev,
                  do: {name(h.target, ctx.rev), x}
                ),
                %{},
                fn {k, x}, m -> Map.update(m, k, x, &(&1 + x)) end
              )
          }
          | acc
        ]

    trig =
      for %Events.TriggerStacked{} = t <- ev,
          w = t.stack_data.text,
          do: [ctx.rev[t.source_object_id] || "?", w, t.stack_data.triggering_event.amount]

    case {trig, acc} do
      {[], _} -> acc
      {_, [h | r]} -> [%{h | triggers: Enum.sort(trig ++ h.triggers)} | r]
      {_, []} -> raise "trigger without damage #{inspect(trig)}"
    end
  end

  defp final(s, acc, ctx) do
    live =
      for {n, e} <- ctx.ents,
          String.first(n) in ["a", "b", "w"],
          id = Enum.find(s.zones.battlefield, &(s.objects[&1].entity_id == e)),
          into: %{},
          do: {n, s.objects[id]}

    want =
      Enum.map(ctx.cell["a"] ++ ctx.cell["b"], & &1["name"]) ++
        if(ctx.cell["loyalty"], do: ["w"], else: [])

    pos = fn m -> for {k, v} <- m, v != 0, into: %{}, do: {k, v} end

    %{
      steps: Enum.reverse(acc),
      life: %{"A" => s.players.alice.life, "B" => s.players.bob.life},
      poison: pos.(%{"A" => poison(s, :alice), "B" => poison(s, :bob)}),
      dead: Enum.sort(want -- Map.keys(live)),
      marked: pos.(Map.new(live, fn {n, o} -> {n, o.damage_marked} end)),
      minus: pos.(Map.new(live, fn {n, o} -> {n, Map.get(o.counters, "-1/-1", 0)} end)),
      loyalty: pos.(Map.new(live, fn {n, o} -> {n, Map.get(o.counters, "loyalty", 0)} end))
    }
  end

  defp poison(s, p), do: Map.get(s.players[p].counters, "poison", 0)

  defp answers(s, %{kind: kind, options: o} = p, ctx) do
    at = ctx.cell["attacks"]
    id = &ctx.ids[String.to_atom(&1)]
    live = fn n -> id.(n) in s.zones.battlefield end

    case kind do
      :choose_replacement ->
        Enum.map(o.candidates, & &1.id)

      :choose_prevention_split ->
        splits(Enum.map(o.entries, &{&1.index, &1.amount}), o.total_to_prevent)

      :order_graveyard_cards ->
        [o.cards]

      :order_triggers ->
        [o.trigger_ids]

      :declare_attackers ->
        [for([a, d, _] <- at, into: %{}, do: {id.(a), target_ref(d, ctx.ids)})]

      :declare_blockers ->
        [for([a, _, bs] <- at, b <- bs, into: %{}, do: {id.(b), id.(a)})]

      :assign_combat_damage ->
        [
          Map.new(o.attackers, fn {aid, _} ->
            [_, d, bs] = Enum.find(at, &(id.(hd(&1)) == aid))
            c = Characteristics.get!(s, aid)
            bs = Enum.filter(bs, live)
            tr = :trample in c.keywords

            {m, left, _} =
              Enum.reduce(bs, {%{}, c.power, length(bs)}, fn b, {m, left, n} ->
                bc = Characteristics.get!(s, id.(b))
                need = max(0, bc.toughness - s.objects[id.(b)].damage_marked)
                need = if :deathtouch in c.keywords, do: min(1, need), else: need
                k = if n == 1 and not tr, do: left, else: min(left, need)
                {Map.put(m, id.(b), k), left - k, n - 1}
              end)

            {aid, if(tr and left > 0, do: Map.put(m, target_ref(d, ctx.ids), left), else: m)}
          end)
        ]

      _ ->
        raise "prompt #{kind} for #{inspect(p.player_id)} #{inspect(o, limit: 20)}"
    end
  end

  defp splits([], 0), do: [%{}]
  defp splits([], _), do: []

  defp splits([{i, n} | r], t),
    do: for(k <- 0..min(n, t), m <- splits(r, t - k), do: Map.put(m, i, k))
end
