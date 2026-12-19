defmodule Preme.VintageRenownTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Events, GameState, Projection, Templates}

  @printed [
    {"Akroan Sergeant", 2, 1},
    {"Citadel Castellan", 2, 2},
    {"Constable of the Realm", 3, 2},
    {"Firefiend Elemental", 3, 1},
    {"Knight of the Pilgrim's Road", 3, 1},
    {"Kytheon's Irregulars", 4, 1},
    {"Outland Colossus", 6, 6},
    {"Pharika's Disciple", 2, 1},
    {"Rhox Maulers", 4, 2},
    {"Stalwart Aven", 1, 1},
    {"Topan Freeblade", 2, 1},
    {"Undercity Troll", 2, 1},
    {"War Oracle", 3, 1}
  ]

  for {name, power, n} <- @printed do
    test "#{name} becomes renowned only as its own combat trigger resolves" do
      power = unquote(power)
      n = unquote(n)
      {s, [id], [target]} = combat([entry(unquote(name))], [entry("Hill Giant")])
      assert {:ok, open, _} = checked_action(s, :b, {:respond, %{}})
      {stacked, events} = pass_pair(open)

      assert %{source_id: ^id, amount: ^power, combat?: true, target: {:player, :b}} =
               single_event!(events, Events.DealDamage)

      assert stacked.players.b.life == 20 - power
      assert [_] = stacked.zones.stack
      assert stacked.objects[id].counters == %{}
      refute stacked.objects[id].meta.renowned?

      assert %{source_object_id: ^id, controller_id: :a} =
               single_event!(events, Events.TriggerStacked)

      {out, evs} = pass_pair(stacked)

      assert %{object_id: ^id, amount: ^n, kind: "+1/+1", by_player_id: :a} =
               single_event!(evs, Events.AddCounter)

      assert %{object_id: ^id} = single_event!(evs, Events.BecomeRenowned)
      assert out.objects[id].meta.renowned?
      assert out.objects[id].counters == %{"+1/+1" => n}
      assert Characteristics.get!(out, id).power == power + n
      refute out.objects[target].meta.renowned?

      for viewer <- [:a, :b] do
        assert Enum.any?(
                 Projection.for_player(out, viewer).battlefield,
                 &match?(%{object_id: ^id, renowned?: true}, &1)
               )

        assert Enum.any?(
                 Projection.filter_events(evs, stacked, out, viewer),
                 &match?(%{type: :become_renowned, card: %{object_id: ^id}}, &1)
               )
      end

      if unquote(name) == "Constable of the Realm" do
        assert %{kind: :choose_targets, player_id: :a} = out.pending_prompt
        assert {:ok, chosen, _} = checked_action(out, :a, {:respond, [{:object, target}]})
        {done, _} = pass_pair(chosen)
        assert [exiled] = done.zones.exile
        assert done.objects[exiled].entity_id == s.objects[target].entity_id
      else
        assert out.zones.stack == []
      end
    end
  end

  test "the same attack blocked by a creature does not earn renown" do
    {s, [id], [blocker]} = combat([entry("Outland Colossus")], [entry("Bear Cub")])
    assert {:ok, blocked, _} = checked_action(s, :b, {:respond, %{blocker => id}})
    {done, events} = pass_pair(blocked)
    assert done.zones.stack == []
    refute done.objects[id].meta.renowned?
    assert done.objects[id].counters == %{}
    assert done.players.b.life == 20

    assert %{target: {:object, ^blocker}} =
             Enum.find(events, &match?(%Events.DealDamage{source_id: ^id}, &1))
  end

  test "renown requires one positive quantity" do
    info = %{name: "Veteran", types: [:creature]}
    library = Templates.load!()

    for line <- ["Renown", "Renown 0", "Renown X", "Renown 1 extra"] do
      assert {:unsupported, _} = Templates.compile(line, info, library)
    end
  end

  test "renown survives a save and legacy permanent records load without a marker" do
    {s, [id], [other]} = combat([entry("Topan Freeblade")], [entry("Hill Giant")])
    assert {:ok, s, _} = checked_action(s, :b, {:respond, %{}})
    {waiting, _} = pass_pair(s)
    assert {:ok, ^waiting} = GameState.from_binary(GameState.to_binary(waiting))
    {done, _} = pass_pair(waiting)
    assert done.objects[id].meta.renowned?
    assert {:ok, ^done} = GameState.from_binary(GameState.to_binary(done))
    legacy = Map.update!(done.objects[id], :meta, &Map.delete(&1, :renowned?))
    hidden = Map.update!(done.objects[other], :meta, &Map.delete(&1, :renowned?))

    saved = %{
      done
      | objects: done.objects |> Map.put(id, legacy) |> Map.delete(other),
        zones: Map.put(done.zones, :battlefield, [id]),
        phased_out: %{other => {:b, hidden}}
    }

    assert {:ok, out} = GameState.from_binary(GameState.to_binary(saved))
    refute out.objects[id].meta.renowned?
    assert {:b, %{meta: %{renowned?: false}}} = out.phased_out[other]
    assert [%{renowned?: false}] = Projection.for_player(out, :b).battlefield
    bad = put_in(done.objects[id].meta.renowned?, :invalid)
    assert {:error, :invalid_saved_state} = GameState.from_binary(GameState.to_binary(bad))
  end

  defp pass_pair(s) do
    assert {:ok, s, first} = checked_action(s, :a, :pass_priority)

    case checked_action(s, :b, :pass_priority) do
      {:ok, out, events} -> {out, first ++ events}
      {:awaiting_input, _, _, out, events} -> {out, first ++ events}
      result -> flunk(inspect(result, limit: 4))
    end
  end
end
