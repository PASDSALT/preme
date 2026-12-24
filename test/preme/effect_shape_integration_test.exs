defmodule Preme.EffectShapeIntegrationTest do
  use ExUnit.Case, async: true

  alias Preme.IR.{EffectScope, EffectShape, Validator}

  # Keyword-synthesized effects validated and executed without YAML decoder clauses.
  @synthesized_only_shapes MapSet.new([
                             {:backup_resolve, 3},
                             {:become_renowned, 2},
                             {:mobilize, 2},
                             {:move_counter, 4},
                             {:myriad, 1}
                           ])

  # YAML shorthand clauses in Decoder that delegate to the canonical arity.
  @decoder_shorthand_inputs MapSet.new([
                              {:manifest, 3},
                              {:manifest_dread, 2}
                            ])

  test "EffectShape, Validator, EffectScope, Decoder, and VM agree by tag and arity" do
    validator_shapes = discover_clause_shapes("ir/validator", :do_validate_effect, 0)
    scope_shapes = discover_clause_shapes("ir/effect_scope", :classify, 0)
    vm_shapes = discover_vm_step_shapes("effects/vm")
    decoder_input_shapes = discover_decoder_input_shapes("templates/decoder/instructions")

    effect_shape_validated =
      EffectShape.all_shapes()
      |> Enum.filter(&(&1.origin == :validated))
      |> MapSet.new(& &1.key)

    assert MapSet.size(validator_shapes) > 95

    # Exact 1:1 agreement between Validator and EffectShape by {tag, arity}.
    assert MapSet.difference(validator_shapes, effect_shape_validated) == MapSet.new(),
           "Validator shapes missing from EffectShape: #{inspect(MapSet.difference(validator_shapes, effect_shape_validated))}"

    assert MapSet.difference(effect_shape_validated, validator_shapes) == MapSet.new(),
           "Stale validated shapes in EffectShape: #{inspect(MapSet.difference(effect_shape_validated, validator_shapes))}"

    # Every Validator {tag, arity} is classified by EffectScope and executed by VM.
    assert MapSet.difference(validator_shapes, scope_shapes) == MapSet.new()
    assert MapSet.difference(validator_shapes, vm_shapes) == MapSet.new()

    # Independent Decoder vs Validator agreement by {tag, arity}.
    non_shorthand_decoder = MapSet.difference(decoder_input_shapes, @decoder_shorthand_inputs)

    assert MapSet.difference(non_shorthand_decoder, validator_shapes) == MapSet.new(),
           "Decoder accepts shapes rejected by Validator: #{inspect(MapSet.difference(non_shorthand_decoder, validator_shapes))}"

    assert MapSet.difference(validator_shapes, non_shorthand_decoder) == @synthesized_only_shapes,
           "Unexpected difference between Validator and Decoder shapes"
  end

  test "Validator rejects any unclassified shape even when do_validate_effect would accept it" do
    source = File.read!("lib/preme/ir/validator.ex")

    rejection =
      "defp do_validate_effect(other, _slots, _vars), do: {:error, {:unsupported_effect, other}}"

    assert source =~ rejection

    scope_line =
      "with scope when scope != :unknown <- Preme.IR.EffectScope.classify(effect),"

    assert source =~ scope_line
    module = Module.concat(__MODULE__, "ShapeGateValidator")

    # Bypass EffectScope and do_validate_effect fallback so only EffectShape gates it.
    source
    |> String.replace("defmodule Preme.IR.Validator do", "defmodule #{inspect(module)} do")
    |> String.replace(scope_line, "with _scope <- :transparent,")
    |> String.replace(rejection, "defp do_validate_effect(_, _, _), do: :ok")
    |> Code.compile_string()

    assert :unknown = EffectShape.describe({:unclassified_future_op, :controller})

    assert {:error, {:unsupported_effect, {:unclassified_future_op, :controller}}} =
             module.validate_effect({:seq, [{:unclassified_future_op, :controller}]})
  end

  test "every effect in every supported card definition is classified by EffectShape and EffectScope" do
    store = Preme.TestCardStore.default!()

    unclassified =
      store.by_name
      |> Map.values()
      |> Enum.uniq_by(& &1.oracle_id)
      |> Enum.filter(& &1.supported?)
      |> Enum.flat_map(fn card ->
        for ab <- card.abilities,
            eff <- ability_effects(ab),
            bad <- find_unclassified(eff) do
          {card.name, bad}
        end
      end)

    assert unclassified == []
  end

  test "all 101 validated shapes pass Validator or have valid shape descriptors" do
    # Independent check: every validated shape key resolves via describe/1 on a concrete sample.
    store = Preme.TestCardStore.default!()

    samples =
      store.by_name
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(%{}, fn {_, card}, acc ->
        if card.supported?, do: collect_shapes(card.abilities, acc), else: acc
      end)
      |> Map.merge(%{
        {:backup_resolve, 3} => {:backup_resolve, 1, :self},
        {:become_renowned, 2} => {:become_renowned, :self},
        {:cascade, 2} => {:cascade, :self},
        {:end_turn, :atom} => :end_turn,
        {:mobilize, 2} => {:mobilize, 1},
        {:move_counter, 4} => {:move_counter, :self, {:slot, :t1}, "+1/+1"},
        {:myriad, 1} => {:myriad},
        {:sacrifice_by, 3} => {:sacrifice_by, :controller, :self},
        {:sacrifice_by_controller, 2} => {:sacrifice_by_controller, :self}
      })

    for key <- discover_clause_shapes("ir/validator", :do_validate_effect, 0) do
      op = Map.fetch!(samples, key)
      assert {:ok, %{key: ^key}} = EffectShape.describe(op), "mismatch for #{inspect(key)}"
      refute EffectScope.classify(op) == :unknown
    end

    # Concrete Validator acceptance check for both keep-per-type arities and multi-arity tags.
    assert :ok == Validator.validate_effect({:choose_keep_per_type_and_sacrifice, :each_player})

    assert :ok ==
             Validator.validate_effect(
               {:choose_keep_per_type_and_sacrifice, :each_player, [:creature, :land]}
             )

    assert :ok == Validator.validate_effect({:destroy, :self})
    assert :ok == Validator.validate_effect({:destroy, :self, %{cant_be_regenerated?: true}})
    assert :ok == Validator.validate_effect({:add_mana, :G, 1})
    assert :ok == Validator.validate_effect({:add_mana, :G, 1, %{persist_until_eot?: true}})
  end

  test "Op.reachable_ops preserves branch order, action wrappers, and separate-ability boundaries for mana classification" do
    mana = {:add_mana, :G, 1}
    other = {:change_life, :gain, :controller, 1}
    ab = fn eff -> %{kind: :activated, cost: [:tap], targets: [], effect: eff} end

    # Immediate children in branch order, including absent optional keys and action wrappers
    assert Preme.IR.Op.reachable_ops({:if, true, mana, other}) == [mana, other]
    assert Preme.IR.Op.reachable_ops({:if, true, other, mana}) == [other, mana]
    assert Preme.IR.Op.reachable_ops({:if, true, mana, nil}) == [mana]
    assert Preme.IR.Op.reachable_ops(:end_turn) == [:end_turn]

    paid_only = {:may_pay_cost, :controller, [{:pay_life, 1}], %{if_paid: mana}}
    assert Preme.IR.Op.reachable_ops(paid_only) == [paid_only, mana]
    assert Preme.Characteristics.mana_ability?(ab.(paid_only))

    not_paid_only = {:may_pay_cost, :controller, [{:pay_life, 1}], %{if_not_paid: mana}}
    assert Preme.IR.Op.reachable_ops(not_paid_only) == [not_paid_only, mana]
    assert Preme.Characteristics.mana_ability?(ab.(not_paid_only))

    both_branches =
      {:may_pay_cost, :controller, [{:pay_life, 1}], %{if_paid: other, if_not_paid: mana}}

    assert Preme.IR.Op.reachable_ops(both_branches) == [both_branches, other, mana]
    assert Preme.Characteristics.mana_ability?(ab.(both_branches))

    rem_ctr = {:remove_counter_if_you_do, :self, "charge", 1, mana}
    assert Preme.IR.Op.reachable_ops(rem_ctr) == [rem_ctr, mana]
    assert Preme.Characteristics.mana_ability?(ab.(rem_ctr))

    # Separate abilities must NOT leak mana into enclosing ability (CR 605.1a / 603.7 / 603.12 / 114)
    for boundary <- [
          {:create_delayed_trigger, %{event: {:step_begins, :end_step}, body: %{effect: mana}}},
          {:may_pay_cost, :controller, [{:pay_life, 1}], {:reflexive_trigger, %{effect: mana}}},
          {:queue_reflexive_trigger, %{effect: mana}},
          {:create_emblem, :controller, %{id: {:line, 1}, kind: :triggered, effect: mana}},
          {:create_token, :controller,
           {:custom, %{abilities: [%{kind: :activated, cost: [:tap], effect: mana}]}, []}, 1},
          {:register_effect, :continuous,
           %{
             duration: :until_end_of_turn,
             target: :self,
             modifications: [
               {:layer6, {:grant_ability, %{kind: :activated, cost: [:tap], effect: mana}}}
             ]
           }}
        ] do
      assert Preme.IR.Op.reachable_ops(boundary) == [boundary], inspect(boundary)
      refute Preme.Characteristics.mana_ability?(ab.(boundary)), inspect(boundary)
    end
  end

  test "Characteristics hand and graveyard zone walks honor CR 113.6m across child flows and trigger boundaries" do
    for zone <- [:hand, :graveyard] do
      move_out = {:move_zone, :self, :battlefield, %{from: zone}}
      move_in = {:move_zone, :self, zone, %{}}
      ab = fn eff -> %{kind: :activated, cost: [], effect: eff} end

      # Sequential put-in before move-out suppresses zone inference
      assert Preme.Characteristics.source_zones(ab.({:seq, [move_in, move_out]})) == [
               :battlefield
             ]

      assert Preme.Characteristics.source_zones(ab.({:let, :x, move_in, move_out})) == [
               :battlefield
             ]

      # Sibling branch putting :self into zone must NOT suppress move-out in the other branch
      assert Preme.Characteristics.source_zones(ab.({:if, true, move_in, move_out})) == [zone]
      assert Preme.Characteristics.source_zones(ab.({:if, true, move_out, move_in})) == [zone]
      assert Preme.Characteristics.source_zones(ab.({:if, true, move_out, nil})) == [zone]

      # Optional :may_pay_cost branches including absent optional keys
      assert Preme.Characteristics.source_zones(
               ab.({:may_pay_cost, :controller, [], %{if_paid: move_out}})
             ) == [zone]

      assert Preme.Characteristics.source_zones(
               ab.({:may_pay_cost, :controller, [], %{if_not_paid: move_out}})
             ) == [zone]

      assert Preme.Characteristics.source_zones(
               ab.({:may_pay_cost, :controller, [], %{if_paid: move_in, if_not_paid: move_out}})
             ) == [zone]

      # CR 113.6m: same-source delayed and reflexive triggers infer the source zone
      assert Preme.Characteristics.source_zones(
               ab.(
                 {:create_delayed_trigger,
                  %{event: {:step_begins, :end_step}, body: %{effect: move_out}}}
               )
             ) == [zone]

      assert Preme.Characteristics.source_zones(
               ab.({:may_pay_cost, :controller, [], {:reflexive_trigger, %{effect: move_out}}})
             ) == [zone]

      assert Preme.Characteristics.source_zones(
               ab.({:queue_reflexive_trigger, %{effect: move_out}})
             ) == [zone]

      # Separate abilities belonging to other objects (tokens, emblems, granted abilities) do NOT infer source zone
      for other_obj_boundary <- [
            {:create_emblem, :controller, %{id: {:line, 1}, kind: :triggered, effect: move_out}},
            {:create_token, :controller,
             {:custom, %{abilities: [%{kind: :activated, cost: [], effect: move_out}]}, []}, 1},
            {:register_effect, :continuous,
             %{
               duration: :until_end_of_turn,
               target: :self,
               modifications: [
                 {:layer6, {:grant_ability, %{kind: :activated, cost: [], effect: move_out}}}
               ]
             }}
          ] do
        assert Preme.Characteristics.source_zones(ab.(other_obj_boundary)) == [:battlefield],
               inspect({zone, other_obj_boundary})
      end
    end
  end

  test "RuntimeSemantics surfaces op notes across immediate children and validated separate abilities including CR 114 single-ability emblems" do
    # Real validated emblem carries a single ability map (CR 114), not %{abilities: [...]}.
    emblem_ab = %{
      id: {:line, 1},
      line: 1,
      kind: :triggered,
      event: {:step_begins, :end_step},
      filter: :controller,
      effect: {:create_token, :controller, {:predefined, :clue}, 1},
      targets: []
    }

    emblem_op = {:create_emblem, :controller, emblem_ab}
    assert :ok == Validator.validate_effect(emblem_op)

    emblem_notes =
      Preme.Templates.RuntimeSemantics.analyze_ability(%{kind: :spell, effect: emblem_op}).op_notes

    assert Enum.any?(emblem_notes, &(&1.op == :create_token))

    # Absent optional branch key in :may_pay_cost still surfaces nested notes
    paid_only =
      {:may_pay_cost, :controller, [{:pay_life, 1}],
       %{if_paid: {:search_library, :controller, :any, %{destination: :hand, max: 1}}}}

    paid_notes =
      Preme.Templates.RuntimeSemantics.analyze_ability(%{kind: :spell, effect: paid_only}).op_notes

    assert Enum.any?(paid_notes, &(&1.op == :search_library))

    # Replacement owner_library redirect note is preserved
    rep_op =
      {:register_effect, :replacement,
       %{
         duration: :until_end_of_turn,
         affected: :self,
         kind: :replacement,
         pattern: {:zone_move, %{object: :affected, from: :battlefield, to: :graveyard}},
         modification: {:redirect, :owner_library, %{}}
       }}

    rep_notes =
      Preme.Templates.RuntimeSemantics.analyze_ability(%{kind: :spell, effect: rep_op}).op_notes

    assert Enum.any?(rep_notes, &(&1.op == :redirect_owner_library))
  end

  defp ability_effects(%{modes: modes}) when is_list(modes) do
    Enum.flat_map(modes, fn
      %{effect: eff} when not is_nil(eff) -> [eff]
      _ -> []
    end)
  end

  defp ability_effects(%{effect: eff}) when not is_nil(eff), do: [eff]
  defp ability_effects(_), do: []

  defp find_unclassified(nil), do: []

  defp find_unclassified(op) do
    case {EffectShape.describe(op), EffectScope.classify(op)} do
      {{:ok, _}, scope} when scope != :unknown ->
        immediate =
          op |> EffectShape.immediate_children() |> Enum.flat_map(&find_unclassified/1)

        separate =
          op
          |> EffectShape.separate_abilities()
          |> Enum.flat_map(fn
            {k, eff} when k in [:delayed_trigger, :reflexive_trigger, :tracked_mana_trigger] ->
              find_unclassified(eff)

            {_k, ab} ->
              ab |> ability_effects() |> Enum.flat_map(&find_unclassified/1)
          end)

        immediate ++ separate

      _ ->
        [op]
    end
  end

  defp collect_shapes(:end_turn, acc), do: Map.put_new(acc, {:end_turn, :atom}, :end_turn)

  defp collect_shapes(tuple, acc) when is_tuple(tuple) do
    acc =
      if tuple_size(tuple) >= 1 and is_atom(elem(tuple, 0)),
        do: Map.put_new(acc, {elem(tuple, 0), tuple_size(tuple)}, tuple),
        else: acc

    collect_shapes(Tuple.to_list(tuple), acc)
  end

  defp collect_shapes(map, acc) when is_map(map), do: collect_shapes(Map.values(map), acc)
  defp collect_shapes(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_shapes/2)
  defp collect_shapes(_, acc), do: acc

  defp parse(file), do: File.read!("lib/preme/#{file}.ex") |> Code.string_to_quoted!()

  defp extract_attrs(ast) do
    {_, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [values]}]} = node, acc when is_list(values) ->
          {node, Map.put(acc, name, values)}

        node, acc ->
          {node, acc}
      end)

    attrs
  end

  defp discover_clause_shapes(file, function, index) do
    ast = parse(file)
    attrs = extract_attrs(ast)

    {_, shapes} =
      Macro.prewalk(ast, MapSet.new(), fn
        {defn, _, [head, _]} = node, acc when defn in [:def, :defp] ->
          {call, guard} = unwrap_guard(head)

          case call do
            {^function, _, args} ->
              entries = extract_pat_shapes(Enum.at(args, index), guard, attrs)
              {node, MapSet.union(acc, MapSet.new(entries))}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    shapes
  end

  defp discover_vm_step_shapes(file) do
    ast = parse(file)
    attrs = extract_attrs(ast)

    {_, shapes} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:defp, _, [head, _]} = node, acc ->
          {call, guard} = unwrap_guard(head)

          case call do
            {:step, _, [_, [{:|, _, [first, _]}], _, _, _, _]} ->
              entries = extract_pat_shapes(first, guard, attrs)
              {node, MapSet.union(acc, MapSet.new(entries))}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    shapes
  end

  defp discover_decoder_input_shapes(file) do
    ast = parse(file)

    {_, shapes} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:def, _, [head, _]} = node, acc ->
          {call, guard} = unwrap_guard(head)

          case call do
            {:decode_op_ir, _, [arg]} ->
              entries = extract_decoder_shapes(arg, guard)
              {node, MapSet.union(acc, MapSet.new(entries))}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    shapes
  end

  defp extract_decoder_shapes(str, _guard) when is_binary(str),
    do: [{String.to_atom(str), :atom}]

  defp extract_decoder_shapes([first | _] = list, _guard) when is_binary(first),
    do: [{String.to_atom(first), length(list)}]

  defp extract_decoder_shapes([{var, _, nil} | rest], guard) do
    arity = 1 + length(rest)

    {_, names} =
      Macro.prewalk(guard, [], fn
        {:in, _, [{^var, _, _}, vals]} = n, acc when is_list(vals) -> {n, vals ++ acc}
        {:==, _, [{^var, _, _}, v]} = n, acc when is_binary(v) -> {n, [v | acc]}
        n, acc -> {n, acc}
      end)

    Enum.map(names, &{String.to_atom(&1), arity})
  end

  defp extract_decoder_shapes(_, _), do: []

  defp unwrap_guard({:when, _, [call, guard]}), do: {call, guard}
  defp unwrap_guard(call), do: {call, nil}

  defp extract_pat_shapes({:=, _, [a, _]}, guard, attrs),
    do: extract_pat_shapes(a, guard, attrs)

  defp extract_pat_shapes(atom, _guard, _attrs) when is_atom(atom), do: [{atom, :atom}]

  defp extract_pat_shapes({:{}, _, [tag | rest]}, guard, attrs) do
    arity = 1 + length(rest)
    Enum.map(extract_tag_atoms(tag, guard, attrs), &{&1, arity})
  end

  defp extract_pat_shapes({tag, _}, guard, attrs) do
    Enum.map(extract_tag_atoms(tag, guard, attrs), &{&1, 2})
  end

  defp extract_pat_shapes(_, _, _), do: []

  defp extract_tag_atoms(tag, _guard, _attrs) when is_atom(tag), do: [tag]

  defp extract_tag_atoms({var, _, nil}, guard, attrs) do
    {_, tags} =
      Macro.prewalk(guard, [], fn
        {:==, _, [{^var, _, _}, val]} = n, acc when is_atom(val) ->
          {n, [val | acc]}

        {:in, _, [{^var, _, _}, vals]} = n, acc when is_list(vals) ->
          {n, vals ++ acc}

        {:in, _, [{^var, _, _}, {:@, _, [{name, _, _}]}]} = n, acc ->
          {n, Map.fetch!(attrs, name) ++ acc}

        n, acc ->
          {n, acc}
      end)

    tags
  end

  defp extract_tag_atoms(_, _, _), do: []
end
