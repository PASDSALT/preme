defmodule Preme.Stack.ManaRollbackHistoryTest do
  use ExUnit.Case, async: true

  alias Preme.Engine
  alias Preme.Oracle.Setup
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    %{altar: game(store, "battlefield"), discard: game(store, "hand")}
  end

  test "an undone discard does not trigger Tinybones after the Altar shuffles the Colossus",
       %{altar: {state, ids}} do
    restored = cancel(state, ids, {:cast_spell, ids["spell"]}, ["cub", :altar])
    assert ids["cub"] in restored.zones[{:hand, :alice}]
    refute ids["colossus"] in restored.zones.battlefield
    assert restored.players.alice.mana_pool.mana[:G] == 1

    ending = pass_round(restored)
    assert ending.step == :end_step
    resolved = if ending.zones.stack == [], do: ending, else: pass_round(ending)
    assert resolved.players.bob.life == 20
    assert resolved.zones[{:hand, :bob}] == []
    assert ending.zones.stack == []
    assert restored.turn_history.cards_discarded == %{}
  end

  test "CR 734.1 cancellation matches the turn history of activating only retained sources",
       ctx do
    :rand.seed(:exsss, {174, 734, 1})

    # Shuffling the Colossus makes either a sacrifice or a discard irreversible.
    # In the latter case the retained activation increments the same discard count.
    for {kept, {state, ids}} <- [{:altar, ctx.altar}, {"colossus", ctx.discard}],
        prior <- [[], ["prior"], [:prior_land], ["prior", :prior_land]] do
      start = activate_all(state, ids, prior)
      expected = activate_all(start, ids, [kept]).turn_history

      for action <- [{:cast_spell, ids["spell"]}, {:activate_ability, ids["tome"], {:line, 1}}],
          _ <- 1..3 do
        reversible = Enum.take_random(["cub", "second", :land], :rand.uniform(3))
        sources = Enum.shuffle([kept | reversible])
        actual = cancel(start, ids, action, sources).turn_history

        assert actual == expected,
               "prior #{inspect(prior)}, action #{inspect(action)}, sources #{inspect(sources)}"
      end
    end
  end

  defp game(store, zone) do
    colossus = %{"colossus" => "Darksteel Colossus"}

    setup = %{
      "turn" => %{"step" => "postcombat_main"},
      "alice" => %{
        "battlefield" => [
          %{"familiar" => "Skirge Familiar"},
          %{"altar" => "Phyrexian Altar"},
          %{"tome" => "Jayemdae Tome"},
          %{"prior_land" => "Grand Coliseum"},
          %{"land" => "Grand Coliseum"}
        ],
        "hand" => [
          %{"spell" => "Serra Angel"},
          %{"prior" => "Plains"},
          %{"cub" => "Bear Cub"},
          %{"second" => "Forest"}
        ]
      },
      "bob" => %{"battlefield" => ["Tinybones, Trinket Thief"], "library" => ["Island"]}
    }

    setup = update_in(setup, ["alice", zone], &[colossus | &1])
    {:ok, state, labels} = Setup.build(%{"setup" => setup}, store)

    ids =
      Map.new(labels, fn {name, entity} ->
        {name,
         Enum.find_value(state.objects, fn {oid, obj} -> if obj.entity_id == entity, do: oid end)}
      end)

    {state, ids}
  end

  defp pass_round(state) do
    Enum.reduce(state.turn_order, state, fn pid, acc ->
      {:ok, next, _} = Engine.handle_action(acc, pid, :pass_priority)
      next
    end)
  end

  defp cancel(state, ids, action, sources) do
    paying = state |> act(action) |> activate_all(ids, sources)
    assert paying.pending_prompt.kind == :pay_mana
    act(paying, {:respond, :cancel})
  end

  defp activate_all(state, ids, actions) do
    Enum.reduce(actions, state, &activate(&2, ids, &1))
  end

  defp activate(state, ids, :altar) do
    state
    |> act({:activate_mana_ability, ids["altar"], {:line, 1}})
    |> act({:respond, [ids["colossus"]]})
    |> act({:respond, :G})
  end

  defp activate(state, ids, land) when land in [:prior_land, :land] do
    state
    |> act({:activate_mana_ability, ids[Atom.to_string(land)], {:line, 3}})
    |> act({:respond, :W})
  end

  defp activate(state, ids, card) do
    state
    |> act({:activate_mana_ability, ids["familiar"], {:line, 2}})
    |> act({:respond, [ids[card]]})
  end

  defp act(state, action) do
    case Engine.handle_action(state, :alice, action) do
      {:ok, next, _} -> next
      {:awaiting_input, :alice, _, next, _} -> next
      {:error, reason} -> flunk("#{inspect(action)} failed: #{inspect(reason)}")
    end
  end
end
