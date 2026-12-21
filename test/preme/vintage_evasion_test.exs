defmodule Preme.VintageEvasionTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage

  @groups [
    {:artifact, ["Argothian Sprite", "Fen Hauler", "Audacious Infiltrator"]},
    {:flying, ["Treetop Scout", "Treetop Rangers", "Silhana Ledgewalker"]},
    {:neither, ["Tormented Soul", "Inkfathom Infiltrator", "Changeling Outcast"]}
  ]
  for {group, names} <- @groups, name <- names do
    test "#{name} applies exactly its own blocking restriction" do
      name = unquote(name)
      group = unquote(group)

      for {blocker, artifact, flying} <- [
            {"Bear Cub", false, false},
            {"Giant Spider", false, false},
            {"Wind Drake", false, true},
            {"Ornithopter", true, true},
            {"Bronze Sable", true, false}
          ] do
        {s, [a], [b]} = combat([entry(name)], [entry(blocker)])
        result = checked_action(s, :b, {:respond, %{b => a}})

        if allowed?(group, artifact, flying) do
          assert {:ok, out, _} = result
          assert a in out.combat.blocked_attackers
        else
          assert {:error, {:cant_be_blocked_by, ^b, ^a}} = result
          assert {:ok, _, _} = checked_action(s, :b, {:respond, %{}})
        end
      end

      {s, [a], [b]} = combat([entry("Bear Cub")], [entry(name)])
      result = checked_action(s, :b, {:respond, %{b => a}})

      if group == :neither,
        do: assert(match?({:error, _}, result)),
        else: assert(match?({:ok, _, _}, result))
    end
  end

  defp allowed?(:artifact, artifact, _), do: not artifact
  defp allowed?(:flying, _, flying), do: flying
  defp allowed?(:neither, _, _), do: false
end
