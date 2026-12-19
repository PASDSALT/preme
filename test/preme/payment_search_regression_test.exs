defmodule Preme.PaymentSearchRegressionTest do
  use ExUnit.Case, async: false

  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.ManaPool
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp scenario(store, alice, steps) do
    scenario = %{
      "id" => "payment",
      "setup" => %{"alice" => alice, "bob" => %{}},
      "steps" => steps
    }

    assert %{status: :pass} = Runner.run_scenario(scenario, "test.yaml", store)
  end

  defp board(store, spell, sources, extra \\ %{}) do
    alice = Map.merge(%{"hand" => [spell], "battlefield" => sources}, extra)
    {:ok, state, _} = Setup.build(%{"setup" => %{"alice" => alice, "bob" => %{}}}, store)
    state
  end

  defp oid(state, name) do
    Enum.find_value(state.objects, fn {id, obj} -> obj.base.name == name && id end)
  end

  defp cast(state, spell) do
    {:awaiting_input, :alice, _, pay, _} =
      Engine.handle_action(state, :alice, {:cast_spell, oid(state, spell)})

    pay
  end

  defp float(state, type, count),
    do: update_in(state.players.alice.mana_pool, &ManaPool.add(&1, type, count))

  for {name, line, targets} <- [
        {"Goblin Firebomb", 2, ["cub"]},
        {"Staff of Domination", 5, []},
        {"Mind Stone", 2, []}
      ] do
    test "pure taps cannot repair #{name}'s tap cost", %{store: store} do
      source = %{"card" => unquote(name), "tapped" => true}

      alice = %{
        "battlefield" => [
          %{"source" => source},
          %{"cub" => "Bear Cub"} | List.duplicate("Mountain", 7)
        ]
      }

      step = %{
        "activate" => %{
          "card" => "source",
          "line" => unquote(line),
          "targets" => unquote(targets)
        }
      }

      scenario(store, alice, [%{"illegal" => step}])
    end
  end

  for n <- [5, 6] do
    test "a graveyard cast needs six counters with #{n} available", %{store: store} do
      cub = %{"card" => "Bear Cub", "counters" => %{"+1/+1" => unquote(n)}}

      alice = %{
        "battlefield" => [
          cub,
          "Ajani, Caller of the Pride",
          %{"card" => "Fishing Pole", "counters" => %{"bait" => 3}} | List.duplicate("Forest", 6)
        ],
        "graveyard" => [%{"spell" => "Quilled Greatwurm"}]
      }

      step = %{"cast" => %{"card" => "spell"}}
      scenario(store, alice, [if(unquote(n) == 5, do: %{"illegal" => step}, else: step)])
    end
  end

  test "a mana tap can satisfy a predicate requiring a tapped permanent", %{store: store} do
    state = board(store, "Bear Cub", ["Mind Stone", "Forest"])
    id = oid(state, "Mind Stone")

    state =
      update_in(state.objects[id].base.abilities, fn [mana, other] ->
        [mana, %{other | cost: [{:mana, %{G: 1}}, {:sacrifice, :tapped, 1}]}]
      end)

    assert {:awaiting_input, :alice, _, pay, _} =
             Engine.handle_action(state, :alice, {:activate_ability, id, {:line, 2}})

    assert {:ok, %{activations: [_]}} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
  end

  test "mana taps cannot supply the energy for an optional payment", %{store: store} do
    state = board(store, "Mind Stone", List.duplicate("Forest", 7))
    costs = [{:mana, %{generic: 1}}, {:pay_energy, 1}]
    branch = %{if_paid: {:add_mana, :G, 2}, if_not_paid: nil}
    effect = {:may_pay_cost, :controller, costs, branch}
    assert {:awaiting_input, :alice, _, pay, _} = VM.run(state, effect, %{controller_id: :alice})

    assert {:error, :insufficient_energy} =
             PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 0)
  end

  for {returned, spell} <- [
        {"Bear Cub", "Juggernaut"},
        {"Blood Pet", "Darksteel Ingot"},
        {"Memnite", "Dragon Engine"}
      ] do
    test "CR 610.3 returning #{returned} funds #{spell}", %{store: store} do
      state =
        board(store, unquote(spell), ["Werefox Bodyguard", "Ashnod's Altar"], %{
          "exile" => [unquote(returned)]
        })

      link = %{
        source_object_id: oid(state, "Werefox Bodyguard"),
        exiled_object_id: oid(state, unquote(returned))
      }

      pay = cast(%{state | exile_links: [link]}, unquote(spell))

      assert {:ok, %{activations: [_, _]}, {:ok, _, _}} =
               PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)
    end
  end

  test "a returning creature can convoke without activating a mana ability", %{store: store} do
    state =
      board(store, "Referee Squad", ["Werefox Bodyguard", "Ashnod's Altar"], %{
        "exile" => ["Aegis Turtle"]
      })

    link = %{
      source_object_id: oid(state, "Werefox Bodyguard"),
      exiled_object_id: oid(state, "Aegis Turtle")
    }

    pay = cast(%{state | exile_links: [link]}, "Referee Squad")

    assert {:ok, %{convoke: [id], activations: [_]}, {:ok, paid, _}} =
             PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)

    assert paid.objects[id].tapped?
  end

  test "the supply can grow when a mana effect makes a token", %{store: store} do
    state = board(store, "Juggernaut", ["Mind Stone", "Bear Cub", "Ashnod's Altar"])

    copy =
      {:create_token, :controller,
       {:copy_of, {:objects_in, :battlefield, {:type, :creature}}, %{}}, 1, %{}}

    state =
      update_in(state.objects[oid(state, "Mind Stone")].base.abilities, fn [mana | _] ->
        [%{mana | effect: {:seq, [mana.effect, copy]}}]
      end)

    pay = cast(state, "Juggernaut")

    assert {:ok, %{activations: [_, _, _]}} =
             PaymentPlanner.plan(pay, :alice, sources: :all_sources)
  end

  test "a departure can give back control of a source", %{store: store} do
    state = board(store, "Bear Cub", ["Blood Pet", "Forest"])

    static = %{
      kind: :static,
      id: {:line, 2},
      line: 2,
      source_zones: [:battlefield],
      filter: {:type, :land},
      modifications: [{:layer2, {:set_controller, {:player, :bob}}}]
    }

    state = update_in(state.objects[oid(state, "Blood Pet")].base.abilities, &[static | &1])
    assert Characteristics.get!(state, oid(state, "Forest")).controller_id == :bob
    pay = cast(state, "Bear Cub")
    assert {:ok, %{activations: [_, _]}} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
  end

  test "a lone sacrifice cannot be spent twice", %{store: store} do
    pay =
      board(store, "Juggernaut", ["Werefox Bodyguard", "Ashnod's Altar"]) |> cast("Juggernaut")

    assert {:error, :cannot_pay} =
             PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 0)
  end

  for {spell, keyword, helper, lands} <- [
        {"Referee Squad", "convoke", "Bear Cub", ["Island", "Island"]},
        {"Reverse Engineer", "improvise", "Memnite", List.duplicate("Island", 4)},
        {"Treasure Cruise", "delve", "Bear Cub", List.duplicate("Island", 7)}
      ] do
    test "named #{keyword} avoids paying life", %{store: store} do
      helper = %{"helper" => unquote(helper)}
      lands = [%{"pain" => "Mana Confluence"} | unquote(lands)]

      zones =
        if unquote(keyword) == "delve",
          do: %{"graveyard" => [helper], "battlefield" => lands},
          else: %{"battlefield" => [helper | lands]}

      alice = Map.merge(zones, %{"life" => 1, "hand" => [%{"spell" => unquote(spell)}]})

      scenario(store, alice, [
        %{"cast" => %{"card" => "spell", unquote(keyword) => ["helper"]}},
        %{"expect" => %{"alice" => %{"life" => 1}, "pain" => %{"tapped" => false}}}
      ])
    end
  end

  for source <- ["Llanowar Elves", "Forest", "Mountain"] do
    test "named convoke uses floating mana from #{source}", %{store: store} do
      alice = %{
        "hand" => [%{"spell" => "Referee Squad"}],
        "battlefield" => [
          %{"cub" => "Bear Cub"},
          %{"source" => unquote(source)},
          "Azorius Chancery"
        ]
      }

      scenario(store, alice, [
        %{"activate" => %{"card" => "source", "line" => 1}},
        %{"cast" => %{"card" => "spell", "convoke" => ["cub"]}},
        %{"expect" => %{"alice" => %{"mana_pool" => %{"W" => 1}}}}
      ])
    end
  end

  test "improvise keeps the starting pool preference with two bundles", %{store: store} do
    alice = %{
      "hand" => [%{"spell" => "Reverse Engineer"}],
      "battlefield" => [
        %{"helper" => "Memnite"},
        %{"source" => "Forest"},
        "Azorius Chancery",
        "Azorius Chancery"
      ]
    }

    scenario(store, alice, [
      %{"activate" => %{"card" => "source", "line" => 1}},
      %{"cast" => %{"card" => "spell", "improvise" => ["helper"]}},
      %{"expect" => %{"alice" => %{"mana_pool" => %{"W" => 1}}}}
    ])
  end

  test "explicit helper payments still choose the named land", %{store: store} do
    alice = %{
      "hand" => [%{"spell" => "Referee Squad"}],
      "battlefield" => [
        %{"cub" => "Bear Cub"},
        %{"tomb" => "Ancient Tomb"},
        %{"blue" => "Island"},
        "Island"
      ]
    }

    scenario(store, alice, [
      %{"cast" => %{"card" => "spell", "convoke" => ["cub"], "pay" => ["tomb", "blue"]}},
      %{"expect" => %{"alice" => %{"life" => 18}, "tomb" => %{"tapped" => true}}}
    ])
  end

  test "X bounds leave unmodeled convoke open", %{store: store} do
    spell = "Worldsoul Colossus"
    state = board(store, spell, ["Bear Cub", "Savannah Lions", "Memnite"])
    choice = cast(state, spell)
    assert choice.pending_prompt.kind == :choose_x

    assert {:error, {:unsure, _}} =
             PaymentPlanner.max_payable_x(choice, :alice, %{X: 1, G: 1, W: 1})

    assert {:awaiting_input, _, _, pay, _} = Engine.handle_action(choice, :alice, {:respond, 1})
    assert {:ok, %{convoke: [_, _, _]}} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
  end

  for {sources, expected} <- [
        {["Vizier of the Menagerie"], {:ok, 1, %{exact?: true}}},
        {[], {:error, :cannot_pay}}
      ] do
    test "X spending permission with #{inspect(sources)}", %{store: store} do
      spell = "Shivan Devastator"
      choice = board(store, spell, unquote(sources)) |> float(:B, 2) |> cast(spell)

      for cost <- [%{X: 1, R: 1}, fn x -> %{generic: x, R: 1} end] do
        assert PaymentPlanner.max_payable_x(choice, :alice, cost, max: 3) ==
                 unquote(Macro.escape(expected))
      end
    end
  end

  test "granted improvise prevents an exact X ceiling", %{store: store} do
    choice =
      board(store, "Shivan Devastator", ["Inspiring Statuary"])
      |> float(:R, 1)
      |> cast("Shivan Devastator")

    assert {:ok, 0, %{exact?: false}} =
             PaymentPlanner.max_payable_x(choice, :alice, %{X: 1, R: 1})
  end

  @signets [
    "Azorius Signet",
    "Dimir Signet",
    "Boros Signet",
    "Gruul Signet",
    "Simic Signet",
    "Izzet Signet"
  ]
  for {spell, restricted} <- [{"Mind Stone", false}, {"Bear Cub", true}, {"Juggernaut", true}] do
    test "no first filter for #{spell}", %{store: store} do
      state = board(store, unquote(spell), [%{"card" => "Forest", "tapped" => true} | @signets])

      state =
        if unquote(restricted),
          do:
            update_in(
              state.players.alice.mana_pool,
              &ManaPool.add_restricted(&1, :G, %{spell: :any})
            ),
          else: state

      pay = cast(state, unquote(spell))
      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
    end
  end

  test "a summoning-sick creature cannot start a filter chain", %{store: store} do
    state = board(store, "Mind Stone", [%{"card" => "Llanowar Elves", "sick" => true} | @signets])
    pay = cast(state, "Mind Stone")
    assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
  end

  test "filters need a usable color, even with enough total mana", %{store: store} do
    state = board(store, "Mind Stone", @signets)

    state =
      Enum.reduce(@signets, state, fn name, st ->
        update_in(st.objects[oid(st, name)].base.abilities, fn [ab] ->
          [%{ab | cost: [:tap, {:mana, %{U: 1}}]}]
        end)
      end)

    for {color, expected} <- [{:G, :error}, {:U, :ok}] do
      pay = state |> float(color, 1) |> cast("Mind Stone")
      assert {^expected, result} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
      if expected == :error, do: assert(result == :cannot_pay)
    end
  end

  test "a single available mana starts the chain", %{store: store} do
    pay = board(store, "Mind Stone", @signets) |> float(:C, 1) |> cast("Mind Stone")
    assert {:ok, _} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
  end

  for {spell, source, mana, expected} <- [
        {"Dragon Engine", "Lapis Orb of Dragonkind", [], %{C: 2, U: 1}},
        {"Firespitter Whelp", "Lapis Orb of Dragonkind", [:R], %{C: 1, R: 1, U: 1}},
        {"Dragon Engine", "Carnelian Orb of Dragonkind", [], %{C: 2, R: 1}},
        {"Darksteel Ingot", "Lapis Orb of Dragonkind", [], %{C: 3}}
      ] do
    test "bonus from #{source} on #{spell}", %{store: store} do
      state = board(store, unquote(spell), [unquote(source)])
      id = oid(state, unquote(source))
      ab = Enum.find(Characteristics.get!(state, id).abilities, &Characteristics.mana_ability?/1)
      {:ok, state, _} = Engine.handle_action(state, :alice, {:activate_mana_ability, id, ab.id})
      state = Enum.reduce(unquote(mana), state, &float(&2, &1, 1))
      pay = state |> float(:C, 3) |> cast(unquote(spell))
      assert {:ok, plan} = PaymentPlanner.plan(pay, :alice)
      assert plan.allocation == unquote(Macro.escape(expected))
    end
  end

  test "save the matching bonus for the spell when a filter must be paid first", %{store: store} do
    state = board(store, "Firespitter Whelp", ["Lapis Orb of Dragonkind", "Shimmering Grotto"])
    source = oid(state, "Lapis Orb of Dragonkind")

    {:ok, state, _} =
      Engine.handle_action(state, :alice, {:activate_mana_ability, source, {:line, 1}})

    pay = state |> float(:C, 2) |> cast("Firespitter Whelp")

    assert {:ok, plan, {:ok, paid, _}} =
             PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)

    assert plan.allocation == %{C: 1, U: 1, R: 1}
    assert length(paid.zones.stack) == 2
  end

  test "damage from the final mana ability precedes spending", %{store: store} do
    pay = board(store, "Mind Stone", ["Ancient Tomb"]) |> cast("Mind Stone")
    assert {:ok, _, result} = PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)
    assert {:fail, _} = Checks.verify_lands_only_payment_events(pay, :alice, result)
  end

  test "the spend ends the check even after a filter", %{store: store} do
    state = board(store, "Mind Stone", ["Forest"])
    made = %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1}
    spent = %Events.SpendMana{player_id: :alice, allocation: %{G: 1}}

    for event <- [
          %Events.LifeChange{player_id: :alice, delta: -1, new_life: 19},
          %Events.RemoveCounter{object_id: oid(state, "Forest"), kind: "charge"}
        ] do
      assert :ok =
               Checks.verify_lands_only_payment_events(
                 state,
                 :alice,
                 {:ok, state, [made, spent, event]}
               )

      assert {:fail, _} =
               Checks.verify_lands_only_payment_events(
                 state,
                 :alice,
                 {:ok, state, [made, spent, made, event, spent]}
               )
    end
  end
end
