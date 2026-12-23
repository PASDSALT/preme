defmodule Preme.CostPairTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Prompt, Stack}
  alias Preme.Stack.CostFeasibility

  # Each group competes for the same resource. Reveals happen before discards
  # and a permanent can tap before it leaves.
  @groups %{
    tap_objects: :tap,
    sacrifice: :leave,
    exile_permanent: :leave,
    return_to_hand: :leave,
    discard: :discard,
    discard_random: :discard,
    reveal_from_hand: :reveal,
    exile_from_graveyard: :graveyard
  }

  test "spell object payments and automatic answers agree with exhaustive assignments" do
    for size <- 1..3 do
      slots =
        List.duplicate(
          %{
            card_def: %CardDefinition{
              oracle_id: "c",
              name: "Creature",
              layout: "normal",
              types: [:creature],
              power: 1,
              toughness: 1,
              supported?: true
            }
          },
          size
        )

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 9,
          players: %{alice: %{hand: slots, battlefield: slots, graveyard: slots}, bob: %{}}
        })

      ctx = %{spell_id: -1, selected_cost_events: [], selected_cost_oids: MapSet.new()}

      cases =
        for {a, group} <- @groups, {b, other} <- @groups, n <- 1..2 do
          left = ids(state, group)
          right = ids(state, other)
          # CostLimits rejects two random discard elements even with enough cards.
          choices =
            for x <- left,
                a != :discard_random or b != :discard_random,
                y <- subsets(right, n),
                group == :reveal or group != other or x not in y,
                do: x

          cost = [{a, :any, 1}, {b, :any, n}]
          result = CostFeasibility.spell(state, :alice, ctx, cost)

          assert result == :ok == (choices != []),
                 "stack/cost_feasibility.ex #{inspect(cost)} on #{size}: #{inspect(result)}"

          unless a == :discard_random do
            info = %{
              cast_ctx: ctx,
              cost_kind: if(a == :tap_objects, do: :tap, else: a),
              count: 1,
              candidates: left,
              remaining_non_mana: tl(cost)
            }

            prompt =
              struct(Prompt,
                player_id: :alice,
                kind: :pay_cost_objects,
                options: %{},
                continuation: {Stack, :handle_pay_cost_objects, info}
              )

            # Independent resource groups are checked before a prompt opens.
            if choices != [] or group == other do
              answer = Stack.solve_pending_cost_prompt(state, prompt)

              assert valid?(answer, choices),
                     "stack/cost_assignment.ex #{inspect(cost)} on #{size}: #{inspect(answer)}"
            end
          end
        end

      assert length(cases) == 128
    end
  end

  defp valid?(:error, []), do: true
  defp valid?({:ok, [x]}, choices), do: x in choices
  defp valid?(_, _), do: false
  defp ids(state, group) when group in [:discard, :reveal], do: state.zones[{:hand, :alice}]
  defp ids(state, :graveyard), do: state.zones[{:graveyard, :alice}]
  defp ids(state, _), do: state.zones.battlefield
  defp subsets(xs, 1), do: Enum.map(xs, &[&1])
  defp subsets(xs, 2), do: for(x <- xs, y <- xs, x < y, do: [x, y])
end
