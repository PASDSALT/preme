defmodule Preme.BatchNTest do
  use ExUnit.Case, async: true

  alias Preme.CardLoader
  alias Preme.CardStore
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Oracle.Pending
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.Replacements
  alias Preme.Zones

  setup_all do
    {:ok, store} = CardLoader.load_default()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    state.objects
    |> Enum.find_value(fn {oid, obj} -> if obj.entity_id == eid, do: oid end)
  end

  describe "CR 701.17b / CR 608.2d: optional :may is not offered when impossible" do
    test "optional mill is skipped when library has fewer cards than N, offered at exact N", %{
      store: store,
      token_index: token_index
    } do
      {st_short, _} =
        build_state(
          %{"alice" => %{"library" => ["Plains"], "filler" => 0}, "bob" => %{"filler" => 0}},
          store,
          token_index
        )

      assert {:ok, st_after, [%Events.OptionalActionDeclined{player_id: :alice, action: :mill}]} =
               VM.run(st_short, {:may, :controller, {:mill, :controller, 2}}, %{
                 controller_id: :alice
               })

      assert length(Zones.card_ids(st_after, {:library, :alice})) == 1

      {st_exact, _} =
        build_state(
          %{
            "alice" => %{"library" => ["Plains", "Island"], "filler" => 0},
            "bob" => %{"filler" => 0}
          },
          store,
          token_index
        )

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, st_prompt, []} =
               VM.run(st_exact, {:may, :controller, {:mill, :controller, 2}}, %{
                 controller_id: :alice
               })

      # CR 404.3: both milled cards entered Alice's graveyard at the same time.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_pr, st_order, _evs} =
        Engine.handle_action(st_prompt, :alice, {:respond, true})

      assert {:ok, st_milled, _evs} =
               Engine.handle_action(
                 st_order,
                 :alice,
                 {:respond, order_pr.id, order_pr.options.cards}
               )

      assert Zones.card_ids(st_milled, {:library, :alice}) == []
      assert length(Zones.card_ids(st_milled, {:graveyard, :alice})) == 2
    end

    test "optional +1/+1 counter on :self is skipped when source left the battlefield", %{
      store: store,
      token_index: token_index
    } do
      {state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, token_index)

      # source_object_id 999999 is no longer a live battlefield object (CR 400.7 / CR 608.2d).
      assert {:ok, ^state,
              [%Events.OptionalActionDeclined{player_id: :alice, action: :modify_counters}]} =
               VM.run(state, {:may, :controller, {:modify_counters, :add, :self, "+1/+1", 1}}, %{
                 controller_id: :alice,
                 source_object_id: 999_999
               })
    end
  end

  describe "CR 616.1: commuting self-ETB replacements on same entering permanent" do
    test "two-line enters tapped + choose a color auto-orders without replacement_order prompt",
         %{
           store: store,
           token_index: token_index
         } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Plains", "Plains"],
              "hand" => [%{"heart" => "Coldsteel Heart"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      heart_oid = live_oid(state, labels, "heart")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_pay, _} =
               Engine.handle_action(state, :alice, {:cast_spell, heart_oid})

      assert {:ok, st_stack, _} = Engine.handle_action(st_pay, :alice, {:respond, :auto_pay})
      assert {:ok, st_bob, _} = Engine.handle_action(st_stack, :alice, :pass_priority)

      # Directly prompts for color (never :choose_replacement) and records ReplacementsOrdered on completion.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_color}, st_color, _evs} =
               Engine.handle_action(st_bob, :bob, :pass_priority)

      assert {:ok, st_done, evs_done} = Engine.handle_action(st_color, :alice, {:respond, :green})
      assert Enum.any?(evs_done, &match?(%Events.ReplacementsOrdered{player_id: :alice}, &1))
      new_oid = live_oid(st_done, labels, "heart")
      obj = Map.fetch!(st_done.objects, new_oid)
      assert obj.zone == :battlefield
      assert obj.tapped? == true
      assert obj.choices == %{color: :green}
    end
  end

  describe "CR 601.2g / 605.1a: explicit pay with painland" do
    test "pay: [kforest] selects damage-dealing red mana ability for {R} and painless {C} for generic",
         %{store: store, token_index: token_index} do
      scenario = %{
        "id" => "painland-explicit-pay",
        "setup" => %{
          "alice" => %{
            "life" => 10,
            "battlefield" => [
              %{"kf1" => "Karplusan Forest"},
              %{"kf2" => "Karplusan Forest"}
            ],
            "hand" => [
              %{"bolt" => "Burst Lightning"},
              %{"gear" => "Adventuring Gear"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "bolt", "targets" => ["bob"], "pay" => ["kf1"]}},
          %{"expect" => %{"alice" => %{"life" => 9}, "kf1" => %{"tapped" => true}}},
          %{"pass_until" => "stack_empty"},
          %{"cast" => %{"card" => "gear", "pay" => ["kf2"]}},
          %{"expect" => %{"alice" => %{"life" => 9}, "kf2" => %{"tapped" => true}}}
        ]
      }

      res = Runner.run_scenario(scenario, "inline.yaml", store, token_index)
      assert res.status == :pass, "unexpected failure: #{inspect(res)}"
    end
  end

  describe "Preme.Oracle.Pending checked pending list" do
    test "parses valid TSV and rejects malformed, duplicate, or unknown reasons" do
      tsv = """
      # comment
      scenario\treason
      oracle/scenarios/core/a.yaml#s1\tcard Sphere of Law
      oracle/scenarios/core/b.yaml#s2\tchallenge
      """

      assert {:ok, entries} = Pending.parse(tsv)

      assert entries == %{
               "oracle/scenarios/core/a.yaml#s1" => {:card, "Sphere of Law"},
               "oracle/scenarios/core/b.yaml#s2" => :challenge
             }

      assert {:error, {:duplicate_pending_entry, 2, "a.yaml#s1"}} =
               Pending.parse("a.yaml#s1\tchallenge\na.yaml#s1\tchallenge\n")

      assert {:error, {:invalid_pending_reason, 1, "wip"}} =
               Pending.parse("a.yaml#s1\twip\n")

      assert {:error, {:invalid_pending_reason, 1, "card"}} =
               Pending.parse("a.yaml#s1\tcard \n")

      assert {:error, {:invalid_pending_key, 1, "no-hash"}} =
               Pending.parse("no-hash\tchallenge\n")
    end

    test "marks matching failures pending and fails on pass, reason mismatch, tier1/2, or stale entries" do
      pending = %{
        "core/a.yaml#ok_card" => {:card, "Sphere of Law"},
        "core/a.yaml#wrong_card" => {:card, "Fire"},
        "core/a.yaml#now_passes" => {:card, "Sphere of Law"},
        "core/b.yaml#ok_chal" => :challenge,
        "core/b.yaml#chal_comp" => :challenge,
        "cards/t1.yaml#<tier1>" => {:card, "Foo"},
        "cards/t2.yaml#<tier2>" => {:card, "Bar"},
        "core/stale.yaml#gone" => {:card, "Old Card"}
      }

      raw = [
        %{
          file: "core/a.yaml",
          id: "ok_card",
          kind: :scenario,
          status: :fail,
          reason: "card does not compile: Sphere of Law ({:unmatched_ability, 1, \"...\"})"
        },
        %{
          file: "core/a.yaml",
          id: "wrong_card",
          kind: :scenario,
          status: :fail,
          reason: "card does not compile: Fire Elemental ({:unmatched_ability, 1, \"...\"})"
        },
        %{
          file: "core/a.yaml",
          id: "now_passes",
          kind: :scenario,
          status: :pass,
          reason: nil
        },
        %{
          file: "core/b.yaml",
          id: "ok_chal",
          kind: :scenario,
          status: :fail,
          reason: "unanswered question: may for alice"
        },
        %{
          file: "core/b.yaml",
          id: "chal_comp",
          kind: :scenario,
          status: :fail,
          reason: "card does not compile: Bojuka Brigand ({:unmatched_ability, 1, \"...\"})"
        },
        %{
          file: "cards/t1.yaml",
          id: "<tier1>",
          kind: :tier1,
          status: :fail,
          reason: "card does not compile: Foo (...)"
        },
        %{
          file: "cards/t2.yaml",
          id: "<tier2>",
          kind: :tier2,
          status: :fail,
          reason: "card does not compile: Bar (...)"
        },
        %{
          file: "core/unlisted.yaml",
          id: "fails",
          kind: :scenario,
          status: :fail,
          reason: "expectation failed"
        }
      ]

      applied = Pending.apply_to_results(raw, pending, check_stale?: true)
      by_key = Map.new(applied, fn r -> {"#{r.file}##{r.id}", r} end)

      assert by_key["core/a.yaml#ok_card"].status == :pending
      assert by_key["core/a.yaml#ok_card"].pending_reason == "card Sphere of Law"

      assert by_key["core/a.yaml#wrong_card"].status == :fail
      assert by_key["core/a.yaml#wrong_card"].reason =~ "different reason"

      assert by_key["core/a.yaml#now_passes"].status == :fail
      assert by_key["core/a.yaml#now_passes"].reason =~ "pending scenario passed"

      assert by_key["core/b.yaml#ok_chal"].status == :pending
      assert by_key["core/b.yaml#ok_chal"].pending_reason == "challenge"

      assert by_key["core/b.yaml#chal_comp"].status == :fail
      assert by_key["core/b.yaml#chal_comp"].reason =~ "different reason"

      assert by_key["cards/t1.yaml#<tier1>"].status == :fail
      assert by_key["cards/t1.yaml#<tier1>"].reason =~ "cannot suppress a tier1"

      assert by_key["cards/t2.yaml#<tier2>"].status == :fail
      assert by_key["cards/t2.yaml#<tier2>"].reason =~ "cannot suppress a tier2"

      assert by_key["core/unlisted.yaml#fails"].status == :fail
      assert by_key["core/unlisted.yaml#fails"].reason == "expectation failed"

      assert by_key["core/stale.yaml#gone"].status == :fail
      assert by_key["core/stale.yaml#gone"].reason =~ "stale pending entry"

      # With check_stale?: false (path-filtered run), stale entries are not added.
      partial = Pending.apply_to_results(raw, pending, check_stale?: false)
      refute Enum.any?(partial, &(&1.file == "core/stale.yaml"))
    end

    test "committed baselines/oracle_pending.tsv parses cleanly with no Tier 1/2 entries" do
      assert {:ok, entries} = Pending.read(Pending.default_path(), allow_missing?: false)
      assert map_size(entries) > 0

      refute Enum.any?(Map.keys(entries), fn k ->
               String.ends_with?(k, "#<tier1>") or String.ends_with?(k, "#<tier2>")
             end)
    end

    test "blocks :deck, rejects crashes/setup/invariant failures under :challenge, and matches semicolon cites.card" do
      pending = %{
        "decks/d.yaml#<deck>" => {:card, "Foo"},
        "templates/t.yaml#s1" => {:card, "Bumi Bash"},
        "core/c.yaml#crash" => :challenge,
        "core/c.yaml#setup" => :challenge,
        "core/c.yaml#unknown_card" => :challenge,
        "core/c.yaml#proj" => :challenge,
        "core/c.yaml#leak" => :challenge,
        "core/c.yaml#check" => :challenge,
        "core/c.yaml#lands" => :challenge
      }

      raw = [
        %{
          file: "decks/d.yaml",
          id: "<deck>",
          kind: :deck,
          status: :fail,
          reason: "card does not compile: Foo (...)"
        },
        %{
          file: "templates/t.yaml",
          id: "s1",
          kind: :scenario,
          status: :fail,
          reason: "cites.card Bumi Bash does not compile in full; unmatched abilities: line 1"
        },
        %{
          file: "core/c.yaml",
          id: "crash",
          kind: :scenario,
          status: :fail,
          reason: "exception: boom"
        },
        %{
          file: "core/c.yaml",
          id: "setup",
          kind: :scenario,
          status: :fail,
          reason: "setup failed: :bad_zone"
        },
        %{
          file: "core/c.yaml",
          id: "unknown_card",
          kind: :scenario,
          status: :fail,
          reason: "unknown card in setup: Not A Card"
        },
        %{
          file: "core/c.yaml",
          id: "proj",
          kind: :scenario,
          status: :fail,
          reason: "projection check (1) for alice failed: missing prompt"
        },
        %{
          file: "core/c.yaml",
          id: "leak",
          kind: :scenario,
          status: :fail,
          reason: "event leak (L1) for alice: hidden library card"
        },
        %{
          file: "core/c.yaml",
          id: "check",
          kind: :scenario,
          status: :fail,
          reason: "oracle check failed: invariant violated"
        },
        %{
          file: "core/c.yaml",
          id: "lands",
          kind: :scenario,
          status: :fail,
          reason: "lands_only payment violation: tapped nonland"
        }
      ]

      applied = Pending.apply_to_results(raw, pending, check_stale?: true)
      by_key = Map.new(applied, fn r -> {"#{r.file}##{r.id}", r} end)

      assert by_key["decks/d.yaml#<deck>"].status == :fail
      assert by_key["decks/d.yaml#<deck>"].reason =~ "cannot suppress a deck"

      assert by_key["templates/t.yaml#s1"].status == :pending
      assert by_key["templates/t.yaml#s1"].pending_reason == "card Bumi Bash"

      for id <- ~w(crash setup unknown_card proj leak check lands) do
        res = by_key["core/c.yaml##{id}"]
        assert res.status == :fail, "expected #{id} not to be downgraded to :pending"
        assert res.reason =~ "different reason"
      end
    end
  end

  describe "Review fixes (Batch N)" do
    test "CR 616.1e-f / 614.12: multiple counter-entry replacements with Doubling Season prompt :choose_replacement",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Doubling Season"],
              "hand" => [%{"pw" => "Ajani, Caller of the Pride"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      pw_oid = live_oid(state, labels, "pw")
      %GameObject{} = pw_obj = Map.fetch!(state.objects, pw_oid)

      extra_etb = %{
        id: {:line, 99},
        line: 99,
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self,
        replace_with: {:enters_with_counters, "+1/+1", 2},
        text: "This permanent enters with two +1/+1 counters on it."
      }

      pw_base2 = %{pw_obj.base | abilities: [extra_etb | pw_obj.base.abilities]}
      pw_obj2 = %GameObject{pw_obj | base: pw_base2}

      state = %{state | objects: Map.put(state.objects, pw_oid, pw_obj2)}
      move = %Events.MoveZone{object_id: pw_oid, from: {:hand, :alice}, to: :battlefield}

      assert {:choose, :alice, :choose_replacement, opts, _plan} =
               Replacements.plan_batch(state, [move])

      assert length(opts.candidates) >= 2
    end

    test "CR 614.12: an unrelated global entry effect does not require ordering tap and color",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Authority of the Consuls"],
              "hand" => [%{"heart" => "Coldsteel Heart"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      heart_oid = live_oid(state, labels, "heart")
      move = %Events.MoveZone{object_id: heart_oid, from: {:hand, :alice}, to: :battlefield}

      assert {:choose, :alice, :choose_color, _, plan} = Replacements.plan_batch(state, [move])
      assert {:done, events} = Replacements.resume(state, plan, :red)

      assert [%Events.MoveZone{enters_tapped?: true, choices: %{color: :red}}] =
               Enum.filter(events, &match?(%Events.MoveZone{}, &1))
    end

    test "CR 701.41a: support_n omits :other on instants/sorceries and keeps :other on permanents",
         %{store: store} do
      {:ok, lead} = CardStore.fetch_by_name(store, "Lead by Example")
      [lead_ab] = lead.abilities
      [lead_spec] = lead_ab.targets
      assert lead_spec.filter == {:and, [:permanent, {:type, :creature}]}

      assert {:ok, %{description: "up to two target creatures"}} =
               Descriptions.format_target_spec(lead_spec, {0, 2})

      {:ok, aerie} = CardStore.fetch_by_name(store, "Aerie Auxiliary")
      aerie_support = Enum.find(aerie.abilities, &(&1.kind == :triggered))
      [aerie_spec] = aerie_support.targets
      assert aerie_spec.filter == {:and, [:other, :permanent, {:type, :creature}]}

      assert {:ok, %{description: "up to two other target creatures"}} =
               Descriptions.format_target_spec(aerie_spec, {0, 2})
    end

    test "CR 800.4f: counter_spell_unless_controller_pays compiles to :counter_unless_pays and counters a lost player's spell",
         %{store: store, token_index: token_index} do
      {:ok, mana_leak} = CardStore.fetch_by_name(store, "Mana Leak")
      [ab] = mana_leak.abilities

      assert {:counter_unless_pays, {:controller_of, {:slot, :t1}}, [mana: %{generic: 3}],
              {:slot, :t1}} = ab.effect

      {state, labels} =
        build_state(
          %{
            "turn" => %{"active" => "bob", "step" => "precombat_main"},
            "alice" => %{},
            "bob" => %{
              "battlefield" => ["Forest", "Forest"],
              "hand" => [%{"spell" => "Bear Cub"}]
            }
          },
          store,
          token_index
        )

      spell_oid = live_oid(state, labels, "spell")

      assert {:awaiting_input, :bob, %Prompt{kind: :pay_mana}, st_pay, _} =
               Engine.handle_action(state, :bob, {:cast_spell, spell_oid})

      assert {:ok, st_stack, _} = Engine.handle_action(st_pay, :bob, {:respond, :auto_pay})
      [stack_oid] = Zones.ids(st_stack, :stack)

      # Mark Bob as having left the game while Bob's spell is still on the stack (CR 800.4f).
      bob = %{Map.fetch!(st_stack.players, :bob) | lost?: true}
      st_lost = %{st_stack | players: Map.put(st_stack.players, :bob, bob)}

      ctx = %{controller_id: :alice, targets: %{t1: [{:object, stack_oid}]}}

      # Compiled :counter_unless_pays counters the spell without prompting the lost controller.
      assert {:ok, st_after, _evs} = VM.run(st_lost, ab.effect, ctx)
      assert Zones.ids(st_after, :stack) == []

      # Direct :may_pay_cost with bind_players?: false also runs if_not_paid when payer left.
      may_pay_ir =
        {:may_pay_cost, {:controller_of, {:slot, :t1}}, [mana: %{generic: 3}],
         %{
           bind_players?: false,
           if_paid: nil,
           if_not_paid: {:counter_stack_object, {:slot, :t1}}
         }}

      assert {:ok, st_after2, _evs2} = VM.run(st_lost, may_pay_ir, ctx)
      assert Zones.ids(st_after2, :stack) == []
    end

    test "CR 608.2d: optional mill/discard checks the target player's library/hand, not the prompted player's",
         %{store: store, token_index: token_index} do
      {st_alice_empty, _} =
        build_state(
          %{
            "alice" => %{"library" => [], "hand" => [], "filler" => 0},
            "bob" => %{
              "library" => ["Plains", "Island", "Swamp"],
              "hand" => ["Plains", "Island"],
              "filler" => 0
            }
          },
          store,
          token_index
        )

      ctx = %{controller_id: :alice, targets: %{t1: [{:player, :bob}]}}

      # Alice has 0 cards, Bob has 3 in library / 2 in hand -> both optional actions ARE offered.
      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _, []} =
               VM.run(st_alice_empty, {:may, :controller, {:mill, {:slot, :t1}, 2}}, ctx)

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _, []} =
               VM.run(st_alice_empty, {:may, :controller, {:discard_cards, {:slot, :t1}, 2}}, ctx)

      {st_bob_short, _} =
        build_state(
          %{
            "alice" => %{
              "library" => ["Plains", "Island", "Swamp", "Mountain", "Forest"],
              "hand" => ["Plains", "Island", "Swamp"],
              "filler" => 0
            },
            "bob" => %{"library" => ["Plains"], "hand" => ["Plains"], "filler" => 0}
          },
          store,
          token_index
        )

      # Alice has plenty, Bob has only 1 -> both optional actions are skipped and emit OptionalActionDeclined.
      assert {:ok, _, [%Events.OptionalActionDeclined{player_id: :alice, action: :mill}]} =
               VM.run(st_bob_short, {:may, :controller, {:mill, {:slot, :t1}, 2}}, ctx)

      assert {:ok, _, [%Events.OptionalActionDeclined{player_id: :alice, action: :discard_cards}]} =
               VM.run(st_bob_short, {:may, :controller, {:discard_cards, {:slot, :t1}, 2}}, ctx)
    end

    test "oracle adapter settles explicit may: false and illegal: {may: true} on auto-declined optional mill",
         %{store: store, token_index: token_index} do
      base_scenario = fn choices ->
        %{
          "id" => "auto-declined-may-choices",
          "setup" => %{
            "turn" => %{"active" => "alice", "step" => "beginning_of_combat"},
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"shard" => %{"card" => "Shard of Broken Glass", "attached_to" => "bear"}}
              ],
              "library" => ["Plains"],
              "filler" => 0
            },
            "bob" => %{"filler" => 0}
          },
          "steps" => [
            %{"attack" => ["bear"]},
            %{"pass_until" => "stack_empty", "choices" => choices},
            %{"expect" => %{"alice" => %{"library" => %{"count" => 1}}}}
          ]
        }
      end

      res_false =
        Runner.run_scenario(
          base_scenario.(%{"alice" => %{"may" => false}}),
          "inline.yaml",
          store,
          token_index
        )

      assert res_false.status == :pass, "expected pass for may: false, got: #{inspect(res_false)}"

      res_illegal_true =
        Runner.run_scenario(
          base_scenario.(%{"alice" => %{"illegal" => %{"may" => true}, "may" => false}}),
          "inline.yaml",
          store,
          token_index
        )

      assert res_illegal_true.status == :pass,
             "expected pass for illegal may: true + may: false, got: #{inspect(res_illegal_true)}"

      res_true =
        Runner.run_scenario(
          base_scenario.(%{"alice" => %{"may" => true}}),
          "inline.yaml",
          store,
          token_index
        )

      assert res_true.status == :fail

      res_illegal_false =
        Runner.run_scenario(
          base_scenario.(%{"alice" => %{"illegal" => %{"may" => false}}}),
          "inline.yaml",
          store,
          token_index
        )

      assert res_illegal_false.status == :fail
    end

    test "projection descriptions render blocking and multicolored target phrases cleanly", %{
      store: store
    } do
      {:ok, vanquish} = CardStore.fetch_by_name(store, "Vanquish")
      [v_ab] = vanquish.abilities
      [v_spec] = v_ab.targets

      assert {:ok, %{description: "target blocking creature"}} =
               Descriptions.format_target_spec(v_spec, {1, 1})

      {:ok, fury} = CardStore.fetch_by_name(store, "Psychotic Fury")
      [f_ab, _draw] = fury.abilities
      [f_spec] = f_ab.targets

      assert {:ok, %{description: "target multicolored creature"}} =
               Descriptions.format_target_spec(f_spec, {1, 1})
    end
  end
end
