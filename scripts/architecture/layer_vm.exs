alias Preme.{CardDefinition, CardStore, ContinuousEffect, Events, Layers}
alias Preme.Effects.{VM, PlayerBinding, ExecutionContext}

record = fn key, rows ->
  hash = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
  IO.puts("#{key} #{length(rows)} #{Base.encode16(hash, case: :lower)}")
end

# In the isolated t07 checkout only, expose the private originals in a temporary module.
binding_fn =
  if Code.ensure_loaded?(PlayerBinding) do
    &PlayerBinding.bind/4
  else
    {:defmodule, _, [_, [do: {:__block__, _, forms}]]} =
      Code.string_to_quoted!(File.read!("lib/preme/effects/vm.ex"))

    names =
      ~w(bind_may_players do_bind_may_players rebind_player_param op_references_explicit_payer? explicit_payer_param? mark_ctx_non_reversible_if_needed non_reversible_vm_events?)a

    clauses =
      for {:defp, _, [head | _]} = form <- forms,
          {name, _, _} =
            (case head do
               {:when, _, [h | _]} -> h
               h -> h
             end),
          name in names do
        if name in [:bind_may_players, :mark_ctx_non_reversible_if_needed],
          do: put_elem(form, 0, :def),
          else: form
      end

    Module.create(
      OriginalBinding,
      quote do
        alias Preme.Events
        unquote_splicing(clauses)
      end,
      Macro.Env.location(__ENV__)
    )

    &OriginalBinding.bind_may_players/4
  end

bindings =
  for mode <- [:may, :branch],
      orig <- [:each_player, :controller, nil],
      player <- [:may_player, :controller, :each_player, :opponent],
      op = {:draw_cards, player, 1},
      tree <- [
        op,
        {:seq, [op, {:draw_cards, :controller, 2}]},
        {:let, :x, op, op},
        {:if, true, op, op}
      ] do
    binding_fn.(tree, {:player_list, [:bob]}, orig, mode)
  end

record.(:bindings, bindings)

batches =
  for zone <- [:stack, :battlefield, :exile, {:graveyard, :bob}, {:hand, :bob}],
      prior <- [[], [struct(Events.DrawCard)]],
      flag <- [true, false],
      stack <- [[], [[:before], [:outer]]] do
    env = %{"$let_stack": stack, "$moved_objects": %{3 => 4}}
    ctx = %{effect_non_reversible?: flag}
    events = [struct(Events.MoveZone, object_id: 1, new_object_id: 2, to: zone)]

    if Code.ensure_loaded?(ExecutionContext) do
      ExecutionContext.after_batch(ctx, env, prior, events)
    else
      {OriginalBinding.mark_ctx_non_reversible_if_needed(ctx, prior, events),
       VM.record_batch_events(env, events)}
    end
  end

record.(:batches, batches)

rows =
  for type <- [:artifact, :creature, :planeswalker],
      down <- [false, true],
      counters <- [%{}, %{"loyalty" => 2, "+1/+1" => 1, "exalted" => 2, "hexproof from red" => 1}],
      order <- [[], [1, 2], [2, 1], [1, 1]] do
    card = %CardDefinition{
      oracle_id: "sample",
      name: "Sample",
      types: [type],
      layout: "normal",
      mana_cost: %{G: 1},
      mana_value: 1,
      supported?: true,
      power: 2,
      toughness: 3,
      abilities: [%{id: {:line, 1}, kind: :keyword, keywords: [:devoid]}]
    }

    setup = %{
      "alice" => %{"filler" => 0, "battlefield" => [%{"sample" => "Sample"}]},
      "bob" => %{"filler" => 0}
    }

    {:ok, state, _} = Preme.Oracle.Setup.build(%{"setup" => setup}, CardStore.new([card]))
    [id] = state.zones[:battlefield]
    obj = %{state.objects[id] | face_down?: down, counters: counters}
    specs = [%{subtypes: {:add, ["Angel"]}}, %{card_types: {:add, [:creature]}}]

    effects =
      for {{ts, spec}, i} <- Enum.with_index(Enum.zip(order, specs)) do
        %ContinuousEffect{
          id: i,
          controller_id: :alice,
          timestamp: ts,
          affected_object_ids: MapSet.new([id]),
          modifications: [{:layer4, {:type_change, spec}}]
        }
      end

    st = %{state | objects: Map.put(state.objects, id, obj), continuous_effects: effects}

    {Layers.fast_characteristics(obj), Layers.fast_characteristics(%{obj | zone: :exile}),
     Layers.evaluate_snapshot(st), Layers.evaluate_object(st, id), Layers.copiable_values(st, id),
     Layers.prospective(st, obj)}
  end

record.(:layers, rows)
