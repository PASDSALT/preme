defmodule Preme.VintageRavenousTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Characteristics, Engine, ManaPool}

  for {name, x, payment, size} <- [
        {"Aberrant", 4, %{G: 6}, {4, 4}},
        {"Jacked Rabbit", 5, %{W: 7}, {6, 7}},
        {"Tervigon", 6, %{G: 8}, {6, 6}},
        {"Hormagaunt Horde", 0, %{G: 1}, {1, 1}},
        {"Mawloc", 5, %{G: 6, R: 1}, {7, 7}},
        {"Zoanthrope", 5, %{U: 6, R: 1}, {5, 5}},
        {"Termagant Swarm", 5, %{G: 6}, {5, 5}}
      ] do
    test "#{name} enters for X = #{x} and resolves its entry abilities" do
      name = unquote(name)
      x = unquote(x)
      payment = unquote(Macro.escape(payment))

      assert {:ok, s, _} =
               Engine.from_setup(%{
                 turn_order: [:a, :b],
                 step: :precombat_main,
                 players: %{
                   a: %{hand: [entry(name)], library: [entry("Island"), entry("Forest")]},
                   b: %{battlefield: if(name == "Mawloc", do: [entry("Bear Cub")], else: [])}
                 }
               })

      pool =
        Enum.reduce(payment, ManaPool.new(), fn {type, n}, acc -> ManaPool.add(acc, type, n) end)

      [id] = s.zones[{:hand, :a}]
      choose = put_in(s.players.a.mana_pool, pool) |> act({:cast_spell, id})
      assert %{kind: :choose_x} = choose.pending_prompt
      stack = choose |> reply(x) |> reply(%{pay: payment})
      entered = passes(stack)
      assert [creature] = entered.zones.battlefield -- s.zones.battlefield
      assert entered.objects[creature].counters == if(x == 0, do: %{}, else: %{"+1/+1" => x})
      chars = Characteristics.get!(entered, creature)
      assert {chars.power, chars.toughness} == unquote(size)
      assert entered.zones[{:hand, :a}] == []

      target =
        case s.zones.battlefield do
          [bear] -> {:object, bear}
          [] -> {:player, :b}
        end

      done = settle(entered, target, 8)

      if name == "Mawloc" do
        assert done.objects[creature].damage_marked == 2
        assert [_] = done.zones.exile
      end

      assert length(done.zones[{:hand, :a}]) == if(x >= 5, do: 1, else: 0)
      assert done.players.b.life == if(name == "Zoanthrope", do: 15, else: 20)
    end
  end

  defp settle(%{pending_prompt: nil, zones: %{stack: []}} = s, _, _), do: s
  defp settle(_, _, 0), do: flunk("entry abilities did not resolve")

  defp settle(s, target, n) do
    next =
      case s.pending_prompt do
        nil -> passes(s)
        %{kind: :order_triggers, options: %{trigger_ids: ids}} -> reply(s, ids)
        %{kind: :choose_targets} -> reply(s, [target])
      end

    settle(next, target, n - 1)
  end
end
