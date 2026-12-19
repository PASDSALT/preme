defmodule Preme.SliceT07SelfGrantedAbilitiesTest do
  @moduledoc """
  Slice t07 (docs/core/42): abilities an object grants to itself.

  A static ability that grants an ability to a group its own source belongs to grants
  that ability to the source too, and the self-granted ability keeps its grant
  provenance (`from_object_id`, `from_entity_id`, `from_line`) so a driver can tell it
  apart from the source's own printed abilities and from grants by other copies of the
  same permanent (CR 604.2, 611.3a, `oracle/docs/SCENARIOS.md` 2026-12-10).

  Covers the engine's provenance rule for activated, triggered, static and keyword
  grants, self-only effects that keep omitting provenance (Station striations,
  Threshold statics, floating effects locked to their own source), the source leaving
  the group, two copies of one grantor told apart by `from`, summoning sickness on a
  self-granted `{T}` ability (CR 302.6), the adapter's `from` matching for a wrong
  grantor and for `from` left out, and D13 (no provenance in the per-player view).
  """
  use ExUnit.Case, async: true

  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.Layers
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TestCardStore

  setup_all do
    {:ok, store: TestCardStore.default!()}
  end

  defp run(store, scenario) do
    Runner.run_scenario(Map.put_new(scenario, "id", "t07"), "test.yaml", store)
  end

  defp build_state(store, setup_map) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store)
    e2o = Projection.omniscient(state).entity_to_object
    {state, labels, e2o}
  end

  defp oid_for(e2o, labels, label), do: Map.fetch!(e2o, Map.fetch!(labels, label))

  defp abilities_of(state, oid), do: Characteristics.get!(state, oid).abilities

  defp find_ability(state, oid, id), do: Enum.find(abilities_of(state, oid), &(&1[:id] == id))

  # Every ability an effect granted, whatever its id tag (CR 611.3a).
  @granted_tags [
    :granted_ability,
    :granted_keyword,
    :granted_keyword_trigger,
    :granted_ability_keyword_trigger
  ]

  defp granted_entries(state, oid) do
    Enum.filter(abilities_of(state, oid), fn
      %{id: {tag, _, _}} when tag in @granted_tags -> true
      _ -> false
    end)
  end

  # Granted by this very object: a self-grant (CR 604.2).
  defp self_granted(state, oid) do
    Enum.filter(granted_entries(state, oid), &(&1[:from_object_id] == oid))
  end

  defp granted_by(state, oid, grantor) do
    Enum.filter(granted_entries(state, oid), &(&1[:from_object_id] == grantor))
  end

  defp floating_grants(state, oid) do
    Enum.filter(granted_entries(state, oid), fn
      %{id: {:granted_ability, {:floating, _}, _}} -> true
      _ -> false
    end)
  end

  defp activated_grants(state, oid) do
    Enum.filter(granted_entries(state, oid), &(&1[:kind] == :activated))
  end

  # Passes priority for whoever has it until nothing is left on the stack, so an activated
  # ability resolves.
  defp drain_stack(state) do
    Enum.reduce_while(1..20, state, &pass_priority_for/2)
  end

  defp pass_priority_for(_n, st) do
    cond do
      stack_empty?(st) -> {:halt, st}
      is_nil(st.priority_player_id) -> {:halt, st}
      true -> pass_priority(st)
    end
  end

  defp pass_priority(st) do
    case Engine.handle_action(st, st.priority_player_id, :pass_priority) do
      {:ok, next, _evs} -> {:cont, next}
      _ -> {:halt, st}
    end
  end

  defp stack_empty?(st), do: Enum.all?(st.objects, fn {_oid, obj} -> obj.zone != :stack end)

  defp find_haste_ce(state, oid) do
    Enum.find(state.continuous_effects, fn ce ->
      ce.source_object_id == oid and ce.modifications == [{:layer6, {:grant_keyword, :haste}}]
    end)
  end

  # A Layer 4 type change (CR 613.1d) that replaces every creature subtype, so the
  # permanent stops matching a subtype filter such as "Each land and Ally you control"
  # or "All Slivers have ...".
  defp type_change_effect(oid) do
    %ContinuousEffect{
      id: nil,
      timestamp: nil,
      controller_id: :alice,
      source_object_id: nil,
      duration: :permanent,
      affected_object_ids: MapSet.new([oid]),
      modifications: [
        {:layer4, {:type_change, %{card_types: :keep, subtypes: {:set, ["Elf"]}}}}
      ]
    }
  end

  # --- Engine: provenance on a self-granted ability ---------------------------

  describe "a self-granted ability keeps its grant provenance" do
    test "an activated ability granted to a group including its source names the grantor",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")
      cub = oid_for(e2o, labels, "cub")

      # The grantor's own printed line carries no provenance of its own.
      printed = find_ability(state, guide, {:line, 1})
      assert printed[:kind] == :static
      assert printed[:from_object_id] == nil
      assert printed[:granted?] == nil

      # CR 604.2 / 611.3a: Great Divide Guide matches its own "Each land and Ally you
      # control" filter, so the mana ability it grants is granted, by it, at line 1.
      assert [%{id: {:granted_ability, {:static, ^guide, {:line, 1}}, 0}, kind: :activated} = ab] =
               granted_by(state, guide, guide)

      assert ab[:from_entity_id] == guide
      assert ab[:from_line] == 1
      assert ab[:line] == 1
      assert ab[:granted?] == true

      # A non-Ally permanent in the same zone does not gain it.
      assert granted_entries(state, cub) == []
    end

    test "a triggered ability granted to a group including its source names the grantor",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"harmonic" => "Harmonic Sliver"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      harmonic = oid_for(e2o, labels, "harmonic")

      assert [
               %{id: {:granted_ability, {:static, ^harmonic, {:line, 1}}, 0}, kind: :triggered} =
                 ab
             ] =
               granted_by(state, harmonic, harmonic)

      assert ab[:from_entity_id] == harmonic
      assert ab[:from_line] == 1
      assert ab[:line] == 1
      assert ab[:granted?] == true

      # The granting static ability itself is printed, not granted.
      assert find_ability(state, harmonic, {:line, 1})[:kind] == :static
      assert find_ability(state, harmonic, {:line, 1})[:from_object_id] == nil
    end

    test "a static ability granted to a group including its source names the grantor",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"sedge" => "Sedge Sliver"}, %{"harmonic" => "Harmonic Sliver"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      sedge = oid_for(e2o, labels, "sedge")
      harmonic = oid_for(e2o, labels, "harmonic")

      assert [%{kind: :static} = ab] =
               Enum.filter(granted_by(state, sedge, sedge), &(&1[:kind] == :static))

      assert ab[:from_entity_id] == sedge
      assert ab[:from_line] == 1
      assert ab[:granted?] == true

      # The same grant reaches the other Sliver from the same grantor.
      assert [%{kind: :static} = other] =
               Enum.filter(granted_by(state, harmonic, sedge), &(&1[:kind] == :static))

      assert other[:from_entity_id] == sedge
      assert other[:from_line] == 1
    end

    test "a keyword granted to a group including its source names the grantor and stays granted",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"dormant" => "Dormant Sliver"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      dormant = oid_for(e2o, labels, "dormant")
      chars = Characteristics.get!(state, dormant)

      assert :defender in chars.keywords

      assert [%{id: {:granted_keyword, {:static, ^dormant, {:line, 1}}, 0}, kind: :keyword} = ab] =
               Enum.filter(granted_by(state, dormant, dormant), &match?(%{kind: :keyword}, &1))

      assert ab[:keywords] == [:defender]
      assert ab[:from_entity_id] == dormant
      assert ab[:from_line] == 1
      assert ab[:granted?] == true
    end

    test "a triggered keyword granted to a group including its source names the grantor",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"side" => "Sidewinder Sliver"}, %{"dorm" => "Dormant Sliver"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      side = oid_for(e2o, labels, "side")

      # CR 702.25a: flanking is a triggered ability, so a grant of it synthesises a trigger
      # rather than a keyword entry. Sidewinder Sliver grants flanking to its own group.
      assert [
               %{
                 id: {:granted_keyword_trigger, {:static, ^side, {:line, 1}}, 0},
                 kind: :triggered
               } = ab
             ] =
               Enum.filter(granted_by(state, side, side), &match?(%{kind: :triggered}, &1))

      assert ab[:event] == :becomes_blocked_by
      assert ab[:from_entity_id] == side
      assert ab[:from_line] == 1
      assert ab[:line] == 1
      assert ab[:granted?] == true
      assert :flanking in Characteristics.get!(state, side).keywords

      # The same grant reaches the other Sliver from the same grantor.
      dorm = oid_for(e2o, labels, "dorm")

      assert [%{kind: :triggered} = other] =
               Enum.filter(granted_by(state, dorm, side), &match?(%{kind: :triggered}, &1))

      assert other[:from_entity_id] == side
      assert other[:from_line] == 1
    end

    test "a self-only effect keeps omitting provenance and stays marked granted", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [
              %{"crusher" => "Debris Field Crusher"},
              %{"sentry" => "Vigilant Sentry"}
            ],
            "hand" => [],
            "graveyard" => for(n <- 1..7, do: %{"g#{n}" => "Bear Cub"}),
            "library" => []
          },
          "bob" => %{}
        })

      crusher = oid_for(e2o, labels, "crusher")
      sentry = oid_for(e2o, labels, "sentry")

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.AddCounter{
          object_id: crusher,
          kind: "charge",
          amount: 8,
          by_player_id: :alice,
          from_effect?: true
        })

      # CR 722.2a-b: a Station striation is a `filter: :self` static, so the abilities it
      # unlocks are the permanent's own printed lines and carry no grant provenance.
      station_abs = granted_entries(state, crusher)
      assert length(station_abs) == 2
      assert Enum.all?(station_abs, &(&1[:from_object_id] == nil and &1[:granted?] == true))

      assert [%{kind: :activated, line: 4} = striation] =
               Enum.filter(station_abs, &(&1[:kind] == :activated))

      assert striation[:id] == {:granted_ability, {:static, crusher, {:line, 3}}, 1}

      # Threshold is an ability word with no rules entry of its own (CR 207.2c), and
      # "As long as ..., this creature has ..." is a `filter: :self` static (CR 604.2,
      # 613.1f), granted by the creature to itself.
      assert [%{kind: :activated} = threshold_ab] =
               Enum.filter(granted_entries(state, sentry), &(&1[:kind] == :activated))

      assert threshold_ab[:from_object_id] == nil
      assert threshold_ab[:from_entity_id] == nil
      assert threshold_ab[:from_line] == nil
      assert threshold_ab[:granted?] == true
    end
  end

  # --- Engine: floating grants ------------------------------------------------

  describe "a floating grant follows the same rule as a static grant" do
    defp grant_effect(source_oid, oids) do
      %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: source_oid,
        source_entity_id: source_oid,
        source_name: "Great Divide Guide",
        source_line: 1,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new(oids),
        modifications: [
          {:layer6,
           {:grant_ability,
            %{
              kind: :activated,
              cost: [{:tap, :self}],
              effect: {:add_mana, %{any_color?: true}},
              source_zones: [:battlefield]
            }}}
        ]
      }
    end

    test "a group grant keeps provenance on every member, the source included", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")
      cub = oid_for(e2o, labels, "cub")

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{
          effect: grant_effect(guide, [guide, cub])
        })

      for oid <- [guide, cub] do
        assert [%{kind: :activated} = ab] = floating_grants(state, oid)
        assert ab[:from_object_id] == guide
        assert ab[:from_entity_id] == guide
        assert ab[:from_line] == 1
        assert ab[:granted?] == true
      end
    end

    test "a mass grant whose only match is its source still keeps provenance", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")

      # A mass effect ("Creatures you control gain ...") registers the group predicate beside
      # the set it locks, so a grant it makes is a grant even when the source is the only
      # permanent the group happens to match (CR 611.2c).
      mass_effect =
        %{grant_effect(guide, [guide]) | filter: {:and, [:permanent, {:type, :creature}]}}

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: mass_effect})

      assert [%{kind: :activated} = ab] = floating_grants(state, guide)
      assert ab[:from_object_id] == guide
      assert ab[:from_entity_id] == guide
      assert ab[:from_line] == 1
      assert ab[:granted?] == true
    end

    test "a floating effect registered as reaching its source alone omits provenance",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")

      # `Preme.Effects.VM` registers `filter: :self` for an effect whose subject is its own
      # source, so the grant it makes is the source's own ability.
      self_effect = %{grant_effect(guide, [guide]) | filter: :self}

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{
          effect: self_effect
        })

      assert [%{kind: :activated} = ab] = floating_grants(state, guide)
      assert ab[:from_object_id] == nil
      assert ab[:from_entity_id] == nil
      assert ab[:from_line] == nil
      assert ab[:granted?] == true
    end

    test "grant_madness_equal_mana_cost follows the same Layer 6 provenance rule", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")
      cub = oid_for(e2o, labels, "cub")

      madness_self = %{
        grant_effect(guide, [guide])
        | filter: :self,
          modifications: [{:layer6, :grant_madness_equal_mana_cost}]
      }

      madness_other = %{
        grant_effect(guide, [cub])
        | filter: nil,
          source_line: nil,
          modifications: [{:layer6, :grant_madness_equal_mana_cost}]
      }

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: madness_self})

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: madness_other})

      # `filter: :self` omits `from_*` provenance while keeping `granted?: true`.
      assert :madness in Characteristics.get!(state, guide).keywords

      assert [%{kind: :madness, cost: :mana_cost} = self_ab] =
               Enum.filter(floating_grants(state, guide), &(&1[:kind] == :madness))

      assert self_ab[:from_object_id] == nil
      assert self_ab[:from_entity_id] == nil
      assert self_ab[:from_line] == nil
      assert self_ab[:granted?] == true

      # A cross-object madness grant keeps full provenance and defaults `from_line` to 1.
      assert :madness in Characteristics.get!(state, cub).keywords

      assert [%{kind: :madness, cost: :mana_cost} = other_ab] =
               Enum.filter(floating_grants(state, cub), &(&1[:kind] == :madness))

      assert other_ab[:from_object_id] == guide
      assert other_ab[:from_entity_id] == guide
      assert other_ab[:from_line] == 1
      assert other_ab[:line] == 1
      assert other_ab[:granted?] == true
    end
  end

  # --- Engine: what `Preme.Effects.VM` registers (CR 611.2a, 611.2c, 609.3) -------

  describe "an effect's subject is recorded when the VM registers it" do
    # The three tests below resolve effects through `Preme.Effects.VM`, so they cover what
    # `build_continuous_reg_events/4` records for each subject rather than a hand-built
    # `%ContinuousEffect{}`.
    defp reg_effect(subj) do
      {:register_effect, :continuous,
       %{
         duration: :until_end_of_turn,
         target: subj,
         modifications: [{:layer6, {:grant_keyword, :haste}}]
       }}
    end

    defp run_effect(state, subj, source_oid) do
      ctx = %{controller_id: :alice, source_object_id: source_oid}
      assert {:ok, state, evs} = VM.run(state, reg_effect(subj), ctx)
      {state, evs}
    end

    test "a `:self` effect registers `filter: :self` and grants to its own source alone", %{
      store: store
    } do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")

      {state, _evs} = run_effect(state, :self, guide)

      # CR 611.2a: the subject is the source, so the effect is registered as reaching the
      # source alone and the haste it grants is the source's own ability.
      assert [%ContinuousEffect{filter: :self, source_object_id: ^guide} = ce] =
               Enum.filter(
                 state.continuous_effects,
                 &match?(%ContinuousEffect{source_object_id: ^guide}, &1)
               )

      assert MapSet.to_list(ce.affected_object_ids) == [guide]

      assert [%{id: {:granted_keyword, {:floating, _}, 0}, keywords: [:haste]} = ab] =
               Enum.filter(granted_entries(state, guide), &match?(%{kind: :keyword}, &1))

      assert ab[:from_object_id] == nil
      assert ab[:granted?] == true
    end

    test "a `:self` effect with no live object registers nothing (CR 609.3)", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")
      before = state.continuous_effects

      # The source has left and nothing else answers to `:self`, so the effect has no object
      # to affect and does only as much as it can (CR 609.3): no continuous effect at all.
      {state, evs} = run_effect(state, :self, guide + 10_000)

      assert evs == []
      assert state.continuous_effects == before
      # The guide's own static grant is untouched; nothing new was registered for it.
      assert floating_grants(state, guide) == []
    end

    test "a mass effect registers the group predicate and keeps provenance on its source", %{
      store: store
    } do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide = oid_for(e2o, labels, "guide")
      pred = {:and, [:permanent, {:type, :creature}]}

      {state, _evs} = run_effect(state, {:objects_in, :battlefield, pred}, guide)

      # CR 611.2c: the set is locked at resolution and the predicate is recorded beside it,
      # so a grant this effect makes is a grant to a group even though the group happens to
      # hold the source alone.
      assert [%ContinuousEffect{filter: ^pred, source_object_id: ^guide} = ce] =
               Enum.filter(
                 state.continuous_effects,
                 &match?(%ContinuousEffect{source_object_id: ^guide}, &1)
               )

      assert [%{id: {:granted_keyword, {:floating, _}, 0}, keywords: [:haste]} = ab] =
               Enum.filter(granted_entries(state, guide), &match?(%{kind: :keyword}, &1))

      assert ab[:from_object_id] == guide
      assert ab[:granted?] == true
      assert ce.affected_object_ids |> MapSet.size() == 1
    end

    test "a card ability that targets its own source keeps the grant on itself", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [
              %{"m1" => "Mountain"},
              %{"m2" => "Mountain"},
              %{"m3" => "Mountain"},
              %{"spirit" => "Greater Stone Spirit"}
            ],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      spirit = oid_for(e2o, labels, "spirit")
      ability = Enum.find(abilities_of(state, spirit), &(&1[:line] == 2))

      # "{2}{R}: Until end of turn, target creature gets +0/+2 and gains ..." aimed at its own
      # source: the subject is a slot, not `:self`, so the grant is a grant (CR 611.2c).
      {:awaiting_input, _pid, prompt, state, _evs} =
        Engine.handle_action(state, :alice, {:activate_ability, spirit, ability[:id]})

      {:awaiting_input, _pid, %Prompt{kind: :pay_mana}, state, _evs} =
        Engine.handle_action(state, :alice, {:respond, prompt.id, [{:object, spirit}]})

      {:ok, state, _evs} = Engine.handle_action(state, :alice, {:respond, :auto_pay})
      state = drain_stack(state)

      assert [%{kind: :activated} = ab] =
               Enum.filter(
                 granted_entries(state, spirit),
                 &match?({:granted_ability, {:floating, _}, _}, &1[:id])
               )

      assert ab[:from_object_id] == spirit
      assert ab[:from_entity_id] == spirit
      assert ab[:from_line] == 2
      assert ab[:granted?] == true
    end
  end

  # --- Engine: Suspend's haste (CR 702.62a) -------------------------------------

  describe "Suspend's haste is a grant to the spell alone" do
    defp cast_suspended_baloth(store) do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"f1" => "Forest"}],
            "hand" => [%{"baloth" => "Durkwood Baloth"}],
            "library" => []
          },
          "bob" => %{}
        })

      baloth = oid_for(e2o, labels, "baloth")

      {:awaiting_input, _pid, prompt, state, _evs} =
        Engine.handle_action(state, :alice, {:special_action, baloth, :suspend})

      {:ok, state, _evs} = Engine.handle_action(state, :alice, {:respond, prompt.id, :auto_pay})

      [{exiled_oid, exiled}] =
        Enum.filter(state.objects, fn {_oid, obj} -> obj.zone == :exile end)

      assert exiled.base.name == "Durkwood Baloth"
      assert exiled.counters["time"] == 5

      # CR 702.62a: the last-time-counter trigger casts the spell without paying its cost and
      # the creature spell gains haste until control changes.
      assert {:awaiting_input, _pid, %Prompt{kind: :choose_cast_from_exile}, state, _evs} =
               VM.run(state, {:suspend_cast_trigger, :self}, %{
                 source_object_id: exiled_oid,
                 controller_id: :alice
               })

      {:ok, state, _evs} =
        Engine.handle_action(state, :alice, {:respond, {:cast, exiled_oid}})

      [{spell_oid, spell}] = Enum.filter(state.objects, fn {_oid, obj} -> obj.zone == :stack end)
      assert spell.base.name == "Durkwood Baloth"
      {state, spell_oid, spell}
    end

    test "it carries no provenance on the stack or after the spell becomes a permanent", %{
      store: store
    } do
      {state, spell_oid, _spell} = cast_suspended_baloth(store)

      haste_ce = find_haste_ce(state, spell_oid)

      assert %ContinuousEffect{filter: :self, affected_object_ids: affected} = haste_ce
      assert MapSet.to_list(affected) == [spell_oid]

      # The haste is the spell's own ability, so it records no grantor.
      assert [%{id: {:granted_keyword, {:floating, _}, 0}, keywords: [:haste]} = ab] =
               Enum.filter(abilities_of(state, spell_oid), &match?(%{kind: :keyword}, &1))

      assert ab[:from_object_id] == nil
      assert ab[:from_entity_id] == nil
      assert ab[:granted?] == true

      # CR 400.7a: the effect follows the spell onto the battlefield, source included.
      {state, _evs} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: spell_oid,
          to: :battlefield,
          reason: :resolve_spell
        })

      [{permanent_oid, _permanent}] =
        Enum.filter(state.objects, fn {_oid, obj} ->
          obj.zone == :battlefield and obj.base.name == "Durkwood Baloth"
        end)

      assert permanent_oid != spell_oid

      assert %ContinuousEffect{
               filter: :self,
               source_object_id: ^permanent_oid,
               affected_object_ids: affected2
             } = find_haste_ce(state, permanent_oid)

      assert MapSet.to_list(affected2) == [permanent_oid]
      assert :haste in Characteristics.get!(state, permanent_oid).keywords

      assert [%{id: {:granted_keyword, {:floating, _}, 0}, keywords: [:haste]} = ab] =
               Enum.filter(abilities_of(state, permanent_oid), &match?(%{kind: :keyword}, &1))

      assert ab[:from_object_id] == nil
      assert ab[:granted?] == true
    end

    test "prospective evaluation omits provenance on Suspend's haste (CR 400.7a, 614.12)", %{
      store: store
    } do
      {state, _spell_oid, spell} = cast_suspended_baloth(store)

      prospective = Layers.prospective(state, spell)

      assert :haste in prospective.keywords

      assert [%{id: {:granted_keyword, {:floating, _}, 0}, keywords: [:haste]} = ab] =
               Enum.filter(prospective.abilities, &match?(%{kind: :keyword}, &1))

      assert ab[:from_object_id] == nil
      assert ab[:from_entity_id] == nil
      assert ab[:from_line] == nil
      assert ab[:granted?] == true
    end
  end

  # --- Engine: the source leaving the group -----------------------------------

  describe "the source leaves the group and loses the ability" do
    test "an object that stops matching the group's filter loses the self-granted ability",
         %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [
              %{"guide_a" => "Great Divide Guide"},
              %{"guide_b" => "Great Divide Guide"}
            ],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide_a = oid_for(e2o, labels, "guide_a")
      guide_b = oid_for(e2o, labels, "guide_b")

      assert length(activated_grants(state, guide_a)) == 2
      assert length(activated_grants(state, guide_b)) == 2

      # CR 604.2 / 613.1f: the group is re-evaluated from base characteristics, so a
      # guide that stops being an Ally leaves its own grant immediately.
      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{
          effect: type_change_effect(guide_a)
        })

      refute "Ally" in Characteristics.get!(state, guide_a).subtypes

      # guide_a is out of "Each land and Ally you control", so nothing reaches it any
      # more, not even guide_b's grant.
      assert self_granted(state, guide_a) == []
      assert activated_grants(state, guide_a) == []

      # guide_b is still an Ally, so it keeps both grants: its own and guide_a's.
      assert length(activated_grants(state, guide_b)) == 2
      assert [%{kind: :activated} = own] = granted_by(state, guide_b, guide_b)
      assert own[:granted?] == true
      assert [%{kind: :activated} = other] = granted_by(state, guide_b, guide_a)
      assert other[:granted?] == true
    end

    test "a permanent that stops being a Sliver loses its self-granted trigger", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"harmonic" => "Harmonic Sliver"}, %{"plague" => "Plague Sliver"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      harmonic = oid_for(e2o, labels, "harmonic")
      plague = oid_for(e2o, labels, "plague")

      assert length(granted_entries(state, harmonic)) == 2

      {state, _evs} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{
          effect: type_change_effect(harmonic)
        })

      refute "Sliver" in Characteristics.get!(state, harmonic).subtypes
      assert granted_entries(state, harmonic) == []

      # The other Sliver keeps the trigger it grants itself.
      assert [%{kind: :triggered} = ab] = granted_by(state, plague, plague)
      assert ab[:from_object_id] == plague
      assert ab[:granted?] == true
    end
  end

  # --- Two copies of one grantor ----------------------------------------------

  describe "two Great Divide Guides are told apart by `from`" do
    test "each guide carries one granted mana ability per grantor", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [
              %{"guide_a" => "Great Divide Guide"},
              %{"guide_b" => "Great Divide Guide"}
            ],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      guide_a = oid_for(e2o, labels, "guide_a")
      guide_b = oid_for(e2o, labels, "guide_b")

      for oid <- [guide_a, guide_b] do
        abs = activated_grants(state, oid)
        assert length(abs) == 2

        assert Enum.map(abs, & &1[:from_entity_id]) |> Enum.sort() ==
                 Enum.sort([guide_a, guide_b])

        assert abs |> Enum.map(& &1[:id]) |> Enum.uniq() |> length() == 2
      end
    end

    test "an activation names the grantor whose grant it uses", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"guide_a" => "Great Divide Guide"},
                %{"guide_b" => "Great Divide Guide"}
              ],
              "hand" => [],
              "library" => []
            },
            "bob" => %{}
          },
          "steps" => [
            # A self-grant: each guide uses the mana ability it granted to itself (CR 604.2).
            %{
              "activate" => %{
                "card" => "guide_a",
                "from" => "guide_a",
                "line" => 1,
                "mana" => "G"
              }
            },
            %{
              "expect" => %{
                "guide_a" => %{"tapped" => true},
                "guide_b" => %{"tapped" => false},
                "alice" => %{"mana_pool" => %{"G" => 1}},
                "stack" => []
              }
            },
            # The other copy's grant reaches guide_b, and tapping guide_b pays for it, so the
            # grantor named by `from` is guide_a and the creature tapped is guide_b.
            %{
              "activate" => %{
                "card" => "guide_b",
                "from" => "guide_a",
                "line" => 1,
                "mana" => "U"
              }
            },
            %{
              "expect" => %{
                "guide_b" => %{"tapped" => true},
                "alice" => %{"mana_pool" => %{"G" => 1, "U" => 1}},
                "stack" => []
              }
            },
            # Untap on Alice's next turn so guide_a can also activate through guide_b's grant,
            # and guide_b through its own self-grant.
            %{"pass_until" => "upkeep"},
            %{"pass_until" => "upkeep"},
            %{
              "activate" => %{
                "card" => "guide_a",
                "from" => "guide_b",
                "line" => 1,
                "mana" => "R"
              }
            },
            %{
              "expect" => %{
                "guide_a" => %{"tapped" => true},
                "guide_b" => %{"tapped" => false},
                "alice" => %{"mana_pool" => %{"R" => 1}},
                "stack" => []
              }
            },
            %{
              "activate" => %{
                "card" => "guide_b",
                "from" => "guide_b",
                "line" => 1,
                "mana" => "W"
              }
            },
            %{
              "expect" => %{
                "guide_b" => %{"tapped" => true},
                "alice" => %{"mana_pool" => %{"R" => 1, "W" => 1}},
                "stack" => []
              }
            }
          ]
        })

      assert result.status == :pass, inspect(result)
    end
  end

  # --- Summoning sickness (CR 302.6) ------------------------------------------

  describe "summoning sickness on a self-granted {T} ability" do
    test "a creature that entered this turn cannot pay its own granted {T} cost", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"guide" => "Great Divide Guide"}],
              "library" => []
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "guide", "pay" => ["f1", "f2"]}},
            %{"pass_until" => "stack_empty"},
            %{
              "illegal" => %{
                "activate" => %{
                  "card" => "guide",
                  "from" => "guide",
                  "line" => 1,
                  "mana" => "R"
                }
              }
            },
            %{
              "expect" => %{"guide" => %{"zone" => "battlefield", "tapped" => false}}
            },
            # The same self-granted ability is legal once the creature has begun a turn under
            # its controller's control (CR 302.6): the refusal above was the summoning-sickness
            # cost, not a missing granted ability.
            %{"pass_until" => "upkeep"},
            %{"pass_until" => "upkeep"},
            %{"activate" => %{"card" => "guide", "from" => "guide", "line" => 1, "mana" => "R"}},
            %{
              "expect" => %{
                "guide" => %{"tapped" => true},
                "alice" => %{"mana_pool" => %{"R" => 1}},
                "stack" => []
              }
            }
          ]
        })

      assert result.status == :pass, inspect(result)
    end
  end

  # --- Adapter: `from` naming the wrong grantor -------------------------------

  describe "`from` naming the wrong grantor fails" do
    test "an activation refused when `from` names an object that grants nothing", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
              "hand" => [],
              "library" => []
            },
            "bob" => %{}
          },
          "steps" => [
            %{
              "activate" => %{
                "card" => "guide",
                "from" => "cub",
                "line" => 1,
                "mana" => "U"
              }
            }
          ]
        })

      assert result.status == :fail, inspect(result)
      assert result.reason =~ "missing_granted_ability"
    end

    test "a stack expectation refused when `from` names the wrong grantor", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            # Bob goes first, so `pass_until: upkeep` reaches Alice's upkeep: the self-granted
            # trigger below is Plague Sliver's own, granted by Plague Sliver (CR 604.2).
            "turn" => %{"active" => "bob"},
            "alice" => %{
              "battlefield" => [%{"plague" => "Plague Sliver"}, %{"cub" => "Bear Cub"}],
              "hand" => [],
              "library" => []
            },
            "bob" => %{}
          },
          "steps" => [
            %{"pass_until" => "upkeep"},
            %{
              "expect" => %{
                "stack" => [%{"trigger" => "plague", "from" => "cub", "line" => 1}]
              }
            }
          ]
        })

      # The trigger is on the stack, but its grantor is `plague`, not `cub`.
      assert result.status == :fail, inspect(result)
      assert result.reason =~ "expected stack"
    end

    test "a trigger_targets answer refused when `from` names the wrong grantor", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"plains" => "Plains"},
                %{"plains2" => "Plains"},
                %{"forest" => "Forest"}
              ],
              "hand" => [%{"harmonic" => "Harmonic Sliver"}],
              "library" => []
            },
            "bob" => %{
              "battlefield" => [%{"gear" => "Adventuring Gear"}, %{"cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "harmonic"}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{
                  "trigger_targets" => [
                    %{
                      "trigger" => "harmonic",
                      "from" => "cub",
                      "line" => 1,
                      "targets" => ["gear"]
                    }
                  ]
                }
              }
            },
            %{
              "expect" => %{
                "stack" => [%{"trigger" => "harmonic", "from" => "harmonic", "line" => 1}]
              }
            }
          ]
        })

      assert result.status == :fail, inspect(result)
      assert result.reason =~ "unused choices: alice.trigger_targets"
    end

    test "a trigger_order entry refused when `from` names the wrong grantor", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"thorn_a" => "Thorncaster Sliver"},
                %{"thorn_b" => "Thorncaster Sliver"},
                %{"cub" => "Bear Cub"}
              ],
              "hand" => [],
              "library" => []
            },
            "bob" => %{
              "battlefield" => [%{"lions" => "Savannah Lions"}]
            }
          },
          "steps" => [
            %{
              "attack" => ["thorn_a"],
              "choices" => %{
                "alice" => %{
                  "trigger_order" => [
                    %{"trigger" => "thorn_a", "from" => "cub", "line" => 1},
                    %{"trigger" => "thorn_a", "from" => "thorn_a", "line" => 1},
                    %{"trigger" => "thorn_a", "from" => "thorn_b", "line" => 1}
                  ],
                  "trigger_targets" => [
                    %{
                      "trigger" => "thorn_a",
                      "from" => "thorn_a",
                      "line" => 1,
                      "targets" => ["lions"]
                    },
                    %{
                      "trigger" => "thorn_a",
                      "from" => "thorn_b",
                      "line" => 1,
                      "targets" => ["bob"]
                    }
                  ]
                }
              }
            }
          ]
        })

      assert result.status == :fail, inspect(result)
      assert result.reason =~ "did not match any pending trigger"
    end
  end

  # --- Adapter: `from` left out -----------------------------------------------

  describe "`from` left out of a self-granted ability fails to match" do
    test "an activation without `from` does not find the granted ability", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"guide" => "Great Divide Guide"}],
              "hand" => [],
              "library" => []
            },
            "bob" => %{}
          },
          "steps" => [
            %{"activate" => %{"card" => "guide", "line" => 1, "mana" => "U"}}
          ]
        })

      assert result.status == :fail, inspect(result)
      assert result.reason =~ "{:unknown_ability, {:line, 1}}"
    end

    test "a stack expectation without `from` does not match a self-granted trigger", %{
      store: store
    } do
      result =
        run(store, %{
          "setup" => %{
            # Bob goes first, so `pass_until: upkeep` reaches Alice's upkeep, where the only
            # trigger on the stack is the one Plague Sliver granted to itself.
            "turn" => %{"active" => "bob"},
            "alice" => %{
              "battlefield" => [%{"plague" => "Plague Sliver"}],
              "hand" => [],
              "library" => []
            },
            "bob" => %{}
          },
          "steps" => [
            %{"pass_until" => "upkeep"},
            %{
              "expect" => %{
                "stack" => [%{"trigger" => "plague", "line" => 1}]
              }
            }
          ]
        })

      # A self-granted trigger is not the source's printed line, so naming only `trigger` and
      # `line` leaves the grantor unspecified and matches nothing.
      assert result.status == :fail, inspect(result)
      assert result.reason =~ "expected stack"
    end

    test "a trigger_targets answer without `from` is refused", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"plains" => "Plains"},
                %{"plains2" => "Plains"},
                %{"forest" => "Forest"}
              ],
              "hand" => [%{"harmonic" => "Harmonic Sliver"}],
              "library" => []
            },
            "bob" => %{
              "battlefield" => [%{"gear" => "Adventuring Gear"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "harmonic"}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{
                  "trigger_targets" => [
                    %{"trigger" => "harmonic", "targets" => ["gear"]}
                  ]
                }
              }
            }
          ]
        })

      # The pending trigger is a self-grant, so the answer names no grantor it can match and
      # is left unused, which fails the scenario (SCENARIOS.md: an unused answer fails).
      assert result.status == :fail, inspect(result)
      assert result.reason =~ "unused choices: alice.trigger_targets"
    end

    test "a trigger_order entry without `from` matches no pending trigger", %{store: store} do
      result =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"thorn_a" => "Thorncaster Sliver"},
                %{"thorn_b" => "Thorncaster Sliver"}
              ],
              "hand" => [],
              "library" => []
            },
            "bob" => %{
              "battlefield" => [%{"lions" => "Savannah Lions"}]
            }
          },
          "steps" => [
            %{
              "attack" => ["thorn_a"],
              "choices" => %{
                "alice" => %{
                  "trigger_order" => [
                    %{"trigger" => "thorn_a"},
                    %{"trigger" => "thorn_a", "from" => "thorn_b", "line" => 1}
                  ],
                  "trigger_targets" => [
                    %{
                      "trigger" => "thorn_a",
                      "from" => "thorn_a",
                      "line" => 1,
                      "targets" => ["lions"]
                    },
                    %{
                      "trigger" => "thorn_a",
                      "from" => "thorn_b",
                      "line" => 1,
                      "targets" => ["bob"]
                    }
                  ]
                }
              }
            }
          ]
        })

      assert result.status == :fail, inspect(result)
      assert result.reason =~ "did not match any pending trigger"
    end
  end

  # --- Projection (D13) --------------------------------------------------------

  describe "grant provenance stays out of the per-player view" do
    test "a self-granted ability projects with granted?: true and no from_* keys", %{store: store} do
      {state, labels, e2o} =
        build_state(store, %{
          "alice" => %{
            "battlefield" => [%{"guide" => "Great Divide Guide"}, %{"cub" => "Bear Cub"}],
            "hand" => [],
            "library" => []
          },
          "bob" => %{}
        })

      view = Projection.for_player(state, :alice)
      [guide_view | _] = view.battlefield
      assert guide_view[:name] == "Great Divide Guide"
      assert oid_for(e2o, labels, "guide") != nil

      assert [%{line: nil, granted?: true} = ab] =
               Enum.filter(guide_view[:abilities], & &1[:granted?])

      refute Map.has_key?(ab, :from_object_id)
      refute Map.has_key?(ab, :from_entity_id)
      refute Map.has_key?(ab, :from_line)

      assert [%{line: 1, granted?: false}] =
               Enum.filter(guide_view[:abilities], &(not &1[:granted?]))
    end
  end
end
