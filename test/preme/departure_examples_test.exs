defmodule Preme.DepartureExamplesTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, Effects.VM}
  @players [:alice, :bob, :carol, :dave]
  @creature {:and, [:permanent, {:type, :creature}]}
  @cases [
    {:choose_and_sacrifice, :each_player, @creature, 1},
    {:discard_cards, :each_player, 1},
    {:scry, :each_player, 1},
    {:surveil, :each_player, 1},
    {:may, :each_player, {:draw_cards, :controller, 1}},
    {:search_library, :each_player, :any, %{max: 1, destination: :hand}},
    {:look_top_and_pick, :each_player, 2, :any,
     %{max: 1, destination: :hand, rest_destination: :graveyard}}
  ]
  for op <- @cases, left <- [:bob, :carol] do
    test "#{inspect(op)} continues when #{left} concedes" do
      op = unquote(Macro.escape(op))
      left = unquote(left)

      card = %Preme.CardDefinition{
        name: "Body",
        oracle_id: "body",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        supported?: true
      }

      cards = List.duplicate(%{card_def: card}, 2)
      players = Map.new(@players, &{&1, %{battlefield: cards, hand: cards, library: cards}})

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: @players,
          active_player_id: :alice,
          step: :precombat_main,
          seed: 1,
          players: players
        })

      effect = {:seq, [op, {:change_life, :gain, :controller, 3}]}
      {:awaiting_input, :alice, _, s, _} = VM.run(s, effect, %{controller_id: :alice})
      s = answer(s, :alice)
      assert s.pending_prompt.player_id == :bob
      s = Engine.handle_action(s, left, :concede) |> next_state()
      survivor = unquote(if left == :bob, do: :carol, else: :bob)
      s = answer(s, survivor) |> answer(:dave)
      assert is_nil(s.pending_prompt)
      assert s.players.alice.life == 23

      for pid <- [:alice, survivor, :dave] do
        check_result(s, pid, elem(op, 0))
      end
    end
  end

  defp check_result(s, pid, kind) do
    case kind do
      kind when kind in [:choose_and_sacrifice, :discard_cards, :look_top_and_pick] ->
        assert length(s.zones[{:graveyard, pid}]) == 1

      kind when kind in [:search_library, :may] ->
        assert length(s.zones[{:hand, pid}]) == 3

      _ ->
        assert length(s.zones[{:library, pid}]) == 2
    end
  end

  defp next_state({:ok, s, _}), do: s
  defp next_state({:awaiting_input, _, _, s, _}), do: s

  defp answer(s, pid) do
    assert %{player_id: ^pid, kind: k, options: opts} = s.pending_prompt

    value =
      case k do
        :scry -> %{top: opts.cards, bottom: []}
        :surveil -> %{top: opts.cards, graveyard: []}
        :confirm_may -> true
        :discard -> [hd(opts.hand)]
        _ -> [hd(opts.candidates)]
      end

    s = Engine.handle_action(s, pid, {:respond, value}) |> next_state()
    s
  end
end
