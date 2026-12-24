defmodule Preme.ArchitectureRatchetsTest do
  @moduledoc """
  Exhaustiveness ratchets preventing silent drift across cross-cutting engine
  contracts without imposing Goodhartable size/edge caps.
  """
  use ExUnit.Case, async: true

  alias Preme.Engine
  alias Preme.Prompt

  @prompt_owner_modules [
    Preme.Combat,
    Preme.Effects.EachPlayer,
    Preme.Effects.LibraryActions,
    Preme.Effects.VM,
    Preme.Engine,
    Preme.EventPipeline,
    Preme.GameStart,
    Preme.SBA,
    Preme.SpecialActions,
    Preme.Stack,
    Preme.Triggers,
    Preme.Turn
  ]

  @non_prompt_handle_funs MapSet.new([
                            :handle_action,
                            :handle_player_departed,
                            :handle_other_player_departed
                          ])

  @effect_scope_nested_ability_ops MapSet.new([
                                     :add_mana_tracked,
                                     :create_delayed_trigger,
                                     :create_emblem,
                                     :may_pay_cost,
                                     :queue_reflexive_trigger
                                   ])

  @effect_scope_isolated_ops MapSet.new([
                               :add_mana,
                               :add_mana_choice,
                               :move_zone,
                               :register_effect
                             ])

  @effect_scope_transparent_ops MapSet.new([
                                  :add_extra_phase,
                                  :attach,
                                  :attach_self,
                                  :backup_resolve,
                                  :become_renowned,
                                  :cascade,
                                  :cast_from_objects,
                                  :change_life,
                                  :choose_and_move,
                                  :choose_and_sacrifice,
                                  :choose_and_untap,
                                  :choose_color_and_grant_protection,
                                  :choose_exile_from_hand_and_plot,
                                  :choose_keep_per_type_and_sacrifice,
                                  :cloak,
                                  :copy_spell,
                                  :counter_and_suspend,
                                  :counter_stack_object,
                                  :counter_unless_pays,
                                  :create_token,
                                  :cumulative_upkeep,
                                  :deal_damage,
                                  :deal_damage_batch,
                                  :deal_damage_from,
                                  :destroy,
                                  :discard_cards,
                                  :discard_cards_random,
                                  :discard_hand,
                                  :double_counters,
                                  :double_power,
                                  :draw_cards,
                                  :encore_create_tokens,
                                  :end_turn,
                                  :exile_and_suspend,
                                  :exile_top,
                                  :exile_until,
                                  :explore,
                                  :fight,
                                  :grant_play_permission,
                                  :if,
                                  :investigate,
                                  :let,
                                  :let_int,
                                  :let_objects,
                                  :living_swap,
                                  :look_top_and_pick,
                                  :look_top_and_pile_split,
                                  :lose_game,
                                  :lose_unspent_mana,
                                  :manifest,
                                  :manifest_dread,
                                  :may,
                                  :mill,
                                  :mobilize,
                                  :modify_counters,
                                  :modify_player_counters,
                                  :move_counter,
                                  :move_random_card,
                                  :myriad,
                                  :phase_out,
                                  :proliferate,
                                  :put_self_onto_bf_tapped_and_attacking,
                                  :regenerate,
                                  :remove_counter_if_you_do,
                                  :retarget,
                                  :reveal_hand,
                                  :reveal_hand_and_choose_discard,
                                  :reveal_hand_and_choose_exile,
                                  :reveal_until_and_move,
                                  :sacrifice,
                                  :sacrifice_by,
                                  :sacrifice_by_controller,
                                  :scry,
                                  :search_library,
                                  :seq,
                                  :shuffle_zone_into_library,
                                  :skip_next_untap,
                                  :skip_next_untap_mass,
                                  :skip_next_untap_mass_player,
                                  :station_add_charge_counters,
                                  :surveil,
                                  :tap,
                                  :tap_mana_lands,
                                  :unearth_return,
                                  :unless_player_acts,
                                  :untap,
                                  :win_game
                                ])

  describe "IR.EffectScope exhaustiveness ratchet" do
    test "every effect op validated in IR.Validator is explicitly partitioned for EffectScope" do
      validated_ops = discover_validated_effect_ops()

      assert MapSet.disjoint?(@effect_scope_nested_ability_ops, @effect_scope_isolated_ops)
      assert MapSet.disjoint?(@effect_scope_nested_ability_ops, @effect_scope_transparent_ops)
      assert MapSet.disjoint?(@effect_scope_isolated_ops, @effect_scope_transparent_ops)

      partitioned =
        @effect_scope_nested_ability_ops
        |> MapSet.union(@effect_scope_isolated_ops)
        |> MapSet.union(@effect_scope_transparent_ops)

      missing = MapSet.difference(validated_ops, partitioned) |> Enum.sort()
      extra = MapSet.difference(partitioned, validated_ops) |> Enum.sort()

      assert missing == [],
             "New IR effect op(s) missing from EffectScope classification ratchet: #{inspect(missing)}"

      assert extra == [],
             "Stale IR effect op(s) in EffectScope classification ratchet: #{inspect(extra)}"

      effect_scope_tags = discover_effect_scope_classify_tags()

      for op <- MapSet.union(@effect_scope_nested_ability_ops, @effect_scope_isolated_ops) do
        assert MapSet.member?(effect_scope_tags, op),
               "#{inspect(op)} is listed as a boundary op in ratchet but has no clause in EffectScope.classify/1"
      end
    end
  end

  describe "Playtest finding-kind exhaustiveness ratchet" do
    test "every finding kind emitted in Playtest.Invariants, Runner, and Attempt.crash_kind is classified by Reproducer.classify_finding/1" do
      kinds = discover_playtest_finding_kinds()
      assert MapSet.size(kinds) > 25

      unclassified =
        kinds
        |> Enum.filter(&(Preme.Playtest.Reproducer.classify_finding(&1) == :unknown))
        |> Enum.sort()

      assert unclassified == [],
             "Unclassified Playtest finding kind(s) in Reproducer.classify_finding/1: #{inspect(unclassified)}"
    end
  end

  describe "GameState / GameObject / Meta field-partition ratchet (UndoDiff & from_binary)" do
    @game_state_undo_diff_tracked MapSet.new([
                                    :players,
                                    :zones,
                                    :objects,
                                    :phased_out,
                                    :lki,
                                    :pending_triggers,
                                    :in_flight_state_triggers,
                                    :delayed_triggers,
                                    :replacement_effects,
                                    :continuous_effects,
                                    :turn_history,
                                    :exile_links,
                                    :combat,
                                    :turn_schedule
                                  ])

    @game_state_caller_or_rollback MapSet.new([
                                     :frozen_library_tops,
                                     :pending_prompt,
                                     :priority_player_id,
                                     :passed_priority,
                                     :rng,
                                     :counters,
                                     :mandatory_loop_tracker
                                   ])

    @game_state_immutable_or_turn_frame MapSet.new([
                                          :format_version,
                                          :seed,
                                          :status,
                                          :outcome,
                                          :turn_number,
                                          :turn_order,
                                          :active_player_id,
                                          :phase,
                                          :step,
                                          :predefined_tokens
                                        ])

    @game_object_delta_diffed MapSet.new([
                                :tapped?,
                                :counters,
                                :counter_timestamps,
                                :damage_marked,
                                :damaged_by_deathtouch?,
                                :activations,
                                :attached_to,
                                :linked_exiled_ids
                              ])

    @game_object_value_diffed MapSet.new([
                                :controller_id,
                                :observed_controller_id,
                                :controlled_since_turn_start,
                                :control_acquired_at_upkeep,
                                :timestamp,
                                :face_down?,
                                :active_face,
                                :chosen_modes,
                                :choices,
                                :base,
                                :stack_data,
                                :bestowed?
                              ])

    @game_object_meta_diffed MapSet.new([:meta])

    @game_object_identity_or_move_only MapSet.new([
                                         :object_id,
                                         :entity_id,
                                         :kind,
                                         :definition_id,
                                         :owner_id,
                                         :zone,
                                         :entered_turn,
                                         :previous_object_id,
                                         :kicked?,
                                         :unearthed?
                                       ])

    test "every GameState field is partitioned for UndoDiff and referenced in UndoDiff.between/2" do
      actual_fields =
        Preme.GameState.__struct__()
        |> Map.keys()
        |> List.delete(:__struct__)
        |> MapSet.new()

      buckets = [
        @game_state_undo_diff_tracked,
        @game_state_caller_or_rollback,
        @game_state_immutable_or_turn_frame
      ]

      partitioned = Enum.reduce(buckets, MapSet.new(), &MapSet.union/2)

      assert MapSet.difference(actual_fields, partitioned) == MapSet.new(),
             "Unclassified GameState fields added without updating UndoDiff/from_binary ratchet: " <>
               inspect(MapSet.to_list(MapSet.difference(actual_fields, partitioned)))

      assert MapSet.difference(partitioned, actual_fields) == MapSet.new(),
             "Stale GameState fields in ratchet: " <>
               inspect(MapSet.to_list(MapSet.difference(partitioned, actual_fields)))

      assert Enum.sum(Enum.map(buckets, &MapSet.size/1)) == MapSet.size(partitioned)

      undo_ast = Code.string_to_quoted!(File.read!("lib/preme/stack/undo_diff.ex"))
      referenced_fields = discover_code_referenced_atoms(undo_ast)

      for field <- @game_state_undo_diff_tracked do
        assert MapSet.member?(referenced_fields, field),
               "GameState field #{inspect(field)} is marked undo_diff_tracked but not referenced in UndoDiff code AST"
      end
    end

    test "every GameObject and GameObject.Meta field is partitioned and undone by UndoDiff" do
      actual_obj_fields =
        Preme.GameObject.__struct__()
        |> Map.keys()
        |> List.delete(:__struct__)
        |> MapSet.new()

      buckets = [
        @game_object_delta_diffed,
        @game_object_value_diffed,
        @game_object_meta_diffed,
        @game_object_identity_or_move_only
      ]

      partitioned = Enum.reduce(buckets, MapSet.new(), &MapSet.union/2)

      assert MapSet.difference(actual_obj_fields, partitioned) == MapSet.new(),
             "Unclassified GameObject fields added without updating UndoDiff: " <>
               inspect(MapSet.to_list(MapSet.difference(actual_obj_fields, partitioned)))

      assert MapSet.difference(partitioned, actual_obj_fields) == MapSet.new(),
             "Stale GameObject fields in ratchet: " <>
               inspect(MapSet.to_list(MapSet.difference(partitioned, actual_obj_fields)))

      assert Enum.sum(Enum.map(buckets, &MapSet.size/1)) == MapSet.size(partitioned)

      actual_meta_fields =
        Preme.GameObject.Meta.__struct__()
        |> Map.keys()
        |> List.delete(:__struct__)
        |> MapSet.new()

      card =
        struct!(Preme.CardDefinition,
          oracle_id: "ratchet-obj",
          name: "Ratchet Bear",
          layout: "normal",
          types: [:creature],
          power: 2,
          toughness: 2,
          supported?: true
        )

      {:ok, before_s, _} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 9,
          players: %{alice: %{battlefield: [%{card_def: card}]}, bob: %{}}
        })

      [oid] = before_s.zones[:battlefield]
      orig = before_s.objects[oid]
      alt_base = %{card | name: "Transformed Bear"}

      mutated_meta = %Preme.GameObject.Meta{
        move_reason: :cast,
        move_batch_id: 7,
        turned_face_up_batch_id: 8,
        face_down_kind: :morph,
        on_adventure_for: :alice,
        convoked_by: [99],
        renowned?: true,
        dashed?: true,
        foretold_turn: 2,
        foretold_cost: %{generic: 1},
        plotted_turn: 3,
        copy_base: alt_base,
        snow_mana_spent: 2
      }

      for field <- actual_meta_fields do
        refute Map.fetch!(mutated_meta, field) == Map.fetch!(orig.meta, field),
               "Test fixture failed to mutate GameObject.Meta.#{field}"
      end

      mutated_obj = %{
        orig
        | tapped?: true,
          counters: %{"+1/+1" => 2},
          counter_timestamps: %{"+1/+1" => 42},
          damage_marked: 1,
          damaged_by_deathtouch?: true,
          activations: %{{:line, 1} => 1},
          attached_to: {:player, :bob},
          linked_exiled_ids: [77],
          controller_id: :bob,
          observed_controller_id: :bob,
          controlled_since_turn_start: :bob,
          control_acquired_at_upkeep: %{bob: 2},
          timestamp: orig.timestamp + 50,
          face_down?: true,
          active_face: 2,
          chosen_modes: %{{:line, 1} => MapSet.new([1])},
          choices: %{color: :G},
          base: alt_base,
          stack_data: %{cast_method: :normal},
          bestowed?: true,
          meta: mutated_meta
      }

      after_s = put_in(before_s.objects[oid], mutated_obj)
      diff = Preme.Stack.UndoDiff.between(before_s, after_s)
      restored = Preme.Stack.UndoDiff.restore(after_s, diff)

      assert restored.objects[oid] == orig

      assert {:ok, decoded} =
               after_s |> Preme.GameState.to_binary() |> Preme.GameState.from_binary()

      assert decoded.objects[oid] == mutated_obj
    end
  end

  defp discover_code_referenced_atoms(ast) do
    # Walk only executable function bodies (ignoring comments and @doc/@moduledoc attributes).
    {_, atoms} =
      Macro.prewalk(ast, MapSet.new(), fn
        {attr, _, _}, acc when attr in [:moduledoc, :doc, :typedoc] ->
          {nil, acc}

        {def_kind, _, [_head, [do: body]]} = node, acc when def_kind in [:def, :defp] ->
          {_, body_atoms} =
            Macro.prewalk(body, acc, fn
              {{:., _, [_target, field]}, _, []} = n, a when is_atom(field) ->
                {n, MapSet.put(a, field)}

              atom, a when is_atom(atom) ->
                {atom, MapSet.put(a, atom)}

              n, a ->
                {n, a}
            end)

          {node, body_atoms}

        node, acc ->
          {node, acc}
      end)

    atoms
  end

  defp discover_playtest_finding_kinds do
    base =
      for path <- ["lib/preme/playtest/invariants.ex", "lib/preme/playtest/runner.ex"],
          reduce: MapSet.new() do
        acc ->
          ast = Code.string_to_quoted!(File.read!(path))
          collect_finding_kinds(ast, acc)
      end

    attempt_ast = Code.string_to_quoted!(File.read!("lib/preme/playtest/attempt.ex"))
    collect_crash_kinds(attempt_ast, base)
  end

  defp collect_finding_kinds(ast, acc) do
    {_, kinds} =
      Macro.prewalk(ast, acc, fn
        {:finding, _, [kind | _]} = node, a when is_atom(kind) ->
          {node, MapSet.put(a, kind)}

        {:add_finding, _, [_acc, kind | _]} = node, a when is_atom(kind) ->
          {node, MapSet.put(a, kind)}

        {:=, _, [{:checks, _, _}, list]} = node, a when is_list(list) ->
          extracted =
            Enum.reduce(list, a, fn
              {kind, _}, set when is_atom(kind) -> MapSet.put(set, kind)
              _, set -> set
            end)

          {node, extracted}

        node, a ->
          {node, a}
      end)

    kinds
  end

  defp collect_crash_kinds(ast, acc) do
    {_, kinds} =
      Macro.prewalk(ast, acc, fn
        {:def, _, [{:when, _, [{:crash_kind, _, _}, _]}, [do: kind]]} = node, a
        when is_atom(kind) ->
          {node, MapSet.put(a, kind)}

        {:def, _, [{:crash_kind, _, _}, [do: kind]]} = node, a when is_atom(kind) ->
          {node, MapSet.put(a, kind)}

        node, a ->
          {node, a}
      end)

    kinds
  end

  defp discover_validated_effect_ops do
    ast = Code.string_to_quoted!(File.read!("lib/preme/ir/validator.ex"))

    {_, tags} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:defp, _, [{:when, _, [{:do_validate_effect, _, [arg1, _, _]}, guard]}, _]} = node,
        acc ->
          {node, maybe_put_op_tag(arg1, guard, acc)}

        {:defp, _, [{:do_validate_effect, _, [arg1, _, _]}, _]} = node, acc ->
          {node, maybe_put_op_tag(arg1, nil, acc)}

        node, acc ->
          {node, acc}
      end)

    tags
  end

  defp maybe_put_op_tag({:=, _, [lhs, _]}, guard, acc), do: maybe_put_op_tag(lhs, guard, acc)

  defp maybe_put_op_tag(tag, _guard, acc) when is_atom(tag) and not is_nil(tag),
    do: MapSet.put(acc, tag)

  defp maybe_put_op_tag({:{}, _, [tag | _]}, _guard, acc) when is_atom(tag),
    do: MapSet.put(acc, tag)

  defp maybe_put_op_tag({tag, _}, _guard, acc) when is_atom(tag), do: MapSet.put(acc, tag)

  defp maybe_put_op_tag({:{}, _, [{var, _, _} | _]}, guard, acc) when is_atom(var) do
    extract_guard_atom_list(guard, var, acc)
  end

  defp maybe_put_op_tag({{var, _, _}, _}, guard, acc) when is_atom(var) do
    extract_guard_atom_list(guard, var, acc)
  end

  defp maybe_put_op_tag(_, _guard, acc), do: acc

  defp extract_guard_atom_list(nil, _var, acc), do: acc

  defp extract_guard_atom_list(guard, var, acc) do
    {_, found} =
      Macro.prewalk(guard, acc, fn
        {:in, _, [{^var, _, _}, atoms]} = node, a when is_list(atoms) ->
          {node, Enum.reduce(atoms, a, &if(is_atom(&1), do: MapSet.put(&2, &1), else: &2))}

        node, a ->
          {node, a}
      end)

    found
  end

  defp discover_effect_scope_classify_tags do
    ast = Code.string_to_quoted!(File.read!("lib/preme/ir/effect_scope.ex"))

    {_, tags} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:def, _, [{:when, _, [{:classify, _, [arg1]}, guard]}, _]} = node, acc ->
          {node, maybe_put_op_tag(arg1, guard, acc)}

        {:def, _, [{:classify, _, [arg1]}, _]} = node, acc ->
          {node, maybe_put_op_tag(arg1, nil, acc)}

        node, acc ->
          {node, acc}
      end)

    tags
  end

  describe "prompt owner and determinize_prompt/3 exhaustiveness ratchet" do
    test "every module constructing a %Prompt{} with a literal continuation owner is registered and exports determinize_prompt/3" do
      discovered_owners = discover_prompt_continuation_owners()

      assert MapSet.subset?(discovered_owners, MapSet.new(@prompt_owner_modules)),
             "Unregistered prompt owner(s): #{inspect(MapSet.difference(discovered_owners, MapSet.new(@prompt_owner_modules)) |> Enum.to_list())}"

      for mod <- @prompt_owner_modules do
        assert Code.ensure_loaded?(mod)

        assert function_exported?(mod, :determinize_prompt, 3),
               "#{inspect(mod)} constructs prompts but does not export determinize_prompt/3"
      end
    end

    test "every exported handle_*/4 prompt handler on every prompt owner is classified by determinize_prompt/3 and unknown handlers fail closed" do
      {:ok, dummy_state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          players: %{alice: %{}, bob: %{}},
          seed: 1
        })

      for mod <- @prompt_owner_modules do
        unknown_prompt = %Prompt{
          id: 1,
          player_id: :alice,
          kind: :choose_option,
          message: "",
          options: %{},
          continuation: {mod, :__unknown_ratchet_handler__, %{}}
        }

        assert {:error, :incompatible_checkpoint} ==
                 mod.determinize_prompt(dummy_state, unknown_prompt, %{}),
               "#{inspect(mod)}.determinize_prompt/3 must fail closed on unknown handlers"

        handlers =
          mod.__info__(:functions)
          |> Enum.filter(fn {fun, arity} ->
            arity == 4 and
              String.starts_with?(Atom.to_string(fun), "handle_") and
              not MapSet.member?(@non_prompt_handle_funs, fun)
          end)
          |> Enum.map(&elem(&1, 0))
          |> Enum.uniq()
          |> Enum.sort()

        assert handlers != [], "#{inspect(mod)} has no handle_*/4 callbacks"

        for fun <- handlers do
          assert :ok = Prompt.check_departure!(mod, fun)

          {probe_kind, probe_ctx} =
            case fun do
              :handle_answer ->
                {:sacrifice_objects,
                 %{
                   question: Preme.Effects.EachPlayer.Sacrifice,
                   current: {:alice, nil},
                   waiting: [],
                   answers: [],
                   params: %{pred: :any, count: 1},
                   frames: [],
                   ctx: %{},
                   env: %{},
                   on_complete: nil
                 }}

              :handle_scry ->
                {:scry,
                 %{
                   pending_players: [],
                   chosen_scries: [],
                   frames: [],
                   ctx: %{},
                   env: %{},
                   on_complete: nil
                 }}

              :handle_surveil ->
                {:surveil,
                 %{
                   pending_players: [],
                   chosen_surveils: [],
                   frames: [],
                   ctx: %{},
                   env: %{},
                   on_complete: nil
                 }}

              _ ->
                {:choose_option, %{}}
            end

          probe = %Prompt{
            id: 1,
            player_id: :alice,
            kind: probe_kind,
            message: "",
            options: %{},
            continuation: {mod, fun, probe_ctx}
          }

          result = mod.determinize_prompt(dummy_state, probe, %{})

          refute result == {:error, :incompatible_checkpoint},
                 "#{inspect(mod)}.#{fun}/4 is unclassified in determinize_prompt/3 (returned :incompatible_checkpoint)"
        end
      end
    end
  end

  defp discover_prompt_continuation_owners do
    Path.wildcard("lib/preme/**/*.ex")
    |> Enum.reduce(MapSet.new(), fn path, acc ->
      ast = Code.string_to_quoted!(File.read!(path))
      collect_prompt_owners(ast, nil, %{}, acc)
    end)
  end

  defp collect_prompt_owners({:defmodule, _, [mod_ast, [do: body]]}, _cur, _aliases, acc) do
    mod = resolve_alias(mod_ast, nil, %{})
    collect_prompt_owners(body, mod, %{}, acc)
  end

  defp collect_prompt_owners({:__block__, _, exprs}, cur, aliases, acc) do
    {_, final_acc} =
      Enum.reduce(exprs, {aliases, acc}, fn expr, {al, a} ->
        case expr do
          {:alias, _, _} -> {update_aliases(expr, al), a}
          _ -> {al, collect_prompt_owners(expr, cur, al, a)}
        end
      end)

    final_acc
  end

  defp collect_prompt_owners(
         {:%, _, [struct_ast, {:%{}, _, entries}]},
         cur,
         aliases,
         acc
       ) do
    {base_nodes, kvs} =
      case entries do
        [{:|, _, [base, fields]}] when is_list(fields) -> {[base], fields}
        fields when is_list(fields) -> {[], fields}
        _ -> {[], []}
      end

    acc =
      if prompt_struct?(struct_ast, aliases) do
        case Keyword.get(kvs, :continuation) do
          {:{}, _, [owner_ast, _fun, _ctx]} ->
            case resolve_alias(owner_ast, cur, aliases) do
              mod when is_atom(mod) and not is_nil(mod) -> MapSet.put(acc, mod)
              _ -> acc
            end

          _ ->
            acc
        end
      else
        acc
      end

    acc = Enum.reduce(base_nodes, acc, &collect_prompt_owners(&1, cur, aliases, &2))

    Enum.reduce(kvs, acc, fn
      {_k, v}, a -> collect_prompt_owners(v, cur, aliases, a)
      other, a -> collect_prompt_owners(other, cur, aliases, a)
    end)
  end

  defp collect_prompt_owners({_, _, args}, cur, aliases, acc) when is_list(args) do
    Enum.reduce(args, acc, &collect_prompt_owners(&1, cur, aliases, &2))
  end

  defp collect_prompt_owners(list, cur, aliases, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_prompt_owners(&1, cur, aliases, &2))
  end

  defp collect_prompt_owners({a, b}, cur, aliases, acc) do
    acc = collect_prompt_owners(a, cur, aliases, acc)
    collect_prompt_owners(b, cur, aliases, acc)
  end

  defp collect_prompt_owners(_, _cur, _aliases, acc), do: acc

  defp prompt_struct?({:__aliases__, _, parts}, aliases) do
    resolve_alias({:__aliases__, [], parts}, nil, aliases) == Preme.Prompt
  end

  defp prompt_struct?(_, _), do: false

  defp update_aliases({:alias, _, [{:__aliases__, _, parts}]}, aliases) do
    full = Module.concat(parts)
    Map.put(aliases, List.last(parts), full)
  end

  defp update_aliases(
         {:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, [short]}]]},
         aliases
       ) do
    Map.put(aliases, short, Module.concat(parts))
  end

  defp update_aliases(
         {:alias, _, [{{:., _, [{:__aliases__, _, prefix}, :{}]}, _, items}]},
         aliases
       ) do
    Enum.reduce(items, aliases, fn
      {:__aliases__, _, suffix}, acc ->
        full = Module.concat(prefix ++ suffix)
        Map.put(acc, List.last(suffix), full)

      _, acc ->
        acc
    end)
  end

  defp update_aliases(_, aliases), do: aliases

  defp resolve_alias({:__MODULE__, _, nil}, cur, _aliases), do: cur

  defp resolve_alias({:__aliases__, _, [head | tail] = parts}, _cur, aliases) do
    case Map.fetch(aliases, head) do
      {:ok, expanded} -> Module.concat([expanded | tail])
      :error -> Module.concat(parts)
    end
  end

  defp resolve_alias(mod, _cur, _aliases) when is_atom(mod), do: mod
  defp resolve_alias(_, _cur, _aliases), do: nil
end
