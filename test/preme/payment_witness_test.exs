defmodule Preme.PaymentWitnessTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, IR.Validator, Stack}

  defp entry(name, abilities \\ []) do
    %{
      card_def: %CardDefinition{
        oracle_id: name,
        name: name,
        layout: "normal",
        mana_cost: %{generic: 0},
        mana_value: 0,
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: abilities,
        supported?: true
      }
    }
  end

  defp setup_cost(kind, cost) do
    ability = %{kind: kind, id: {:line, 1}, line: 1, cost: cost}

    ability =
      if kind == :activated,
        do: Map.put(ability, :effect, {:change_life, :gain, :controller, 1}),
        else: ability

    assert :ok = Validator.validate_ability(ability)
    source = entry("Source", [ability])
    others = [entry("Only"), entry("Other")]

    player =
      if kind == :additional_cost,
        do: %{hand: [source], battlefield: others},
        else: %{battlefield: others ++ [source]}

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: player, b: %{}}
      })

    case kind do
      :additional_cost ->
        {state, {:cast_spell, hd(state.zones[{:hand, :a}])}}

      :activated ->
        {state, {:activate_ability, List.last(state.zones.battlefield), {:line, 1}}}

      :morph ->
        oid = List.last(state.zones.battlefield)

        state =
          update_in(state.objects[oid], fn obj ->
            %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
          end)

        {state, {:special_action, oid, :turn_face_up, %{using: :morph}}}
    end
  end

  defp answer({:awaiting_input, :a, prompt, state, _}) do
    assert {:ok, ids} = Stack.solve_pending_cost_prompt(state, prompt)
    {ids, Engine.handle_action(state, :a, {:respond, ids})}
  end

  test "both automatic answers commit across competing costs in all three payment paths" do
    kinds = [:return_to_hand, :exile_permanent, :sacrifice]

    for route <- [:additional_cost, :activated, :morph],
        first <- kinds,
        last <- kinds,
        first != last do
      {state, action} =
        setup_cost(route, [
          {first, {:or, [{:name, "Only"}, {:name, "Other"}]}, 1},
          {last, {:name, "Only"}, 1}
        ])

      [only, other | _] = state.zones.battlefield
      assert {[^other], second} = answer(Engine.handle_action(state, :a, action))
      assert {[^only], {:ok, done, _}} = answer(second)
      refute only in done.zones.battlefield
      refute other in done.zones.battlefield
    end
  end
end
