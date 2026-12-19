defmodule Preme.EngineCoreTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Projection
  alias Preme.Prompt

  defp basic_land_def(subtype) do
    %CardDefinition{
      oracle_id: "test-#{subtype}",
      name: subtype,
      layout: "normal",
      mana_cost: nil,
      mana_value: 0,
      supertypes: [:basic],
      types: [:land],
      subtypes: [subtype],
      colors: [],
      supported?: true
    }
  end

  defp vanilla_creature_def(name, mana_cost, color, p, t, subtype) do
    %CardDefinition{
      oracle_id: "test-#{name}",
      name: name,
      layout: "normal",
      mana_cost: mana_cost,
      mana_value: Preme.ManaCost.mana_value(mana_cost),
      supertypes: [],
      types: [:creature],
      subtypes: [subtype],
      colors: [color],
      power: p,
      toughness: t,
      supported?: true
    }
  end

  defp base_setup(alice_spec, bob_spec \\ %{}, opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: Keyword.get(opts, :seed, 42),
        players: %{
          alice: Map.put(alice_spec, :name, "alice"),
          bob: Map.put(bob_spec, :name, "bob")
        }
      })

    {state, labels}
  end

  test "GameState serializes cleanly with :safe decoding and deterministic PRNG" do
    {state, _} =
      base_setup(%{
        library:
          Enum.map(1..10, fn i -> %{card_def: basic_land_def("Plains"), label: "p#{i}"} end)
      })

    bin = GameState.to_binary(state)
    assert byte_size(bin) < 20_000
    assert {:ok, decoded} = GameState.from_binary(bin)
    assert decoded == state

    {s1, _} = EventPipeline.apply_event(state, %Events.ShuffleLibrary{player_id: :alice})
    {s2, _} = EventPipeline.apply_event(decoded, %Events.ShuffleLibrary{player_id: :alice})
    assert s1.zones[{:library, :alice}] == s2.zones[{:library, :alice}]
  end

  test "CR 400.7 fresh object_id on zone change and cross-step LKI retention" do
    cub = vanilla_creature_def("Cub", %{generic: 1, G: 1}, :green, 2, 2, "Bear")
    forest = basic_land_def("Forest")

    {state, labels} =
      base_setup(%{
        battlefield: [%{card_def: forest, label: "f1"}, %{card_def: forest, label: "f2"}],
        hand: [%{card_def: cub, label: "cub"}]
      })

    hand_oid = Projection.omniscient(state).entity_to_object[labels["cub"]]

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
      Engine.handle_action(state, :alice, {:cast_spell, hand_oid})

    stack_oid = Projection.omniscient(state).entity_to_object[labels["cub"]]
    assert stack_oid != hand_oid
    assert Map.has_key?(state.lki, hand_oid)

    f1_oid = Projection.omniscient(state).entity_to_object[labels["f1"]]
    f2_oid = Projection.omniscient(state).entity_to_object[labels["f2"]]

    # Also verify CR 605.3a: {:activate_ability, ...} for a mana ability works during :pay_mana.
    {:awaiting_input, :alice, _, state, _} =
      Engine.handle_action(
        state,
        :alice,
        {:activate_ability, f1_oid, {:intrinsic_mana, "Forest"}}
      )

    {:awaiting_input, :alice, _, state, _} =
      Engine.handle_action(
        state,
        :alice,
        {:activate_mana_ability, f2_oid, {:intrinsic_mana, "Forest"}}
      )

    {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{G: 2}}})
    {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
    {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)

    bf_oid = Projection.omniscient(state).entity_to_object[labels["cub"]]
    assert bf_oid != stack_oid
    assert Map.has_key?(state.lki, stack_oid)

    # Pass to beginning_of_combat — LKI is NOT prematurely pruned per step (PIE finding #10).
    {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
    {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)
    assert Map.has_key?(state.lki, stack_oid)
  end

  test "CR 601.2g always pauses for :pay_mana and CR 734.1 :cancel rolls back inside engine" do
    cub = vanilla_creature_def("Cub", %{generic: 1, G: 1}, :green, 2, 2, "Bear")
    forest = basic_land_def("Forest")

    {state, labels} =
      base_setup(%{
        battlefield: [%{card_def: forest, label: "f1"}],
        hand: [%{card_def: cub, label: "cub"}]
      })

    cub_oid = Projection.omniscient(state).entity_to_object[labels["cub"]]
    f1_oid = Projection.omniscient(state).entity_to_object[labels["f1"]]

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana, allow_mana_abilities?: true}, s1, _} =
      Engine.handle_action(state, :alice, {:cast_spell, cub_oid})

    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s2, _} =
      Engine.handle_action(
        s1,
        :alice,
        {:activate_mana_ability, f1_oid, {:intrinsic_mana, "Forest"}}
      )

    assert Projection.omniscient(s2).objects[f1_oid].tapped? == true

    {:ok, rolled_back, [%Events.ActionCancelled{reversed_mana_abilities: rev}]} =
      Engine.handle_action(s2, :alice, {:respond, :cancel})

    assert length(rev) == 1
    assert rolled_back == state
  end

  test "CR 302.6 continuous control clears stale controlled_since_turn_start on TurnStarted" do
    cub = vanilla_creature_def("Cub", %{generic: 1, G: 1}, :green, 2, 2, "Bear")
    {state, labels} = base_setup(%{battlefield: [%{card_def: cub, label: "cub"}]})
    oid = Projection.omniscient(state).entity_to_object[labels["cub"]]

    refute Characteristics.summoning_sick?(state, oid)

    # Bob steals the creature before Alice's next turn starts.
    stolen = put_in(state.objects[oid].controller_id, :bob)
    assert Characteristics.summoning_sick?(stolen, oid)

    # Alice's turn starts while Bob controls the creature -> Alice's stale mark must clear.
    {after_turn_start, _} =
      EventPipeline.apply_event(stolen, %Events.TurnStarted{
        turn_number: 3,
        active_player_id: :alice
      })

    # Alice regains control during Turn 3 -> still summoning sick (CR 302.6)!
    regained = put_in(after_turn_start.objects[oid].controller_id, :alice)
    assert Characteristics.summoning_sick?(regained, oid)
  end

  test "CR 122.1a applies general ±X/±Y counters on creatures on and off the battlefield" do
    cub = vanilla_creature_def("Cub", %{generic: 1, G: 1}, :green, 2, 2, "Bear")

    {state, labels} =
      base_setup(%{
        battlefield: [%{card_def: cub, label: "bf_cub", counters: %{"+1/+0" => 2, "-0/-1" => 1}}],
        exile: [%{card_def: cub, label: "ex_cub", counters: %{"+1/+1" => 1}}]
      })

    view = Projection.omniscient(state)
    bf_obj = view.objects[view.entity_to_object[labels["bf_cub"]]]
    ex_obj = view.objects[view.entity_to_object[labels["ex_cub"]]]

    assert bf_obj.power == 4
    assert bf_obj.toughness == 1
    assert ex_obj.power == 3
    assert ex_obj.toughness == 3
  end

  test "CR 104.3a concede works without priority and post-finish actions fail" do
    cub = vanilla_creature_def("Cub", %{generic: 1, G: 1}, :green, 2, 2, "Bear")
    {state, _} = base_setup(%{battlefield: [%{card_def: cub, label: "cub"}]})

    {:ok, finished, _} = Engine.handle_action(state, :bob, :concede)
    assert Projection.omniscient(finished).outcome == {:win, :alice}
    assert {:error, :game_finished} = Engine.handle_action(finished, :alice, :concede)
    assert {:error, :game_finished} = Engine.handle_action(finished, :alice, :pass_priority)
  end

  test "Projection.for_player redacts opponent hand, libraries, entity_id, and other prompts" do
    plains = basic_land_def("Plains")
    cub = vanilla_creature_def("Cub", %{generic: 1, G: 1}, :green, 2, 2, "Bear")

    {state, labels} =
      base_setup(
        %{
          hand: [%{card_def: cub, label: "a_hand"}],
          library: [%{card_def: plains, label: "a_lib"}]
        },
        %{
          hand: [%{card_def: plains, label: "b_hand"}],
          library: [%{card_def: plains, label: "b_lib"}]
        }
      )

    cub_oid = Projection.omniscient(state).entity_to_object[labels["a_hand"]]

    {:awaiting_input, :alice, %Prompt{} = pub_prompt, state_with_pub_prompt, _} =
      Engine.handle_action(state, :alice, {:cast_spell, cub_oid})

    alice_view = Projection.for_player(state_with_pub_prompt, :alice)
    bob_view = Projection.for_player(state_with_pub_prompt, :bob)

    assert is_list(alice_view.players[:alice].hand)
    assert bob_view.players[:alice].hand == %{count: 0}
    assert alice_view.players[:bob].hand == %{count: 1}
    assert alice_view.players[:alice].library == %{count: 1}
    assert alice_view.players[:bob].library == %{count: 1}
    refute Map.has_key?(hd(alice_view.stack), :entity_id)

    # :public prompt: acting player sees full options, opponent sees waiting stub with visible source only.
    assert alice_view.pending_prompt.id == pub_prompt.id
    assert Map.has_key?(alice_view.pending_prompt, :options)
    assert alice_view.pending_prompt.cancellable? == true

    assert bob_view.pending_prompt == %{
             waiting_for: :alice,
             kind: :pay_mana,
             source: %{
               object_id: pub_prompt.options.spell_id,
               name: "Cub",
               zone: :stack,
               zone_key: :stack,
               owner_id: :alice,
               hidden?: false
             }
           }

    # :acting_player_only prompt: opponent still sees waiting stub (never options or message).
    priv_state = %{
      state_with_pub_prompt
      | pending_prompt: %{pub_prompt | visibility: :acting_player_only}
    }

    assert Projection.for_player(priv_state, :alice).pending_prompt.id == pub_prompt.id

    assert Projection.for_player(priv_state, :bob).pending_prompt == %{
             waiting_for: :alice,
             kind: :pay_mana,
             source: %{
               object_id: pub_prompt.options.spell_id,
               name: "Cub",
               zone: :stack,
               zone_key: :stack,
               owner_id: :alice,
               hidden?: false
             }
           }
  end

  test "CR 704.5a/c/d/f SBAs handle draw, poison, off-battlefield token cease with LKI, and zero toughness" do
    zero_t = vanilla_creature_def("Fragile", %{G: 1}, :green, 1, 0, "Spirit")
    token_def = vanilla_creature_def("Token", nil, :white, 1, 1, "Cat")

    {state, labels} =
      base_setup(
        %{
          life: 0,
          battlefield: [%{card_def: zero_t, label: "fragile"}],
          graveyard: [%{card_def: token_def, label: "gy_token", kind: :token}]
        },
        %{life: 20, counters: %{"poison" => 10}}
      )

    token_oid = Projection.omniscient(state).entity_to_object[labels["gy_token"]]
    {:ok, after_sba, _} = Preme.Turn.grant_priority_with_sba(state, :alice)
    view = Projection.omniscient(after_sba)

    assert view.outcome == :draw
    oid = view.entity_to_object[labels["fragile"]]
    assert view.objects[oid].zone == :graveyard
    # CR 704.5d: Off-battlefield token ceased to exist and recorded LKI.
    refute Map.has_key?(view.entity_to_object, labels["gy_token"])
    assert Map.has_key?(after_sba.lki, token_oid)
  end

  test "D16 architecture boundaries: engine never names oracle; oracle never accesses GameState or ManaPool structs" do
    engine_files =
      (Path.wildcard("lib/preme/**/*.ex") -- Path.wildcard("lib/preme/oracle/**/*.ex")) ++
        ["lib/preme.ex"]

    for file <- engine_files do
      content = File.read!(file)
      refute content =~ "Preme.Oracle", "#{file} must not reference Preme.Oracle"
    end

    oracle_files = Path.wildcard("lib/preme/oracle/*.ex")

    for file <- oracle_files do
      content = File.read!(file)
      refute content =~ "Preme.GameState", "#{file} must treat GameState as opaque"
      refute content =~ "%ManaPool{", "#{file} must not construct %ManaPool{} directly"

      refute content =~ "%Preme.ManaPool{",
             "#{file} must not construct %Preme.ManaPool{} directly"
    end
  end
end
