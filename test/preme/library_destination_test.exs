defmodule Preme.LibraryDestinationTest do
  use ExUnit.Case, async: true
  alias Preme.IR.Validator

  test "unknown library destinations and shuffle sources fail validation" do
    search = %{max: 1, destination: :hand}
    pick = Map.put(search, :rest_destination, :graveyard)

    for {valid, invalid} <- [
          {{:search_library, :controller, :any, search},
           {:search_library, :controller, :any, %{search | destination: :unknown}}},
          {{:look_top_and_pick, :controller, 2, :any, pick},
           {:look_top_and_pick, :controller, 2, :any, %{pick | destination: :unknown}}},
          {{:shuffle_zone_into_library, :controller, :your_hand},
           {:shuffle_zone_into_library, :controller, :unknown}}
        ] do
      assert :ok = Validator.validate_effect(valid)
      assert {:error, _} = Validator.validate_effect(invalid)
    end
  end

  defp allowed(fun, field) do
    ast = File.read!("lib/preme/ir/validator.ex") |> Code.string_to_quoted!()

    {_, values} =
      Macro.prewalk(ast, [], fn
        {:defp, _, [{^fun, _, _}, body]} = node, acc ->
          {_, values} =
            Macro.prewalk(body, acc, fn
              {:in, _, [{^field, _, _}, values]} = n, _ -> {n, values}
              n, a -> {n, a}
            end)

          {node, values}

        n, a ->
          {n, a}
      end)

    refute values == []
    values
  end

  test "search and look move chosen and remaining cards to each allowed destination" do
    for dest <- allowed(:validate_search_library_opts, :dest) do
      run_pick(
        {:search_library, :controller, :any, %{max: 1, destination: dest, shuffle?: false}},
        dest,
        nil
      )
    end

    for dest <- allowed(:validate_look_top_and_pick_opts, :dest),
        rest <- allowed(:validate_look_top_and_pick_opts, :rest_dest) do
      run_pick(
        {:look_top_and_pick, :controller, 2, :any,
         %{max: 1, destination: dest, rest_destination: rest}},
        dest,
        rest
      )
    end
  end

  defp run_pick(op, dest, rest) do
    assert :ok = Validator.validate_effect(op)

    cards =
      for n <- ~w(A B C),
          do: %{
            card_def: %Preme.CardDefinition{
              oracle_id: n,
              name: n,
              layout: "normal",
              types: [:creature],
              power: 2,
              toughness: 2,
              supported?: true
            }
          }

    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 1,
        players: %{alice: %{library: cards}, bob: %{}}
      })

    [a, b, c] = s.zones[{:library, :alice}]
    {:awaiting_input, :alice, _, s, _} = Preme.Effects.VM.run(s, op, %{controller_id: :alice})
    {:ok, s, _} = Preme.Engine.handle_action(s, :alice, {:respond, [b]})
    assert is_nil(s.pending_prompt)

    expected =
      case dest do
        :library_top -> {:library, :alice}
        d when d in [:graveyard, :hand] -> {d, :alice}
        d when d in [:battlefield, :exile] -> d
      end

    assert Enum.find_value(s.objects, fn {_, o} -> if o.base.name == "B", do: o.zone end) ==
             expected

    remaining =
      case rest do
        nil -> [a, c]
        :graveyard -> [c]
        :top_any_order -> [a, c]
        r when r in [:bottom_random, :bottom_any_order] -> [c, a]
      end

    assert Enum.reject(s.zones[{:library, :alice}], &(&1 == b)) == remaining
  end
end
