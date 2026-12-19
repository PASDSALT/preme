defmodule Preme.VintageExpiryTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck

  for {name, keyword, n} <- [
        {"Ancient Hydra", :fading, 5},
        {"Blastoderm", :fading, 3},
        {"Cloudskate", :fading, 3},
        {"Defender en-Vec", :fading, 4},
        {"Jolting Merfolk", :fading, 4},
        {"Phyrexian Prowler", :fading, 3},
        {"Rejuvenation Chamber", :fading, 2},
        {"Skyshroud Behemoth", :fading, 2},
        {"Skyshroud Ridgeback", :fading, 2},
        {"Woodripper", :fading, 3},
        {"Calciderm", :vanishing, 4},
        {"Deep Forest Hermit", :vanishing, 3},
        {"Lavacore Elemental", :vanishing, 1},
        {"Soultether Golem", :vanishing, 1},
        {"Waning Wurm", :vanishing, 2}
      ] do
    test "#{name} enters with #{keyword} #{n} before any ETB ability resolves" do
      name = unquote(name)
      counter = unquote(if keyword == :fading, do: "fade", else: "time")
      s = game(:precombat_main, %{hand: [entry(name)]})
      pool = Enum.reduce([:W, :U, :R, :G, :B], ManaPool.new(), &ManaPool.add(&2, &1, 10))
      s = put_in(s.players.a.mana_pool, pool)
      [id] = s.zones[{:hand, :a}]

      assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
               checked_action(s, :a, {:cast_spell, id})

      assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
      {out, _} = resolve(stack)
      assert [permanent] = out.zones.battlefield
      assert out.objects[permanent].counters == %{counter => unquote(n)}
      assert out.objects[permanent].tapped? == (name == "Skyshroud Behemoth")
      assert {unquote(keyword), unquote(n)} in Characteristics.get!(out, permanent).keywords
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(out, :a), :a)
      check_entry(name, out, permanent)
    end
  end

  defp check_entry("Deep Forest Hermit", s, id) do
    assert length(s.zones.stack) == 1
    {done, _} = resolve(s)
    assert done.zones.stack == []
    tokens = done.zones.battlefield -- [id]
    assert length(tokens) == 4

    for token <- tokens do
      assert done.objects[token].kind == :token
      assert %{name: "Squirrel Token", power: 2, toughness: 2} = Characteristics.get!(done, token)
    end
  end

  defp check_entry(_, s, _), do: assert(s.zones.stack == [])

  test "Prowler can spend its last fade counter in response to upkeep" do
    for n <- [1, 2] do
      source = Map.put(entry("Phyrexian Prowler"), :counters, %{"fade" => n})
      {s, _} = resolve(game(:end_step, %{battlefield: [source]}))
      [id] = s.zones.battlefield
      assert [upkeep] = s.zones.stack
      assert {:ok, stack, cost} = checked_action(s, :a, {:activate_ability, id, {:line, 2}})

      assert %{object_id: ^id, kind: "fade", amount: 1} =
               single_event!(cost, Events.RemoveCounter)

      {pumped, _} = resolve(stack)
      assert [^upkeep] = pumped.zones.stack
      assert %{power: 4, toughness: 4} = Characteristics.get!(pumped, id)
      {out, events} = resolve(pumped)
      assert out.zones.stack == []

      if n == 1 do
        assert %{object_id: ^id, reason: :sacrifice} = single_event!(events, Events.MoveZone)
        assert out.zones.battlefield == []
      else
        assert %{object_id: ^id, kind: "fade", amount: 1} =
                 single_event!(events, Events.RemoveCounter)

        assert [^id] = out.zones.battlefield
        assert Map.get(out.objects[id].counters, "fade", 0) == 0
      end
    end
  end

  test "Vanishing counts down only its own time counters, with a response window before sacrifice" do
    for n <- [1, 2] do
      wurm = Map.put(entry("Waning Wurm"), :counters, %{"time" => n, "fade" => 2})
      {s, _} = resolve(game(:end_step, %{battlefield: [wurm, entry("Calciderm")]}))
      [id, empty] = s.zones.battlefield
      assert [upkeep] = s.zones.stack
      {out, events} = resolve(s)

      assert %{object_id: ^id, kind: "time", amount: 1} =
               single_event!(events, Events.RemoveCounter)

      assert out.zones.battlefield == [id, empty]
      assert out.objects[id].counters["fade"] == 2
      assert Map.get(out.objects[id].counters, "time", 0) == n - 1

      if n == 1 do
        assert [last] = out.zones.stack
        assert last != upkeep
        {done, moves} = resolve(out)
        assert %{object_id: ^id, reason: :sacrifice} = single_event!(moves, Events.MoveZone)
        assert done.zones.battlefield == [empty]
        assert done.zones.stack == []
      else
        assert out.zones.stack == []
      end
    end
  end

  test "Dust of Moments triggers both players' Vanishing in active then nonactive order" do
    wurm = Map.put(entry("Waning Wurm"), :counters, %{"time" => 2})
    beast = Map.put(entry("Calciderm"), :counters, %{"time" => 1})

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b],
               players: %{
                 a: %{hand: [entry("Dust of Moments")], battlefield: [wurm]},
                 b: %{battlefield: [beast]}
               }
             })

    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :W, 3))
    [dust] = s.zones[{:hand, :a}]
    [ours, theirs] = s.zones.battlefield

    assert {:awaiting_input, :a, %{kind: :choose_modes, id: prompt}, choose, _} =
             checked_action(s, :a, {:cast_spell, dust})

    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(choose, :a, {:respond, prompt, [1]})

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    {both, _} = resolve(stack)
    assert length(both.zones.stack) == 2
    assert both.zones.battlefield == [ours, theirs]
    {one, moves} = resolve(both)

    assert %{object_id: ^theirs, reason: :sacrifice, to: {:graveyard, :b}} =
             single_event!(moves, Events.MoveZone)

    {done, moves} = resolve(one)

    assert %{object_id: ^ours, reason: :sacrifice, to: {:graveyard, :a}} =
             single_event!(moves, Events.MoveZone)

    assert done.zones.stack == []
    assert done.zones.battlefield == []
  end

  defp game(step, a) do
    {:ok, s, _} =
      Engine.from_setup(%{
        step: step,
        active_player_id: if(step == :end_step, do: :b, else: :a),
        turn_order: [:a, :b],
        players: %{a: a, b: %{}}
      })

    s
  end

  defp resolve(s) do
    assert {:ok, next, _} = checked_action(s, s.priority_player_id, :pass_priority)
    assert {:ok, out, events} = checked_action(next, next.priority_player_id, :pass_priority)
    {out, events}
  end
end
