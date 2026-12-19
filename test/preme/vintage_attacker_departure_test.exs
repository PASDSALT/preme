defmodule Preme.VintageAttackerDepartureTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events}

  # CR 800.4a–b. An unfinished batch cannot create a token under the
  # departing player's control, even for an already answered destination.
  for {attacker, kind, destinations} <- [
        {"Warchief Giant", :myriad_attack, [:c, :d]},
        {"Dalkovan Packbeasts", :mobilize_attack, [:b, :c, :d]}
      ],
      copies <- [1, 2] do
    test "#{attacker} controller concedes during any of #{length(destinations) * copies} destination choices" do
      copies = unquote(copies)
      first = start(unquote(attacker), copies)
      sequence = Enum.flat_map(unquote(destinations), &List.duplicate(&1, copies))

      for k <- 0..(length(sequence) - 1) do
        pending =
          Enum.reduce(Enum.take(sequence, k), first, fn pid, s ->
            answer(s, {:player, pid})
          end)

        assert %{kind: :choose_option, player_id: :a, options: %{reason: unquote(kind)}} =
                 pending.pending_prompt

        {out, evs} = act(pending, :a, :concede)
        assert out.players.a.lost?
        assert is_nil(out.pending_prompt)
        assert out.priority_player_id == :b
        refute Enum.any?(evs, &is_struct(&1, Events.CreateToken))
        assert out.delayed_triggers == []
        assert out.zones.stack == []
        assert length(out.zones.battlefield) == 2
        assert Enum.all?(out.zones.battlefield, &(out.objects[&1].base.name == "Jace Beleren"))
      end
    end
  end

  defp start(name, copies) do
    jace = Map.put(entry("Jace Beleren"), :counters, %{"loyalty" => 3})
    field = [entry(name)] ++ List.duplicate(entry("Doubling Season"), copies - 1)

    players = %{
      a: %{battlefield: field},
      b: %{},
      c: %{battlefield: [jace]},
      d: %{battlefield: [jace]}
    }

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c, :d],
               players: players,
               step: :beginning_of_combat
             })

    [source | _] = s.zones.battlefield
    first = s |> pass_round() |> answer(%{source => {:player, :b}}) |> pass_round()
    if name == "Warchief Giant", do: first |> answer(true) |> answer(true), else: first
  end

  defp pass_round(s) do
    Enum.reduce(s.turn_order, s, fn p, state -> elem(act(state, p, :pass_priority), 0) end)
  end

  defp answer(s, pick), do: elem(act(s, :a, {:respond, pick}), 0)

  defp act(s, p, action) do
    case checked_action(s, p, action) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      other -> flunk(inspect({action, other}, limit: 8))
    end
  end
end
