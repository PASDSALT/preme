defmodule Preme.VintageJumpStartTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage

  alias Preme.{
    CardLoader,
    Characteristics,
    Engine,
    Events,
    ManaPool,
    PaymentPlanner,
    Projection,
    Templates
  }

  alias Preme.Oracle.PlainDataCheck

  for {name, mana, target, effect} <- [
        {"Beacon Bolt", 3, :theirs, :count},
        {"Chemister's Insight", 4, nil, {:draw, 2}},
        {"Direct Current", 3, :player, :damage},
        {"Gravitic Punch", 4, :both, :damage},
        {"Maximize Altitude", 1, :ours, :flying},
        {"Maximize Velocity", 1, :ours, :haste},
        {"Quasiduplicate", 3, :ours, :copy},
        {"Radical Idea", 2, nil, {:draw, 1}},
        {"Sonic Assault", 3, :theirs, :tap}
      ] do
    test "#{name} costs #{mana} mana plus a card only when cast via Jump-start" do
      name = unquote(name)

      for route <- [:normal, :jump_start] do
        jump? = route == :jump_start
        s = game(name, jump?)
        [ours, theirs] = s.zones.battlefield
        [spell | _] = if jump?, do: s.zones[{:graveyard, :a}], else: s.zones[{:hand, :a}]
        [land, other] = s.zones[{:hand, :a}] -- [spell]
        other_route = if jump?, do: :normal, else: :jump_start
        assert {:error, _} = checked_action(s, :a, {:cast_spell, spell, %{using: other_route}})
        action = {:cast_spell, spell, %{using: route}}
        assert action in Engine.legal_actions(s, :a)
        pay = s |> act(action) |> target(unquote(target), ours, theirs)
        assert %{kind: :pay_mana} = pay.pending_prompt
        assert act(pay, {:respond, :cancel}) == s
        {stack, events} = commit(s, pay, jump?, land, other)
        assert [id] = stack.zones.stack
        assert %{object_id: ^id, entity_id: eid} = single_event!(events, Events.CastSpell)
        assert eid == s.objects[spell].entity_id

        assert ManaPool.total(s.players.a.mana_pool) - ManaPool.total(stack.players.a.mana_pool) ==
                 unquote(mana)

        assert stack.objects[id].stack_data.cast_method == route
        view = Projection.for_player(stack, :b)
        assert :ok == PlainDataCheck.check_projection(view, :b)
        assert [%{stack_info: %{cast_method: ^route}, keywords: kws, abilities: abs}] = view.stack
        assert :jump_start in kws
        assert Enum.any?(abs, &(&1.text == "Jump-start"))
        out = resolve(stack)
        assert is_nil(out.pending_prompt)
        assert out.zones.stack == []
        destination = if jump?, do: :exile, else: {:graveyard, :a}
        assert [moved] = Enum.filter(out.zones[destination], &(out.objects[&1].entity_id == eid))
        assert moved not in [spell, id]

        assert {:cast_spell, moved, %{using: :jump_start}} in Engine.legal_actions(out, :a) ==
                 not jump?

        check_effect(unquote(Macro.escape(effect)), out, ours, theirs, jump?)
      end
    end
  end

  test "Storm copies the Jump-start spell without another payment or exile replacement" do
    spell =
      CardLoader.parse_card(
        %{
          "oracle_id" => "test-jump-start-copy",
          "name" => "Echoing Insight",
          "layout" => "normal",
          "type_line" => "Instant",
          "mana_cost" => "{U}",
          "oracle_text" => "Draw a card.\nJump-start\nStorm"
        },
        Templates.load!()
      )

    assert spell.supported?

    s =
      start(
        %{
          hand: [entry("Memnite"), entry("Forest")],
          graveyard: [%{card_def: spell}],
          library: [entry("Island"), entry("Island")]
        },
        %{}
      )

    [free, land] = s.zones[{:hand, :a}]
    [src] = s.zones[{:graveyard, :a}]

    pay =
      s |> act({:cast_spell, free}) |> resolve() |> act({:cast_spell, src, %{using: :jump_start}})

    assert {:awaiting_input, :a, %{kind: :pay_cost_objects}, choice, _} =
             PaymentPlanner.auto_pay(pay, :a, [])

    trigger = act(choice, {:respond, [land]})
    assert [_, original] = trigger.zones.stack
    copies = resolve(trigger)
    assert [copy, ^original] = copies.zones.stack
    assert %{kind: :copy, stack_data: %{leave_stack_replacement: nil}} = copies.objects[copy]
    interim = resolve(copies)
    assert interim.zones.stack == [original]
    assert interim.zones.exile == []
    assert [_] = interim.zones[{:hand, :a}]
    done = resolve(interim)
    assert [exiled] = done.zones.exile
    assert done.objects[exiled].entity_id == s.objects[src].entity_id
    assert [_, _] = done.zones[{:hand, :a}]
  end

  defp commit(_, pay, false, land, other) do
    assert {:ok, stack, events} = PaymentPlanner.auto_pay(pay, :a, [])
    assert stack.zones[{:hand, :a}] == [land, other]
    refute Enum.any?(events, &is_struct(&1, Events.DiscardCard))
    {stack, events}
  end

  defp commit(s, pay, true, land, other) do
    assert {:awaiting_input, :a,
            %{
              kind: :pay_cost_objects,
              id: prompt,
              options: %{cost_kind: :discard, count: 1, candidates: [^land, ^other]}
            }, choice, _} = PaymentPlanner.auto_pay(pay, :a, [])

    assert act(choice, {:respond, :cancel}) == s

    for bad <- [[], [land, other], [hd(s.zones[{:graveyard, :a}])], choice.zones.stack] do
      assert {:error, _} = checked_action(choice, :a, {:respond, prompt, bad})
    end

    assert {:error, _} = checked_action(choice, :b, {:respond, prompt, [other]})
    assert {:ok, stack, events} = checked_action(choice, :a, {:respond, prompt, [other]})

    assert %{reason: :cost, object_id: ^other, new_object_id: paid, filtered_cost?: false} =
             single_event!(events, Events.DiscardCard)

    assert stack.zones[{:hand, :a}] == [land]
    assert paid in stack.zones[{:graveyard, :a}]
    assert stack.objects[paid].entity_id == s.objects[other].entity_id
    {stack, events}
  end

  defp check_effect(:count, s, _, theirs, jump?) do
    # The original Bolt is still on the stack. The discarded instant counts.
    assert s.objects[theirs].damage_marked == if(jump?, do: 2, else: 1)
  end

  defp check_effect({:draw, n}, s, _, _, _) do
    assert length(s.zones[{:library, :a}]) == 2 - n
    assert Enum.count(s.zones[{:hand, :a}], &(s.objects[&1].base.name == "Island")) == n
  end

  defp check_effect(:damage, s, _, _, _), do: assert(s.players.b.life == 18)

  defp check_effect(:tap, s, _, theirs, _) do
    assert s.objects[theirs].tapped?
    assert s.players.b.life == 18
  end

  defp check_effect(:copy, s, ours, theirs, _) do
    assert [copy] = s.zones.battlefield -- [ours, theirs]
    assert s.objects[copy].kind == :token
    assert %{name: "Bear Cub", power: 2, toughness: 2} = Characteristics.get!(s, copy)
  end

  defp check_effect(keyword, s, ours, _, _) do
    assert %{power: 3, toughness: 3, keywords: kws} = Characteristics.get!(s, ours)
    assert keyword in kws
  end

  defp game(name, jump?) do
    {hand, grave} = if jump?, do: {[], [entry(name)]}, else: {[entry(name)], []}

    a = %{
      hand: hand ++ [entry("Forest"), entry("Shock")],
      graveyard: grave ++ [entry("Lightning Bolt")],
      battlefield: [entry("Bear Cub")],
      library: [entry("Island"), entry("Island")]
    }

    b = %{battlefield: [entry("Hill Giant")]}
    start(a, b)
  end

  defp start(a, b) do
    {:ok, s, _} =
      Engine.from_setup(%{step: :precombat_main, turn_order: [:a, :b], players: %{a: a, b: b}})

    pool = ManaPool.new() |> ManaPool.add(:R, 10) |> ManaPool.add(:U, 10)
    put_in(s.players.a.mana_pool, pool)
  end

  defp target(s, nil, _, _), do: s
  defp target(s, :theirs, _, id), do: act(s, {:respond, [{:object, id}]})
  defp target(s, :ours, id, _), do: act(s, {:respond, [{:object, id}]})
  defp target(s, :player, _, _), do: act(s, {:respond, [{:player, :b}]})

  defp target(s, :both, id, _),
    do: s |> act({:respond, [{:object, id}]}) |> act({:respond, [{:player, :b}]})

  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, a) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
      other -> flunk(inspect(other, limit: 12))
    end
  end
end
