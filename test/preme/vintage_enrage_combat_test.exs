defmodule Preme.VintageEnrageCombatTest do
  use ExUnit.Case, async: true
  @moduletag :snapshot
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [passes: 1, reply: 2]
  alias Preme.ManaPool

  defp blocked(attacker, blocker, extras) do
    {s, [a | rest], [b]} = combat([entry(attacker) | extras], [blocker])
    s = s |> reply(%{b => [a]}) |> passes()
    assert [_] = s.zones.stack
    {s, a, rest}
  end

  test "Urban Daggertooth proliferates each counter kind once on a chosen permanent" do
    bear = Map.put(entry("Bear Cub"), :counters, %{"charge" => 2, "+1/+1" => 1})
    {s, a, [chosen, skipped]} = blocked("Urban Daggertooth", entry("Bear Cub"), [bear, bear])
    assert s.objects[a].damage_marked == 2
    refute s.objects[a].tapped?
    prompt = passes(s)
    assert prompt.pending_prompt.player_id == :a
    result = reply(prompt, [{:object, chosen}])
    assert result.objects[chosen].counters == %{"charge" => 3, "+1/+1" => 2}
    assert result.objects[skipped].counters == bear.counters
  end

  test "lethal combat damage creates one Polyraptor copy even after the source dies" do
    giant = Map.put(entry("Hill Giant"), :counters, %{"+1/+1" => 2})
    {s, a, []} = blocked("Polyraptor", giant, [])
    refute a in s.zones.battlefield
    assert [_] = s.zones[{:graveyard, :a}]
    result = passes(s)
    assert [copy] = result.zones.battlefield

    assert %{kind: :token, controller_id: :a, base: %{name: "Polyraptor"}, damage_marked: 0} =
             result.objects[copy]
  end

  test "Raphael adds only the damage received and retains it through the combat phase" do
    {s, a, []} = blocked("Raphael, Ninja Destroyer", entry("Bear Cub"), [])
    assert s.objects[a].damage_marked == 2
    assert ManaPool.empty?(s.players.a.mana_pool)
    resolved = passes(s)
    assert ManaPool.non_zero_map(resolved.players.a.mana_pool) == %{R: 2}
    main = resolved |> passes() |> passes()
    assert main.phase == :postcombat_main
    assert ManaPool.non_zero_map(main.players.a.mana_pool) == %{R: 2}
    assert ManaPool.empty?(main.players.b.mana_pool)
  end
end
