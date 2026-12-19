defmodule Preme.PlannerReviewFixesTest do
  @moduledoc """
  Reviewers' findings on the rebuilt payment planner and the rules added with it: floating
  mana, paying 0 life, the adapter's checks, what a concession and a cancellation leave
  behind, and battles. The solver's own tests are in `Preme.PaymentPlannerPolicyTest`.
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.CombatState
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.ManaPool
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.RulesText
  alias Preme.TargetSpec
  alias Preme.Templates.Loader
  alias Preme.Templates.PoolCoverage
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  # --- Helpers ---

  defp with_cards(store, cards) do
    Enum.reduce(cards, store, fn defn, acc ->
      %{
        acc
        | by_name: Map.put(acc.by_name, defn.name, defn),
          by_oracle_id: Map.put(acc.by_oracle_id, defn.oracle_id, defn)
      }
    end)
  end

  defp card(name, types, opts) do
    struct!(
      %CardDefinition{
        oracle_id: "review-#{name}",
        name: name,
        layout: "normal",
        types: types,
        mana_cost: %{},
        mana_value: 0,
        colors: [],
        abilities: [],
        supported?: true
      },
      opts
    )
  end

  defp run(store, scenario) do
    Runner.run_scenario(Map.put_new(scenario, "id", "review"), "test.yaml", store)
  end

  defp ids(state, labels) do
    by_entity = Map.new(state.objects, fn {oid, obj} -> {obj.entity_id, oid} end)
    Map.new(labels, fn {name, eid} -> {name, by_entity[eid]} end)
  end

  defp game(store, setup) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup}, store, nil)
    {state, ids(state, labels)}
  end

  # Alice, Bob and Carol; `zones` gives each player's `%{label => card name}` by zone.
  defp three_players(store, players, opts \\ []) do
    entries = fn cards ->
      for {label, name} <- cards,
          do: %{label: Atom.to_string(label), card_def: Map.fetch!(store.by_name, name)}
    end

    specs =
      for pid <- [:alice, :bob, :carol], into: %{} do
        {pid, Map.new(players[pid] || [], fn {zone, cards} -> {zone, entries.(cards)} end)}
      end

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: opts[:step] || :precombat_main,
        players: specs
      })

    {state, Map.new(ids(state, labels), fn {k, oid} -> {String.to_atom(k), oid} end)}
  end

  defp act(state, pid \\ :alice, action) do
    case Engine.handle_action(state, pid, action) do
      {:ok, next, _} -> next
      {:awaiting_input, _, _, next, _} -> next
      {:error, reason} -> flunk("#{inspect(action)} failed: #{inspect(reason)}")
    end
  end

  defp floating(state, type, n \\ 1) do
    update_in(state.players.alice.mana_pool, &ManaPool.add(&1, type, n))
  end

  defp put_in_life(state, life), do: put_in(state.players.alice.life, life)

  # A permanent turned face down whose hidden face has a morph ability.
  defp with_morph(state, oid, kind, cost) do
    morph = %{id: {:line, 9}, line: 9, kind: :morph, cost: cost, megamorph?: false}

    update_in(state.objects[oid], fn obj ->
      %{
        obj
        | base: %{obj.base | abilities: [morph | obj.base.abilities]},
          face_down?: true,
          meta: %{obj.meta | face_down_kind: kind}
      }
    end)
  end

  defp pool(state), do: ManaPool.non_zero_map(state.players.alice.mana_pool)

  # --- 1. Floating mana ---

  describe "automatic payment with floating mana" do
    defp auto_paid(store, battlefield, spell, mana) do
      {state, ids} =
        game(store, %{
          "alice" => %{"battlefield" => battlefield, "hand" => [%{"spell" => spell}]},
          "bob" => %{}
        })

      state = Enum.reduce(mana, state, fn type, acc -> floating(acc, type) end)
      paying = act(state, {:cast_spell, ids["spell"]})
      paid = act(paying, {:respond, :auto_pay})

      tapped = for {name, oid} <- ids, name != "spell", paid.objects[oid].tapped?, do: name
      {Enum.sort(tapped), pool(paid)}
    end

    test "no permanent is used only to spend it", %{store: store} do
      board = [%{"plains" => "Plains"}, %{"prism" => "Prophetic Prism"}]
      assert {["plains"], %{G: 1}} = auto_paid(store, board, "Savannah Lions", [:G])

      # With every source allowed, the planner looks at the filter too and still leaves it.
      {state, ids} =
        game(store, %{
          "alice" => %{"battlefield" => board, "hand" => [%{"spell" => "Savannah Lions"}]},
          "bob" => %{}
        })

      paying = state |> floating(:G) |> act({:cast_spell, ids["spell"]})
      plains = ids["plains"]

      assert {:ok, %{activations: [{^plains, _, _}], allocation: %{W: 1}}} =
               PaymentPlanner.plan(paying, :alice, sources: :all_sources)
    end

    test "it is spent before the mana that the same lands make", %{store: store} do
      five = [%{"card" => "Wastes", "count" => 4, "tapped" => true}]
      temple = [%{"temple" => "Temple of the False God"} | five]
      assert {["temple"], %{C: 1}} = auto_paid(store, temple, "Mind Stone", [:G])

      commons = [%{"commons" => "Guildless Commons"}]
      assert {["commons"], %{C: 1}} = auto_paid(store, commons, "Mind Stone", [:G])
    end
  end

  # --- 3. Paying 0 life ---

  describe "CR 119.4b: a player can always pay 0 life" do
    test "the bound of X at a negative life total", %{store: store} do
      {state, _} =
        game(store, %{
          "alice" => %{"battlefield" => [%{"angel" => "Platinum Angel"}]},
          "bob" => %{}
        })

      for life <- [-3, 0] do
        low =
          state |> floating(:C, 2) |> put_in_life(life)

        assert {:ok, 2, %{exact?: true}} = PaymentPlanner.max_payable_x(low, :alice, %{X: 1})

        assert {:ok, 2, _} =
                 PaymentPlanner.max_payable_x(low, :alice, &%{generic: &1}, max: 2, life_cost: 0)

        assert {:error, :cannot_pay} =
                 PaymentPlanner.max_payable_x(low, :alice, %{X: 1}, life_cost: 1)
      end
    end

    test "a special action whose other costs have no life in them", %{store: store} do
      {state, ids} =
        game(store, %{
          "alice" => %{
            "battlefield" => [%{"angel" => "Platinum Angel"}, %{"bear" => "Grizzly Bears"}],
            "hand" => [%{"card" => "Forest"}]
          },
          "bob" => %{}
        })

      bear = ids["bear"]
      face_up = {:special_action, bear, :turn_face_up, %{using: :morph}}

      for {cost, life, allowed?} <- [
            {[{:discard, :card, 1}], -3, true},
            {[{:discard, :card, 1}], 20, true},
            {[{:discard, :card, 1}, {:pay_life, 2}], -3, false},
            {[{:discard, :card, 1}, {:pay_life, 2}], 1, false},
            {[{:discard, :card, 1}, {:pay_life, 2}], 2, true}
          ] do
        hidden = state |> with_morph(bear, :morph, cost) |> put_in_life(life)
        assert face_up in Engine.legal_actions(hidden, :alice) == allowed?

        result = Engine.handle_action(hidden, :alice, {:special_action, bear, :turn_face_up})

        assert match?({:awaiting_input, :alice, %{kind: :pay_cost_objects}, _, _}, result) ==
                 allowed?
      end
    end
  end

  # --- 5. The adapter's checks ---

  describe "a bare illegal special action" do
    # A manifested creature card with morph can be turned face up for either cost (CR 701.40c).
    defp manifested(store, kind) do
      {state, ids} =
        game(store, %{
          "alice" => %{
            "battlefield" => [
              %{"card" => "Forest", "count" => 2},
              %{"card" => "Mountain", "count" => 2},
              %{"bear" => "Grizzly Bears"}
            ]
          },
          "bob" => %{}
        })

      oid = ids["bear"]
      {with_morph(state, oid, kind, [{:mana, %{R: 1}}]), oid}
    end

    defp bare(state, oid, action, using) do
      spec = %{"card" => "bear", "action" => Atom.to_string(action)}
      spec = if using, do: Map.put(spec, "using", Atom.to_string(using)), else: spec
      info = %{oid: oid, action: action, using: using}
      Checks.assert_bare_illegal_unlisted(state, :alice, "special", info, spec, nil)
    end

    test "fails when the list holds any way to take it", %{store: store} do
      {two_ways, oid} = manifested(store, :manifest)

      listed =
        for {:special_action, ^oid, _, _} = a <- Engine.legal_actions(two_ways, :alice), do: a

      assert length(listed) == 2

      assert {:fail, message} = bare(two_ways, oid, :turn_face_up, nil)
      assert message =~ "was listed"
      assert {:fail, _} = bare(two_ways, oid, :turn_face_up, :morph)
      assert {:fail, _} = bare(two_ways, oid, :turn_face_up, :mana_cost)
      assert :ok = bare(two_ways, oid, :turn_face_up, :disguise)
      assert :ok = bare(two_ways, oid, :plot, nil)

      {one_way, oid} = manifested(store, :morph)
      assert {:fail, _} = bare(one_way, oid, :turn_face_up, nil)
      assert :ok = bare(one_way, oid, :turn_face_up, :mana_cost)

      # A step that is meant to work still has to name one of two costs.
      info = %{oid: oid, action: :turn_face_up}
      assert {:fail, _} = Checks.assert_legal_listed(two_ways, :alice, "special", info)
      assert :ok = Checks.assert_legal_listed(one_way, :alice, "special", info)
    end

    test "passes when the list holds none", %{store: store} do
      {state, ids} =
        game(store, %{"alice" => %{"battlefield" => [%{"bear" => "Grizzly Bears"}]}, "bob" => %{}})

      assert :ok = bare(state, ids["bear"], :turn_face_up, nil)
    end
  end

  describe "the lands-only check looks at the whole payment" do
    setup %{store: store} do
      {state, ids} =
        game(store, %{
          "alice" => %{
            "battlefield" => [
              %{"forest" => "Forest"},
              %{"grove" => "Shimmering Grotto"},
              %{"elf" => "Llanowar Elves"}
            ]
          },
          "bob" => %{}
        })

      made = fn oid ->
        [
          %Events.TapPermanent{object_id: oid, player_id: :alice},
          %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
          %Events.ActivateAbility{
            player_id: :alice,
            source_object_id: oid,
            ability_id: {:line, 1},
            stack_object_id: nil
          }
        ]
      end

      spent = [%Events.SpendMana{player_id: :alice, allocation: %{G: 1}}]
      %{state: state, ids: ids, made: made, spent: spent}
    end

    defp lands_only(state, evs, prompt) do
      result =
        if prompt, do: {:awaiting_input, :alice, prompt, state, evs}, else: {:ok, state, evs}

      Checks.verify_lands_only_payment_events(state, :alice, result)
    end

    test "past the mana that a filter land's own cost spends", ctx do
      %{state: state, ids: ids, made: made, spent: spent} = ctx
      filter = made.(ids["forest"]) ++ spent ++ made.(ids["grove"])
      life = %Events.LifeChange{player_id: :alice, delta: -1, new_life: 19, reason: :cost}

      for prompt <- [nil, %{kind: :pay_cost_objects}] do
        paid = if prompt, do: [], else: spent
        assert :ok = lands_only(state, filter ++ paid, prompt)

        for bad <- [made.(ids["elf"]), [life | made.(ids["forest"])]] do
          assert {:fail, message} = lands_only(state, filter ++ bad ++ paid, prompt)
          assert message =~ "lands_only payment violation"
        end
      end
    end

    test "but not at what follows the payment", ctx do
      %{state: state, ids: ids, made: made, spent: spent} = ctx
      # The ability's own {T} and a later loss of life are no part of paying the mana.
      own_tap = %Events.TapPermanent{object_id: ids["elf"], player_id: :alice}
      life = %Events.LifeChange{player_id: :alice, delta: -2, new_life: 18, reason: :effect}
      evs = made.(ids["forest"]) ++ [own_tap] ++ spent ++ [life]

      for prompt <- [nil, %{kind: :pay_cost_objects}, %{kind: :choose_mana}],
          do: assert(:ok = lands_only(state, evs, prompt))
    end
  end

  # --- 6. Conceding inside a nested mana payment ---

  describe "CR 800.4f, 608.2n: a spell whose question holds a mana ability finishes resolving" do
    # Alice casts a creature, Bob answers with a counterspell that asks her to pay.
    defp at_the_question(store, battlefield) do
      {state, ids} =
        three_players(store,
          alice: [battlefield: battlefield, hand: [bears: "Grizzly Bears"]],
          bob: [hand: [leak: "Mana Leak"], battlefield: [i1: "Island", i2: "Island"]],
          carol: []
        )

      state =
        state
        |> floating(:G, 2)
        |> act({:cast_spell, ids.bears})
        |> act({:respond, :auto_pay})
        |> act(:pass_priority)

      [bears] = state.zones.stack
      targeted = act(state, :bob, {:cast_spell, ids.leak})

      asked =
        targeted
        |> act(:bob, {:respond, {:object, bears}})
        |> act(:bob, {:respond, :auto_pay})
        |> act(:bob, :pass_priority)
        |> act(:carol, :pass_priority)
        |> act(:alice, :pass_priority)

      assert asked.pending_prompt.kind == :pay_optional_cost
      assert asked.pending_prompt.player_id == :alice
      {asked, ids}
    end

    defp assert_finished(left) do
      assert left.players.alice.lost?
      assert left.zones.stack == []
      assert left.pending_prompt == nil
      assert [spell] = left.zones[{:graveyard, :bob}]
      assert left.objects[spell].base.name == "Mana Leak"
      assert left.priority_player_id == :bob
      assert act(left, :bob, :pass_priority).priority_player_id == :carol
    end

    test "at the mana payment of a filter", %{store: store} do
      {asked, ids} = at_the_question(store, prism: "Prophetic Prism", forest: "Forest")
      paying = act(asked, {:activate_mana_ability, ids.prism, {:line, 2}})
      assert paying.pending_prompt.kind == :pay_mana
      paying |> act(:concede) |> assert_finished()
    end

    test "at the payment of a filter inside another filter's", %{store: store} do
      {asked, ids} =
        at_the_question(store, prism: "Prophetic Prism", grotto: "Shimmering Grotto")

      inner =
        asked
        |> act({:activate_mana_ability, ids.prism, {:line, 2}})
        |> act({:activate_mana_ability, ids.grotto, {:line, 2}})

      assert inner.pending_prompt.kind == :pay_mana
      inner |> act(:concede) |> assert_finished()
    end

    test "at the choice of what to sacrifice, and of how to pay a hybrid symbol", %{store: store} do
      gate =
        card("Hybrid Gate", [:artifact],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [{:mana, %{{:hybrid, :W, :U} => 1}}, :tap],
              targets: [],
              effect: {:add_mana, :W, 2}
            }
          ]
        )

      {asked, ids} =
        store
        |> with_cards([gate])
        |> at_the_question(altar: "Phyrexian Altar", gate: "Hybrid Gate", bear: "Bear Cub")

      sacrificing = act(asked, {:activate_mana_ability, ids.altar, {:line, 1}})
      assert sacrificing.pending_prompt.kind == :pay_cost_objects
      sacrificing |> act(:concede) |> assert_finished()

      hybrid = act(asked, {:activate_mana_ability, ids.gate, {:line, 1}})
      assert hybrid.pending_prompt.kind == :choose_hybrid
      hybrid |> act(:concede) |> assert_finished()
    end

    test "as it does at the question itself and at the choice of a color", %{store: store} do
      {asked, ids} = at_the_question(store, prism: "Prophetic Prism")
      asked |> act(:concede) |> assert_finished()

      choosing =
        asked
        |> floating(:C)
        |> act({:activate_mana_ability, ids.prism, {:line, 2}})
        |> act({:respond, %{pay: %{C: 1}}})

      assert choosing.pending_prompt.kind == :choose_mana
      choosing |> act(:concede) |> assert_finished()
    end

    test "a spell that was only being cast leaves with the player", %{store: store} do
      {state, ids} =
        three_players(store,
          alice: [battlefield: [prism: "Prophetic Prism"], hand: [bears: "Grizzly Bears"]]
        )

      left =
        state
        |> act({:cast_spell, ids.bears})
        |> act({:activate_mana_ability, ids.prism, {:line, 2}})
        |> act(:concede)

      assert left.zones.stack == []
      assert left.pending_prompt == nil
      assert left.priority_player_id == :bob
    end
  end

  # --- 7. Cancelling after a departure ---

  describe "an undone sacrifice after the attacked player has left" do
    defp attacking(store, target) do
      {state, ids} =
        three_players(
          store,
          [
            alice: [
              battlefield: [altar: "Phyrexian Altar", bear: "Bear Cub", elf: "Llanowar Elves"],
              hand: [spell: "Giant Growth"]
            ],
            bob: [battlefield: [walker: "Jace Beleren"]]
          ],
          step: :declare_blockers
        )

      state = put_in(state.objects[ids.walker].counters, %{"loyalty" => 3})
      target = if target == :walker, do: {:object, ids.walker}, else: target

      combat = %{
        CombatState.new()
        | attackers_declared?: true,
          any_attacker_declared?: true,
          attackers: %{ids.bear => target, ids.elf => {:player, :carol}},
          attacker_defenders: %{ids.bear => :bob, ids.elf => :carol}
      }

      {%{state | combat: combat}, ids}
    end

    defp sacrifice(state, ids) do
      state
      |> act({:cast_spell, ids.spell})
      |> act({:respond, {:object, ids.elf}})
      |> act({:activate_mana_ability, ids.altar, {:line, 1}})
      |> act({:respond, [ids.bear]})
    end

    for target <- [{:player, :bob}, :walker], leave_at <- [:payment, :color] do
      test "the attack on #{inspect(target)} isn't put back, leaving at the #{leave_at}",
           %{store: store} do
        {state, ids} = attacking(store, unquote(Macro.escape(target)))
        choosing = sacrifice(state, ids)
        refute Map.has_key?(choosing.combat.attackers, ids.bear)

        restored =
          case unquote(leave_at) do
            :payment ->
              choosing |> act({:respond, :R}) |> act(:bob, :concede) |> act({:respond, :cancel})

            :color ->
              choosing
              |> act(:bob, :concede)
              |> act({:respond, :cancel})
              |> act({:respond, :cancel})
          end

        # As if the creature had never left combat.
        assert restored.combat == act(state, :bob, :concede).combat
        assert restored.combat.attackers == %{ids.bear => nil, ids.elf => {:player, :carol}}
        assert restored.combat.attacker_defenders == %{ids.elf => :carol}
        assert ids.bear in restored.zones.battlefield
      end
    end

    test "the attack is put back if somebody else left, or nobody", %{store: store} do
      for target <- [{:player, :bob}, :walker] do
        {state, ids} = attacking(store, target)
        paying = state |> sacrifice(ids) |> act({:respond, :R})

        restored = paying |> act(:carol, :concede) |> act({:respond, :cancel})
        assert restored.combat == act(state, :carol, :concede).combat
        assert restored.combat.attacker_defenders == %{ids.bear => :bob}

        assert act(paying, {:respond, :cancel}).combat == state.combat
      end
    end
  end

  describe "cancelling the choice of how to play a land after a departure (CR 117.5)" do
    defp choosing_permission(store, bob, alice) do
      mine = [muldrotha: "Muldrotha, the Gravetide", crucible: "Crucible of Worlds"] ++ alice

      {state, ids} =
        three_players(store,
          alice: [battlefield: mine, graveyard: [land: "Plains"]],
          bob: [battlefield: bob]
        )

      {state, ids}
    end

    defp choose_and_cancel(state, ids, between) do
      choosing = act(state, {:play_land, ids.land})
      assert choosing.pending_prompt.kind == :choose_play_permission
      choosing |> between.() |> act({:respond, :cancel})
    end

    test "an Aura left on nothing is put into the graveyard", %{store: store} do
      {state, ids} = choosing_permission(store, [bear: "Bear Cub"], aura: "Pacifism")
      state = put_in(state.objects[ids.aura].attached_to, ids.bear)

      restored = choose_and_cancel(state, ids, &act(&1, :bob, :concede))

      refute ids.aura in restored.zones.battlefield
      assert length(restored.zones[{:graveyard, :alice}]) == 2
      assert restored.pending_prompt == nil
      assert restored.priority_player_id == :alice
      assert ids.land in restored.zones[{:graveyard, :alice}]
    end

    test "a creature that only the departed player's permanent kept alive dies", %{store: store} do
      {state, ids} = choosing_permission(store, [crusade: "Crusade"], lion: "Savannah Lions")
      state = put_in(state.objects[ids.lion].counters, %{"-1/-1" => 1})

      restored = choose_and_cancel(state, ids, &act(&1, :bob, :concede))
      refute ids.lion in restored.zones.battlefield
      assert restored.priority_player_id == :alice
    end

    test "without a departure the state is the one before the choice", %{store: store} do
      {state, ids} = choosing_permission(store, [bear: "Bear Cub"], aura: "Pacifism")
      state = put_in(state.objects[ids.aura].attached_to, ids.bear)
      restored = choose_and_cancel(state, ids, & &1)

      for key <- [:objects, :zones, :players, :priority_player_id, :pending_prompt],
          do: assert(Map.fetch!(restored, key) == Map.fetch!(state, key))
    end
  end

  # --- 8. Battles ---

  describe "CR 310.10: an Aura that is also a battle can't be attached" do
    defp aura(types, extra \\ []) do
      enchant = %{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}}
      name = "Aura " <> Enum.map_join(types, " ", &Atom.to_string/1)
      card(name, types, [subtypes: ["Aura"], abilities: [enchant]] ++ extra)
    end

    defp aura_board(store, defn, zone) do
      game(with_cards(store, [defn]), %{
        "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}], zone => [%{"aura" => defn.name}]},
        "bob" => %{}
      })
    end

    def settled(state, _ctx, events), do: {:ok, state, events}

    defp put_onto_battlefield(state, oid) do
      move = %Events.MoveZone{
        object_id: oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      }

      EventPipeline.apply_all_and_continue(state, [move], {__MODULE__, :settled, %{}})
    end

    test "cast as a spell, it goes to the graveyard without entering", %{store: store} do
      {state, ids} = aura_board(store, aura([:enchantment, :battle], defense: 3), "hand")

      {state, events} =
        Enum.reduce(
          [
            alice: {:cast_spell, ids["aura"]},
            alice: {:respond, {:object, ids["cub"]}},
            alice: :pass_priority,
            bob: :pass_priority
          ],
          {state, []},
          fn {pid, action}, {acc, evs} ->
            case Engine.handle_action(acc, pid, action) do
              {:ok, next, more} -> {next, evs ++ more}
              {:awaiting_input, _, _, next, more} -> {next, evs ++ more}
            end
          end
        )

      assert state.zones.battlefield == [ids["cub"]]
      assert [_] = state.zones[{:graveyard, :alice}]
      refute Enum.any?(events, &match?(%Events.MoveZone{to: :battlefield}, &1))
    end

    test "put onto the battlefield by an effect, it stays where it is", %{store: store} do
      {state, ids} = aura_board(store, aura([:enchantment, :battle], defense: 3), "graveyard")
      assert {:ok, after_move, _} = put_onto_battlefield(state, ids["aura"])
      assert after_move.zones.battlefield == [ids["cub"]]
      assert [_] = after_move.zones[{:graveyard, :alice}]
    end

    test "an Aura that is only an enchantment is attached both ways", %{store: store} do
      {state, ids} = aura_board(store, aura([:enchantment]), "hand")

      resolved =
        state
        |> act({:cast_spell, ids["aura"]})
        |> act({:respond, {:object, ids["cub"]}})
        |> act(:pass_priority)
        |> act(:bob, :pass_priority)

      assert [cub, aura] = resolved.zones.battlefield
      assert resolved.objects[aura].attached_to == cub

      {state, ids} = aura_board(store, aura([:enchantment]), "graveyard")

      attached =
        case put_onto_battlefield(state, ids["aura"]) do
          {:ok, next, _} -> next
          {:awaiting_input, _, _, next, _} -> act(next, {:respond, {:object, ids["cub"]}})
        end

      assert [cub, aura] = attached.zones.battlefield
      assert attached.objects[aura].attached_to == cub
    end
  end

  describe "CR 115.4: any target" do
    defp siege(name \\ "Test Siege", opts \\ []) do
      card(name, [:battle], [subtypes: ["Siege"], defense: 4] ++ opts)
    end

    defp shoot(store, card, target, steps, mode \\ "cast") do
      board = [
        %{"siege" => "Test Siege"},
        %{"stone" => "Mind Stone"},
        %{"bears" => "Grizzly Bears"}
      ]

      step = %{"card" => "shot", "targets" => [target]}
      action = if mode == "cast", do: %{"cast" => step}, else: %{"illegal" => %{"cast" => step}}

      run(with_cards(store, [siege()]), %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"card" => "Mountain", "count" => 3},
              %{"card" => "Forest", "count" => 3}
            ],
            "hand" => [%{"shot" => card}]
          },
          "bob" => %{"battlefield" => board}
        },
        "steps" => [action | steps]
      })
    end

    test "includes a battle for a spell and for an ability", %{store: store} do
      resolved = [
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"siege" => %{"zone" => "battlefield", "counters" => %{"defense" => 2}}}}
      ]

      assert %{status: :pass} = shoot(store, "Shock", "siege", resolved)

      assert %{status: :pass} =
               run(with_cards(store, [siege()]), %{
                 "setup" => %{
                   "alice" => %{"battlefield" => [%{"tim" => "Prodigal Pyromancer"}]},
                   "bob" => %{"battlefield" => [%{"siege" => "Test Siege"}]}
                 },
                 "steps" => [
                   %{"activate" => %{"card" => "tim", "line" => 1, "targets" => ["siege"]}},
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"siege" => %{"counters" => %{"defense" => 3}}}}
                 ]
               })
    end

    test "leaves out other permanents, and other phrases leave out battles", %{store: store} do
      assert %{status: :pass} = shoot(store, "Shock", "stone", [], "illegal")
      assert %{status: :pass} = shoot(store, "Flame Slash", "siege", [], "illegal")
      assert %{status: :pass} = shoot(store, "Shock", "bears", [%{"pass_until" => "stack_empty"}])
    end

    test "is still described as any target" do
      spec = %TargetSpec{id: :t1, filter: :any_target, count: 1}
      assert {:ok, %{description: "any target"}} = RulesText.format_target_spec(spec, {1, 1})

      another = %{spec | filter: {:and, [:any_target, {:not_in_slot, :t0}]}}

      assert {:ok, %{description: "another target"}} =
               RulesText.format_target_spec(another, {1, 1})
    end
  end

  describe "a battle's defense in the setup and in the card data" do
    test "0 counters are accepted and checked as the game goes on", %{store: store} do
      store = with_cards(store, [siege()])
      zero = %{"siege" => %{"card" => "Test Siege", "counters" => %{"defense" => 0}}}

      scenario = %{
        "setup" => %{"alice" => %{"battlefield" => [zero]}, "bob" => %{}},
        "steps" => [
          %{"pass" => "alice"},
          %{"expect" => %{"siege" => %{"zone" => "graveyard"}}}
        ]
      }

      assert :ok = Preflight.check(scenario, store)
      assert %{status: :pass} = run(store, scenario)

      {state, ids} = game(store, scenario["setup"])
      assert state.objects[ids["siege"]].counters == %{}

      # With a counter left, the same steps leave the battle where it is.
      one = put_in(zero, ["siege", "counters", "defense"], 1)
      stays = [%{"pass" => "alice"}, %{"expect" => %{"siege" => %{"zone" => "battlefield"}}}]
      scenario = %{scenario | "steps" => stays}

      assert %{status: :pass} =
               run(store, put_in(scenario, ["setup", "alice", "battlefield"], [one]))
    end

    test "the printed number is used unless the setup names it", %{store: store} do
      store = with_cards(store, [siege()])

      for {counters, expected} <- [
            {nil, %{"defense" => 4}},
            {%{"defense" => 1}, %{"defense" => 1}},
            {%{"charge" => 2}, %{"charge" => 2, "defense" => 4}}
          ] do
        entry = %{"card" => "Test Siege"}
        entry = if counters, do: Map.put(entry, "counters", counters), else: entry
        board = [%{"siege" => entry}]
        {state, ids} = game(store, %{"alice" => %{"battlefield" => board}, "bob" => %{}})
        assert state.objects[ids["siege"]].counters == expected
      end
    end

    test "0 stays refused for a counter that the permanent doesn't start with", %{store: store} do
      store = with_cards(store, [siege()])

      for {name, kind} <- [
            {"Grizzly Bears", "defense"},
            {"Test Siege", "loyalty"},
            {"Test Siege", "charge"},
            {"Jace Beleren", "defense"}
          ] do
        entry = %{"it" => %{"card" => name, "counters" => %{kind => 0}}}
        setup = %{"alice" => %{"battlefield" => [entry]}, "bob" => %{}}

        assert {:error, {:invalid_counter_count, ^kind, 0}} =
                 Setup.build(%{"setup" => setup}, store, nil)
      end

      walker = %{"it" => %{"card" => "Jace Beleren", "counters" => %{"loyalty" => 0}}}
      {state, ids} = game(store, %{"alice" => %{"battlefield" => [walker]}, "bob" => %{}})
      assert state.objects[ids["it"]].counters == %{}
    end

    test "a printed defense has to be a number, on either face" do
      raw = %{
        "oracle_id" => "review-battle",
        "name" => "Raw Battle",
        "layout" => "normal",
        "mana_cost" => "{2}",
        "cmc" => 2.0,
        "type_line" => "Battle — Siege",
        "oracle_text" => "",
        "colors" => [],
        "defense" => "5"
      }

      assert %CardDefinition{defense: 5, supported?: true} = CardLoader.parse_card(raw)

      for stat <- ["X", "*"] do
        assert %CardDefinition{supported?: false, unsupported_reason: {:dynamic_defense, ^stat}} =
                 CardLoader.parse_card(%{raw | "defense" => stat})
      end

      face = fn name, type, stats ->
        Map.merge(
          %{"name" => name, "mana_cost" => "{2}", "type_line" => type, "oracle_text" => ""},
          stats
        )
      end

      creature = face.("Back", "Creature — Bear", %{"power" => "2", "toughness" => "2"})

      two_faced = fn defense ->
        faces = [face.("Front", "Battle — Siege", %{"defense" => defense}), creature]

        raw
        |> Map.drop(["defense", "mana_cost", "oracle_text"])
        |> Map.merge(%{"layout" => "modal_dfc", "name" => "Front // Back", "card_faces" => faces})
      end

      assert %CardDefinition{supported?: true} = CardLoader.parse_card(two_faced.("5"))

      assert %CardDefinition{supported?: false, unsupported_reason: reason} =
               CardLoader.parse_card(two_faced.("X"))

      assert inspect(reason) =~ "dynamic_defense"

      # The report on what compiles agrees with the loader.
      {:ok, library} = Loader.load()

      for {bad, face_index} <- [{%{raw | "defense" => "X"}, 0}, {two_faced.("X"), 0}] do
        report = PoolCoverage.analyze_card(bad, library)
        refute report.compiles?

        assert report.blockers == [
                 %{
                   "kind" => "stat",
                   "face_index" => face_index,
                   "stat" => "defense",
                   "value" => "X"
                 }
               ]
      end

      for good <- [raw, two_faced.("5")],
          do: assert(PoolCoverage.analyze_card(good, library).compiles?)
    end
  end
end
