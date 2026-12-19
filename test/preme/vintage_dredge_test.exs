defmodule Preme.VintageDredgeTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection, TurnHistory}
  alias Preme.Oracle.PlainDataCheck

  # Printed numbers, independent of the template and the ability's line.
  for {name, n} <- [
        {"Shenanigans", 1},
        {"Grave-Shell Scarab", 1},
        {"Dakmor Salvage", 2},
        {"Moldervine Cloak", 2},
        {"Life from the Loam", 3},
        {"Darkblast", 3},
        {"Greater Mossdog", 3},
        {"Shambling Shell", 3},
        {"Golgari Thug", 4},
        {"Stinkweed Imp", 5},
        {"Golgari Grave-Troll", 6}
      ] do
    test "#{name} replaces a draw by milling exactly #{n} and returning the same card" do
      name = unquote(name)
      n = unquote(n)
      deck = List.duplicate(entry("Forest"), n) ++ [entry("Island")]
      s = setup_draw([name], deck)
      [source] = s.zones[{:graveyard, :a}]
      {top, rest} = Enum.split(s.zones[{:library, :a}], n)
      option = {:dredge, source, n}
      assert s.pending_prompt.options == %{reason: :dredge, options: [option, :draw]}

      assert [:graveyard] ==
               Characteristics.source_zones(%{kind: :keyword, keywords: [{:dredge, n}]})

      assert :ok == PlainDataCheck.check_projection(Projection.for_player(s, :a), :a)
      {out, events} = replace_draw(s, option)
      assert out.zones[{:library, :a}] == rest
      assert [returned] = out.zones[{:hand, :a}]
      assert returned != source
      assert out.objects[returned].entity_id == s.objects[source].entity_id
      assert out.objects[returned].base.name == name
      assert TurnHistory.cards_drawn(out.turn_history, :a) == 0
      refute Enum.any?(events, &is_struct(&1, Events.DrawCard))

      assert for(%Events.MoveZone{reason: r, object_id: id} <- events, do: {r, id}) ==
               Enum.map(top, &{:mill, &1}) ++ [{:dredge, source}]

      assert length(out.zones[{:graveyard, :a}]) == n
      assert out.priority_player_id == :a
    end
  end

  test "only eligible objects are offered, and only the chooser sees the options" do
    s =
      setup_draw(["Darkblast", "Dakmor Salvage", "Dakmor Salvage"], [
        entry("Island"),
        entry("Forest")
      ])

    [dark, first, second] = s.zones[{:graveyard, :a}]
    prompt = Projection.for_player(s, :a).pending_prompt
    assert prompt.options.options == [{:dredge, first, 2}, {:dredge, second, 2}, :draw]

    for viewer <- [:b, :spectator] do
      waiting = Projection.for_player(s, viewer).pending_prompt
      assert waiting.waiting_for == :a
      refute Map.has_key?(waiting, :options)
    end

    for forged <- [{:dredge, dark, 3}, {:dredge, first, 1}, {:dredge, first, 2.0}] do
      assert {:error, _} = checked_action(s, :a, {:respond, prompt.id, forged})
    end

    {out, _} = replace_draw(s, {:dredge, second, 2})
    assert out.zones[{:library, :a}] == []
    assert [_, _, ^dark, ^first] = out.zones[{:graveyard, :a}]
    assert {:ok, normal, events} = checked_action(s, :a, {:respond, prompt.id, :draw})
    assert single_event!(events, Events.DrawCard).draw_number == 1
    assert normal.zones[{:graveyard, :a}] == [dark, first, second]
  end

  test "Grave-Shell Scarab can replace the very draw it was sacrificed to pay for" do
    {:ok, state, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b],
        players: %{
          a: %{battlefield: [entry("Grave-Shell Scarab")], library: [entry("Swamp")]},
          b: %{}
        }
      })

    [scarab] = state.zones.battlefield
    state = put_in(state.players.a.mana_pool, ManaPool.add(ManaPool.new(), :G, 1))

    assert {:awaiting_input, :a, %{kind: :pay_mana}, paying, _} =
             checked_action(state, :a, {:activate_ability, scarab, {:line, 1}})

    assert {:ok, paid, _} = PaymentPlanner.auto_pay(paying, :a, [])
    [source] = paid.zones[{:graveyard, :a}]
    assert source != scarab
    prompt = pass_to_draw(paid)
    assert prompt.pending_prompt.options.options == [{:dredge, source, 1}, :draw]
    {out, _} = replace_draw(prompt, {:dredge, source, 1})
    assert out.zones.stack == []
    assert [returned] = out.zones[{:hand, :a}]
    assert out.objects[returned].entity_id == state.objects[scarab].entity_id
    assert out.players.a.lost? == false
  end

  defp setup_draw(names, library) do
    {:ok, s, _} =
      Engine.from_setup(%{
        step: :upkeep,
        turn_order: [:a, :b],
        players: %{
          a: %{graveyard: Enum.map(names, &entry/1), library: library},
          b: %{graveyard: [entry("Shenanigans")]}
        }
      })

    pass_to_draw(s)
  end

  defp pass_to_draw(s) do
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)

    assert {:awaiting_input, :a, %{kind: :choose_option}, s, _} =
             checked_action(s, :b, :pass_priority)

    s
  end

  defp replace_draw(s, {:dredge, source, n} = option) do
    result = checked_action(s, :a, {:respond, s.pending_prompt.id, option})

    if n == 1 do
      assert {:ok, out, events} = result
      {out, events}
    else
      assert {:awaiting_input, :a, %{kind: :order_graveyard_cards} = prompt, mid, mill} = result
      assert source in mid.zones[{:graveyard, :a}]
      assert mid.zones[{:hand, :a}] == []

      assert {:ok, out, events} =
               checked_action(mid, :a, {:respond, prompt.id, prompt.options.cards})

      {out, mill ++ events}
    end
  end
end
