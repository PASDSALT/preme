defmodule Preme.VintageRevoltRollbackTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, GameState, TurnHistory}
  alias Preme.Test.Branch

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp game do
    players = %{
      a: %{
        hand: [free("Unsummon"), entry("Shivan Dragon"), free("Greenwheel Liberator")],
        battlefield:
          Enum.map(["Lotus Petal", "Lotus Petal", "Bear Cub", "Shimmering Grotto"], &entry/1)
      },
      b: %{}
    }

    {:ok, state, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    [first, second, cub, grotto] = state.zones.battlefield
    [bounce, dragon, liberator] = state.zones[{:hand, :a}]

    {Branch.start(state),
     %{
       first: first,
       second: second,
       cub: cub,
       grotto: grotto,
       bounce: bounce,
       dragon: dragon,
       liberator: liberator
     }}
  end

  defp activate(branch, id) do
    ability =
      Enum.find(
        Characteristics.get!(branch.state, id).abilities,
        &Characteristics.mana_ability?/1
      )

    Branch.act(branch, :a, {:activate_mana_ability, id, ability.id})
  end

  defp pass_both(branch),
    do: branch |> Branch.act(:a, :pass_priority) |> Branch.act(:b, :pass_priority)

  defp observation(s, ids) do
    %{
      next_counters: counters(Branch.start(s), ids),
      battlefield: s.zones.battlefield,
      mana: s.players.a.mana_pool,
      hand: s.zones[{:hand, :a}],
      departures: s.turn_history.permanent_departures
    }
  end

  defp counters(branch, ids) do
    out = branch |> Branch.act(:a, {:cast_spell, ids.liberator}) |> pass_both()
    [id] = out.state.zones.battlefield -- [ids.first, ids.second, ids.cub, ids.grotto]
    Map.get(out.state.objects[id].counters, "+1/+1", 0)
  end

  for keep <- [:first, :second], prior <- [false, true] do
    test "keeping the #{keep} sacrifice agrees with paying only that one, prior departure #{prior}" do
      {start, ids} = game()

      before =
        if unquote(prior) do
          start
          |> Branch.act(:a, {:cast_spell, ids.bounce})
          |> Branch.reply([{:object, ids.cub}])
          |> pass_both()
        else
          start
        end

      paying = Branch.act(before, :a, {:cast_spell, ids.dragon})
      retained = Map.fetch!(ids, unquote(keep))
      color = if retained == ids.first, do: :G, else: :R
      cancel = {:cancel, keep: [retained]}
      single = paying |> activate(retained) |> Branch.reply(color) |> Branch.reply(cancel)

      paid =
        paying
        |> activate(ids.first)
        |> Branch.reply(:G)
        |> activate(ids.second)
        |> Branch.reply(:R)

      both = Branch.reply(paid, cancel)
      Branch.assert_replay(paid, both)
      assert counters(single, ids) == 2
      Branch.assert_same(both, single, &observation(&1, ids))
    end
  end

  test "inner cancellation carries the second sacrifice into the outer rollback" do
    {start, ids} = game()
    paying = Branch.act(start, :a, {:cast_spell, ids.dragon})
    nested = Branch.act(paying, :a, {:activate_mana_ability, ids.grotto, {:line, 2}})

    inner =
      nested
      |> activate(ids.first)
      |> Branch.reply(:G)
      |> activate(ids.second)
      |> Branch.reply(:R)

    outer = Branch.reply(inner, {:cancel, keep: [ids.second]})
    direct = paying |> activate(ids.second) |> Branch.reply(:R)
    assert outer.state.pending_prompt.kind == :pay_mana

    # The extra sacrifice allocated another zone object. Compare which
    # card entered the graveyard, independently of its transient ID.
    Branch.assert_same(outer, direct, fn s ->
      [oid] = s.zones[{:graveyard, :a}]
      assert s.turn_history.put_in_graveyard_this_turn == MapSet.new([oid])

      {s.objects[oid].entity_id, s.turn_history.permanent_departures, s.zones.battlefield,
       s.players.a.mana_pool}
    end)

    assert TurnHistory.departure_count(outer.state.turn_history, :a) == 1
    undone = Branch.reply(outer, :cancel)
    Branch.assert_same(undone, start, & &1)
    kept = Branch.reply(outer, {:cancel, keep: [ids.second]})
    assert counters(kept, ids) == 2
    Branch.assert_replay(inner, kept)
    Branch.assert_replay(outer, undone)
  end

  test "full undo and keep-all preserve zero and two contributions respectively" do
    {start, ids} = game()

    paid =
      start
      |> Branch.act(:a, {:cast_spell, ids.dragon})
      |> activate(ids.first)
      |> Branch.reply(:G)
      |> activate(ids.second)
      |> Branch.reply(:R)

    both = Branch.reply(paid, {:cancel, keep: :all})
    undo = Branch.reply(paid, :cancel)
    assert TurnHistory.departure_count(both.state.turn_history, :a) == 2

    assert TurnHistory.departure_count(TurnHistory.reset_for_turn(both.state.turn_history), :a) ==
             0

    assert counters(both, ids) == 2
    assert counters(undo, ids) == 0
    Branch.assert_same(undo, start, & &1)
  end

  test "earlier saves keep a known departure and tolerate absent history" do
    {start, ids} = game()

    for {old, expected} <- [{MapSet.new([:a]), 2}, {nil, 0}] do
      history =
        if old,
          do: %{start.state.turn_history | permanent_departures: old},
          else: Map.delete(start.state.turn_history, :permanent_departures)

      bytes = GameState.to_binary(%{start.state | turn_history: history})
      assert {:ok, restored} = GameState.from_binary(bytes)
      assert counters(Branch.start(restored), ids) == expected
    end
  end

  test "a saved set-based payment retains the second departure using its last controller" do
    {start, ids} = game()

    paid =
      start
      |> Branch.act(:a, {:cast_spell, ids.dragon})
      |> activate(ids.first)
      |> Branch.reply(:G)
      |> activate(ids.second)
      |> Branch.reply(:R)

    # In the old log only the first of the two sacrifices changed membership.
    %{continuation: {mod, fun, ctx}} = paid.state.pending_prompt
    [second, first] = ctx.mana_abilities_activated
    entries = [old_entry(second, []), old_entry(first, [:a])]

    legacy =
      paid.state
      |> put_in([Access.key(:turn_history), Access.key(:permanent_departures)], MapSet.new([:a]))
      |> put_in(
        [Access.key(:pending_prompt), Access.key(:continuation)],
        {mod, fun, %{ctx | mana_abilities_activated: entries}}
      )

    assert {:ok, loaded} = GameState.from_binary(GameState.to_binary(legacy))

    for retained <- [ids.first, ids.second] do
      branch = Branch.reply(Branch.start(loaded), {:cancel, keep: [retained]})
      assert counters(branch, ids) == 2
    end

    # Only the new land activation survives. Neither legacy sacrifice counts.
    kept_land =
      loaded
      |> Branch.start()
      |> activate(ids.grotto)
      |> Branch.reply({:cancel, keep: [ids.grotto]})

    assert counters(kept_land, ids) == 0
  end

  defp old_entry(entry, added) do
    update_in(entry.undo_diff.history_diff, fn diff ->
      change = {MapSet.new(added), MapSet.new()}

      diff
      |> Map.delete(:permanent_departures)
      |> Map.put(:sets, [{:permanent_departures, change} | diff.sets])
    end)
  end

  test "an irreversible Colossus shuffle preserves its departure in either order" do
    players = %{
      a: %{
        hand: [entry("Shivan Dragon"), free("Greenwheel Liberator")],
        battlefield: Enum.map(["Lotus Petal", "Phyrexian Altar", "Darksteel Colossus"], &entry/1)
      },
      b: %{}
    }

    {:ok, state, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    [petal, altar, colossus] = state.zones.battlefield
    [dragon, liberator] = state.zones[{:hand, :a}]
    paying = Branch.act(Branch.start(state), :a, {:cast_spell, dragon})

    for order <- [[:petal, :shuffle], [:shuffle, :petal]] do
      paid =
        Enum.reduce(order, paying, fn
          :petal, b -> b |> activate(petal) |> Branch.reply(:G)
          :shuffle, b -> b |> activate(altar) |> Branch.reply([colossus]) |> Branch.reply(:R)
        end)

      kept = Branch.reply(paid, :cancel)
      assert petal in kept.state.zones.battlefield
      refute colossus in kept.state.zones.battlefield
      assert TurnHistory.departure_count(kept.state.turn_history, :a) == 1
      assert kept.state.players.a.mana_pool.mana[:R] == 1
      out = kept |> Branch.act(:a, {:cast_spell, liberator}) |> pass_both()
      [id] = out.state.zones.battlefield -- [petal, altar]
      assert out.state.objects[id].counters["+1/+1"] == 2
      Branch.assert_replay(paid, kept)
    end
  end

  test "all three-Petal orders and retained subsets match the remaining mana and departures" do
    players = %{
      a: %{
        hand: [entry("Shivan Dragon"), free("Greenwheel Liberator")],
        battlefield: List.duplicate(entry("Lotus Petal"), 3)
      },
      b: %{}
    }

    {:ok, state, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    petals = state.zones.battlefield
    [dragon, liberator] = state.zones[{:hand, :a}]
    paying = Branch.act(Branch.start(state), :a, {:cast_spell, dragon})

    for a <- petals, b <- petals -- [a] do
      [c] = petals -- [a, b]

      paid =
        Enum.reduce([a, b, c], paying, fn id, branch ->
          branch |> activate(id) |> Branch.reply(:G)
        end)

      for keep <- [[], [a], [b], [c], [a, b], [a, c], [b, c], [a, b, c]] do
        result = Branch.reply(paid, {:cancel, keep: keep})
        assert result.state.zones.battlefield == petals -- keep
        assert result.state.players.a.mana_pool.mana[:G] == length(keep)
        assert TurnHistory.departure_count(result.state.turn_history, :a) == length(keep)
        out = result |> Branch.act(:a, {:cast_spell, liberator}) |> pass_both()
        [id] = out.state.zones.battlefield -- petals

        assert Map.get(out.state.objects[id].counters, "+1/+1", 0) ==
                 if(keep == [], do: 0, else: 2)
      end
    end
  end
end
