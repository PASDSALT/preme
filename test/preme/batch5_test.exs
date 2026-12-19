defmodule Preme.Batch5Test do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.Oracle.Expectations
  alias Preme.Predicate
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Templates
  alias Preme.Templates.AbilityWords
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Tokens
  alias Preme.TurnHistory
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    lib = Templates.load!()
    {:ok, store: store, lib: lib}
  end

  defp defn_by_name!(store, name) do
    {:ok, defn} = CardStore.fetch_by_name(store, name)
    defn
  end

  defp make_state(store, opts) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: Keyword.get(opts, :seed, 0),
        predefined_tokens: CardStore.predefined_tokens(store),
        players: %{
          alice: Keyword.get(opts, :alice, %{}),
          bob: Keyword.get(opts, :bob, %{})
        }
      })

    {state, labels}
  end

  defp oid_for(state, labels, label) do
    view = Projection.omniscient(state)
    Map.fetch!(view.entity_to_object, Map.fetch!(labels, label))
  end

  describe "TurnHistory (CR 508.3a, 508.4, 700.4)" do
    test "records attacker declarations (including vigilance) and creature deaths (including tokens), resetting on TurnStarted",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")

      token_def =
        Tokens.build_definition(%{
          power: 1,
          toughness: 1,
          colors: [:red],
          types: [:creature],
          subtypes: ["Goblin"]
        })

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: cub, label: "cub"},
              %{card_def: token_def, label: "goblin", kind: :token}
            ]
          },
          bob: %{}
        )

      cub_oid = oid_for(state, labels, "cub")
      goblin_oid = oid_for(state, labels, "goblin")

      refute TurnHistory.attacked_this_turn?(state.turn_history, :alice)
      refute TurnHistory.creature_died_this_turn?(state.turn_history)

      {s1, _} =
        EventPipeline.apply_event(state, %Events.DeclareAttackers{
          player_id: :alice,
          attackers: %{cub_oid => {:player, :bob}}
        })

      assert TurnHistory.attacked_this_turn?(s1.turn_history, :alice)
      refute TurnHistory.attacked_this_turn?(s1.turn_history, :bob)

      # Creature token dying counts for Morbid (CR 700.4).
      {s2, _} =
        EventPipeline.apply_event(s1, %Events.MoveZone{
          object_id: goblin_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :destroy
        })

      assert TurnHistory.creature_died_this_turn?(s2.turn_history)
      assert s2.turn_history.creatures_died == 1

      # Exiling a creature does NOT increment creatures_died (CR 700.4).
      {s3, _} =
        EventPipeline.apply_event(s2, %Events.MoveZone{
          object_id: cub_oid,
          to: :exile,
          controller_id: :alice,
          reason: :effect
        })

      assert s3.turn_history.creatures_died == 1

      # TurnStarted resets TurnHistory.
      {s4, _} =
        EventPipeline.apply_event(s3, %Events.TurnStarted{
          turn_number: 2,
          active_player_id: :bob
        })

      refute TurnHistory.attacked_this_turn?(s4.turn_history, :alice)
      refute TurnHistory.creature_died_this_turn?(s4.turn_history)

      # :safe binary serialization roundtrip preserves TurnHistory.
      bin = GameState.to_binary(s2)
      assert {:ok, decoded} = GameState.from_binary(bin)
      assert decoded.turn_history == s2.turn_history
    end
  end

  describe "Predicate, triggering_player, and object_stat LKI (CR 400.7, 608.2h, 107.1b, D16)" do
    test "Predicate checks effective Characteristics.controller_id and object metadata" do
      chars = %Characteristics{
        name: "Elf",
        types: [:creature],
        subtypes: ["Elf"],
        colors: [:green],
        controller_id: :bob
      }

      ctx = %{object_id: 2, source_object_id: 1, controller_id: :alice, token?: false}

      assert Predicate.matches_object?(
               chars,
               {:and, [:other, :nontoken, {:subtype, "Elf"}, {:controller, :opponent}]},
               ctx
             )

      refute Predicate.matches_object?(chars, {:controller, :you}, ctx)
      refute Predicate.matches_object?(chars, :other, %{ctx | object_id: 1})
    end

    test ":triggering_player resolves from triggering_subject and DealDamage target", %{
      store: store
    } do
      {state, _} = make_state(store, alice: %{}, bob: %{})

      assert [:bob] ==
               Eval.resolve_players(state, :triggering_player, %{
                 controller_id: :alice,
                 triggering_subject: {:player, :bob}
               })

      assert [:bob] ==
               Eval.resolve_players(state, :triggering_player, %{
                 controller_id: :alice,
                 triggering_event: %Events.DealDamage{
                   source_id: 1,
                   target: {:player, :bob},
                   amount: 2,
                   combat?: true
                 }
               })
    end

    test "{:object_stat, :power, :self} falls back to LKI after object leaves battlefield (CR 608.2h)",
         %{store: store} do
      bane = defn_by_name!(store, "Heroes' Bane")

      {state, labels} =
        make_state(store,
          alice: %{battlefield: [%{card_def: bane, label: "bane", counters: %{"+1/+1" => 4}}]},
          bob: %{}
        )

      bane_oid = oid_for(state, labels, "bane")

      assert 4 ==
               Eval.eval_int(state, {:object_stat, :power, :self}, %{source_object_id: bane_oid})

      {after_death, _} =
        EventPipeline.apply_event(state, %Events.DestroyPermanent{
          object_id: bane_oid,
          reason: :destroy
        })

      # Dead object still reads last-known power via LKI (CR 608.2h).
      assert 4 ==
               Eval.eval_int(after_death, {:object_stat, :power, :self}, %{
                 source_object_id: bane_oid
               })
    end
  end

  describe "Tokens (CR 111.1-111.4)" do
    test "build_definition follows CR 111.4 naming and compiles keywords" do
      defn =
        Tokens.build_definition(
          %{
            power: 1,
            toughness: 1,
            colors: [:black, :green],
            types: [:creature],
            subtypes: ["Insect"]
          },
          [:flying]
        )

      assert defn.name == "Insect Token"
      assert defn.mana_value == 0
      assert defn.colors == [:black, :green]
      assert defn.types == [:creature]
      assert defn.subtypes == ["Insect"]
      assert [%{kind: :keyword, keywords: [:flying]}] = defn.abilities
      assert defn.supported?

      ew =
        Tokens.build_definition(%{
          power: 1,
          toughness: 1,
          colors: [:green],
          types: [:creature],
          subtypes: ["Elf", "Warrior"]
        })

      assert ew.name == "Elf Warrior Token"
      assert ew.abilities == []
    end
  end

  describe "APNAP simultaneous discard, surveil, search & optional actions (CR 101.4, 701.9, 701.23-25, D13)" do
    test "each player discards gathers choices in APNAP order before mutating any hand (PIE finding #6)",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      lions = defn_by_name!(store, "Savannah Lions")

      {state, labels} =
        make_state(store,
          active: :alice,
          alice: %{hand: [%{card_def: cub, label: "a1"}, %{card_def: lions, label: "a2"}]},
          bob: %{hand: [%{card_def: cub, label: "b1"}, %{card_def: lions, label: "b2"}]}
        )

      a1 = oid_for(state, labels, "a1")
      b2 = oid_for(state, labels, "b2")

      {:awaiting_input, :alice, %Prompt{kind: :discard}, s1, []} =
        VM.run(state, {:discard_cards, :each_player, 1}, %{controller_id: :alice})

      # Reject empty or oversized discard.
      assert {:error, :invalid_discard_choice} = Engine.handle_action(s1, :alice, {:respond, []})

      # Alice chooses a1, then Bob is prompted while Alice STILL has both cards in hand!
      {:awaiting_input, :bob, %Prompt{kind: :discard}, s2, []} =
        Engine.handle_action(s1, :alice, {:respond, [a1]})

      assert length(Zones.ids(s2, {:hand, :alice})) == 2
      assert Zones.ids(s2, {:graveyard, :alice}) == []

      # Bob chooses b2 -> both discard simultaneously.
      {:ok, s3, evs} = Engine.handle_action(s2, :bob, {:respond, [b2]})
      assert length(Zones.ids(s3, {:hand, :alice})) == 1
      assert length(Zones.ids(s3, {:hand, :bob})) == 1
      assert length(Zones.ids(s3, {:graveyard, :alice})) == 1
      assert length(Zones.ids(s3, {:graveyard, :bob})) == 1
      assert Enum.count(evs, &match?(%Events.DiscardCard{}, &1)) == 2
      refute Enum.any?(evs, &match?(%Events.CardsShown{}, &1))
    end

    test "surveil emits CardsShown to surveiling player, projects cards without entity_id, and moves graveyard before top reorder",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      lions = defn_by_name!(store, "Savannah Lions")
      plains = defn_by_name!(store, "Plains")

      {state, labels} =
        make_state(store,
          alice: %{
            library: [
              %{card_def: cub, label: "c1"},
              %{card_def: lions, label: "c2"},
              %{card_def: plains, label: "c3"}
            ]
          },
          bob: %{}
        )

      c1 = oid_for(state, labels, "c1")
      c2 = oid_for(state, labels, "c2")

      {:awaiting_input, :alice, %Prompt{kind: :surveil}, s1, evs1} =
        VM.run(state, {:surveil, :controller, 2}, %{controller_id: :alice})

      assert [%Events.CardsShown{entity_ids: shown_eids, viewers: [:alice], reason: :surveil}] =
               evs1

      assert MapSet.new(shown_eids) == MapSet.new([labels["c1"], labels["c2"]])

      # Projection for Alice shows card maps without entity_id; Bob sees redacted prompt.
      alice_proj = Projection.for_player(s1, :alice)
      bob_proj = Projection.for_player(s1, :bob)
      assert length(alice_proj.pending_prompt.options.cards) == 2
      refute Enum.any?(alice_proj.pending_prompt.options.cards, &Map.has_key?(&1, :entity_id))
      assert bob_proj.pending_prompt == %{waiting_for: :alice, kind: :surveil, source: nil}

      {:ok, s2, _evs2} =
        Engine.handle_action(s1, :alice, {:respond, %{top: [c2], graveyard: [c1]}})

      view = Projection.omniscient(s2)

      assert Map.fetch!(view.objects, Map.fetch!(view.entity_to_object, labels["c1"])).zone ==
               :graveyard

      assert hd(view.players.alice.library) == Map.fetch!(view.entity_to_object, labels["c2"])
    end

    test "search_library rejects duplicates, enforces CR 701.23d for :any, and empty library still prompts",
         %{store: store} do
      forest = defn_by_name!(store, "Forest")
      cub = defn_by_name!(store, "Bear Cub")

      {state, labels} =
        make_state(store,
          alice: %{library: [%{card_def: forest, label: "f1"}, %{card_def: cub, label: "c1"}]},
          bob: %{}
        )

      f1 = oid_for(state, labels, "f1")

      opts = %{
        max: 2,
        up_to?: true,
        destination: :battlefield,
        tapped?: true,
        reveal?: false,
        shuffle?: true
      }

      pred = {:and, [{:supertype, :basic}, {:type, :land}]}

      {:awaiting_input, :alice, %Prompt{kind: :search_library}, s1, shown_evs} =
        VM.run(state, {:search_library, :controller, pred, opts}, %{controller_id: :alice})

      assert [%Events.CardsShown{viewers: [:alice], reason: :search}] = shown_evs
      # Duplicate ID rejected (Finding #10).
      assert {:error, :invalid_search_choice} =
               Engine.handle_action(s1, :alice, {:respond, [f1, f1]})

      # Quantity-only (:any) search rejects [] when library is non-empty (CR 701.23d).
      any_opts = %{
        max: 1,
        up_to?: false,
        destination: :battlefield,
        tapped?: false,
        reveal?: false,
        shuffle?: true
      }

      {:awaiting_input, :alice, %Prompt{kind: :search_library, options: %{min: 1, max: 1}}, s_any,
       _} =
        VM.run(state, {:search_library, :controller, :any, any_opts}, %{controller_id: :alice})

      assert {:error, :invalid_search_choice} =
               Engine.handle_action(s_any, :alice, {:respond, []})

      # Empty library still prompts :search_library with min: 0, max: 0 (Finding #4).
      {empty_state, _} = make_state(store, alice: %{library: []}, bob: %{})

      {:awaiting_input, :alice, %Prompt{kind: :search_library, options: %{min: 0, max: 0}},
       s_empty, []} =
        VM.run(empty_state, {:search_library, :controller, pred, opts}, %{controller_id: :alice})

      assert {:ok, _done, evs_empty} = Engine.handle_action(s_empty, :alice, {:respond, []})
      assert Enum.any?(evs_empty, &match?(%Events.ShuffleLibrary{player_id: :alice}, &1))
    end

    test "declining {:may, ...} skips inner search, CardsShown, and shuffle (CR 603.5 / 608.2d)",
         %{store: store} do
      forest = defn_by_name!(store, "Forest")
      cub = defn_by_name!(store, "Bear Cub")

      {state, _} =
        make_state(store,
          alice: %{library: [%{card_def: cub, label: "c1"}, %{card_def: forest, label: "f1"}]},
          bob: %{}
        )

      search_op =
        {:search_library, :controller, {:and, [{:supertype, :basic}, {:type, :land}]},
         %{
           max: 1,
           up_to?: false,
           destination: :battlefield,
           tapped?: true,
           reveal?: false,
           shuffle?: true
         }}

      {:awaiting_input, :alice, %Prompt{kind: :confirm_may, options: %{action: :search_library}},
       s1, []} =
        VM.run(state, {:may, :controller, search_op}, %{controller_id: :alice})

      assert {:error, :invalid_may_choice} = Engine.handle_action(s1, :alice, {:respond, "yes"})
      assert {:ok, s2, evs} = Engine.handle_action(s1, :alice, {:respond, false})
      assert evs == []
      assert Zones.ids(s2, {:library, :alice}) == Zones.ids(state, {:library, :alice})
    end
  end

  describe "ETB counter replacements, double_counters, sacrifice, and owner_hand (CR 614.1c, 701.10e, 701.21a, 400.7)" do
    test "double_counters emits AddCounter for current count only (CR 701.10e / PIE finding #20)",
         %{store: store} do
      hydra = defn_by_name!(store, "Mossborn Hydra")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: hydra, label: "hydra", counters: %{"+1/+1" => 3, "stun" => 1}}
            ]
          },
          bob: %{}
        )

      hydra_oid = oid_for(state, labels, "hydra")

      {:ok, s1, evs} =
        VM.run(state, {:double_counters, :self, "+1/+1"}, %{
          controller_id: :alice,
          source_object_id: hydra_oid
        })

      assert [%Events.AddCounter{object_id: ^hydra_oid, kind: "+1/+1", amount: 3}] = evs
      assert Map.fetch!(s1.objects, hydra_oid).counters == %{"+1/+1" => 6, "stun" => 1}
    end

    test "sacrifice checks effective controller and bypasses indestructible; owner_hand returns to owner",
         %{store: store} do
      arcanis = defn_by_name!(store, "Arcanis the Omnipotent")
      zetalpa = defn_by_name!(store, "Zetalpa, Primal Dawn")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: arcanis, label: "arcanis"},
              %{card_def: zetalpa, label: "zetalpa"}
            ]
          },
          bob: %{}
        )

      arc_oid = oid_for(state, labels, "arcanis")
      zet_oid = oid_for(state, labels, "zetalpa")

      # Give Bob control of Alice's Arcanis: Alice cannot sacrifice it, Bob returning it puts it in Alice's hand.
      stolen_arc = %{Map.fetch!(state.objects, arc_oid) | controller_id: :bob}
      s_stolen = %{state | objects: Map.put(state.objects, arc_oid, stolen_arc)}

      {:ok, s_nosac, []} =
        VM.run(s_stolen, {:sacrifice, :self}, %{controller_id: :alice, source_object_id: arc_oid})

      assert Map.fetch!(s_nosac.objects, arc_oid).zone == :battlefield

      {:ok, s_bounced, _} =
        VM.run(s_stolen, {:move_zone, :self, :hand, %{}}, %{
          controller_id: :bob,
          source_object_id: arc_oid
        })

      view = Projection.omniscient(s_bounced)
      new_arc_oid = Map.fetch!(view.entity_to_object, labels["arcanis"])
      assert Map.fetch!(view.objects, new_arc_oid).zone == :hand
      assert Map.fetch!(view.objects, new_arc_oid).owner_id == :alice
      assert Map.fetch!(view.objects, new_arc_oid).controller_id == :alice

      # Sacrificing indestructible Zetalpa succeeds (CR 701.21a / CR 702.12b).
      {:ok, s_sac_zet, _} =
        VM.run(state, {:sacrifice, :self}, %{controller_id: :alice, source_object_id: zet_oid})

      view2 = Projection.omniscient(s_sac_zet)
      new_zet_oid = Map.fetch!(view2.entity_to_object, labels["zetalpa"])
      assert Map.fetch!(view2.objects, new_zet_oid).zone == :graveyard
    end
  end

  describe "Templates, AbilityWords, Slots, Matcher, Validator, CR 605.1a & Oracle.Bind" do
    test "AbilityWords strips CR 207.2c prefixes and preserves modal headers" do
      assert AbilityWords.strip_prefix("Raid — When {SELF} enters, draw a card.") ==
               "When {SELF} enters, draw a card."

      assert AbilityWords.strip_prefix("#{Preme.TestText.line!(:landfall_life)} gain 1 life.") ==
               "Whenever a land you control enters, gain 1 life."

      assert AbilityWords.strip_prefix("Choose one —") == "Choose one —"
    end

    test "Slots validates creature_token_spec, keyword_list, and permanent_trigger_filter strictly",
         %{lib: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}

      assert {:ok,
              %{
                power: 1,
                toughness: 1,
                colors: [:black, :green],
                types: [:creature],
                subtypes: ["Insect"]
              }} =
               Slots.parse_value(:creature_token_spec, "1/1 black and green Insect", slot_ctx)

      assert {:ok, %{colors: [], subtypes: ["Servo"]}} =
               Slots.parse_value(:creature_token_spec, "1/1 colorless Servo", slot_ctx)

      # Reject duplicate colors and "colorless" mixed with colors.
      assert {:error, _} =
               Slots.parse_value(:creature_token_spec, "1/1 red and red Goblin", slot_ctx)

      assert {:error, _} =
               Slots.parse_value(:creature_token_spec, "1/1 colorless and red Goblin", slot_ctx)

      assert {:error, _} = Slots.parse_value(:creature_token_spec, "1/1 red NotAType", slot_ctx)

      # keyword_list uses loaded keywords.yaml and rejects duplicates.
      assert {:ok, [:flying, :lifelink]} =
               Slots.parse_value(:keyword_list, "flying and lifelink", slot_ctx)

      assert {:error, _} = Slots.parse_value(:keyword_list, "flying and flying", slot_ctx)
      assert {:ok, [:prowess]} = Slots.parse_value(:keyword_list, "prowess", slot_ctx)
      assert {:error, _} = Slots.parse_value(:keyword_list, "banding", slot_ctx)

      # "permanent" uses `:permanent` (not `{:type, :permanent}`, CR 205.2a).
      assert {:ok, {:predicate, {:and, [:permanent, {:controller, :you}]}}} =
               Slots.parse_value(:permanent_trigger_filter, "a permanent you control", slot_ctx)

      assert {:ok,
              {:predicate,
               {:and, [:permanent, :other, :nontoken, {:type, :creature}, {:controller, :you}]}}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "another nontoken creature you control",
                 slot_ctx
               )
    end

    test "Matcher guards 'you may' atomic scope and bare-verb 'and' continuations (Finding #3)",
         %{lib: lib} do
      # Must NOT wrap mandatory ', then discard a card.' inside {:may, ...}.
      ab_may_then = %NormalizedAbility{
        line: 1,
        raw: "When {SELF} enters, you may draw a card, then discard a card.",
        text: "When {SELF} enters, you may draw a card, then discard a card."
      }

      assert :nomatch = Matcher.match(lib, ab_may_then)

      # Must NOT allow bare-verb 'lose 1 life' after a non-controller subject.
      ab_bad_and = %NormalizedAbility{
        line: 1,
        raw: "When {SELF} enters, each opponent loses 1 life and lose 1 life.",
        text: "When {SELF} enters, each opponent loses 1 life and lose 1 life."
      }

      assert :nomatch = Matcher.match(lib, ab_bad_and)

      # Valid controller continuation compiles cleanly.
      ab_good_and = %NormalizedAbility{
        line: 1,
        raw: Preme.TestText.line!(:upkeep_draw_loss),
        text: Preme.TestText.line!(:upkeep_draw_loss)
      }

      assert {:ok,
              %{
                effect:
                  {:seq, [{:draw_cards, :controller, 1}, {:change_life, :lose, :controller, 1}]}
              }, _} =
               Matcher.match(lib, ab_good_and)
    end

    test "CR 605.1a structural mana_ability? rejects surveil, mill, search_library, and may-draw (PIE finding #8)" do
      for op <- [
            {:surveil, :controller, 1},
            {:mill, :controller, 2},
            {:search_library, :controller, :any,
             %{
               max: 1,
               up_to?: false,
               destination: :battlefield,
               tapped?: true,
               reveal?: false,
               shuffle?: true
             }},
            {:may, :controller, {:draw_cards, :controller, 1}}
          ] do
        ab = %{
          kind: :activated,
          cost: [:tap],
          targets: [],
          effect: {:seq, [{:add_mana, :G, 1}, op]}
        }

        refute Characteristics.mana_ability?(ab)
      end

      assert :ok = Validator.validate_effect({:double_counters, :self, "+1/+1"})
      assert {:error, _} = Validator.validate_effect({:double_counters, :controller, "+1/+1"})
    end

    test "Oracle.Expectations bind and bind_any thread labels and reject duplicates/already-labeled objects",
         %{store: store} do
      goblin =
        Tokens.build_definition(%{
          power: 1,
          toughness: 1,
          colors: [:red],
          types: [:creature],
          subtypes: ["Goblin"]
        })

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: goblin, label: "known", kind: :token},
              %{card_def: goblin, kind: :token},
              %{card_def: goblin, kind: :token}
            ]
          },
          bob: %{}
        )

      # Duplicate label name rejected.
      assert {:fail, _} =
               Expectations.check(
                 state,
                 %{"bind_any" => %{"known" => %{"token" => true}}},
                 labels,
                 %{}
               )

      # Exact bind fails when 2 unlabeled Goblins match.
      assert {:fail, _} =
               Expectations.check(
                 state,
                 %{"bind" => %{"g1" => %{"token" => true, "name" => "Goblin Token"}}},
                 labels,
                 %{}
               )

      # bind_any binds 1, then exact bind finds the remaining 1 unlabeled Goblin.
      assert {:ok, labels1} =
               Expectations.check(
                 state,
                 %{"bind_any" => %{"g1" => %{"token" => true, "name" => "Goblin Token"}}},
                 labels,
                 %{}
               )

      assert {:ok, labels2} =
               Expectations.check(
                 state,
                 %{"bind" => %{"g2" => %{"token" => true, "name" => "Goblin Token"}}},
                 labels1,
                 %{}
               )

      assert labels2["g1"] != labels2["g2"]
      assert labels2["g1"] != labels["known"]
      assert labels2["g2"] != labels["known"]
    end

    test "CR 608.2d / CR 701.17b: :may rejects impossible mill/discard/sacrifice but allows draw/search on empty library",
         %{store: store} do
      plains = defn_by_name!(store, "Plains")
      cub = defn_by_name!(store, "Bear Cub")

      {state, labels} =
        make_state(store,
          alice: %{library: [%{card_def: plains, label: "p1"}], hand: []},
          bob: %{battlefield: [%{card_def: cub, label: "bob_bear"}]}
        )

      bob_bear_oid = oid_for(state, labels, "bob_bear")
      ctx = %{controller_id: :alice, source_object_id: bob_bear_oid}

      # Mill 2 from 1-card library: choice is not offered (CR 701.17b / CR 608.2d), library unchanged.
      assert {:ok, state_m_done,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :mill}]} =
               VM.run(state, {:may, :controller, {:mill, :controller, 2}}, ctx)

      assert length(Zones.ids(state_m_done, {:library, :alice})) == 1

      # Direct handle_confirm_may still defensively rejects `true` when illegal.
      assert {:error, :illegal_may_choice} =
               VM.handle_confirm_may(
                 state,
                 %Prompt{
                   id: 1,
                   player_id: :alice,
                   kind: :confirm_may,
                   message: "",
                   options: %{},
                   continuation: {VM, :handle_confirm_may, %{}}
                 },
                 true,
                 %{
                   inner_op: {:mill, :controller, 2},
                   pending_players: [],
                   consenting: [],
                   bind_players?: {false, :controller},
                   frames: [],
                   ctx: ctx,
                   env: %{},
                   on_complete: nil
                 }
               )

      # Discard 1 from empty hand: choice is not offered, completes without discarding.
      assert {:ok, _state_d_done,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :discard_cards}]} =
               VM.run(state, {:may, :controller, {:discard_cards, :controller, 1}}, ctx)

      # Sacrifice permanent controlled by opponent: choice is not offered, completes without sacrificing.
      assert {:ok, _state_s_done,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :sacrifice}]} =
               VM.run(state, {:may, :controller, {:sacrifice, :self}}, ctx)

      # Draw from empty library is legal per CR 121.3 / CR 608.2d.
      {empty_state, _} = make_state(store, alice: %{library: []}, bob: %{})

      {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, state_dr, _} =
        VM.run(empty_state, {:may, :controller, {:draw_cards, :controller, 1}}, %{
          controller_id: :alice
        })

      assert {:ok, state_dr_done, _} = Engine.handle_action(state_dr, :alice, {:respond, true})
      assert state_dr_done.players[:alice].drew_from_empty_library? == true

      # Search empty library is legal per CR 701.23a.
      search_op =
        {:search_library, :controller, :any,
         %{
           max: 1,
           up_to?: false,
           destination: :battlefield,
           tapped?: true,
           reveal?: false,
           shuffle?: true
         }}

      {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, state_sr, _} =
        VM.run(empty_state, {:may, :controller, search_op}, %{controller_id: :alice})

      assert {:awaiting_input, :alice, %Prompt{kind: :search_library}, _s2, _} =
               Engine.handle_action(state_sr, :alice, {:respond, true})
    end

    test "D17 / CR 101.4 / CR 608.2d: :may tracks consenting players in APNAP order and validates per player",
         %{store: store} do
      plains = defn_by_name!(store, "Plains")

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :bob,
          step: :precombat_main,
          seed: 11,
          predefined_tokens: CardStore.predefined_tokens(store),
          players: %{
            alice: %{library: [%{card_def: plains}]},
            bob: %{library: []},
            carol: %{library: [%{card_def: plains}]}
          }
        })

      {:awaiting_input, :bob, %Prompt{kind: :confirm_may}, s1, _} =
        VM.run(state, {:may, :each_player, {:change_life, :gain, :controller, 1}}, %{
          controller_id: :alice
        })

      {:awaiting_input, :carol, %Prompt{kind: :confirm_may}, s2, _} =
        Engine.handle_action(s1, :bob, {:respond, true})

      {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, s3, _} =
        Engine.handle_action(s2, :carol, {:respond, false})

      {:ok, s4, evs} = Engine.handle_action(s3, :alice, {:respond, true})

      # Bob and Alice chose true (Carol chose false): Bob and Alice each gain 1 life simultaneously.
      assert s4.players[:bob].life == 21
      assert s4.players[:carol].life == 20
      assert s4.players[:alice].life == 21
      assert Enum.map(evs, & &1.player_id) == [:bob, :alice]

      # Per-player legality (CR 701.17b / CR 608.2d): Bob has empty library so choice is
      # skipped for Bob and offered only to Carol and Alice in APNAP order.
      {:awaiting_input, :carol, %Prompt{kind: :confirm_may}, sm2, _} =
        VM.run(state, {:may, :each_player, {:mill, :controller, 1}}, %{controller_id: :alice})

      {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, sm3, _} =
        Engine.handle_action(sm2, :carol, {:respond, true})

      {:ok, sm4, _} = Engine.handle_action(sm3, :alice, {:respond, false})
      assert length(Zones.ids(sm4, {:graveyard, :carol})) == 1
      assert Zones.ids(sm4, {:graveyard, :alice}) == []
    end

    test "CR 400.7e / CR 603.6c: :move_zone on :dies trigger finds card in graveyard unless moved again",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")

      {state, labels} =
        make_state(store,
          alice: %{battlefield: [%{card_def: cub, label: "bear"}]},
          bob: %{}
        )

      old_oid = oid_for(state, labels, "bear")

      {after_die, [%Events.MoveZone{object_id: ^old_oid, new_object_id: gy_oid} = die_ev]} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: old_oid,
            to: {:graveyard, :alice},
            controller_id: :alice,
            reason: :sba
          }
        ])

      assert gy_oid in Zones.ids(after_die, {:graveyard, :alice})

      # Self-dies return to owner's hand succeeds while still in graveyard.
      {:ok, returned, _} =
        VM.run(after_die, {:move_zone, :self, :hand, %{}}, %{
          controller_id: :alice,
          source_object_id: old_oid,
          triggering_subject: {:object, old_oid},
          triggering_event: die_ev
        })

      assert Zones.ids(returned, {:graveyard, :alice}) == []
      assert length(Zones.ids(returned, {:hand, :alice})) == 1

      # Triggering-object dies return also succeeds.
      {:ok, returned2, _} =
        VM.run(after_die, {:move_zone, :triggering_object, :hand, %{}}, %{
          controller_id: :alice,
          source_object_id: 9999,
          triggering_subject: {:object, old_oid},
          triggering_event: die_ev
        })

      assert length(Zones.ids(returned2, {:hand, :alice})) == 1

      # If the card left the graveyard (e.g. exiled) before resolution, CR 400.7e finds nothing.
      {exiled, _} =
        EventPipeline.apply_all(after_die, [
          %Events.MoveZone{object_id: gy_oid, to: :exile, controller_id: :alice, reason: :effect}
        ])

      {:ok, unchanged, _} =
        VM.run(exiled, {:move_zone, :self, :hand, %{}}, %{
          controller_id: :alice,
          source_object_id: old_oid,
          triggering_subject: {:object, old_oid},
          triggering_event: die_ev
        })

      assert Zones.ids(unchanged, {:hand, :alice}) == []
      assert length(Zones.ids(unchanged, :exile)) == 1
    end

    test "CR 508.5 & that_player: DeclareAttackers resolves :triggering_player to defending player and Matcher compiles that player",
         %{store: store, lib: lib} do
      cub = defn_by_name!(store, "Bear Cub")

      # "Whenever {SELF} attacks" has no player antecedent for "that player" (CR 508.5
      # uses "defending player"); Matcher rejects it while combat-damage-to-player compiles.
      attack_ab = %NormalizedAbility{
        line: 1,
        raw: "Whenever ~ attacks, that player loses 1 life.",
        text: "Whenever {SELF} attacks, that player loses 1 life."
      }

      assert :nomatch = Matcher.match(lib, attack_ab)

      dmg_ab = %NormalizedAbility{
        line: 1,
        raw: "Whenever ~ deals combat damage to a player, that player discards a card.",
        text: "Whenever {SELF} deals combat damage to a player, that player discards a card."
      }

      assert {:ok, compiled_dmg, _trace} = Matcher.match(lib, dmg_ab)
      assert compiled_dmg.event == :deals_combat_damage_to_player
      assert compiled_dmg.effect == {:discard_cards, :triggering_player, 1}

      {state, labels} =
        make_state(store,
          alice: %{battlefield: [%{card_def: cub, label: "atk"}]},
          bob: %{battlefield: [%{card_def: cub, label: "pw"}]}
        )

      atk_oid = oid_for(state, labels, "atk")
      pw_oid = oid_for(state, labels, "pw")

      # Attacking player Bob: :triggering_player is :bob (not attacker controller :alice).
      ev_player = %Events.DeclareAttackers{
        player_id: :alice,
        attackers: %{atk_oid => {:player, :bob}}
      }

      ctx_player = %{
        controller_id: :alice,
        source_object_id: atk_oid,
        triggering_subject: {:object, atk_oid},
        triggering_event: ev_player
      }

      assert [:bob] = Eval.resolve_players(state, :triggering_player, ctx_player)

      {:ok, after_loss, _} =
        VM.run(state, {:change_life, :lose, :triggering_player, 1}, ctx_player)

      assert after_loss.players[:bob].life == 19
      assert after_loss.players[:alice].life == 20

      # Attacking a permanent controlled by Bob: :triggering_player is still :bob.
      ev_obj = %Events.DeclareAttackers{
        player_id: :alice,
        attackers: %{atk_oid => {:object, pw_oid}}
      }

      assert [:bob] =
               Eval.resolve_players(state, :triggering_player, %{
                 controller_id: :alice,
                 source_object_id: atk_oid,
                 triggering_subject: {:object, atk_oid},
                 triggering_event: ev_obj
               })
    end

    test "CR 605.1a: Characteristics.mana_ability?/1 checks 4-tuple library :move_zone and allows :shuffle_library" do
      mk_ab = fn eff -> %{kind: :activated, cost: [:tap], targets: [], effect: eff} end

      # 4-tuple move_zone to/from library disqualifies mana ability.
      refute Characteristics.mana_ability?(
               mk_ab.({:seq, [{:add_mana, :G, 1}, {:move_zone, :self, {:library, :top}, %{}}]})
             )

      refute Characteristics.mana_ability?(
               mk_ab.(
                 {:seq,
                  [{:add_mana, :G, 1}, {:move_zone, {:objects_in, :library, :any}, :hand, %{}}]}
               )
             )

      # Non-library move_zone and :shuffle_library do not move cards to/from library.
      assert Characteristics.mana_ability?(
               mk_ab.({:seq, [{:add_mana, :G, 1}, {:move_zone, :self, :hand, %{}}]})
             )

      assert Characteristics.mana_ability?(mk_ab.({:seq, [{:add_mana, :G, 1}, :shuffle_library]}))
    end

    test "CR 205.3m: 1-character creature type Q is accepted in slots while invalid 1-char types fail",
         %{lib: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}

      assert {:ok, %{subtypes: ["Q"]}} =
               Slots.parse_value(:creature_token_spec, "1/1 blue Q", slot_ctx)

      assert {:error, _} = Slots.parse_value(:creature_token_spec, "1/1 blue Z", slot_ctx)

      assert {:ok,
              {:exists,
               {:objects_in, :battlefield, {:and, [:other, {:subtype, "Q"}, {:controller, :you}]}}}} =
               Slots.parse_value(:if_condition, "if you control another Q", slot_ctx)

      assert {:error, _} = Slots.parse_value(:if_condition, "if you control another Z", slot_ctx)
    end
  end

  describe "Merge Review Regressions (Findings 1–6)" do
    test "Finding 1: that_creature / that_player rejected on spells, activated abilities, non-matching triggers, and targeted triggers",
         %{lib: lib} do
      # Spell with "that creature" referring to a single prior creature target resolves
      # anaphorically to {:slot, :t1} (never :triggering_object); without a prior target it fails.
      spell_ab = %NormalizedAbility{
        line: 1,
        raw: "#{Preme.TestText.line!(:shrink_two)} Return that creature to its owner's hand.",
        text: "#{Preme.TestText.line!(:shrink_two)} Return that creature to its owner's hand."
      }

      assert {:ok,
              %{
                kind: :spell,
                effect:
                  {:seq,
                   [
                     {:register_effect, :continuous, %{target: {:slot, :t1}}},
                     {:move_zone, {:slot, :t1}, :hand, %{}}
                   ]}
              }, _} = Matcher.match(lib, spell_ab, spell_card?: true)

      spell_no_antecedent = %NormalizedAbility{
        line: 1,
        raw: "Return that creature to its owner's hand.",
        text: "Return that creature to its owner's hand."
      }

      assert :nomatch = Matcher.match(lib, spell_no_antecedent, spell_card?: true)

      # Trigger with prior object target + "that creature" resolves anaphorically to {:slot, :t1}.
      targeted_etb = %NormalizedAbility{
        line: 1,
        raw:
          "When {SELF} enters, target creature gets -2/-2 until end of turn. Return that creature to its owner's hand.",
        text:
          "When {SELF} enters, target creature gets -2/-2 until end of turn. Return that creature to its owner's hand."
      }

      assert {:ok,
              %{
                kind: :triggered,
                effect:
                  {:seq,
                   [
                     {:register_effect, :continuous, %{target: {:slot, :t1}}},
                     {:move_zone, {:slot, :t1}, :hand, %{}}
                   ]}
              }, _} = Matcher.match(lib, targeted_etb)

      # Trigger whose event yields no triggering player must NOT match "that player".
      etb_that_player = %NormalizedAbility{
        line: 1,
        raw: "When {SELF} enters, that player loses 1 life.",
        text: "When {SELF} enters, that player loses 1 life."
      }

      assert :nomatch = Matcher.match(lib, etb_that_player)

      # Activated ability with "that creature" must NOT match.
      act_that_creature = %NormalizedAbility{
        line: 1,
        raw: "{T}: Return that creature to its owner's hand.",
        text: "{T}: Return that creature to its owner's hand."
      }

      assert :nomatch = Matcher.match(lib, act_that_creature)

      # Valid untargeted trigger with triggering object still matches.
      valid_etb = %NormalizedAbility{
        line: 1,
        raw: Preme.TestText.line!(:entry_counter),
        text: Preme.TestText.line!(:entry_counter)
      }

      assert {:ok,
              %{
                kind: :triggered,
                effect: {:modify_counters, :add, :triggering_object, "+1/+1", 1}
              }, _} =
               Matcher.match(lib, valid_etb)
    end

    test "Finding 2 (CR 608.2b / PIE #11): {:object_stat, _, {:slot, id}} returns :no_information for illegal target and VM skips dependent op",
         %{store: store} do
      {state, _} = make_state(store, alice: %{}, bob: %{})

      ctx = %{
        controller_id: :alice,
        targets: %{t1: []},
        illegal_targets: %{t1: [{:object, 999}]}
      }

      expr = {:add, {:object_stat, :power, {:slot, :t1}}, 2}
      assert :no_information == Eval.eval_int_checked(state, expr, ctx)
      assert :no_information == Eval.eval_bool_checked(state, {:cmp, :gte, expr, 3}, ctx)

      # VM skips the op needing illegal-target stat (must NOT gain 0+2 = 2 life),
      # while still executing an independent following op in :seq.
      effect =
        {:seq,
         [{:change_life, :gain, :controller, expr}, {:change_life, :lose, :each_opponent, 1}]}

      {:ok, next_state, _evs} = VM.run(state, effect, ctx)
      assert next_state.players[:alice].life == 20
      assert next_state.players[:bob].life == 19
    end

    test "Finding 4: conditional static ability with :objects_in evaluates against working layer state without recursion",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      elf = defn_by_name!(store, "Llanowar Elves")

      cond_static_def = %{
        cub
        | abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: :self,
              condition:
                {:exists,
                 {:objects_in, :battlefield,
                  {:and, [:other, {:subtype, "Elf"}, {:controller, :you}]}}},
              modifications: [{:layer7c, {:modify_pt, {2, 2}}}],
              source_zones: [:battlefield]
            }
          ]
      }

      {s_with_elf, labels1} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: cond_static_def, label: "hero"},
              %{card_def: elf, label: "elf"}
            ]
          },
          bob: %{}
        )

      chars_with = Characteristics.get!(s_with_elf, oid_for(s_with_elf, labels1, "hero"))
      assert chars_with.power == 4
      assert chars_with.toughness == 4

      {s_alone, labels2} =
        make_state(store,
          alice: %{battlefield: [%{card_def: cond_static_def, label: "hero"}]},
          bob: %{}
        )

      chars_alone = Characteristics.get!(s_alone, oid_for(s_alone, labels2, "hero"))
      assert chars_alone.power == 2
      assert chars_alone.toughness == 2
    end

    test "Finding 5 (CR 613.7c): CreateToken with enters_with_counters populates counter_timestamps",
         %{store: store} do
      {state, _} = make_state(store, alice: %{}, bob: %{})

      tok_def =
        Tokens.build_definition(%{
          power: 0,
          toughness: 0,
          colors: [:green],
          types: [:creature],
          subtypes: ["Hydra"]
        })

      {s1, [%Events.CreateToken{object_ids: [tok_oid]}]} =
        EventPipeline.apply_event(state, %Events.CreateToken{
          controller_id: :alice,
          token_def: tok_def,
          amount: 1,
          enters_with_counters: %{"+1/+1" => 2}
        })

      tok_obj = Map.fetch!(s1.objects, tok_oid)
      assert tok_obj.counters == %{"+1/+1" => 2}
      assert tok_obj.counter_timestamps == %{"+1/+1" => tok_obj.timestamp}
    end

    test "Finding 6: creature_token_spec enforces English color-list conjunction and player clauses enforce verb agreement",
         %{lib: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}

      assert {:ok, %{colors: [:white, :blue, :red]}} =
               Slots.parse_value(
                 :creature_token_spec,
                 "1/1 white, blue, and red Dragon",
                 slot_ctx
               )

      assert {:error, _} =
               Slots.parse_value(:creature_token_spec, "1/1 white, blue Bird", slot_ctx)

      assert {:error, _} =
               Slots.parse_value(:creature_token_spec, "1/1 white and blue, red Dragon", slot_ctx)

      assert {:error, _} =
               Slots.parse_value(:creature_token_spec, "1/1 white, and blue Bird", slot_ctx)

      bad_2p = %NormalizedAbility{
        line: 1,
        raw: "When {SELF} enters, you loses 1 life.",
        text: "When {SELF} enters, you loses 1 life."
      }

      bad_3s = %NormalizedAbility{
        line: 1,
        raw: "When {SELF} enters, each opponent gain 1 life.",
        text: "When {SELF} enters, each opponent gain 1 life."
      }

      assert :nomatch = Matcher.match(lib, bad_2p)
      assert :nomatch = Matcher.match(lib, bad_3s)
    end
  end
end
