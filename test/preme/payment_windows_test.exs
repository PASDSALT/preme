defmodule Preme.PaymentWindowsTest do
  use ExUnit.Case, async: false

  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.ManaPool
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp setup_map(spell, sources, life) do
    %{
      "alice" => %{"life" => life, "hand" => [%{"spell" => spell}], "battlefield" => sources},
      "bob" => %{}
    }
  end

  defp scenario(store, setup, steps) do
    Runner.run_scenario(
      %{"id" => "payment-window", "setup" => setup, "steps" => steps},
      "test.yaml",
      store
    )
  end

  defp board(store, spell, sources, life \\ 20) do
    {:ok, state, _} = Setup.build(%{"setup" => setup_map(spell, sources, life)}, store, nil)
    state
  end

  defp oid(state, name) do
    Enum.find_value(state.objects, fn {id, obj} ->
      if match?(%{name: ^name}, obj.base) and obj.zone in [:battlefield, {:hand, :alice}] and
           not obj.tapped?,
         do: id
    end)
  end

  defp action(state, action), do: Engine.handle_action(state, :alice, action)

  defp pending(state, action, kind) do
    assert {:awaiting_input, :alice, %{kind: ^kind}, next, _} = action(state, action)
    next
  end

  defp cast(state, spell, using \\ :normal), do: {:cast_spell, oid(state, spell), %{using: using}}

  defp mana(state, name) do
    id = oid(state, name)
    ab = Enum.find(Characteristics.get!(state, id).abilities, &Characteristics.mana_ability?/1)
    {:activate_mana_ability, id, ab.id}
  end

  defp tap_source(state, name), do: pending(state, mana(state, name), :pay_mana)

  test "pure taps cannot supply a missing additional resource", %{store: store} do
    for {spell, land} <- [
          {"Arbiter of Woe", "Swamp"},
          {"Skaab Goliath", "Island"},
          {"Seize the Spoils", "Mountain"}
        ] do
      state = board(store, spell, List.duplicate(land, 8))
      pay = pending(state, cast(state, spell), :pay_mana)

      assert {:error, :unpayable_cost} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)

      refute cast(state, spell) in Engine.legal_actions(state, :alice)
    end
  end

  test "a life choice with many lands still requires life or a way to gain it", %{store: store} do
    sources = [
      "Bear Cub",
      "Anthem of Champions",
      "Swiftfoot Boots" | List.duplicate("Plains", 4) ++ List.duplicate("Swamp", 4)
    ]

    for {life, extra, can_pay} <- [
          {4, [], false},
          {4, ["Pristine Talisman"], true},
          {5, [], true}
        ] do
      state = board(store, "Final Payment", extra ++ sources, life)
      choice = pending(state, cast(state, "Final Payment"), :choose_additional_cost)
      assert Enum.any?(choice.pending_prompt.options.choices, &(&1.id == :pay_life)) == can_pay
    end
  end

  describe "D32 omitted pay" do
    for lands <- [["Crystal Grotto", "Plains"], ["Mana Confluence"], ["City of Brass"]] do
      test "legal and illegal cast with #{inspect(lands)}", %{store: store} do
        setup = setup_map("Giant Growth", [%{"bear" => "Grizzly Bears"} | unquote(lands)], 20)
        step = %{"cast" => %{"card" => "spell", "targets" => ["bear"]}}
        assert %{status: :fail, reason: reason} = scenario(store, setup, [%{"illegal" => step}])
        assert reason =~ "accepted"
        assert %{status: :pass} = scenario(store, setup, [step])
      end
    end

    test "X optional cost and its illegal trial", %{store: store} do
      setup =
        setup_map(
          "Bear Cub",
          ["Wildborn Preserver", %{"a" => "Forest"}, %{"b" => "Forest"}, "Mana Confluence"],
          20
        )

      steps = [
        %{"cast" => %{"card" => "spell", "pay" => ["a", "b"]}},
        %{"pass" => "alice"},
        %{"pass" => "bob"},
        %{"pass" => "alice"}
      ]

      pay = fn choices ->
        scenario(store, setup, steps ++ [%{"pass" => "bob", "choices" => %{"alice" => choices}}])
      end

      assert %{status: :pass} = pay.(%{"pay_cost" => 1})

      assert %{status: :fail, reason: reason} =
               pay.(%{"illegal" => %{"pay_cost" => 1}, "pay_cost" => false})

      assert reason =~ "accepted"
    end

    test "non-X ward uses an untapped land with a life cost", %{store: store} do
      setup = setup_map("Stab", [%{"s" => "Swamp"}, "Mana Confluence"], 20)
      setup = put_in(setup["bob"]["battlefield"], [%{"target" => "Cetacean Ops"}])

      steps = [
        %{"cast" => %{"card" => "spell", "targets" => ["target"], "pay" => ["s"]}},
        %{"pass" => "alice"},
        %{"pass" => "bob", "choices" => %{"alice" => %{"pay_cost" => true}}},
        %{"expect" => %{"alice" => %{"life" => 19}, "stack" => [%{"spell" => "spell"}]}}
      ]

      assert %{status: :pass} = scenario(store, setup, steps)
    end

    test "an activated ability can use a land with a life payment", %{store: store} do
      setup = setup_map("Bear Cub", [%{"dragon" => "Shivan Dragon"}, "Mana Confluence"], 20)
      step = %{"activate" => %{"card" => "dragon", "line" => 2}}

      assert %{status: :pass} =
               scenario(store, setup, [step, %{"expect" => %{"alice" => %{"life" => 19}}}])

      assert %{status: :fail, reason: reason} = scenario(store, setup, [%{"illegal" => step}])
      assert reason =~ "accepted"
    end

    test "a required convoke list leaves a colored cost payable with life", %{store: store} do
      setup =
        setup_map(
          "Stoke the Flames",
          [
            %{"g" => "Raging Goblin"},
            %{"a" => "Bear Cub"},
            %{"b" => "Bear Cub"},
            "Mana Confluence"
          ],
          20
        )

      step = %{"cast" => %{"card" => "spell", "targets" => ["bob"], "convoke" => ["a", "b", "g"]}}

      assert %{status: :pass} =
               scenario(store, setup, [
                 step,
                 %{"expect" => %{"alice" => %{"life" => 19}, "g" => %{"tapped" => true}}}
               ])
    end

    test "a filter cannot use a nested nonland activation", %{store: store} do
      setup =
        setup_map("Giant Growth", [%{"bear" => "Bear Cub"}, "Crystal Grotto", "Mind Stone"], 20)

      step = %{"cast" => %{"card" => "spell", "targets" => ["bear"]}}
      assert %{status: :pass} = scenario(store, setup, [%{"illegal" => step}])
    end

    test "no nonland, tapped source, unpaid filter or explicit empty payment", %{store: store} do
      for {lands, extra} <- [
            {["Llanowar Elves"], %{}},
            {[%{"card" => "Mana Confluence", "tapped" => true}], %{}},
            {["Crystal Grotto"], %{}},
            {["Mana Confluence"], %{"pay" => []}}
          ] do
        setup = setup_map("Giant Growth", [%{"bear" => "Bear Cub"} | lands], 20)

        assert %{status: :pass} =
                 scenario(store, setup, [
                   %{
                     "illegal" => %{
                       "cast" => Map.merge(extra, %{"card" => "spell", "targets" => ["bear"]})
                     }
                   }
                 ])
      end
    end
  end

  describe "D35 additional cost choices" do
    for {life, talismans} <- [{2, 2}, {1, 3}, {3, 0}] do
      test "announce life at #{life} with #{talismans} mana abilities gaining life", %{
        store: store
      } do
        artifacts = List.duplicate("Pristine Talisman", unquote(talismans))
        sources = ["Swamp", "Bear Cub" | if(artifacts == [], do: ["Wastes"], else: artifacts)]
        state = board(store, "Bitter Triumph", sources, unquote(life))
        spell = cast(state, "Bitter Triumph")
        choice = pending(state, spell, :choose_additional_cost)
        target = pending(choice, {:respond, :pay_life}, :choose_targets)
        pay = pending(target, {:respond, [{:object, oid(state, "Bear Cub")}]}, :pay_mana)
        ready = Enum.reduce(artifacts, pay, &tap_source(&2, &1)) |> tap_source("Swamp")
        ready = if artifacts == [], do: tap_source(ready, "Wastes"), else: ready
        assert {:ok, paid, _} = action(ready, {:respond, %{pay: %{B: 1, C: 1}}})
        assert paid.players.alice.life == unquote(life + talismans - 3)
        assert spell in Engine.legal_actions(state, :alice)
      end
    end

    test "the additional cost can be supplied with the full mana cost floating", %{store: store} do
      state = board(store, "Bitter Triumph", ["Pristine Talisman", "Bear Cub"], 2)
      state = update_in(state.players.alice.mana_pool, &ManaPool.add(&1, :B, 2))
      assert cast(state, "Bitter Triumph") in Engine.legal_actions(state, :alice)
    end

    test "both alternatives stay available when mana can fund the life choice", %{store: store} do
      state =
        board(
          store,
          "Final Payment",
          ["Pristine Talisman", "Pristine Talisman", "Swamp", "Plains", "Bear Cub"],
          4
        )

      choice = pending(state, cast(state, "Final Payment"), :choose_additional_cost)

      assert Enum.sort(Enum.map(choice.pending_prompt.options.choices, & &1.id)) == [
               :pay_life,
               :sacrifice
             ]

      pending(choice, {:respond, :pay_life}, :choose_targets)
    end

    test "announcing life does not waive payment when the player skips the gain", %{store: store} do
      state =
        board(store, "Bitter Triumph", ["Pristine Talisman", "Bear Cub", "Swamp", "Swamp"], 2)

      choice = pending(state, cast(state, "Bitter Triumph"), :choose_additional_cost)
      target = pending(choice, {:respond, :pay_life}, :choose_targets)
      pay = pending(target, {:respond, [{:object, oid(state, "Bear Cub")}]}, :pay_mana)
      ready = pay |> tap_source("Swamp") |> tap_source("Swamp")
      assert {:error, :unpayable_cost} = action(ready, {:respond, %{pay: %{B: 2}}})
    end

    test "insufficient life without a source remains illegal", %{store: store} do
      state = board(store, "Bitter Triumph", ["Swamp", "Swamp", "Bear Cub"], 2)
      refute cast(state, "Bitter Triumph") in Engine.legal_actions(state, :alice)
    end
  end

  describe "D36 locked total" do
    for {source, n} <- [{"Blood Pet", 1}, {"Wild Cantor", 1}, {"Blood Pet", 2}] do
      test "free cast with #{n} tax and #{source}", %{store: store} do
        sources =
          ["Omniscience", unquote(source)] ++
            List.duplicate("Sphere of Resistance", unquote(n)) ++
            List.duplicate("Swamp", unquote(n - 1))

        state = board(store, "Cobbled Lancer", sources)
        spell = cast(state, "Cobbled Lancer", :without_paying)
        pay = pending(state, spell, :pay_mana)
        assert pay.pending_prompt.options.cost == %{generic: unquote(n)}

        assert {:ok, _,
                {:awaiting_input, :alice,
                 %{kind: :pay_cost_objects, options: %{candidates: [id]}}, exile, _}} =
                 PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)

        assert exile.objects[id].base.name == unquote(source)
        assert {:ok, _, _} = action(exile, {:respond, [id]})
        assert spell in Engine.legal_actions(state, :alice)
      end
    end

    test "a noncreature tax opens a window after target selection", %{store: store} do
      state =
        board(store, "Weigh Down", [
          "Omniscience",
          "Thalia, Guardian of Thraben",
          "Blood Pet",
          "Bear Cub"
        ])

      spell = cast(state, "Weigh Down", :without_paying)
      target = pending(state, spell, :choose_targets)
      pay = pending(target, {:respond, [{:object, oid(state, "Bear Cub")}]}, :pay_mana)
      assert pay.pending_prompt.options.cost == %{generic: 1}
      ready = tap_source(pay, "Blood Pet")
      exile = pending(ready, {:respond, %{pay: %{B: 1}}}, :pay_cost_objects)
      assert [id] = exile.pending_prompt.options.candidates
      assert exile.objects[id].base.name == "Blood Pet"
      assert {:ok, _, _} = action(exile, {:respond, [id]})
      assert spell in Engine.legal_actions(state, :alice)
    end

    test "without a tax, no target can supply the missing additional cost", %{store: store} do
      state = board(store, "Weigh Down", ["Omniscience", "Blood Pet", "Bear Cub"])
      assert {:error, :unpayable_cost} = action(state, cast(state, "Weigh Down", :without_paying))
    end

    test "no tax gives no window and an unrelated mana source cannot pay exile", %{store: store} do
      for sources <- [["Blood Pet"], ["Sphere of Resistance", "Swamp"]] do
        state = board(store, "Cobbled Lancer", ["Omniscience" | sources])

        refute cast(state, "Cobbled Lancer", :without_paying) in Engine.legal_actions(
                 state,
                 :alice
               )
      end
    end
  end

  defp floating(store, spell, sources) do
    state = board(store, spell, sources)

    mana_sources = Enum.filter(sources, &(&1 in ["Pyromancer's Goggles", "Mountain"]))

    Enum.reduce(mana_sources, state, fn name, st ->
      {:ok, next, _} = action(st, mana(st, name))
      next
    end)
  end

  describe "D63 automatic tag selection" do
    for spell <- ["Raging Goblin", "Adventuring Gear"] do
      test "preserve tagged red on #{spell}", %{store: store} do
        state = floating(store, unquote(spell), ["Pyromancer's Goggles", "Mountain"])
        pay = pending(state, cast(state, unquote(spell)), :pay_mana)

        assert {:ok, %{tags: [], unit_allocation: units}, verified} =
                 PaymentPlanner.plan_and_verify(pay, :alice)

        assert verified == action(pay, {:respond, %{pay: units, tags: []}})
        assert {:ok, paid, _} = action(pay, {:respond, :auto_pay})
        assert ManaPool.total(paid.players.alice.mana_pool) == 1
        assert [_] = ManaPool.tags(paid.players.alice.mana_pool)
        assert [_] = paid.delayed_triggers
      end
    end

    test "generic payment can preserve a tag by spending a different color", %{store: store} do
      for basic <- ["Forest", "Island", "Swamp", "Plains"] do
        state = floating(store, "Adventuring Gear", ["Pyromancer's Goggles", basic])
        {:ok, state, _} = action(state, mana(state, basic))
        pay = pending(state, cast(state, "Adventuring Gear"), :pay_mana)
        assert {:ok, paid, _} = action(pay, {:respond, :auto_pay})
        assert [_] = ManaPool.tags(paid.players.alice.mana_pool)
      end
    end

    test "optional X uses an untagged unit", %{store: store} do
      state =
        board(store, "Bear Cub", [
          "Pyromancer's Goggles",
          "Mountain",
          "Forest",
          "Forest",
          "Wildborn Preserver"
        ])

      pay = pending(state, cast(state, "Bear Cub"), :pay_mana)

      {:ok, cast, _} =
        action(tap_source(tap_source(pay, "Forest"), "Forest"), {:respond, :auto_pay})

      {:ok, passed, _} = action(cast, :pass_priority)
      {:ok, resolved, _} = Engine.handle_action(passed, :bob, :pass_priority)
      {:ok, red, _} = action(resolved, mana(resolved, "Pyromancer's Goggles"))
      {:ok, floating, _} = action(red, mana(red, "Mountain"))
      {:ok, passed, _} = action(floating, :pass_priority)

      {:awaiting_input, :alice, %{kind: :pay_optional_cost}, optional, _} =
        Engine.handle_action(passed, :bob, :pass_priority)

      assert {:ok, paid, _} = action(optional, {:respond, {:auto_pay_x, 1, :auto}})
      assert [_] = ManaPool.tags(paid.players.alice.mana_pool)
    end

    test "ability payment preserves a spell trigger", %{store: store} do
      state = floating(store, "Bear Cub", ["Pyromancer's Goggles", "Mountain", "Shivan Dragon"])
      id = oid(state, "Shivan Dragon")
      ab = Enum.find(Characteristics.get!(state, id).abilities, &(&1.kind == :activated))
      pay = pending(state, {:activate_ability, id, ab.id}, :pay_mana)
      assert {:ok, paid, _} = action(pay, {:respond, {:auto_pay, :lands_only}})
      assert [_] = ManaPool.tags(paid.players.alice.mana_pool)
    end

    test "a searched filter also keeps the delayed trigger", %{store: store} do
      state =
        floating(store, "Llanowar Elves", ["Pyromancer's Goggles", "Mountain", "Crystal Grotto"])

      pay = pending(state, cast(state, "Llanowar Elves"), :pay_mana)

      assert {:ok, plan, {:ok, paid, _}} =
               PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)

      assert [_] = ManaPool.tags(paid.players.alice.mana_pool)
      assert {:ok, ready, _} = PaymentPlanner.execute_plan(pay, :alice, plan)
      assert [_] = ManaPool.tags(ready.players.alice.mana_pool)
    end

    test "matching spell uses the tag", %{store: store} do
      state = floating(store, "Lightning Bolt", ["Pyromancer's Goggles", "Mountain"])
      target = pending(state, cast(state, "Lightning Bolt"), :choose_targets)
      pay = pending(target, {:respond, [{:player, :bob}]}, :pay_mana)
      assert {:ok, paid, _} = action(pay, {:respond, :auto_pay})
      assert [] = ManaPool.tags(paid.players.alice.mana_pool)
      assert length(Preme.Zones.ids(paid, :stack)) == 2
    end

    test "the only available unit can still pay", %{store: store} do
      state = floating(store, "Raging Goblin", ["Pyromancer's Goggles"])
      pay = pending(state, cast(state, "Raging Goblin"), :pay_mana)
      assert {:ok, paid, _} = action(pay, {:respond, :auto_pay})
      assert ManaPool.total(paid.players.alice.mana_pool) == 0
    end
  end
end
