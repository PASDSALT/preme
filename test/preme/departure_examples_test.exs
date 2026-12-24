defmodule Preme.DepartureExamplesTest do
  use ExUnit.Case, async: true
  alias Preme.{Engine, Effects.VM}
  @players [:alice, :bob, :carol, :dave]
  @creature {:and, [:permanent, {:type, :creature}]}
  @cases [
    {:choose_and_untap, :each_player, {:and, [@creature, {:controller, :you}]}, {:up_to, 1}},
    {:choose_and_move, :each_player, :your_hand, :card, :graveyard,
     %{min: 1, max: 1, prompt_reason: :choose}},
    {:choose_keep_per_type_and_sacrifice, :each_player, [:creature]},
    {:manifest_dread, :each_player, %{}},
    {:manifest, :each_player, :hand, %{}},
    {:cloak, :each_player, :hand},
    {:may_pay_cost, :each_player, [{:discard, :card, 1}],
     %{if_paid: nil, if_not_paid: nil, bind_players?: false}},
    {:may_pay_cost, :each_player, [{:pay_life, 1}],
     %{if_paid: nil, if_not_paid: nil, bind_players?: false}},
    {:may_pay_cost, :each_player, [{:sacrifice, @creature, 1}],
     %{if_paid: nil, if_not_paid: nil, bind_players?: false}},
    {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 1},
     [%{option: :sacrifice, kind: :sacrifice, filter: :nonland_permanent, count: 1}]},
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

      s = setup_game()
      effect = {:seq, [op, {:change_life, :gain, :controller, 3}]}
      {:awaiting_input, :alice, _, s, _} = VM.run(s, effect, %{controller_id: :alice})
      s = answer(s, :alice)
      assert s.pending_prompt.player_id == :bob
      check_nested_choice(s, left)
      s = Engine.handle_action(s, left, :concede) |> next_state()
      survivor = unquote(if left == :bob, do: :carol, else: :bob)
      s = answer(s, survivor) |> answer(:dave)
      assert is_nil(s.pending_prompt)

      assert s.players.alice.life ==
               unquote(if elem(op, 0) == :unless_player_acts, do: 22, else: 23)

      for pid <- [:alice, survivor, :dave] do
        check_result(s, pid, elem(op, 0))
      end
    end
  end

  defp setup_game do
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

    players =
      Map.new(
        @players,
        &{&1,
         %{
           battlefield: Enum.map(cards, fn c -> Map.put(c, :tapped?, true) end),
           hand: cards,
           library: cards
         }}
      )

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: @players,
        active_player_id: :alice,
        step: :precombat_main,
        seed: 1,
        players: players
      })

    s
  end

  for left <- [:bob, :carol] do
    test "library ordering continues after #{left} concedes" do
      left = unquote(left)
      original = setup_game()
      s = original

      op =
        {:look_top_and_pick, :each_player, 2, {:type, :land},
         %{max: 1, destination: :hand, rest_destination: :bottom_any_order}}

      effect = {:seq, [op, {:change_life, :gain, :controller, 3}]}
      {:awaiting_input, :alice, _, s, _} = VM.run(s, effect, %{controller_id: :alice})

      s =
        Enum.reduce(@players, s, fn pid, state ->
          assert %{kind: :choose_objects, player_id: ^pid} = state.pending_prompt
          Engine.handle_action(state, pid, {:respond, []}) |> next_state()
        end)

      assert s.pending_prompt.kind == :order_library_cards
      s = answer(s, :alice)
      assert s.pending_prompt.player_id == :bob
      s = Engine.handle_action(s, left, :concede) |> next_state()
      survivor = unquote(if left == :bob, do: :carol, else: :bob)
      s = answer(s, survivor) |> answer(:dave)
      assert s.players.alice.life == 23

      for pid <- [:alice, survivor, :dave],
          do: assert(s.zones[{:library, pid}] == Enum.reverse(original.zones[{:library, pid}]))
    end
  end

  defp check_nested_choice(%{pending_prompt: %{kind: :choose_option}} = s, left) do
    s = Engine.handle_action(s, :bob, {:respond, :sacrifice}) |> next_state()

    assert {Preme.Effects.EachPlayer, :handle_answer,
            %{question: Preme.Effects.EachPlayer.Unless, current: {:bob, {:objects, _}}}} =
             s.pending_prompt.continuation

    s = Engine.handle_action(s, left, :concede) |> next_state()
    survivor = if left == :bob, do: :carol, else: :bob
    s = answer(s, survivor) |> answer(:dave)
    assert is_nil(s.pending_prompt)
    assert s.players.alice.life == 22
    assert s.players.dave.life == 19
    if left == :carol, do: assert(length(s.zones[{:graveyard, :bob}]) == 1)
  end

  defp check_nested_choice(_, _), do: :ok

  defp check_result(s, pid, kind) do
    case kind do
      :choose_and_untap ->
        assert Enum.any?(s.objects, fn {_, o} ->
                 o.zone == :battlefield and o.controller_id == pid and not o.tapped?
               end)

      k when k in [:manifest, :cloak] ->
        assert length(s.zones[{:hand, pid}]) == 1

      kind
      when kind in [
             :choose_and_move,
             :choose_keep_per_type_and_sacrifice,
             :manifest_dread,
             :choose_and_sacrifice,
             :discard_cards,
             :look_top_and_pick
           ] ->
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
        :order_library_cards -> Enum.reverse(opts.cards)
        :choose_keep_per_type -> %{creature: hd(opts.candidates_by_type.creature)}
        :pay_optional_cost -> false
        :choose_option -> :lose_life
        :scry -> %{top: opts.cards, bottom: []}
        :surveil -> %{top: opts.cards, graveyard: []}
        :confirm_may -> true
        :discard -> [hd(Map.get(opts, :hand, opts[:candidates]))]
        _ -> [hd(opts.candidates)]
      end

    s = Engine.handle_action(s, pid, {:respond, value}) |> next_state()
    s
  end
end
