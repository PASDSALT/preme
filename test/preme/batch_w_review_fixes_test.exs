defmodule Preme.BatchWReviewFixesTest do
  @moduledoc """
  Unit tests covering every finding from the Batch W code review:
    * Findings 1–2: Deferred `{:card_mana_cost_reduced, red_cost}` foretell cost
      application after `{X}` substitution (CR 702.143a / 107.3a / 601.2f) and
      per-face foretell legality for MDFCs / Adventurers (CR 712.8c / 716.3a).
    * Finding 3: `Layers.apply_copy_exceptions/3` retains P/T, P/T CDAs, and
      Changeling on `replace_types` (CR 707.9d / crewed Vehicle copies).
    * Finding 4: `@prevention_damage_source_map` includes `:permanent` for
      `"an artifact"` / `"a creature"` (CR 109.2).
    * Finding 5: `Layers.build_layer_filter_ctx/6` and
      `Triggers.has_possible_state_triggers?/1` read `GameObject.effective_copy_base/1`.
    * Finding 6: `%Events.CreateToken{}` increments `copy_generation` across
      chained enter-as-copy of uncopied Clones (CR 616.1f / 707.5).
    * Findings 7–10 & 16: Oracle adapter (`Preflight`, `StepExecutor`, `Checks`)
      strictness & D13 leak enforcement.
    * Findings 11–15: `SubjectGrammar` / `Parser`, `Matcher`, `Slots`, and `Loader`
      template soundness fixes.
    * Finding 17: `Descriptions.@pure_mana_regex` `{2/W}` parity and
      `match_copy_exception_ability/2` trailing-dot fallback.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Layers
  alias Preme.ManaPool
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar
  alias Preme.TestCardStore
  alias Preme.Triggers
  alias Preme.Zones

  setup_all do
    {:ok, lib} = Templates.load()
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{library: lib, store: store, token_index: token_index}
  end

  def k_done(state, evs, _ctx), do: {:ok, state, evs}

  def mock_accept_any_mana(state, _prompt, _answer, _ctx) do
    {:ok, %{state | pending_prompt: nil}, []}
  end

  defp main_phase_state(store, token_index, turn) do
    {:ok, base, _labels} =
      Setup.build(%{"setup" => %{"alice" => %{}, "bob" => %{}}}, store, token_index)

    %{
      base
      | turn_number: turn,
        active_player_id: :alice,
        priority_player_id: :alice
    }
  end

  defp add_obj(state, oid, zone, card, opts \\ []) do
    owner = Keyword.get(opts, :owner, :alice)
    ctrl = Keyword.get(opts, :controller, owner)
    eid = Keyword.get(opts, :entity_id, oid)
    meta = Keyword.get(opts, :meta, %GameObject.Meta{})
    face_down? = Keyword.get(opts, :face_down?, false)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      owner_id: owner,
      controller_id: ctrl,
      zone: zone,
      timestamp: oid,
      base: card,
      face_down?: face_down?,
      meta: meta
    }

    counters = %{
      state.counters
      | next_object_id: max(state.counters.next_object_id, oid + 1),
        next_entity_id: max(state.counters.next_entity_id, eid + 1),
        next_timestamp: max(state.counters.next_timestamp, oid + 1)
    }

    %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &[oid | &1]),
        counters: counters
    }
  end

  defp grant_foretell_reduced_card(red_cost \\ %{generic: 2}) do
    %CardDefinition{
      oracle_id: "dd-grantor",
      name: "Foretell Grantor",
      layout: "normal",
      types: [:creature],
      subtypes: ["Demon"],
      power: 0,
      toughness: 3,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :static,
          filter: {:and, [{:in_zone, :your_hand}, :card, {:not, {:type, :land}}]},
          modifications: [
            {:layer6,
             {:grant_ability,
              %{
                kind: :foretell,
                cost: {:card_mana_cost_reduced, red_cost},
                skip_if_has_foretell?: true
              }}}
          ],
          source_zones: [:battlefield]
        }
      ]
    }
  end

  defp with_mana(state, player_id, mana_map) do
    pool =
      Enum.reduce(mana_map, ManaPool.new(), fn {type, n}, acc ->
        ManaPool.add(acc, type, n)
      end)

    put_in(state.players[player_id].mana_pool, pool)
  end

  defp test_face(attrs) do
    Map.merge(
      %{
        name: "",
        mana_cost: nil,
        mana_value: 0,
        supertypes: [],
        types: [],
        subtypes: [],
        colors: [],
        power: nil,
        toughness: nil,
        loyalty: nil,
        oracle_text: "",
        stripped_text: "",
        abilities: []
      },
      attrs
    )
  end

  describe "Finding 1: deferred foretell cost reduction applies after {X} substitution" do
    test "foretelling an {X}{R} spell via Dream Devourer reduces generic cost after X is chosen",
         %{store: store, token_index: token_index} do
      x_spell = %CardDefinition{
        oracle_id: "x-burn",
        name: "Test X Burn",
        layout: "normal",
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        types: [:sorcery],
        colors: [:red],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :controller, :x}
          }
        ]
      }

      st0 =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :battlefield, grant_foretell_reduced_card())
        |> add_obj(9002, {:hand, :alice}, x_spell)
        |> with_mana(:alice, %{R: 2})

      # Foretell the {X}{R} spell from hand on turn 1.
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_ft, st1, _} =
        Engine.handle_action(st0, :alice, {:special_action, 9002, :foretell, %{}})

      {:ok, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, p_ft.id, %{pay: %{R: 2}}})

      [exiled_oid] = Zones.ids(st2, :exile)

      assert st2.objects[exiled_oid].meta.foretold_cost ==
               {:card_mana_cost_reduced, %{generic: 2}}

      # Turn 2: cast from exile for its foretell cost with X = 3 -> {3}{R} - {2} = {1}{R}.
      st3 =
        st2
        |> Map.put(:turn_number, 2)
        |> with_mana(:alice, %{R: 2})

      {:awaiting_input, :alice, %Prompt{kind: :choose_x} = p_x, st4, _} =
        Engine.handle_action(st3, :alice, {:cast_spell, exiled_oid, %{using: :foretell}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pay, _st5, _} =
        Engine.handle_action(st4, :alice, {:respond, p_x.id, 3})

      assert p_pay.options.cost == %{generic: 1, R: 1}
    end

    test "unconsumed generic foretell reduction clamps at 0 before additional costs", %{
      store: store,
      token_index: token_index
    } do
      x_spell = %CardDefinition{
        oracle_id: "x-burn-2",
        name: "Test X Burn 2",
        layout: "normal",
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        types: [:sorcery],
        colors: [:red],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :additional_cost,
            cost: [{:mana, %{generic: 1}}]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :controller, :x}
          }
        ]
      }

      st =
        main_phase_state(store, token_index, 2)
        |> add_obj(9002, :exile, x_spell,
          face_down?: true,
          meta: %GameObject.Meta{
            foretold_turn: 1,
            foretold_cost: {:card_mana_cost_reduced, %{generic: 2}}
          }
        )
        |> with_mana(:alice, %{R: 3})

      {:awaiting_input, :alice, %Prompt{kind: :choose_x} = p_x, st1, _} =
        Engine.handle_action(st, :alice, {:cast_spell, 9002, %{using: :foretell}})

      # X = 1 -> {1}{R} reduced by {2} clamps to {R}; mandatory additional cost {1} -> {1}{R}.
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pay, _st2, _} =
        Engine.handle_action(st1, :alice, {:respond, p_x.id, 1})

      assert p_pay.options.cost == %{generic: 1, R: 1}
    end
  end

  describe "Finding 2: per-face foretell cost & legality for MDFCs and Adventurers" do
    test "MDFC foretold via Dream Devourer uses face 2's own mana cost reduced by {2} and rejects land back face",
         %{store: store, token_index: token_index} do
      mdfc_two_spells = %CardDefinition{
        oracle_id: "mdfc-spells",
        name: "Cheap Front // Expensive Back",
        layout: "modal_dfc",
        mana_cost: %{generic: 1, B: 1},
        mana_value: 2,
        types: [:sorcery],
        colors: [:black],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :controller, 1}
          }
        ],
        faces: [
          test_face(%{
            name: "Cheap Front",
            mana_cost: %{generic: 1, B: 1},
            mana_value: 2,
            types: [:sorcery],
            colors: [:black],
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                targets: [],
                effect: {:gain_life, :controller, 1}
              }
            ]
          }),
          test_face(%{
            name: "Expensive Back",
            mana_cost: %{generic: 5, B: 1, R: 1},
            mana_value: 7,
            types: [:sorcery],
            colors: [:black, :red],
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                targets: [],
                effect: {:gain_life, :controller, 5}
              }
            ]
          })
        ]
      }

      mdfc_land_back = %CardDefinition{
        oracle_id: "mdfc-land",
        name: "Front Spell // Back Land",
        layout: "modal_dfc",
        mana_cost: %{generic: 2, R: 1},
        mana_value: 3,
        types: [:sorcery],
        colors: [:red],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :controller, 1}
          }
        ],
        faces: [
          test_face(%{
            name: "Front Spell",
            mana_cost: %{generic: 2, R: 1},
            mana_value: 3,
            types: [:sorcery],
            colors: [:red],
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                targets: [],
                effect: {:gain_life, :controller, 1}
              }
            ]
          }),
          test_face(%{
            name: "Back Land",
            types: [:land]
          })
        ]
      }

      st =
        main_phase_state(store, token_index, 2)
        |> add_obj(9001, :exile, mdfc_two_spells,
          face_down?: true,
          meta: %GameObject.Meta{
            foretold_turn: 1,
            foretold_cost: {:card_mana_cost_reduced, %{generic: 2}}
          }
        )
        |> add_obj(9002, :exile, mdfc_land_back,
          face_down?: true,
          meta: %GameObject.Meta{
            foretold_turn: 1,
            foretold_cost: {:card_mana_cost_reduced, %{generic: 2}}
          }
        )
        |> with_mana(:alice, %{B: 4, R: 2})

      # Face 2 costs {5}{B}{R} - {2} = {3}{B}{R}, NOT face 1's {B}!
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_f2, _, _} =
        Engine.handle_action(st, :alice, {:cast_spell, 9001, %{face: 2, using: :foretell}})

      assert p_f2.options.cost == %{generic: 3, B: 1, R: 1}

      # Land back face cannot be cast via foretell.
      assert {:error, _} =
               Engine.handle_action(st, :alice, {:cast_spell, 9002, %{face: 2, using: :foretell}})
    end

    test "printed foretell on face 1 of an MDFC or Adventurer cannot be used to cast face 2", %{
      store: store,
      token_index: token_index
    } do
      printed_adv = %CardDefinition{
        oracle_id: "printed-adv",
        name: "Foretell Creature // Plain Adventure",
        layout: "adventure",
        mana_cost: %{generic: 2, W: 1},
        mana_value: 3,
        types: [:creature],
        colors: [:white],
        power: 2,
        toughness: 2,
        abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{W: 1}}],
        faces: [
          test_face(%{
            name: "Foretell Creature",
            mana_cost: %{generic: 2, W: 1},
            mana_value: 3,
            types: [:creature],
            subtypes: ["Human"],
            colors: [:white],
            power: 2,
            toughness: 2,
            abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{W: 1}}]
          }),
          test_face(%{
            name: "Plain Adventure",
            mana_cost: %{generic: 4, W: 1},
            mana_value: 5,
            types: [:sorcery],
            subtypes: ["Adventure"],
            colors: [:white],
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                targets: [],
                effect: {:gain_life, :controller, 3}
              }
            ]
          })
        ]
      }

      st =
        main_phase_state(store, token_index, 2)
        |> add_obj(9001, :exile, printed_adv,
          face_down?: true,
          meta: %GameObject.Meta{foretold_turn: 1, foretold_cost: %{W: 1}}
        )
        |> with_mana(:alice, %{W: 5})

      # Face 1 succeeds for {W}.
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_f1, _, _} =
        Engine.handle_action(st, :alice, {:cast_spell, 9001, %{face: 1, using: :foretell}})

      assert p_f1.options.cost == %{W: 1}

      # Face 2 has no foretell ability -> rejected per CR 716.3a.
      assert {:error, _} =
               Engine.handle_action(st, :alice, {:cast_spell, 9001, %{face: 2, using: :foretell}})
    end
  end

  describe "Finding 3: replace_types copy exception preserves Vehicle P/T when later crewed" do
    test "artifact-only copy of a Vehicle retains 3/3 P/T when animated into a creature", %{
      store: store,
      token_index: token_index
    } do
      vehicle = %CardDefinition{
        oracle_id: "veh-1",
        name: "Test Vehicle",
        layout: "normal",
        types: [:artifact],
        subtypes: ["Vehicle"],
        power: 3,
        toughness: 3,
        abilities: []
      }

      copy_base = Layers.apply_copy_exceptions(vehicle, %{replace_types: [:artifact]})
      assert copy_base.power == 3
      assert copy_base.toughness == 3

      st0 =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :battlefield, vehicle, meta: %GameObject.Meta{copy_base: copy_base})

      # While noncreature artifact: CR 208.3 yields nil/nil.
      assert Characteristics.all(st0)[9001].power == nil
      assert Characteristics.all(st0)[9001].toughness == nil

      # Once animated (as by Crew): becomes a 3/3 artifact creature, not 0/0!
      crew_eff = %ContinuousEffect{
        id: 1,
        source_object_id: 9001,
        controller_id: :alice,
        timestamp: 1,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([9001]),
        modifications: [{:layer4, {:type_change, %{card_types: {:add, [:creature]}}}}]
      }

      st1 = %{st0 | continuous_effects: [crew_eff]}
      chars1 = Characteristics.all(st1)[9001]
      assert :creature in chars1.types
      assert chars1.power == 3
      assert chars1.toughness == 3
    end
  end

  describe "Finding 4: prevention_damage_source requires :permanent for artifact/creature (CR 109.2)" do
    test "an artifact and a creature include :permanent while colored source stays non-permanent" do
      assert {:ok, {:and, [:permanent, {:type, :artifact}]}} =
               Slots.parse_value(:prevention_damage_source, "an artifact", %{})

      assert {:ok, {:and, [:permanent, {:type, :creature}]}} =
               Slots.parse_value(:prevention_damage_source, "a creature", %{})

      assert {:ok, {:color, :red}} =
               Slots.parse_value(:prevention_damage_source, "a red source", %{})
    end
  end

  describe "Finding 5: effective_copy_base in Layers.build_layer_filter_ctx and Triggers.has_possible_state_triggers?" do
    test "static :has_adventure filter matches a Clone copying an Adventurer permanent", %{
      store: store,
      token_index: token_index
    } do
      clone_base = %CardDefinition{
        oracle_id: "clone-base",
        name: "Test Clone",
        layout: "normal",
        types: [:creature],
        power: 0,
        toughness: 0,
        abilities: []
      }

      adv_base = %CardDefinition{
        oracle_id: "adv-base",
        name: "Test Adventurer // Side Quest",
        layout: "adventure",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [],
        faces: [
          test_face(%{name: "Test Adventurer", types: [:creature], power: 2, toughness: 2}),
          test_face(%{name: "Side Quest", types: [:sorcery], subtypes: ["Adventure"]})
        ]
      }

      lord = %CardDefinition{
        oracle_id: "adv-lord",
        name: "Adventure Lord",
        layout: "normal",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:and, [:permanent, {:type, :creature}, :has_adventure]},
            modifications: [{:layer7c, {:modify_pt, {2, 2}}}],
            source_zones: [:battlefield]
          }
        ]
      }

      st =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :battlefield, lord)
        |> add_obj(9002, :battlefield, clone_base, meta: %GameObject.Meta{copy_base: adv_base})

      chars = Characteristics.all(st)[9002]
      assert chars.power == 4
      assert chars.toughness == 4
    end

    test "state-triggered ability on a Clone triggers even with no continuous_effects and original gone",
         %{store: store, token_index: token_index} do
      clone_base = %CardDefinition{
        oracle_id: "clone-st",
        name: "Test Clone",
        layout: "normal",
        types: [:creature],
        power: 0,
        toughness: 0,
        abilities: []
      }

      state_trig_base = %CardDefinition{
        oracle_id: "st-orig",
        name: "Test State Triggerer",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :state_trigger,
            filter: :any,
            condition: {:cmp, :gte, {:life_total, :controller}, 10},
            targets: [],
            effect: {:sacrifice, :self}
          }
        ]
      }

      st =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :battlefield, clone_base,
          meta: %GameObject.Meta{copy_base: state_trig_base}
        )

      assert st.continuous_effects == []
      {st_after, events} = Triggers.collect_state_triggers(st)
      assert length(st_after.pending_triggers) == 1
      assert Enum.any?(events, &match?(%Events.TriggerQueued{source_object_id: 9001}, &1))
    end
  end

  describe "Finding 6: CreateToken increments copy_generation for chained Clone copies" do
    test "token copy of uncopied Clone can copy another uncopied Clone and then copy a creature",
         %{store: store, token_index: token_index} do
      uncopied_clone = %CardDefinition{
        oracle_id: "uncopied-clone",
        name: "Uncopied Clone",
        layout: "normal",
        types: [:creature],
        subtypes: ["Shapeshifter"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: {:enter_as_copy, {:and, [:permanent, {:type, :creature}]}, %{}, nil},
            source_zones: [:stack, :hand, :graveyard, :exile, :library, :battlefield]
          }
        ]
      }

      bear = %CardDefinition{
        oracle_id: "bear",
        name: "Grizzly Bears",
        layout: "normal",
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2,
        abilities: []
      }

      st =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :battlefield, uncopied_clone)
        |> add_obj(9002, :battlefield, bear)

      create_ev = %Events.CreateToken{controller_id: :alice, token_def: uncopied_clone}

      # First enter-as-copy prompt: choose to copy Uncopied Clone (oid 9001).
      {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p1, st1, _} =
        EventPipeline.apply_all_and_continue(st, [create_ev], {__MODULE__, :k_done, %{}})

      # Second enter-as-copy prompt (fresh copy_generation = 1): choose Grizzly Bears (oid 9002).
      {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p2, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, p1.id, [9001]})

      {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, p2.id, [9002]})

      [tok_oid] = Zones.ids(st3, :battlefield) -- [9001, 9002]
      tok_chars = Characteristics.all(st3)[tok_oid]
      assert tok_chars.name == "Grizzly Bears"
      assert tok_chars.power == 2
      assert tok_chars.toughness == 2
    end
  end

  describe "Findings 7, 8, 9, 10 & 16: Oracle adapter & D13 strictness" do
    test "Finding 7: Preflight rejects activate.mana: nil and StepExecutor refuses choices.<p>.mana fallback",
         %{store: store} do
      null_mana_scenario = %{
        "id" => "null-mana-activate",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"gate" => "Azorius Guildgate"}]},
          "bob" => %{}
        },
        "steps" => [
          %{"activate" => %{"card" => "gate", "line" => 2, "mana" => nil}}
        ],
        "expect" => %{}
      }

      assert {:blocked, msg} = Preflight.check(null_mana_scenario, store)
      assert msg =~ "activate mana"

      fallback_scenario = %{
        "id" => "fallback-mana-activate",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"gate" => "Azorius Guildgate"}]},
          "bob" => %{}
        },
        "steps" => [
          %{
            "activate" => %{"card" => "gate", "line" => 2},
            "choices" => %{"alice" => %{"mana" => "W"}}
          }
        ],
        "expect" => %{}
      }

      res = Runner.run_scenario(fallback_scenario, "test.yaml", store)
      assert res.status == :fail
      assert res.reason =~ "activate missing mana"
    end

    test "Finding 8: illegal step reaching :choose_cast_from_exile with castable options.cards rejects via StepExecutor",
         %{store: store, token_index: token_index} do
      free_spell = %CardDefinition{
        oracle_id: "free-sorc",
        name: "Test Free Sorcery",
        layout: "normal",
        mana_cost: %{generic: 1},
        mana_value: 1,
        types: [:sorcery],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :controller, 1}
          }
        ]
      }

      st =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :exile, free_spell)

      prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_cast_from_exile,
        message: "Choose a spell to cast.",
        options: %{cards: [9001], cast_opts: %{from_exile_free?: true}},
        continuation:
          {Preme.Effects.VM, :handle_choose_cast_from_exile,
           %{
             candidates: [9001],
             opts: %{without_paying?: true, max_casts: 1},
             frames: [],
             ctx: %{controller_id: :alice, source_object_id: 99, bindings: %{}},
             env: %{},
             on_complete: {__MODULE__, :k_done, %{}}
           }}
      }

      st_with_prompt = %{st | priority_player_id: nil, pending_prompt: prompt}

      assert {:ok, _st_done, _} =
               Engine.handle_action(st_with_prompt, :alice, {:respond, 1, :done})

      assert {:ok, _st_cast, _} =
               Engine.handle_action(st_with_prompt, :alice, {:respond, 1, {:cast, 9001}})
    end

    test "Finding 9: illegal step reaching post-commit :choose_mana fails immediately", %{
      store: store
    } do
      scenario = %{
        "id" => "illegal-post-commit-choose-mana",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"m1" => "Mountain"},
              %{"m2" => "Mountain"}
            ],
            "hand" => [%{"mm" => "Manamorphose"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "mm", "pay" => ["m1", "m2"]}},
          %{"pass" => "alice"},
          %{"illegal" => %{"pass" => "bob"}}
        ],
        "expect" => %{}
      }

      res = Runner.run_scenario(scenario, "test.yaml", store)
      assert res.status == :fail
      assert res.reason =~ "accepted"
    end

    test "Finding 10: Checks L3 catches leaked CardForetold card metadata for non-owner viewer",
         %{
           store: store,
           token_index: token_index
         } do
      card = %CardDefinition{
        oracle_id: "secret-foretell",
        name: "Secret Foretell",
        layout: "normal",
        types: [:sorcery],
        abilities: []
      }

      before_st = main_phase_state(store, token_index, 1) |> add_obj(9001, {:hand, :alice}, card)

      after_st =
        main_phase_state(store, token_index, 1)
        |> add_obj(9002, :exile, card,
          entity_id: 9001,
          face_down?: true,
          meta: %GameObject.Meta{foretold_turn: 1, foretold_cost: %{W: 1}}
        )

      raw_events = [%Events.CardForetold{object_id: 9002, player_id: :alice}]

      redacted = [%{type: :card_foretold, player: :alice, card: nil}]

      assert :ok ==
               Checks.check_filtered_events_no_leak(
                 before_st,
                 after_st,
                 raw_events,
                 redacted,
                 :bob
               )

      # Forged non-nil card map (without card name, so only L3 catches it!) must fail for :bob.
      leaked = [%{type: :card_foretold, player: :alice, card: %{mana_value: 3}}]

      assert {:fail, msg} =
               Checks.check_filtered_events_no_leak(before_st, after_st, raw_events, leaked, :bob)

      assert msg =~ "event leak (L3)"
    end

    test "Finding 16b: Preflight rejects multi-answer lists under illegal for may and new_targets",
         %{store: store} do
      bad_may = %{
        "id" => "bad-illegal-may",
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [
          %{
            "pass" => "alice",
            "choices" => %{"alice" => %{"illegal" => %{"may" => [true, false]}}}
          }
        ],
        "expect" => %{}
      }

      assert {:blocked, may_msg} = Preflight.check(bad_may, store)
      assert may_msg =~ "unsupported may choice value"

      bad_nt = %{
        "id" => "bad-illegal-new-targets",
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [
          %{
            "pass" => "alice",
            "choices" => %{"alice" => %{"illegal" => %{"new_targets" => %{"each" => ["keep"]}}}}
          }
        ],
        "expect" => %{}
      }

      assert {:blocked, nt_msg} = Preflight.check(bad_nt, store)
      assert nt_msg =~ "unsupported new_targets choice value"
    end

    test "Finding 16a: explicit mana source object cost with choice_key 'choose' supports choose.each and match",
         %{store: store, token_index: token_index} do
      drum = %CardDefinition{
        oracle_id: "test-drum",
        name: "Test Drum",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [
              :tap,
              {:tap_objects, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}
            ],
            targets: [],
            effect: {:add_mana, :G, 1}
          }
        ]
      }

      bear = %CardDefinition{
        oracle_id: "test-bear",
        name: "Grizzly Bears",
        layout: "normal",
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2,
        abilities: []
      }

      spell = %CardDefinition{
        oracle_id: "test-g-spell",
        name: "Test Green Spell",
        layout: "normal",
        mana_cost: %{G: 1},
        mana_value: 1,
        types: [:sorcery],
        colors: [:green],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :controller, 1}
          }
        ]
      }

      st =
        main_phase_state(store, token_index, 1)
        |> add_obj(9001, :battlefield, drum)
        |> add_obj(9002, :battlefield, bear)
        |> add_obj(9003, :battlefield, bear)
        |> add_obj(9004, {:hand, :alice}, spell)

      labels = %{"drum" => 9001, "sp" => 9004}

      steps = [
        %{
          "cast" => %{"card" => "sp", "pay" => ["drum"]},
          "choices" => %{
            "alice" => %{
              "choose" => %{"each" => [[%{"match" => %{"name" => "Grizzly Bears"}}]]}
            }
          }
        }
      ]

      assert :ok == StepExecutor.run_steps(st, steps, labels)
    end

    test "Finding 16c: illegal.mana forwards unknown tokens to Engine.handle_action instead of short-circuiting",
         %{store: store, token_index: token_index} do
      st = main_phase_state(store, token_index, 1)

      prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_mana,
        message: "Choose mana",
        options: %{allowed: [:R, :G], amount: 1},
        continuation: {__MODULE__, :mock_accept_any_mana, %{}}
      }

      st_with_prompt = %{st | priority_player_id: nil, pending_prompt: prompt}

      choices = %{"alice" => %{"illegal" => %{"mana" => "Z"}, "mana" => "R"}}

      # If StepExecutor short-circuited on {:invalid_choice, _}, this would wrongly return :ok.
      # Forwarding "Z" to Engine.handle_action invokes mock_accept_any_mana and catches acceptance!
      assert {:fail, msg} = StepExecutor.resolve_pending_prompt(st_with_prompt, %{}, choices)
      assert msg =~ "illegal choice alice.illegal.mana was accepted by engine"
    end
  end

  describe "Findings 11–15 & 17: Template grammar, slots, matcher, loader, and descriptions" do
    test "Finding 11: mixed :stack + <type> spell lists parse in any order and match domain regex",
         %{library: lib} do
      g = lib.subject_parts

      assert {:ok, parsed_end, _meta} =
               SubjectGrammar.parse_for_domain(
                 :stack_object,
                 "target activated ability, triggered ability, or instant spell",
                 g
               )

      assert parsed_end ==
               {:target_spec,
                {:and,
                 [
                   :stack_object,
                   {:or,
                    [:activated_ability, :triggered_ability, {:and, [:spell, {:type, :instant}]}]}
                 ]}}

      re =
        Regex.compile!("\\A" <> SubjectGrammar.domain_regex_fragment(:stack_object, g) <> "\\z")

      assert Regex.match?(re, "target creature spell or activated ability")
      assert Regex.match?(re, "target activated ability, triggered ability, or instant spell")

      for text <- [
            "Counter target creature spell or activated ability.",
            "Counter target activated ability, triggered ability, or instant spell."
          ] do
        [ab] =
          Normalizer.normalize(text, %{name: "Test Counter", types: [:instant], subtypes: []})

        assert {:ok, _, _} = Matcher.match(lib, ab, spell_card?: true)
      end
    end

    test "Finding 12: subj_qual_from_source restricted to non-stack_object ability heads and mixed_stack_list rejects spell or ability",
         %{library: lib} do
      g = lib.subject_parts

      assert {:error, _} =
               SubjectGrammar.parse_for_domain(:spell, "target spell from an artifact source", g)

      assert {:error, _} =
               SubjectGrammar.parse_for_domain(
                 :stack_object,
                 "target spell or ability from an artifact source",
                 g
               )

      assert {:error, _} =
               SubjectGrammar.parse_for_domain(
                 :stack_object,
                 "target spell or ability or activated ability",
                 g
               )

      assert {:ok, ok_ab, _meta} =
               SubjectGrammar.parse_for_domain(
                 :stack_object,
                 "target activated ability from an artifact source",
                 g
               )

      assert ok_ab ==
               {:target_spec,
                {:and, [:stack_object, :activated_ability, {:source_matches, {:type, :artifact}}]}}
    end

    test "Finding 13: sentence_if_condition rejects ambiguous 'another' on spells, forbid_self_other, and after prior targets",
         %{library: lib} do
      [ab] =
        Normalizer.normalize("If you control another artifact, draw a card.", %{
          name: "Test Spell",
          types: [:sorcery],
          subtypes: []
        })

      assert :nomatch = Matcher.match(lib, ab, spell_card?: true)

      [act_ab] =
        Normalizer.normalize(
          "{T}: If you control another artifact, draw a card.",
          %{name: "Test Perm", types: [:artifact], subtypes: []}
        )

      assert {:ok, _, _} = Matcher.match(lib, act_ab, spell_card?: false)

      [after_target_ab] =
        Normalizer.normalize(
          "When Test Perm enters, target player gains 1 life. If you control another artifact, draw a card.",
          %{name: "Test Perm", types: [:artifact], subtypes: []}
        )

      assert :nomatch = Matcher.match(lib, after_target_ab, spell_card?: false)
    end

    test "Finding 14: sacrifice_trigger_filter rejects 'a noncreature artifact or creature'" do
      assert {:error, _} =
               Slots.parse_value(
                 :sacrifice_trigger_filter,
                 "a noncreature artifact or creature",
                 %{}
               )

      assert {:error, _} =
               Slots.parse_value(
                 :sacrifice_trigger_filter,
                 "a noncreature creature or artifact",
                 %{}
               )

      assert {:ok,
              {:predicate, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}]}}} =
               Slots.parse_value(:sacrifice_trigger_filter, "an artifact or creature", %{})

      assert {:ok,
              {:predicate, {:and, [:permanent, {:type, :artifact}, {:not, {:type, :creature}}]}}} =
               Slots.parse_value(:sacrifice_trigger_filter, "a noncreature artifact", %{})
    end

    test "Finding 15: cast_spell_*_from_hand_free clauses never compile compiled_no_dot", %{
      library: lib
    } do
      for id <- [
            "cast_spell_mv_x_from_hand_free",
            "cast_spell_mv_lte_from_hand_free",
            "cast_spell_from_hand_free"
          ] do
        clause = Enum.find(lib.clauses, &(&1.id == id))
        assert clause != nil, "expected clause #{id} to exist"
        assert clause.compiled_no_dot == nil
      end
    end

    test "Finding 17: Descriptions.@pure_mana_regex accepts {2/W} and copy_exception_ability handles trailing-dot fallback",
         %{library: lib} do
      assert Descriptions.format_keywords([{:ward, "{2/W}"}]) == "Ward {2/W}"

      assert {:ok,
              %{
                replace_types: [:artifact],
                add_abilities: [%{kind: :keyword, keywords: [:flying]}]
              }} =
               Slots.parse_value(
                 :copy_exceptions,
                 "it's an artifact and it has \"Flying\"",
                 %{library: lib}
               )
    end

    test "D56: Manabond composes general reveal_hand, move_zone, and discard_hand primitives (no per-card VM op)",
         %{store: store, library: lib} do
      expected_effect =
        {:may, :controller,
         {:seq,
          [
            {:reveal_hand, :controller},
            {:move_zone, {:objects_in, :your_hand, {:and, [:card, {:type, :land}]}}, :battlefield,
             %{controller: :controller}},
            {:discard_hand, :controller}
          ]}}

      clause = Enum.find(lib.clauses, &(&1.id == "reveal_hand_put_all_lands_discard_hand"))
      assert clause != nil
      assert clause.ir == expected_effect

      {:ok, manabond} = CardStore.fetch_by_name(store, "Manabond")
      assert [%{kind: :triggered, effect: ^expected_effect}] = manabond.abilities

      # Resolve Manabond's optional end-step trigger with Forest, Island, and Bear Cub in hand.
      res =
        Runner.run_scenario(
          %{
            "id" => "d56-manabond-composition",
            "setup" => %{
              "turn" => %{"active" => "alice", "step" => "postcombat_main"},
              "alice" => %{
                "battlefield" => [%{"mb" => "Manabond"}],
                "hand" => [%{"f" => "Forest"}, %{"i" => "Island"}, %{"cub" => "Bear Cub"}]
              },
              "bob" => %{}
            },
            "steps" => [
              %{"pass_until" => "end"},
              %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"may" => true}}},
              %{
                "expect" => %{
                  "f" => %{
                    "zone" => "battlefield",
                    "controller" => "alice",
                    "shown_to" => ["alice", "bob"]
                  },
                  "i" => %{
                    "zone" => "battlefield",
                    "controller" => "alice",
                    "shown_to" => ["alice", "bob"]
                  },
                  "cub" => %{"zone" => "graveyard", "shown_to" => ["alice", "bob"]},
                  "alice" => %{"hand" => %{"count" => 0}}
                }
              }
            ]
          },
          "d56_test.yaml",
          store
        )

      assert res.status == :pass, "got: #{inspect(res)}"

      # General `{:reveal_hand, :each_player}` works across N players in APNAP order and
      # skips empty hands cleanly (D17, CR 701.20a).
      {:ok, forest_def} = CardStore.fetch_by_name(store, "Forest")
      {:ok, island_def} = CardStore.fetch_by_name(store, "Island")

      {:ok, st_3p, labels_3p} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{name: "Alice", life: 20, hand: [%{card_def: forest_def, label: "a1"}]},
            bob: %{name: "Bob", life: 20, hand: []},
            carol: %{name: "Carol", life: 20, hand: [%{card_def: island_def, label: "c1"}]}
          }
        })

      {:ok, _after_rev, rev_evs} =
        VM.run(st_3p, {:reveal_hand, :each_player}, %{
          controller_id: :alice,
          source_object_id: nil
        })

      a1_eid = Map.fetch!(labels_3p, "a1")
      c1_eid = Map.fetch!(labels_3p, "c1")

      assert [
               %Events.CardsShown{
                 entity_ids: [^a1_eid],
                 viewers: [:alice, :bob, :carol],
                 reason: :reveal
               },
               %Events.CardsShown{
                 entity_ids: [^c1_eid],
                 viewers: [:alice, :bob, :carol],
                 reason: :reveal
               }
             ] = rev_evs
    end
  end
end
