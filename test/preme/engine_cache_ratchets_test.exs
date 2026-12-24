defmodule Preme.EngineCacheRatchetsTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.Layers.Base
  alias Preme.Layers.CardMeta
  alias Preme.Layers.ObjectCache
  alias Preme.Oracle.Setup
  alias Preme.Projection.Events, as: ProjEvents
  alias Preme.Projection.View
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    {:ok, store: TestCardStore.default!()}
  end

  defp struct_field_set(mod) do
    mod.__struct__()
    |> Map.keys()
    |> Enum.reject(&(&1 == :__struct__))
    |> MapSet.new()
  end

  describe "struct-field partition ratchets" do
    test "GameState fields are exhaustively partitioned for Layers snapshot cache" do
      checked = MapSet.new(Layers.layer_input_fields())
      ignored = MapSet.new(Layers.ignored_layer_input_fields())
      actual = struct_field_set(GameState)

      assert MapSet.disjoint?(checked, ignored)
      assert MapSet.union(checked, ignored) == actual
    end

    test "GameObject fields are exhaustively partitioned for ObjectCache" do
      checked = MapSet.new(ObjectCache.char_input_fields())
      ignored = MapSet.new(ObjectCache.non_char_fields())
      actual = struct_field_set(GameObject)

      assert MapSet.disjoint?(checked, ignored)
      assert MapSet.union(checked, ignored) == actual
    end

    test "GameObject.Meta fields are exhaustively partitioned for Base.fast_characteristics/1" do
      checked = MapSet.new(Base.fast_char_meta_checked_fields())
      ignored = MapSet.new(Base.fast_char_meta_ignored_fields())
      actual = struct_field_set(GameObject.Meta)

      assert MapSet.disjoint?(checked, ignored)
      assert MapSet.union(checked, ignored) == actual
    end

    test "Characteristics fields match CardMeta template fields" do
      template_fields = MapSet.new(CardMeta.template_characteristics_fields())
      assert template_fields == struct_field_set(Characteristics)
    end

    test ":erts_debug is centralized inside Preme.TermIdentity" do
      offenders =
        Path.wildcard("lib/preme/**/*.ex")
        |> Enum.reject(&(&1 == "lib/preme/term_identity.ex"))
        |> Enum.filter(fn path -> File.read!(path) =~ ":erts_debug" end)

      assert offenders == []
    end
  end

  describe "Layers and CardMeta cache invariants" do
    test "Layers.clear_process_caches/0 empties all process-local caches", %{store: store} do
      {:ok, state, _} =
        Setup.build(%{"setup" => %{"alice" => %{"battlefield" => ["Bear Cub"]}}}, store)

      _ = Layers.evaluate_snapshot(state)
      assert Process.get(:preme_layers_snapshot_cache) != nil
      assert Process.get(:preme_layers_object_cache) != nil
      assert Process.get(:preme_layers_card_meta_cache) != nil

      assert :ok = Layers.clear_process_caches()
      assert Process.get(:preme_layers_snapshot_cache) == nil
      assert Process.get(:preme_layers_object_cache) == nil
      assert Process.get(:preme_layers_card_meta_cache) == nil
    end

    test "Layers snapshot cache distinguishes phase and turn_number changes", %{store: store} do
      {:ok, state, _} =
        Setup.build(%{"setup" => %{"alice" => %{"battlefield" => ["Bear Cub"]}}}, store)

      Layers.clear_process_caches()
      _ = Layers.evaluate_snapshot(state)
      [key1] = Process.get(:preme_layers_snapshot_cache) |> Enum.map(&elem(&1, 0))

      state_post = %{state | phase: :postcombat_main}
      _ = Layers.evaluate_snapshot(state_post)
      keys2 = Process.get(:preme_layers_snapshot_cache) |> Enum.map(&elem(&1, 0))
      assert length(keys2) == 2

      state_turn2 = %{state_post | turn_number: state.turn_number + 1}
      _ = Layers.evaluate_snapshot(state_turn2)
      keys3 = Process.get(:preme_layers_snapshot_cache) |> Enum.map(&elem(&1, 0))
      assert length(keys3) == 3
      assert key1 in keys3
    end

    test "CardMeta multi-face cache never collides across active_face on battlefield or unshared copies" do
      face1 = %CardDefinition{
        oracle_id: "room-test",
        name: "Left Door",
        layout: "split",
        mana_cost: %{W: 1},
        mana_value: 1,
        types: [:enchantment],
        subtypes: ["Room"],
        colors: [:white]
      }

      face2 = %CardDefinition{
        oracle_id: "room-test",
        name: "Right Door",
        layout: "split",
        mana_cost: %{U: 2},
        mana_value: 2,
        types: [:enchantment],
        subtypes: ["Room"],
        colors: [:blue]
      }

      room = %CardDefinition{
        oracle_id: "room-test",
        name: "Left Door // Right Door",
        layout: "split",
        mana_cost: %{W: 1, U: 2},
        mana_value: 3,
        types: [:enchantment],
        subtypes: ["Room"],
        colors: [:white, :blue],
        faces: [face1, face2]
      }

      # Simulate message-passed unshared copy of the same struct.
      room_copy = room |> :erlang.term_to_binary() |> :erlang.binary_to_term()

      Layers.clear_process_caches()
      m_stack_1 = CardMeta.fetch(room, :stack, 1)
      m_stack_2 = CardMeta.fetch(room_copy, :stack, 2)
      m_bf_1 = CardMeta.fetch(room, :battlefield, 1)
      m_bf_2 = CardMeta.fetch(room, :battlefield, 2)

      assert m_stack_1.eff_base.name == "Left Door"
      assert m_stack_2.eff_base.name == "Right Door"
      assert m_bf_1.eff_base == elem(CardDefinition.effective_base(room, :battlefield, 1), 0)
      assert m_bf_2.eff_base == elem(CardDefinition.effective_base(room, :battlefield, 2), 0)
    end
  end

  describe "Targeting.legal_targets/4 parity with full scan" do
    test "matches full-scan valid_target?/5 across zone-scoped, compound, and unknown predicates",
         %{store: store} do
      {:ok, state, _} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => ["Bear Cub", "Forest", "Expedition Map"],
                "hand" => ["Stab", "Opt"],
                "graveyard" => ["Bear Cub", "Opt"],
                "exile" => ["Plains"]
              },
              "bob" => %{
                "battlefield" => ["Serra Angel", "Island"],
                "graveyard" => ["Cancel"]
              }
            }
          },
          store
        )

      cm = Characteristics.all(state)
      ctx = %{controller_id: :alice, source_object_id: nil, stack_object_id: nil}

      full_scan = fn filter ->
        player_refs = state |> GameState.active_players() |> Enum.map(&{:player, &1})
        obj_refs = state.objects |> Map.keys() |> Enum.sort() |> Enum.map(&{:object, &1})
        Enum.filter(player_refs ++ obj_refs, &Targeting.valid_target?(state, filter, &1, ctx, cm))
      end

      filters = [
        :any,
        :player,
        :opponent,
        :controller,
        :any_target,
        :permanent,
        :spell,
        :stack_object,
        {:and, [:permanent, {:type, :creature}]},
        {:and, [:permanent, {:not, {:type, :land}}]},
        {:and, [{:in_zone, :graveyard}, {:type, :creature}]},
        {:and, [{:in_zone, :your_graveyard}, {:type, :instant}]},
        {:and, [{:in_zone, :your_hand}, :card]},
        {:in_zone, :exile},
        {:or, [:player, {:and, [:permanent, {:type, :creature}]}]},
        {:or, [{:in_zone, :graveyard}, {:in_zone, :exile}]},
        {:not, {:type, :land}},
        {:and, [:player, {:not_in_slot, :t1}]}
      ]

      for filter <- filters do
        spec = %TargetSpec{id: :t1, filter: filter, count: 1}

        assert Targeting.legal_targets(state, spec, ctx, cm) == full_scan.(filter),
               "mismatch for filter #{inspect(filter)}"
      end

      unknown = {:and, [:player, :unrecognized_future_pred]}
      spec = %TargetSpec{id: :t1, filter: unknown, count: 1}

      assert_raise ArgumentError, ~r/unrecognized_future_pred/, fn -> full_scan.(unknown) end

      assert_raise ArgumentError, ~r/unrecognized_future_pred/, fn ->
        Targeting.legal_targets(state, spec, ctx, cm)
      end
    end
  end

  describe "Projection.View.event_context_info/3 parity with full projection" do
    test "agrees identically with View.for_player_with_snapshot/3 for all viewers", %{
      store: store
    } do
      {:ok, state, _} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => ["Bear Cub", "Forest"],
                "hand" => ["Stab", "Opt"],
                "graveyard" => ["Plains"],
                "exile" => ["Island"]
              },
              "bob" => %{
                "battlefield" => ["Serra Angel", "Swamp"],
                "hand" => ["Cancel"],
                "graveyard" => ["Mountain"]
              }
            }
          },
          store
        )

      # Put one face-down foretold card in exile owned by :alice and one generic face-down exiled card.
      [exile_oid | _] = Map.get(state.zones, :exile, [])

      state =
        update_in(state.objects[exile_oid], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :foretold}}
        end)

      snap = Characteristics.snapshot(state)

      for viewer <- [:alice, :bob, :spectator] do
        full_proj = View.for_player_with_snapshot(state, snap, viewer)
        info = View.event_context_info(state, snap, viewer)

        expected_oids = ProjEvents.collect_projected_oids(full_proj)
        assert info.visible_oids == expected_oids
        assert info.pending_prompt == full_proj.pending_prompt

        # Verify every projected non-empty name matches our override + chars fallback.
        zone_objs =
          full_proj.battlefield ++
            Map.get(full_proj, :entering_battlefield, []) ++
            full_proj.stack ++
            full_proj.exile ++
            full_proj.command ++
            Enum.flat_map(Map.values(full_proj.players), fn p ->
              hand = if is_list(p.hand), do: p.hand, else: []

              top =
                case p.library,
                  do: (
                    %{top: %{} = o} -> [o]
                    _ -> []
                  )

              hand ++ p.graveyard ++ top
            end)

        for %{object_id: oid, name: name} <- zone_objs,
            is_integer(oid) and is_binary(name) and name != "" do
          resolved =
            Map.get(info.name_overrides, oid) ||
              case Map.get(snap.chars, oid) do
                %Characteristics{name: n} when is_binary(n) and n != "" -> n
                _ -> nil
              end

          assert resolved == name,
                 "name mismatch for viewer #{inspect(viewer)} oid #{oid}: #{inspect(resolved)} != #{inspect(name)}"
        end
      end
    end

    test "Projection.Events.library_tracking_events/0 covers every advance_ctx_before reader" do
      {:ok, ast} = File.read!("lib/preme/projection/events.ex") |> Code.string_to_quoted()

      readers =
        ast
        |> Macro.prewalk([], fn
          {:defp, _,
           [
             {:advance_ctx_before, _, [{:%, _, [{:__aliases__, _, alias_parts}, _]}, _]},
             [do: body]
           ]} =
              node,
          acc ->
            body_str = Macro.to_string(body)

            if body_str =~ "library_eids" or body_str =~ "before_library_oids" do
              mod = Module.concat([Preme | alias_parts])
              {node, [mod | acc]}
            else
              {node, acc}
            end

          node, acc ->
            {node, acc}
        end)
        |> elem(1)
        |> MapSet.new()

      declared = MapSet.new(ProjEvents.library_tracking_events())
      assert MapSet.subset?(readers, declared)
    end
  end
end
