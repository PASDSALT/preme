defmodule Preme.VintageAftermathPermissionTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner}

  test "a free cast offers a split card only if an allowed half fits the mana value limit" do
    # Kari Zev's Expertise allows MV <= 2. Only Survive fits the limit,
    # but it is restricted to graveyards. Claim is a legal neighbor.
    hand = Enum.map(["Kari Zev's Expertise", "Struggle // Survive", "Claim // Fame"], &entry/1)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{
                   hand: hand,
                   battlefield: [entry("Hill Giant")],
                   graveyard: [entry("Bear Cub")]
                 },
                 b: %{}
               }
             })

    [expertise, survive, claim] = s.zones[{:hand, :a}]
    [giant] = s.zones.battlefield
    [cub] = s.zones[{:graveyard, :a}]
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :R, 3))
    assert {:awaiting_input, :a, _, s, _} = checked_action(s, :a, {:cast_spell, expertise})
    assert {:awaiting_input, :a, _, s, _} = checked_action(s, :a, {:respond, [{:object, giant}]})
    assert {:ok, s, _} = PaymentPlanner.auto_pay(s, :a, [])
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)

    assert {:awaiting_input, :a, %{kind: :choose_cast_from_exile, options: opts}, s, _} =
             checked_action(s, :b, :pass_priority)

    assert {:error, _} = checked_action(s, :a, {:respond, {:cast, survive, %{face: 2}}})
    assert {:error, _} = checked_action(s, :a, {:respond, {:cast, claim, %{face: 2}}})
    assert opts.cards == [claim]

    assert {:awaiting_input, :a, %{kind: :choose_targets}, s, _} =
             checked_action(s, :a, {:respond, {:cast, claim, %{face: 1}}})

    assert {:ok, s, _} = checked_action(s, :a, {:respond, [{:object, cub}]})
    assert [spell] = s.zones.stack
    assert s.objects[spell].active_face == 1
    assert [survive] == s.zones[{:hand, :a}]
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
    assert {:ok, out, _} = checked_action(s, :b, :pass_priority)
    assert out.zones.exile == []
    assert Enum.any?(out.zones.battlefield, &(out.objects[&1].base.name == "Bear Cub"))
    assert Enum.any?(out.zones[{:graveyard, :a}], &(out.objects[&1].base.name == "Claim // Fame"))
  end

  # CR 601.3e, 608.2g, 702.127a and 709.3a. At X=2 the only half
  # within budget is forbidden. At X=3 Struggle is legal from hand.
  for x <- [2, 3] do
    test "Electrodominance at X=#{x} considers only halves castable from hand" do
      x = unquote(x)

      assert {:ok, s, _} =
               Engine.from_setup(%{
                 turn_order: [:a, :b],
                 step: :precombat_main,
                 players: %{
                   a: %{
                     hand: [entry("Electrodominance"), entry("Struggle // Survive")],
                     battlefield: List.duplicate(entry("Mountain"), 3)
                   },
                   b: %{battlefield: [entry("Bear Cub")]}
                 }
               })

      s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :R, x + 2))
      [ed, split] = s.zones[{:hand, :a}]
      cub = List.last(s.zones.battlefield)

      assert {:awaiting_input, :a, _, s, _} = checked_action(s, :a, {:cast_spell, ed})

      assert {:awaiting_input, :a, %{kind: :choose_targets}, s, _} =
               checked_action(s, :a, {:respond, x})

      assert {:awaiting_input, :a, %{kind: :pay_mana}, s, _} =
               checked_action(s, :a, {:respond, [{:player, :b}]})

      assert {:ok, s, _} = checked_action(s, :a, {:respond, %{pay: %{R: x + 2}}})
      assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
      result = checked_action(s, :b, :pass_priority)

      if x == 2 do
        assert {:ok, out, _} = result
        assert out.zones.stack == []
        assert out.pending_prompt == nil
        assert out.zones[{:hand, :a}] == [split]
        assert out.players.b.life == 18
      else
        assert {:awaiting_input, :a,
                %{kind: :choose_cast_from_exile, options: %{from_zone: :hand, cards: [^split]}},
                choice, _} = result

        assert {:error, :aftermath_requires_graveyard} =
                 checked_action(choice, :a, {:respond, {:cast, split, %{face: 2}}})

        assert {:awaiting_input, :a, %{kind: :choose_targets}, target, _} =
                 checked_action(choice, :a, {:respond, {:cast, split, %{face: 1}}})

        assert {:ok, stack, events} =
                 checked_action(target, :a, {:respond, [{:object, cub}]})

        assert [spell] = stack.zones.stack
        assert Characteristics.get!(stack, spell).name == "Struggle"
        assert %Events.CastSpell{object_id: ^spell} = single_event!(events, Events.CastSpell)
        assert {:ok, s, _} = checked_action(stack, :a, :pass_priority)
        assert {:ok, out, _} = checked_action(s, :b, :pass_priority)
        assert out.zones.stack == []
        assert out.zones.exile == []
        assert out.players.b.life == 17
        refute cub in out.zones.battlefield
        assert length(out.zones[{:graveyard, :a}]) == 2
      end
    end
  end
end
