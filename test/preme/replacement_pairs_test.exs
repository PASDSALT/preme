defmodule Preme.ReplacementPairsTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, EventPipeline, Events, IR.Validator, Zones}

  @move {:zone_move, %{object: :any, from: :battlefield, to: :graveyard}}
  @by {:put_counters_by, :you, :permanent_or_player, :any}
  @cases [
    {{:damage, %{}}, :prevent, 20},
    {{:damage, %{}}, {:prevent_amount, 1}, 18},
    {{:damage, %{}}, {:multiply_amount, 2}, 14},
    {{:gain_life, :you}, {:add_amount, 2}, 25},
    {{:create_tokens, :you}, {:multiply_amount, 2}, 2},
    {{:put_counters, :any}, {:multiply_amount, 2}, 6},
    {@by, {:multiply_amount, 2}, 6},
    {@by, :halve_floor, 1},
    {{:explore, :any}, {:multiply_amount, 2}, 2},
    {{:enters, :any}, [:tapped], true},
    {@move, {:redirect, :exile}, :exile},
    {@move, {:redirect, :owner_library, %{}}, {:library, :alice}},
    {{:discard, %{object: :self, by: :opponent}},
     {:redirect, :battlefield, %{controller: :owner}}, :battlefield}
  ]

  test "every accepted combination has an execution witness" do
    pairs =
      for {pattern, _, _} <- @cases,
          {_, mod, _} <- @cases,
          Validator.validate_ability(ability(pattern, mod)) == :ok,
          into: MapSet.new(),
          do: {pattern, mod}

    assert pairs == MapSet.new(@cases, fn {p, m, _} -> {p, m} end)
    ast = File.read!("lib/preme/ir/validator.ex") |> Code.string_to_quoted!()

    {_, heads} =
      Macro.prewalk(ast, [], fn
        {:defp, _, [{:validate_replacement_pair, _, _} = head, [do: :ok]]} = node, acc ->
          {node, [head | acc]}

        {:defp, _, [{:when, _, [{:validate_replacement_pair, _, _}, _]} = head, [do: :ok]]} = node,
        acc ->
          {node, [head | acc]}

        node, acc ->
          {node, acc}
      end)

    assert length(@cases) == 13

    assert length(heads) == 11,
           "add each new validator pair to replacement_pairs_test.exs and replacements.ex"
  end

  defp ability(pattern, mod) do
    %{
      kind: :replacement,
      line: 1,
      id: {:line, 1},
      pattern: pattern,
      modification: mod,
      source_zones: if(elem(pattern, 0) == :discard, do: [:hand], else: [:battlefield])
    }
  end

  defp creature(name, abilities \\ []) do
    %CardDefinition{
      oracle_id: name,
      name: name,
      layout: "normal",
      types: [:creature],
      power: 1,
      toughness: 1,
      abilities: abilities,
      supported?: true
    }
  end

  for {pattern, mod, result} <- @cases do
    test "replacements.ex executes #{inspect({pattern, mod})}" do
      pattern = unquote(Macro.escape(pattern))
      mod = unquote(Macro.escape(mod))
      assert witness(pattern, mod) == unquote(Macro.escape(result))
    end
  end

  defp witness(pattern, mod) do
    tag = elem(pattern, 0)
    ab = ability(pattern, mod)
    assert :ok = Validator.validate_ability(ab)
    source = %{card_def: creature("Source", [ab])}
    target = %{card_def: creature("Target")}

    board =
      case tag do
        :discard -> %{hand: [source]}
        :enters -> %{hand: [target], battlefield: [source]}
        _ -> %{battlefield: [source, target]}
      end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: board, bob: %{}}
      })

    oid =
      Enum.find_value(state.objects, fn {id, obj} ->
        if obj.base.name == "Target" or tag == :discard, do: id
      end)

    execute(tag, state, oid)
  end

  defp execute(:explore, state, oid) do
    {:ok, next, _} =
      Preme.Effects.VM.run(state, {:explore, :self, 1}, %{
        source_object_id: oid,
        controller_id: :alice
      })

    next.objects[oid].counters["+1/+1"]
  end

  defp execute(tag, state, oid) do
    ev =
      case tag do
        :damage ->
          %Events.DealDamage{source_id: oid, target: {:player, :alice}, amount: 3}

        :gain_life ->
          %Events.LifeChange{player_id: :alice, delta: 3, new_life: 23}

        :create_tokens ->
          %Events.CreateToken{controller_id: :alice, token_def: creature("Token"), amount: 1}

        t when t in [:put_counters, :put_counters_by] ->
          %Events.AddCounter{object_id: oid, kind: "+1/+1", amount: 3, by_player_id: :alice}

        :enters ->
          %Events.MoveZone{object_id: oid, to: :battlefield, controller_id: :alice}

        :zone_move ->
          %Events.MoveZone{object_id: oid, to: {:graveyard, :alice}}

        :discard ->
          %Events.DiscardCard{
            object_id: oid,
            player_id: :alice,
            reason: :effect,
            caused_by_controller_id: :bob
          }
      end

    {next, _} = EventPipeline.apply_event(state, ev)

    case tag do
      t when t in [:damage, :gain_life] ->
        next.players.alice.life

      :create_tokens ->
        length(Zones.ids(next, :battlefield)) - 2

      t when t in [:put_counters, :put_counters_by] ->
        next.objects[oid].counters["+1/+1"]

      _ ->
        object =
          Enum.find_value(next.objects, fn {_, obj} ->
            if obj.entity_id == state.objects[oid].entity_id, do: obj
          end)

        if tag == :enters, do: object.tapped?, else: object.zone
    end
  end
end
