defmodule Preme.EntryVariantsTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, EventPipeline, Events}

  # Exercise each self-entry transform on both sides of CR 614.12.
  # Neither event is a cast, so X and colors spent are zero.
  @entries [
    {[:tapped], true, %{}, %{}},
    {[{:counters, "charge", 2}], false, %{"charge" => 2}, %{}},
    {[{:counters, "charge", :x}], false, %{}, %{}},
    {[:tapped, {:counters, "charge", 2}], true, %{"charge" => 2}, %{}},
    {[{:counters, :sunburst, :colors_spent}], false, %{}, %{}},
    {[{:counters, "+1/+1", :colors_spent}], false, %{}, %{}},
    {[{:counters, "+1/+1", {:bloodthirst, 2}}], false, %{"+1/+1" => 2}, %{}},
    {[{:counters, "+1/+1", {:bloodthirst, :x}}], false, %{"+1/+1" => 3}, %{}},
    {{:optional, :riot, [{:counters, "+1/+1", 1}], [{:grant, :haste}]}, false, %{"+1/+1" => 1},
     %{}},
    {{:optional, :unleash, [{:counters, "+1/+1", 1}], []}, false, %{"+1/+1" => 1}, %{}},
    {{:devour, 2}, false, %{"+1/+1" => 2}, %{}},
    {{:optional, {:pay_life, 2}, [], [:tapped]}, true, %{}, %{}},
    {{:optional, {:reveal, {:type, :creature}, nil}, [], [:tapped]}, false, %{}, %{}},
    {{:optional, {:return, :permanent}, [{:counters, "+1/+1", 1}], []}, false, %{"+1/+1" => 1},
     %{}},
    {[{:choose, :color}], false, %{}, %{color: :red}},
    {[{:choose, :creature_type}], false, %{}, %{creature_type: "Bear"}},
    {[:tapped, {:choose, :color}], true, %{}, %{color: :red}},
    {[:tapped, {:choose, :creature_type}], true, %{}, %{creature_type: "Bear"}},
    {[{:choose, :creature_type}, {:counters, "charge", 1}], false, %{"charge" => 1},
     %{creature_type: "Bear"}},
    {{:look_hand_and_choose_name, :opponent}, false, %{}, %{card_name: "Bear"}},
    {{:enter_as_copy, {:type, :creature}, %{}, nil}, false, %{}, %{}}
  ]

  def done(s, _, events), do: {:ok, s, events}

  for {effect, tapped, counters, choices} <- @entries do
    test "moved card and created token apply #{inspect(effect)}" do
      effect = unquote(Macro.escape(effect))

      bear = %CardDefinition{
        oracle_id: "bear",
        name: "Bear",
        layout: "normal",
        supported?: true,
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2
      }

      ability = %{
        id: {:line, 1},
        line: 1,
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self,
        replace_with: effect
      }

      card = %{bear | oracle_id: "entrant", name: "Entrant", abilities: [ability]}

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :a,
          step: :precombat_main,
          players: %{
            a: %{hand: [%{card_def: card}, %{card_def: bear}], battlefield: [%{card_def: bear}]},
            b: %{}
          }
        })

      s = put_in(s.turn_history.damage_dealt_to_players, %{b: 3})
      [id, _] = s.zones[{:hand, :a}]

      for event <- [
            %Events.MoveZone{
              object_id: id,
              to: :battlefield,
              controller_id: :a,
              reason: :effect,
              position: :bottom
            },
            %Events.CreateToken{controller_id: :a, token_def: card}
          ] do
        final =
          EventPipeline.apply_all_and_continue(s, [event], {__MODULE__, :done, %{}}, [])
          |> settle()

        [new] = final.zones.battlefield -- s.zones.battlefield
        obj = final.objects[new]

        assert {obj.tapped?, obj.counters, obj.choices} ==
                 unquote(Macro.escape({tapped, counters, choices}))

        assert Preme.Characteristics.get!(final, new).name ==
                 unquote(
                   if match?({:enter_as_copy, _, _, _}, effect), do: "Bear", else: "Entrant"
                 )
      end
    end
  end

  defp settle({:ok, s, _}), do: s

  defp settle({:awaiting_input, pid, p, s, _}) do
    a =
      case p.kind do
        :choose_color -> :red
        :choose_creature_type -> "Bear"
        :pay_optional_cost -> :decline
        :confirm_may -> true
        :choose_card_name -> "Bear"
        :choose_objects -> Enum.take(p.options.candidates, 1)
      end

    Engine.handle_action(s, pid, {:respond, p.id, a}, valid_card_names: MapSet.new(["Bear"]))
    |> settle()
  end
end
