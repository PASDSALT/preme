defmodule Preme.Batch10Test do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Projection
  alias Preme.Replacements
  alias Preme.SBA
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.Zones

  @batch10_cards [
    "Abyssal Harvester",
    "Banishing Light",
    "Biogenic Upgrade",
    "Bite Down",
    "Campus Guide",
    "Chandra, Flameshaper",
    "Charming Prince",
    "Cultivator's Caravan",
    "Darksteel Colossus",
    "Demonic Pact",
    "Electroduplicate",
    "Exemplar of Light",
    "Exsanguinate",
    "Fanatical Firebrand",
    "Fishing Pole",
    "Fynn, the Fangbearer",
    "Garruk's Uprising",
    "Genesis Wave",
    "Giada, Font of Hope",
    "Herald of Eternal Dawn",
    "High Fae Trickster",
    "Inspiration from Beyond",
    "Kaito, Cunning Infiltrator",
    "Liliana, Dreadhorde General",
    "Loot, Exuberant Explorer",
    "Lunar Insight",
    "Maze's End",
    "Mentor of the Meek",
    "Prayer of Binding",
    "Progenitus",
    "Rogue's Passage",
    "Sphinx of the Final Word",
    "Tolarian Terror",
    "Tragic Banshee",
    "Tribute to Hunger",
    "Valorous Stance",
    "Vizier of the Menagerie",
    "Wildwood Scourge",
    "Zimone, Paradox Sculptor",
    "Zul Ashur, Lich Lord"
  ]

  setup_all do
    store = TestCardStore.default!()
    {:ok, library} = Templates.load()
    %{store: store, library: library}
  end

  defp base_state do
    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        players: %{
          alice: %{name: "Alice", life: 20},
          bob: %{name: "Bob", life: 20}
        },
        active_player_id: :alice,
        step: :precombat_main,
        seed: 10
      })

    state
  end

  defp add_card_to_zone(state, store, name, owner, controller, zone, opts \\ []) do
    {:ok, card_def} = CardStore.fetch_by_name(store, name)
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: owner,
      controller_id: controller,
      observed_controller_id: controller,
      zone: zone,
      base: card_def,
      timestamp: ts,
      entered_turn: Keyword.get(opts, :entered_turn, 0),
      controlled_since_turn_start: Keyword.get(opts, :controlled_since_turn_start, controller)
    }

    zones = Map.update!(state.zones, zone, &(&1 ++ [oid]))
    objects = Map.put(state.objects, oid, obj)
    {oid, %{state | zones: zones, objects: objects}}
  end

  describe "Templates v0.10.1" do
    test "all 40 Batch 10 cards and Kaito emblem compile cleanly", %{store: store, library: lib} do
      for name <- @batch10_cards do
        {:ok, card} = CardStore.fetch_by_name(store, name)
        assert card.supported?, "expected #{name} to be supported"
      end

      assert {:ok, _} =
               Templates.compile(
                 Preme.TestText.line!(:ninja_cast),
                 %{name: "Kaito, Cunning Infiltrator Emblem", supertypes: []},
                 lib
               )

      assert Version.compare(lib.library_version, "0.10.1") in [:eq, :gt]
    end
  end

  describe "CR 104.2a vs CR 104.2b (winning & cant_win)" do
    test "last player standing wins immediately even if in cant_win (CR 104.2a)" do
      state = base_state()

      # Give Alice a floating cant_win rule effect (e.g. opponent's effect)
      cant_win_eff = %ContinuousEffect{
        id: 1,
        timestamp: 1,
        duration: :permanent,
        controller_id: :bob,
        filter: {:player, :opponents},
        modifications: [{:rule, :cant_win}]
      }

      state = %{state | continuous_effects: [cant_win_eff]}

      # Effect-based win for Alice is prevented by cant_win (CR 104.2b)
      {after_win, _} =
        EventPipeline.apply_event(state, %Events.PlayerWon{player_id: :alice, reason: :effect})

      assert after_win.status == :in_progress
      assert after_win.outcome == nil

      # Bob losing leaves Alice as the only remaining player -> Alice wins immediately (CR 104.2a)
      {after_loss, _} =
        EventPipeline.apply_event(after_win, %Events.PlayerLost{player_id: :bob, reason: :effect})

      assert after_loss.status == :finished
      assert after_loss.outcome == {:win, :alice}

      # SBA.check_game_end also overrides cant_win if called directly after a loss
      bob_lost =
        update_in(state.players[:bob], &%{&1 | lost?: true})

      {sba_end, _} = SBA.check_game_end(bob_lost, [])
      assert sba_end.status == :finished
      assert sba_end.outcome == {:win, :alice}
    end
  end

  describe "CR 614.17c CounterStackObject Stage-1 drop" do
    test "uncounterable spell drops CounterStackObject in Stage 1 even with graveyard->exile replacement active",
         %{store: store} do
      state = base_state()

      {_sphinx_oid, state} =
        add_card_to_zone(state, store, "Sphinx of the Final Word", :alice, :alice, :battlefield)

      {_militant_oid, state} =
        add_card_to_zone(state, store, "Dryad Militant", :bob, :bob, :battlefield)

      {bolt_oid, state} =
        add_card_to_zone(state, store, "Burst Lightning", :alice, :alice, :stack)

      # Dryad Militant would normally replace an instant moving to a graveyard with exile,
      # but Sphinx of the Final Word makes Alice's instants uncounterable, so Stage 1 drops
      # CounterStackObject completely (CR 614.17c) without prompting or exiling.
      assert {:done, []} =
               Replacements.plan_batch(state, [%Events.CounterStackObject{object_id: bolt_oid}])
    end
  end

  describe "CR 401.5 frozen_library_tops & CR 734.1 library-top cancel" do
    test "casting from top of library hides newly exposed top card during payment, returns to top on cancel, and reveals on completion",
         %{store: store} do
      state = base_state()

      {_vizier_oid, state} =
        add_card_to_zone(state, store, "Vizier of the Menagerie", :alice, :alice, :battlefield)

      {top1_oid, state} =
        add_card_to_zone(state, store, "Bear Cub", :alice, :alice, {:library, :alice})

      {top2_oid, state} =
        add_card_to_zone(state, store, "Forest", :alice, :alice, {:library, :alice})

      state = put_in(state.players[:alice].mana_pool, ManaPool.new() |> ManaPool.add(:G, 2))

      # Idle: Alice can see top1 (Bear Cub), not top2 (Forest)
      assert Projection.visible_to(state, top1_oid) == [:alice]
      assert Projection.visible_to(state, top2_oid) == []

      # Start casting top1 through Engine.handle_action -> pauses at :pay_mana
      assert {:awaiting_input, :alice, %Preme.Prompt{kind: :pay_mana}, mid_state, _evs} =
               Engine.handle_action(state, :alice, {:cast_spell, top1_oid})

      # While casting, top2 is now on top of library but HIDDEN (CR 401.5)!
      assert Zones.top(mid_state, {:library, :alice}) == top2_oid
      assert Projection.visible_to(mid_state, top2_oid) == []

      # Cancelling returns Bear Cub to the TOP of Alice's library (CR 734.1) and unfreezes
      assert {:ok, cancelled_state, _evs} =
               Engine.handle_action(mid_state, :alice, {:respond, :cancel})

      restored_top = Zones.top(cancelled_state, {:library, :alice})
      assert Map.fetch!(cancelled_state.objects, restored_top).base.name == "Bear Cub"
      assert Projection.visible_to(cancelled_state, restored_top) == [:alice]

      # Cast again and finish paying -> top2 becomes visible once spell becomes cast (CR 601.2i)
      assert {:awaiting_input, :alice, %Preme.Prompt{kind: :pay_mana}, mid2, _evs} =
               Engine.handle_action(cancelled_state, :alice, {:cast_spell, restored_top})

      assert Projection.visible_to(mid2, top2_oid) == []

      assert {:ok, after_cast, _evs} =
               Engine.handle_action(mid2, :alice, {:respond, %{pay: %{G: 2}}})

      assert Projection.visible_to(after_cast, top2_oid) == [:alice]
    end
  end

  describe "Review fixes: ManaPool per-unit tracking, RemovePlayerCounter, multi-player :may, CR 608.3f copy permanent, CR 111.8 tokens" do
    test "ManaPool.spend_tracked prevents mana laundering and skipped delayed triggers (Finding #7)",
         %{store: store} do
      state = base_state()

      {angel_oid, state} =
        add_card_to_zone(state, store, "Herald of Eternal Dawn", :alice, :alice, :stack)

      {bear_oid, state} = add_card_to_zone(state, store, "Bear Cub", :alice, :alice, :stack)
      angel_ctx = %{kind: :spell, chars: Characteristics.get!(state, angel_oid)}
      bear_ctx = %{kind: :spell, chars: Characteristics.get!(state, bear_oid)}
      angel_pred = {:and, [:spell, {:subtype, "Angel"}]}

      # 1 tagged unrestricted {W} + 1 Angel-only {W}: spending {W} on an Angel must leave the
      # other unit intact (never strip both tag and restriction on a single spend).
      pool_w =
        ManaPool.new()
        |> ManaPool.add_tagged(:W, :tag1)
        |> ManaPool.add_restricted(:W, angel_pred, 1)

      assert {:ok, rem_pool, [:tag1]} = ManaPool.spend_tracked(pool_w, %{W: 1}, nil, angel_ctx)
      assert ManaPool.count(rem_pool, :W) == 1
      # Remaining {W} is still Angel-only (unusable for Bear Cub)!
      assert Map.get(ManaPool.usable_mana(rem_pool, bear_ctx), :W, 0) == 0
      assert Map.get(ManaPool.usable_mana(rem_pool, angel_ctx), :W, 0) == 1

      # 1 tagged unrestricted {G} + 1 Angel-only {G}: spending {G} on a non-Angel with
      # prefer_tags: [] MUST spend the tagged {G} (since the Angel-only {G} is unusable).
      pool_g =
        ManaPool.new()
        |> ManaPool.add_tagged(:G, :tag2)
        |> ManaPool.add_restricted(:G, angel_pred, 1)

      assert {:ok, rem_g, [:tag2]} = ManaPool.spend_tracked(pool_g, %{G: 1}, [], bear_ctx)
      assert ManaPool.count(rem_g, :G) == 1
      assert Map.get(ManaPool.usable_mana(rem_g, bear_ctx), :G, 0) == 0
    end

    test "modify_player_counters :remove removes counters and prunes zero entries (Finding #9)" do
      state = base_state()

      {state, _} =
        EventPipeline.apply_event(state, %Events.AddPlayerCounter{
          player_id: :bob,
          kind: "poison",
          amount: 3
        })

      assert state.players[:bob].counters == %{"poison" => 3}

      {:ok, state2, _} =
        VM.run(
          state,
          {:modify_player_counters, :remove, :each_opponent, "poison", 2},
          %{controller_id: :alice},
          nil
        )

      assert state2.players[:bob].counters == %{"poison" => 1}

      {:ok, state3, _} =
        VM.run(
          state2,
          {:modify_player_counters, :remove, :each_opponent, "poison", 5},
          %{controller_id: :alice},
          nil
        )

      assert state3.players[:bob].counters == %{}
    end

    test "multi-player :may binds only consenting players even when controller alone consents (Finding #10)",
         %{store: store} do
      state = base_state()
      {_a1, state} = add_card_to_zone(state, store, "Plains", :alice, :alice, {:library, :alice})
      {_b1, state} = add_card_to_zone(state, store, "Swamp", :bob, :bob, {:library, :bob})

      assert {:awaiting_input, :alice, %Preme.Prompt{kind: :confirm_may}, s1, _} =
               VM.run(
                 state,
                 {:may, :each_player, {:draw_cards, :each_player, 1}},
                 %{controller_id: :alice},
                 nil
               )

      assert {:awaiting_input, :bob, %Preme.Prompt{kind: :confirm_may}, s2, _} =
               Engine.handle_action(s1, :alice, {:respond, true})

      assert {:ok, s3, _} = Engine.handle_action(s2, :bob, {:respond, false})
      assert length(Zones.ids(s3, {:hand, :alice})) == 1
      assert Zones.ids(s3, {:hand, :bob}) == []
    end

    test "resolving copy of permanent spell becomes a token permanent and survives SBAs (Finding #12, CR 608.3f)",
         %{store: store} do
      state = base_state()

      {copy_oid, state} =
        add_card_to_zone(state, store, "Bear Cub", :alice, :alice, :stack, kind: :copy)

      {after_move, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: copy_oid,
          to: :battlefield,
          controller_id: :alice,
          reason: :resolve_spell
        })

      [bf_oid] = Zones.ids(after_move, :battlefield)
      assert Map.fetch!(after_move.objects, bf_oid).kind == :token

      {:ok, after_sba, _} =
        SBA.check_and_continue(after_move, [], {__MODULE__, :sba_passthrough_k, %{}})

      assert Zones.ids(after_sba, :battlefield) == [bf_oid]
    end

    test "CR 111.8 prevents a token off the battlefield from moving to another zone (Finding #13)",
         %{store: store} do
      state = base_state()

      {tok_oid, state} =
        add_card_to_zone(state, store, "Bear Cub", :alice, :alice, {:graveyard, :alice},
          kind: :token
        )

      {after_move, evs} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: tok_oid,
          to: :battlefield,
          controller_id: :alice,
          reason: :effect
        })

      assert evs == []
      assert Map.fetch!(after_move.objects, tok_oid).zone == {:graveyard, :alice}
      assert Zones.ids(after_move, :battlefield) == []
    end
  end

  def sba_passthrough_k(state, _ctx, events, _any_sba?), do: {:ok, state, events}

  describe "CR 106.6 + CR 609.4b restricted mana with any_type?" do
    test "any_type? relaxes color matching without waiving spending restrictions", %{store: store} do
      state = base_state()

      {angel_oid, state} =
        add_card_to_zone(state, store, "Herald of Eternal Dawn", :alice, :alice, :stack)

      {bear_oid, state} = add_card_to_zone(state, store, "Bear Cub", :alice, :alice, :stack)

      angel_chars = Characteristics.get!(state, angel_oid)
      bear_chars = Characteristics.get!(state, bear_oid)

      angel_pred = {:and, [:spell, {:subtype, "Angel"}]}
      pool = ManaPool.add_restricted(ManaPool.new(), :W, angel_pred, 1)
      {:ok, cost_g} = ManaCost.parse("{G}")

      # Spending restricted Angel mana on a Bear spell fails even with any_type?: true!
      bear_ctx = %{kind: :spell, chars: bear_chars}
      assert Map.get(ManaPool.usable_mana(pool, bear_ctx), :W, 0) == 0

      assert {:error, _} =
               ManaPool.validate_payment(pool, cost_g, %{W: 1},
                 any_type?: true,
                 spend_context: bear_ctx
               )

      # Spending restricted Angel mana on an Angel spell succeeds with any_type?: true (paying {G} with {W})!
      angel_ctx = %{kind: :spell, chars: angel_chars}
      assert Map.get(ManaPool.usable_mana(pool, angel_ctx), :W, 0) == 1

      assert {:ok, %{W: 1}} =
               ManaPool.validate_payment(pool, cost_g, %{W: 1},
                 any_type?: true,
                 spend_context: angel_ctx
               )
    end
  end

  describe "CR 610.3 + CR 111.8 exile_links post-Stage-3 return" do
    test "exiled token linked to a leaving permanent never returns to the battlefield", %{
      store: store
    } do
      state = base_state()

      {light_oid, state} =
        add_card_to_zone(state, store, "Banishing Light", :alice, :alice, :battlefield)

      {tok_oid, state} =
        add_card_to_zone(state, store, "Bear Cub", :bob, :bob, :exile, kind: :token)

      {card_oid, state} =
        add_card_to_zone(state, store, "Bear Cub", :bob, :bob, :exile, kind: :card)

      state = %{
        state
        | exile_links: [
            %{source_object_id: light_oid, exiled_object_id: tok_oid},
            %{source_object_id: light_oid, exiled_object_id: card_oid}
          ]
      }

      {:ok, after_state, _evs} =
        EventPipeline.apply_all_and_continue(
          state,
          [%Events.DestroyPermanent{object_id: light_oid}],
          {__MODULE__, :passthrough_k, %{}}
        )

      # Token stays in exile (CR 111.8); non-token card returns to battlefield under owner's control (CR 610.3)
      assert Map.fetch!(after_state.objects, tok_oid).zone == :exile

      bf_card =
        Enum.find(
          Map.values(after_state.objects),
          &(&1.zone == :battlefield and &1.kind == :card)
        )

      assert bf_card != nil
      assert bf_card.owner_id == :bob
      assert bf_card.controller_id == :bob
      assert after_state.exile_links == []
    end
  end

  def passthrough_k(state, _ctx, events), do: {:ok, state, events}
end
