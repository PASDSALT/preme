defmodule Preme.SliceT04ScrySurveilEachTest do
  @moduledoc """
  Slice t04: `scry` and `surveil` answers as `{ each: [..] }` (`SCENARIOS.md` 2026-12-10;
  CR 701.22, 701.25, 701.20e), for one resolution that scries or surveils more than once
  in sequence — Cryptic Annelid's "scry 1, then scry 2, then scry 3".

  The oracle run through `Preme.Oracle.Runner` is the acceptance test (docs/CORE.md §38);
  these are the fresh unit tests for the three adapter pieces the slice changes:
  `Preme.Oracle.Preflight` (the `{ each: [..] }` shape, two or more entries only, matching
  `oracle/scripts/check_scenarios.exs`), `Preme.Oracle.ChoicePool` (the FIFO `pop_legal_scry/2`
  and `pop_legal_surveil/2` queues and their strict exhaustion/unused rules), and
  `Preme.Oracle.StepExecutor` (per-prompt FIFO answering, re-projection between prompts, and
  the engine as the single source of truth for which cards a look may name). Scenarios are
  inlined maps over the real Scryfall store; no PIE tests are ported.
  """

  use ExUnit.Case, async: true

  alias Preme.Effects.VM
  alias Preme.Events
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.Prompt
  alias Preme.TestCardStore
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  # --- Helpers ---------------------------------------------------------------

  defp run_scenario(scenario, store, token_index) do
    Runner.run_scenario(scenario, "t04-unit.yaml", store, token_index)
  end

  defp assert_pass(scenario, store, token_index) do
    assert %{status: :pass} = run_scenario(scenario, store, token_index)
  end

  defp assert_fail(scenario, store, token_index, reason_part) do
    assert %{status: :fail, reason: reason} = run_scenario(scenario, store, token_index)
    assert reason =~ reason_part, "expected #{inspect(reason)} to contain #{inspect(reason_part)}"
  end

  defp library(cards) do
    Enum.map(cards, fn {label, name} -> %{label => name} end)
  end

  @five_cards [
    {"c1", "Bear Cub"},
    {"c2", "Savannah Lions"},
    {"c3", "Swab Goblin"},
    {"c4", "Highborn Vampire"},
    {"c5", "Fire Elemental"}
  ]
  @seven_cards @five_cards ++ [{"c6", "Aegis Turtle"}, {"c7", "Forest"}]

  # The Cryptic Annelid scenario shape from the held file: cast it, let it resolve
  # (its enter trigger lands on the stack), then resolve the trigger with `choices`.
  defp annelid_scenario(choices, library_cards, extra_steps) do
    %{
      "id" => "t04-annelid",
      "setup" => %{
        "alice" => %{
          "battlefield" => [%{"card" => "Island", "count" => 4}],
          "hand" => [%{"annelid" => "Cryptic Annelid"}],
          "library" => library(library_cards),
          "filler" => 0
        },
        "bob" => %{}
      },
      "steps" =>
        [
          %{"cast" => %{"card" => "annelid"}},
          %{"pass" => "alice"},
          %{"pass" => "bob"},
          %{"expect" => %{"stack" => [%{"trigger" => "annelid"}]}},
          %{"pass" => "alice"},
          %{"pass" => "bob", "choices" => %{"alice" => choices}}
        ] ++ extra_steps
    }
  end

  defp scry_choices(each) do
    %{"scry" => %{"each" => each}}
  end

  defp surveil_choices(each) do
    %{"surveil" => %{"each" => each}}
  end

  defp build_state(setup, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup}, store, token_index)
    {state, labels}
  end

  defp simple_setup(library_cards, opts \\ []) do
    %{
      "alice" =>
        Map.merge(
          %{
            "library" => library(library_cards),
            "filler" => 0
          },
          Keyword.get(opts, :alice, %{})
        ),
      "bob" => %{}
    }
  end

  # Drives the engine directly (no Preflight), so tests can feed the adapter answers a
  # scenario file could never carry and assert the adapter's own strictness.
  defp vm_pause(state, op) do
    ctx = %{controller_id: :alice, source_object_id: nil}

    {:awaiting_input, pid, prompt, paused, evs} =
      VM.run(state, op, ctx, {__MODULE__, :on_vm_done, %{}})

    {pid, prompt, paused, evs}
  end

  def on_vm_done(state, _arg, events), do: {:ok, state, events}

  defp entity_ids(state, zone_key) do
    Zones.card_ids(state, zone_key)
    |> Enum.map(&state.objects[&1].entity_id)
  end

  defp seq_scry(counts) do
    {:seq, Enum.map(counts, &{:scry, :controller, &1})}
  end

  defp seq_surveil(counts) do
    {:seq, Enum.map(counts, &{:surveil, :controller, &1})}
  end

  # ============================================================================
  # 1. Preflight — the `{ each: [..] }` shape (docs/CORE.md §38.2)
  # ============================================================================

  describe "Preflight: scry and surveil { each: [..] }" do
    defp choices_scenario(choices) do
      %{
        "id" => "t04-preflight",
        "setup" => %{},
        "steps" => [%{"pass_until" => "stack_empty", "choices" => %{"alice" => choices}}]
      }
    end

    test "accepts a valid scry each (full and omitted keys) and a single answer", %{
      store: store,
      token_index: ti
    } do
      assert Preflight.check(
               choices_scenario(%{
                 "scry" => %{
                   "each" => [
                     %{"top" => [], "bottom" => ["c1"]},
                     %{"top" => ["c2"], "bottom" => []}
                   ]
                 }
               }),
               store,
               ti
             ) == :ok

      assert Preflight.check(
               choices_scenario(%{
                 "scry" => %{"each" => [%{"bottom" => ["c1"]}, %{"top" => []}]}
               }),
               store,
               ti
             ) == :ok

      assert Preflight.check(
               choices_scenario(%{"scry" => %{"top" => ["c1"], "bottom" => []}}),
               store,
               ti
             ) == :ok

      assert Preflight.check(choices_scenario(%{"scry" => %{}}), store, ti) == :ok
    end

    test "accepts a valid surveil each and a single surveil answer", %{
      store: store,
      token_index: ti
    } do
      assert Preflight.check(
               choices_scenario(%{
                 "surveil" => %{
                   "each" => [
                     %{"top" => [], "graveyard" => ["c1"]},
                     %{"top" => ["c2"], "graveyard" => []}
                   ]
                 }
               }),
               store,
               ti
             ) == :ok

      assert Preflight.check(
               choices_scenario(%{"surveil" => %{"each" => [%{"graveyard" => ["c1"]}, %{}]}}),
               store,
               ti
             ) == :ok

      assert Preflight.check(choices_scenario(%{"surveil" => %{"top" => ["c1"]}}), store, ti) ==
               :ok
    end

    test "accepts a single illegal scry and surveil answer", %{store: store, token_index: ti} do
      assert Preflight.check(
               choices_scenario(%{"illegal" => %{"scry" => %{"top" => [], "bottom" => ["c1"]}}}),
               store,
               ti
             ) == :ok

      assert Preflight.check(
               choices_scenario(%{"illegal" => %{"surveil" => %{"graveyard" => ["c1"]}}}),
               store,
               ti
             ) == :ok
    end

    test "blocks a one-entry each: the format allows each only for two or more looks", %{
      store: store,
      token_index: ti
    } do
      # SCENARIOS.md: `{ each: [..] }` "where one resolution scries or surveils more
      # than once"; check_scenarios.exs rejects fewer than two entries.
      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{"scry" => %{"each" => [%{"top" => []}]}}),
                 store,
                 ti
               )

      assert reason =~ "unsupported scry choice value"

      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{"surveil" => %{"each" => [%{"graveyard" => ["c1"]}]}}),
                 store,
                 ti
               )

      assert reason =~ "unsupported surveil choice value"
    end

    test "blocks an empty each, a non-list each, and sibling keys beside each", %{
      store: store,
      token_index: ti
    } do
      for choices <- [
            %{"scry" => %{"each" => []}},
            %{"scry" => %{"each" => %{}}},
            %{"scry" => %{"each" => "c1"}},
            %{"scry" => %{"each" => [%{"top" => []}, %{"top" => []}], "top" => []}},
            %{"surveil" => %{"each" => []}},
            %{"surveil" => %{"each" => [%{"top" => []}, %{"top" => []}], "graveyard" => []}}
          ] do
        assert {:blocked, reason} = Preflight.check(choices_scenario(choices), store, ti),
               "expected #{inspect(choices)} to be blocked"

        assert reason =~ "choice value"
      end
    end

    test "blocks a nested each inside an entry", %{store: store, token_index: ti} do
      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{
                   "scry" => %{"each" => [%{"each" => [%{"top" => []}]}, %{"top" => []}]}
                 }),
                 store,
                 ti
               )

      assert reason =~ "unsupported scry choice key(s): each"
    end

    test "blocks wrong entry keys per kind", %{store: store, token_index: ti} do
      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{
                   "scry" => %{"each" => [%{"graveyard" => ["c1"]}, %{"top" => []}]}
                 }),
                 store,
                 ti
               )

      assert reason =~ "unsupported scry choice key(s): graveyard"

      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{
                   "surveil" => %{"each" => [%{"bottom" => ["c1"]}, %{"top" => []}]}
                 }),
                 store,
                 ti
               )

      assert reason =~ "unsupported surveil choice key(s): bottom"
    end

    test "blocks non-map entries and non-list or non-string label lists", %{
      store: store,
      token_index: ti
    } do
      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{"scry" => %{"each" => ["c1", %{"top" => []}]}}),
                 store,
                 ti
               )

      assert reason =~ "unsupported scry choice entry"

      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{"scry" => %{"each" => [%{"top" => "c1"}, %{"top" => []}]}}),
                 store,
                 ti
               )

      assert reason =~ "unsupported scry choice value"

      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{"scry" => %{"each" => [%{"top" => [1]}, %{"top" => []}]}}),
                 store,
                 ti
               )

      assert reason =~ "unsupported scry choice value"
    end

    test "blocks each under illegal: illegal holds at most one answer of each kind", %{
      store: store,
      token_index: ti
    } do
      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{
                   "illegal" => %{
                     "scry" => %{"each" => [%{"top" => []}, %{"top" => []}]}
                   }
                 }),
                 store,
                 ti
               )

      assert reason =~ "unsupported illegal scry choice value"

      assert {:blocked, reason} =
               Preflight.check(
                 choices_scenario(%{
                   "illegal" => %{
                     "surveil" => %{"each" => [%{"top" => []}, %{"top" => []}]}
                   }
                 }),
                 store,
                 ti
               )

      assert reason =~ "unsupported illegal surveil choice value"
    end
  end

  # ============================================================================
  # 2. ChoicePool — FIFO queues and strictness (docs/CORE.md §38.3)
  # ============================================================================

  describe "ChoicePool: pop_legal_scry/2 and pop_legal_surveil/2" do
    test ":none when the key is absent" do
      pool = ChoicePool.new(%{"alice" => %{}})
      assert ChoicePool.pop_legal_scry(pool, :alice) == :none
      assert ChoicePool.pop_legal_surveil(pool, :alice) == :none
    end

    test "a single answer pops once, marks the key used, then exhausts" do
      answer = %{"top" => ["c1"], "bottom" => []}
      pool = ChoicePool.new(%{"alice" => %{"scry" => answer}})

      assert {:ok, ^answer, pool2} = ChoicePool.pop_legal_scry(pool, :alice)
      refute ChoicePool.has_unused_legal_choice?(pool2, :alice, "scry")
      assert ChoicePool.check_all_used(pool2) == :ok
      assert ChoicePool.pop_legal_scry(pool2, :alice) == :exhausted
    end

    test "each pops FIFO, stays unused while the tail is non-empty, then exhausts" do
      e1 = %{"top" => [], "bottom" => ["c1"]}
      e2 = %{"top" => ["c2"], "bottom" => []}
      e3 = %{"top" => ["c3"], "bottom" => ["c4"]}
      pool = ChoicePool.new(%{"alice" => %{"scry" => %{"each" => [e1, e2, e3]}}})

      assert {:ok, ^e1, pool2} = ChoicePool.pop_legal_scry(pool, :alice)
      assert ChoicePool.has_unused_legal_choice?(pool2, :alice, "scry")
      assert {:error, msg} = ChoicePool.check_all_used(pool2)
      assert msg =~ "unused choices: alice.scry"

      assert {:ok, ^e2, pool3} = ChoicePool.pop_legal_scry(pool2, :alice)
      assert ChoicePool.has_unused_legal_choice?(pool3, :alice, "scry")

      assert {:ok, ^e3, pool4} = ChoicePool.pop_legal_scry(pool3, :alice)
      refute ChoicePool.has_unused_legal_choice?(pool4, :alice, "scry")
      assert ChoicePool.check_all_used(pool4) == :ok
      assert ChoicePool.pop_legal_scry(pool4, :alice) == :exhausted
    end

    test "a one-entry each pops once, then exhausts (tested directly, bypassing Preflight)" do
      e1 = %{"top" => [], "bottom" => ["c1"]}
      pool = ChoicePool.new(%{"alice" => %{"scry" => %{"each" => [e1]}}})

      assert {:ok, ^e1, pool2} = ChoicePool.pop_legal_scry(pool, :alice)
      assert ChoicePool.check_all_used(pool2) == :ok
      assert ChoicePool.pop_legal_scry(pool2, :alice) == :exhausted
    end

    test "an empty each exhausts on pop and stays unused when never popped" do
      pool = ChoicePool.new(%{"alice" => %{"scry" => %{"each" => []}}})
      assert ChoicePool.pop_legal_scry(pool, :alice) == :exhausted
      assert {:error, msg} = ChoicePool.check_all_used(pool)
      assert msg =~ "unused choices: alice.scry"
    end

    test "a mixed each-plus-sibling map is returned whole, not unpacked" do
      e1 = %{"top" => [], "bottom" => ["c1"]}
      mixed = %{"each" => [e1], "top" => []}
      pool = ChoicePool.new(%{"alice" => %{"scry" => mixed}})

      assert {:ok, ^mixed, pool2} = ChoicePool.pop_legal_scry(pool, :alice)
      assert ChoicePool.check_all_used(pool2) == :ok
    end

    test "surveil queues behave the same" do
      e1 = %{"top" => [], "graveyard" => ["c1"]}
      e2 = %{"top" => ["c2"], "graveyard" => []}
      pool = ChoicePool.new(%{"alice" => %{"surveil" => %{"each" => [e1, e2]}}})

      assert {:ok, ^e1, pool2} = ChoicePool.pop_legal_surveil(pool, :alice)
      assert ChoicePool.has_unused_legal_choice?(pool2, :alice, "surveil")
      assert {:ok, ^e2, pool3} = ChoicePool.pop_legal_surveil(pool2, :alice)
      refute ChoicePool.has_unused_legal_choice?(pool3, :alice, "surveil")
      assert ChoicePool.pop_legal_surveil(pool3, :alice) == :exhausted
    end

    test "queues are independent per player and per kind (D17)" do
      a1 = %{"top" => [], "bottom" => ["a1"]}
      a2 = %{"top" => ["a2"], "bottom" => []}
      b1 = %{"top" => [], "graveyard" => ["b1"]}

      pool =
        ChoicePool.new(%{
          "alice" => %{"scry" => %{"each" => [a1, a2]}},
          "bob" => %{"surveil" => %{"each" => [b1]}}
        })

      assert {:ok, ^a1, pool2} = ChoicePool.pop_legal_scry(pool, :alice)
      assert {:ok, ^b1, pool3} = ChoicePool.pop_legal_surveil(pool2, :bob)
      assert {:ok, ^a2, pool4} = ChoicePool.pop_legal_scry(pool3, :alice)
      # bob's surveil key and alice's scry key are both used; nothing else remains.
      assert ChoicePool.check_all_used(pool4) == :ok
    end
  end

  # ============================================================================
  # 3. StepExecutor end-to-end through the full adapter (Runner + Preflight)
  # ============================================================================

  describe "StepExecutor: Cryptic Annelid scry sequences through the adapter" do
    # scry 1 looks at [c1]; scry 2 at [c2, c3] (c1 bottomed out of reach);
    # scry 3 looks at [c3, c4, c5] again while c6 stays unseen (CR 701.20e).
    @right_each [
      %{"top" => [], "bottom" => ["c1"]},
      %{"top" => ["c3"], "bottom" => ["c2"]},
      %{"top" => ["c5", "c3"], "bottom" => ["c4"]}
    ]

    test "three sequential scries answer in order and reorder the library (CR 701.22a)", %{
      store: store,
      token_index: ti
    } do
      assert_pass(
        annelid_scenario(
          scry_choices(@right_each),
          @seven_cards,
          [
            %{
              "expect" => %{
                "alice" => %{
                  "library" => %{
                    "count" => 7,
                    "top" => ["c5", "c3", "c6", "c7"],
                    "bottom" => ["c1", "c2", "c4"]
                  }
                },
                "c1" => %{"zone" => "library", "shown_to" => ["alice"]},
                "c2" => %{"zone" => "library", "shown_to" => ["alice"]},
                "c3" => %{"zone" => "library", "shown_to" => ["alice"]},
                "c4" => %{"zone" => "library", "shown_to" => ["alice"]},
                "c5" => %{"zone" => "library", "shown_to" => ["alice"]},
                "c6" => %{"zone" => "library", "shown_to" => []}
              }
            }
          ]
        ),
        store,
        ti
      )
    end

    test "a single (non-each) answer through the adapter keeps its meaning", %{
      store: store,
      token_index: ti
    } do
      # One scry on a five-card library through a plain answer, as every existing
      # single-look scenario writes it. Cryptic Annelid always scries 1, 2, 3, so the
      # single-answer path is driven directly here (and through the full adapter by the
      # 27k existing scenarios) rather than against the held card.
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, {:scry, :controller, 1})

      choices = %{"alice" => %{"scry" => %{"top" => [], "bottom" => ["c1"]}}}

      assert {:ok, final} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      # c1 bottomed out of [c1, c2, c3, c4, c5].
      assert entity_ids(final, {:library, :alice}) ==
               [labels["c2"], labels["c3"], labels["c4"], labels["c5"], labels["c1"]]
    end

    test "two entries for three scries leave a question unanswered", %{
      store: store,
      token_index: ti
    } do
      assert_fail(
        annelid_scenario(scry_choices(Enum.take(@right_each, 2)), @seven_cards, []),
        store,
        ti,
        "unanswered question: scry exhausted for alice"
      )
    end

    test "one answer too many fails the scenario as unused", %{store: store, token_index: ti} do
      # A fourth entry against Cryptic Annelid's three scries can never be consumed;
      # SCENARIOS.md: an unused answer fails the scenario.
      assert_fail(
        annelid_scenario(
          scry_choices(@right_each ++ [%{"top" => [], "bottom" => []}]),
          @seven_cards,
          []
        ),
        store,
        ti,
        "unused choices: alice.scry"
      )
    end

    test "an entry naming a card scry did not look at is refused by the engine", %{
      store: store,
      token_index: ti
    } do
      # scry 1 looks at [c1] only: naming deeper c2 is not a valid partition (CR 701.22a).
      assert_fail(
        annelid_scenario(
          scry_choices([%{"top" => [], "bottom" => ["c2"]}, %{"top" => ["c2"]}, %{"top" => []}]),
          @seven_cards,
          []
        ),
        store,
        ti,
        "prompt response rejected: :invalid_scry_choice"
      )
    end

    test "an entry omitting a looked-at card is refused by the engine", %{
      store: store,
      token_index: ti
    } do
      # scry 1 looks at [c1]; an answer naming neither c1 on top nor bottom drops it.
      assert_fail(
        annelid_scenario(
          scry_choices([%{"top" => [], "bottom" => []}, %{"top" => ["c1"]}, %{"top" => []}]),
          @seven_cards,
          []
        ),
        store,
        ti,
        "prompt response rejected: :invalid_scry_choice"
      )
    end

    test "an illegal single answer is refused and the legal each still answers", %{
      store: store,
      token_index: ti
    } do
      # illegal.scry names c6, which scry 1 (looking at [c1]) must refuse; the legal
      # each then answers all three scries.
      assert_pass(
        annelid_scenario(
          Map.put(scry_choices(@right_each), "illegal", %{
            "scry" => %{"top" => [], "bottom" => ["c6"]}
          }),
          @seven_cards,
          []
        ),
        store,
        ti
      )
    end

    test "an each answer with no prompt at all (empty library) is unused", %{
      store: store,
      token_index: ti
    } do
      # CR 701.22d: scrying an empty library asks nothing, so every entry is unused.
      assert_fail(
        annelid_scenario(scry_choices(@right_each), [], []),
        store,
        ti,
        "unused choices: alice.scry"
      )
    end
  end

  # ============================================================================
  # 4. StepExecutor driven directly (no Preflight): strictness and malformed input
  # ============================================================================

  describe "StepExecutor: direct scry sequences (bypassing Preflight)" do
    defp two_scry_state(store, ti), do: build_state(simple_setup(@five_cards), store, ti)

    test "two entries answer two scries in order", %{store: store, token_index: ti} do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{
        "alice" =>
          scry_choices([
            %{"top" => [], "bottom" => ["c1"]},
            %{"top" => ["c3"], "bottom" => ["c2"]}
          ])
      }

      assert {:ok, final} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      # [c1] bottomed out of [c1, c2, c3, c4, c5] leaves [c2, c3, c4, c5, c1]; scry 2
      # then looks at [c2, c3] and answers [c3] over [c2], giving [c3, c4, c5, c1, c2].
      assert entity_ids(final, {:library, :alice}) ==
               [labels["c3"], labels["c4"], labels["c5"], labels["c1"], labels["c2"]]
    end

    test "one entry for two scries fails exhausted", %{store: store, token_index: ti} do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{"alice" => scry_choices([%{"top" => [], "bottom" => ["c1"]}])}

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unanswered question: scry exhausted for alice"
    end

    test "an empty each fails exhausted on the first prompt", %{store: store, token_index: ti} do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{"alice" => scry_choices([])}

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unanswered question: scry exhausted for alice"
    end

    test "a single non-each answer fails exhausted on the second scry", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{"alice" => %{"scry" => %{"top" => [], "bottom" => ["c1"]}}}

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unanswered question: scry exhausted for alice"
    end

    test "three entries for two scries leave an answer unused", %{store: store, token_index: ti} do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{
        "alice" =>
          scry_choices([
            %{"top" => [], "bottom" => ["c1"]},
            %{"top" => ["c3"], "bottom" => ["c2"]},
            %{"top" => [], "bottom" => []}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unused choices: alice.scry"
    end

    test "an entry naming a card out of reach of an earlier scry is refused", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      # scry 1 bottoms c1; scry 2 looks at [c2, c3] and may not name c1 again.
      choices = %{
        "alice" =>
          scry_choices([
            %{"top" => [], "bottom" => ["c1"]},
            %{"top" => ["c3"], "bottom" => ["c1"]}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "prompt response rejected: :invalid_scry_choice"
      assert labels["c1"] != nil
    end

    test "an entry naming a battlefield card is refused", %{store: store, token_index: ti} do
      setup =
        simple_setup(@five_cards,
          alice: %{"battlefield" => [%{"bc" => "Bear Cub"}]}
        )

      {state, labels} = build_state(setup, store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{
        "alice" =>
          scry_choices([
            %{"top" => [], "bottom" => ["bc"]},
            %{"top" => ["c2"], "bottom" => ["c3"]}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "prompt response rejected: :invalid_scry_choice"
    end

    test "a nested each inside an entry fails cleanly, not as an engine refusal", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{
        "alice" =>
          scry_choices([
            %{"each" => [%{"top" => [], "bottom" => ["c1"]}]},
            %{"top" => ["c2"], "bottom" => ["c3"]}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unknown scry choice key(s): each"
    end

    test "a non-list top fails cleanly, not as an engine refusal", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{"alice" => %{"scry" => %{"top" => "c1", "bottom" => []}}}

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "invalid scry choice"
    end

    test "a mixed each-plus-sibling map fails cleanly, not as an engine refusal", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{
        "alice" => %{
          "scry" => %{"each" => [%{"top" => [], "bottom" => ["c1"]}], "top" => []}
        }
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unknown scry choice key(s): each"
    end

    test "an illegal each fails loudly rather than reading as an engine refusal", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = two_scry_state(store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_scry([1, 2]))

      choices = %{
        "alice" => %{
          "illegal" => %{"scry" => %{"each" => [%{"top" => []}, %{"top" => []}]}}
        }
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unknown scry choice key(s): each"
    end

    test "both players' scry queues stay independent in one resolution (D17)", %{
      store: store,
      token_index: ti
    } do
      setup = %{
        "alice" => %{
          "library" =>
            library([{"a1", "Bear Cub"}, {"a2", "Savannah Lions"}, {"a3", "Swab Goblin"}]),
          "filler" => 0
        },
        "bob" => %{
          "library" =>
            library([{"b1", "Bear Cub"}, {"b2", "Savannah Lions"}, {"b3", "Swab Goblin"}]),
          "filler" => 0
        }
      }

      {state, labels} = build_state(setup, store, ti)

      {:awaiting_input, _pid, _prompt, paused, _evs} =
        VM.run(
          state,
          {:seq, [{:scry, :each_player, 1}, {:scry, :each_player, 2}]},
          %{controller_id: :alice, source_object_id: nil},
          {__MODULE__, :on_vm_done, %{}}
        )

      choices = %{
        "alice" =>
          scry_choices([
            %{"top" => [], "bottom" => ["a1"]},
            %{"top" => ["a3"], "bottom" => ["a2"]}
          ]),
        "bob" =>
          scry_choices([
            %{"top" => ["b1"], "bottom" => []},
            %{"top" => ["b1"], "bottom" => ["b2"]}
          ])
      }

      assert {:ok, final} = StepExecutor.resolve_pending_prompt(paused, labels, choices)

      assert entity_ids(final, {:library, :alice}) ==
               [labels["a3"], labels["a1"], labels["a2"]]

      assert entity_ids(final, {:library, :bob}) ==
               [labels["b1"], labels["b3"], labels["b2"]]
    end
  end

  # ============================================================================
  # 5. StepExecutor driven directly: surveil sequences (no card surveils twice)
  # ============================================================================

  describe "StepExecutor: direct surveil sequences" do
    test "two sequential surveils answer in order (CR 701.25a)", %{store: store, token_index: ti} do
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)

      top_id = hd(Zones.card_ids(state, {:library, :alice}))

      {:alice, %Prompt{kind: :surveil, options: %{cards: looked}}, paused, evs} =
        vm_pause(state, seq_surveil([1, 2]))

      # The first surveil looks at exactly the top card (CR 701.25a)...
      assert looked == [top_id]

      # ...and shows it only to its controller (D13), as entity ids (CR 400.7).
      assert %Events.CardsShown{entity_ids: [shown_eid], viewers: [:alice], reason: :surveil} =
               Enum.find(evs, &match?(%Events.CardsShown{reason: :surveil}, &1))

      assert shown_eid == state.objects[top_id].entity_id

      choices = %{
        "alice" =>
          surveil_choices([
            %{"top" => [], "graveyard" => ["c1"]},
            %{"top" => ["c3"], "graveyard" => ["c2"]}
          ])
      }

      assert {:ok, final} = StepExecutor.resolve_pending_prompt(paused, labels, choices)

      assert entity_ids(final, {:library, :alice}) ==
               [labels["c3"], labels["c4"], labels["c5"]]

      # c1 went first, then c2 on top of it (CR 400.7 fresh object ids; labels follow
      # the entity, not the object id).
      assert entity_ids(final, {:graveyard, :alice}) == [labels["c2"], labels["c1"]]
    end

    test "an entry naming a deeper library card is refused", %{store: store, token_index: ti} do
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_surveil([1, 2]))

      choices = %{
        "alice" =>
          surveil_choices([
            %{"top" => [], "graveyard" => ["c2"]},
            %{"top" => ["c2"], "graveyard" => []}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "prompt response rejected: :invalid_surveil_choice"
    end

    test "an entry naming a card an earlier surveil already buried is refused", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_surveil([1, 2]))

      # surveil 1 puts c1 into the graveyard; surveil 2 looks at [c2, c3] and may not
      # send c1 again.
      choices = %{
        "alice" =>
          surveil_choices([
            %{"top" => [], "graveyard" => ["c1"]},
            %{"top" => ["c3"], "graveyard" => ["c1"]}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "prompt response rejected: :invalid_surveil_choice"
    end

    test "an entry omitting a looked-at card is refused", %{store: store, token_index: ti} do
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_surveil([1, 2]))

      choices = %{
        "alice" =>
          surveil_choices([
            %{"top" => [], "graveyard" => ["c1"]},
            %{"top" => ["c3"], "graveyard" => []}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "prompt response rejected: :invalid_surveil_choice"
    end

    test "three entries for two surveils leave an answer unused", %{store: store, token_index: ti} do
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_surveil([1, 2]))

      choices = %{
        "alice" =>
          surveil_choices([
            %{"top" => [], "graveyard" => ["c1"]},
            %{"top" => ["c3"], "graveyard" => ["c2"]},
            %{"top" => [], "graveyard" => []}
          ])
      }

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(paused, labels, choices)
      assert reason =~ "unused choices: alice.surveil"
    end

    test "an illegal single surveil answer is refused and the legal each still answers", %{
      store: store,
      token_index: ti
    } do
      {state, labels} = build_state(simple_setup(@five_cards), store, ti)
      {_pid, _prompt, paused, _evs} = vm_pause(state, seq_surveil([1, 2]))

      choices = %{
        "alice" =>
          Map.put(
            surveil_choices([
              %{"top" => [], "graveyard" => ["c1"]},
              %{"top" => ["c3"], "graveyard" => ["c2"]}
            ]),
            "illegal",
            %{"surveil" => %{"top" => [], "graveyard" => ["c3"]}}
          )
      }

      assert {:ok, final} = StepExecutor.resolve_pending_prompt(paused, labels, choices)

      assert entity_ids(final, {:library, :alice}) ==
               [labels["c3"], labels["c4"], labels["c5"]]
    end
  end
end
