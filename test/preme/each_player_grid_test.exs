defmodule Preme.EachPlayerGridTest do
  @moduledoc """
  Code-discovered grid tests covering every `@behaviour Preme.Effects.EachPlayer`
  question module across 3-player APNAP ordering, all four departure cases,
  illegal answers, binary save/load, CR 101.4a/b prompt visibility, and
  hidden-information-safe determinization.
  """

  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, Determinize, Engine, Events, GameState, Projection, Zones}
  alias Preme.Effects.EachPlayer
  alias Preme.Effects.VM

  @expected_question_count 14
  @expected_grid_cases 18

  defp discovered_questions do
    {:ok, modules} = :application.get_key(:preme, :modules)

    modules
    |> Enum.filter(fn mod ->
      behaviours =
        mod.module_info(:attributes)
        |> Keyword.get_values(:behaviour)
        |> List.flatten()

      EachPlayer in behaviours
    end)
    |> Enum.sort()
  end

  defp card(name, types, opts \\ []) do
    %CardDefinition{
      oracle_id: "grid-#{name}",
      name: name,
      layout: "normal",
      types: types,
      subtypes: Keyword.get(opts, :subtypes, []),
      mana_cost: %{},
      mana_value: Keyword.get(opts, :mv, 1),
      power: if(:creature in types, do: 2, else: nil),
      toughness: if(:creature in types, do: 2, else: nil),
      supported?: true,
      abilities: []
    }
  end

  defp three_player_state(active_player_id) do
    c1 = card("BearA", [:creature])
    c2 = card("BearB", [:creature])
    art = card("Relic", [:artifact])
    land = card("Plains", [:land], subtypes: ["Plains"])

    player_spec = fn tag ->
      %{
        battlefield: [
          %{card_def: card("#{tag}BearA", [:creature]), tapped?: true},
          %{card_def: card("#{tag}BearB", [:creature]), tapped?: true},
          %{card_def: art, tapped?: false},
          %{card_def: land, tapped?: false}
        ],
        hand: [
          %{card_def: card("#{tag}SecretHandA", [:creature])},
          %{card_def: card("#{tag}SecretHandB", [:creature])}
        ],
        graveyard: [%{card_def: c1}, %{card_def: c2}],
        library: [
          %{card_def: card("#{tag}SecretLibA", [:creature])},
          %{card_def: card("#{tag}SecretLibB", [:creature])},
          %{card_def: art}
        ]
      }
    end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: active_player_id,
        step: :precombat_main,
        seed: 42,
        players: %{
          alice: player_spec.("Alice"),
          bob: player_spec.("Bob"),
          carol: player_spec.("Carol")
        }
      })

    state
  end

  defp grid_specs do
    [
      %{
        id: :sacrifice,
        module: EachPlayer.Sacrifice,
        op: {:choose_and_sacrifice, :each_player, {:type, :creature}, 1},
        mode: :first_cand,
        bad: [:bad],
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(bf_names(state, pid)) == 3
              assert length(gy_names(state, pid)) == 3
            end
          end
        end
      },
      %{
        id: :untap,
        module: EachPlayer.Untap,
        op:
          {:choose_and_untap, :each_player, {:and, [{:type, :creature}, {:controller, :you}]},
           {:up_to, 1}},
        mode: :first_cand,
        bad: [:bad],
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              untapped_creatures =
                state.zones.battlefield
                |> Enum.count(fn oid ->
                  o = state.objects[oid]
                  o.controller_id == pid and :creature in o.base.types and not o.tapped?
                end)

              assert untapped_creatures == 1
            end
          end
        end
      },
      %{
        id: :keep_per_type,
        module: EachPlayer.KeepPerType,
        op: {:choose_keep_per_type_and_sacrifice, :each_player, [:creature, :land]},
        mode: :keep_first,
        bad: %{creature: -1},
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(bf_names(state, pid)) == 2
              assert length(gy_names(state, pid)) == 4
            end
          end
        end
      },
      %{
        id: :discard,
        module: EachPlayer.Discard,
        op: {:discard_cards, :each_player, 1},
        mode: :first_hand,
        bad: [:bad],
        public?: false,
        det_before: {:error, :batched_private_choices},
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(hand_names(state, pid)) == 1
              assert length(gy_names(state, pid)) == 3
            end
          end
        end
      },
      %{
        id: :choose_and_move_public,
        module: EachPlayer.ChooseAndMove,
        op:
          {:choose_and_move, :each_player, :your_graveyard, {:type, :creature}, :hand,
           %{min: 1, max: 1, prompt_reason: :return}},
        mode: :first_cand,
        bad: [:bad],
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(hand_names(state, pid)) == 3
              assert length(gy_names(state, pid)) == 1
            end
          end
        end
      },
      %{
        id: :choose_and_move_hand,
        module: EachPlayer.ChooseAndMove,
        op:
          {:choose_and_move, :each_player, :your_hand, {:type, :creature}, :graveyard,
           %{min: 1, max: 1, prompt_reason: :choose}},
        mode: :first_cand,
        bad: [:bad],
        public?: false,
        det_before: {:error, :batched_private_choices},
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(hand_names(state, pid)) == 1
              assert length(gy_names(state, pid)) == 3
            end
          end
        end
      },
      %{
        id: :choose_and_move_named,
        module: EachPlayer.ChooseAndMove,
        op:
          {:choose_and_move, :controller, :battlefield, :self, :hand,
           %{min: 0, max: 1, prompt_reason: :return}},
        mode: :may_true,
        bad: :not_a_bool,
        public?: true,
        single_seat?: true,
        det_before: :ok,
        det_after: :single_seat,
        check_board: fn state, live_participants ->
          if :alice in live_participants do
            assert length(bf_names(state, :alice)) == 3
            assert length(hand_names(state, :alice)) == 3
          end
        end
      },
      %{
        id: :unless_sacrifice,
        module: EachPlayer.Unless,
        op:
          {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 3},
           [%{option: :sacrifice, kind: :sacrifice, filter: {:type, :creature}, count: 1}]},
        mode: :unless_alt,
        bad: :bogus_option,
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert state.players[pid].life == 20
              assert length(bf_names(state, pid)) == 3
              assert length(gy_names(state, pid)) == 3
            end
          end
        end
      },
      %{
        id: :unless_discard,
        module: EachPlayer.Unless,
        op:
          {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 3},
           [%{option: :discard, kind: :discard, filter: {:type, :creature}, count: 1}]},
        mode: :unless_alt,
        bad: :bogus_option,
        public?: false,
        det_before: {:error, :batched_private_choices},
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert state.players[pid].life == 20
              assert length(hand_names(state, pid)) == 1
              assert length(gy_names(state, pid)) == 3
            end
          end
        end
      },
      %{
        id: :may,
        module: EachPlayer.May,
        op: {:may, :each_player, {:change_life, :gain, :controller, 2}},
        mode: :may_true,
        bad: :not_a_bool,
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert state.players[pid].life == 22
            end
          end
        end
      },
      %{
        id: :library_position,
        module: EachPlayer.LibraryPosition,
        op:
          {:move_zone,
           {:objects_in, :battlefield,
            {:and,
             [
               {:type, :creature},
               {:or, [{:name, "AliceBearA"}, {:name, "BobBearA"}, {:name, "CarolBearA"}]}
             ]}}, :library, %{position: :owner_choice}},
        mode: :lib_bottom,
        bad: :sideways,
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(bf_names(state, pid)) == 3
              assert length(lib_names(state, pid)) == 4
              assert List.last(lib_names(state, pid)) =~ "BearA"
            end
          end
        end
      },
      %{
        id: :reveal_hand,
        module: EachPlayer.RevealHand,
        op: {:reveal_hand_and_choose_discard, :controller, :each_opponent, {:type, :creature}},
        mode: :first_cand,
        bad: [:bad],
        public?: true,
        same_chooser?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          # Only bob and carol discard, and only if alice (the chooser) survived.
          if :alice in live_participants do
            for pid <- [:bob, :carol] do
              if pid in live_participants do
                assert length(hand_names(state, pid)) == 1
                assert length(gy_names(state, pid)) == 3
              end
            end
          else
            for pid <- [:bob, :carol] do
              if not state.players[pid].lost? do
                assert length(hand_names(state, pid)) == 2
              end
            end
          end
        end
      },
      %{
        id: :scry,
        module: EachPlayer.Scry,
        op: {:scry, :each_player, 2},
        mode: :scry_bottom_first,
        bad: %{top: [], bottom: []},
        public?: false,
        det_before: :ok,
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              [first, _second, third] = lib_names(state, pid)
              assert first =~ "SecretLibB"
              assert third =~ "SecretLibA"
            end
          end
        end
      },
      %{
        id: :surveil,
        module: EachPlayer.Surveil,
        op: {:surveil, :each_player, 2},
        mode: :surveil_gy_first,
        bad: %{top: [], graveyard: []},
        public?: false,
        det_before: :ok,
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(lib_names(state, pid)) == 2
              assert hd(lib_names(state, pid)) =~ "SecretLibB"
              assert length(gy_names(state, pid)) == 3
            end
          end
        end
      },
      %{
        id: :search_library,
        module: EachPlayer.SearchLibrary,
        op:
          {:search_library, :each_player, {:type, :creature},
           %{max: 1, destination: :hand, shuffle?: false}},
        mode: :first_cand,
        bad: [:bad],
        public?: false,
        det_before: {:error, :batched_private_choices},
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(hand_names(state, pid)) == 3
              assert length(lib_names(state, pid)) == 2
            end
          end
        end
      },
      %{
        id: :look_top_and_pick_hidden,
        module: EachPlayer.LookTopAndPick,
        op:
          {:look_top_and_pick, :each_player, 2, {:type, :creature},
           %{max: 1, up_to?: false, destination: :hand, rest_destination: :graveyard}},
        mode: :first_cand,
        bad: [:bad],
        public?: false,
        det_before: {:error, :batched_private_choices},
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(hand_names(state, pid)) == 3
              assert length(gy_names(state, pid)) == 3
              assert length(lib_names(state, pid)) == 1
            end
          end
        end
      },
      %{
        id: :look_top_and_pick_public,
        module: EachPlayer.LookTopAndPick,
        op:
          {:look_top_and_pick, :each_player, 2, {:type, :creature},
           %{
             max: 1,
             up_to?: true,
             reveal_all?: true,
             destination: :hand,
             rest_destination: :graveyard
           }},
        mode: :first_cand,
        bad: [:bad],
        public?: true,
        det_before: :ok,
        det_after: :ok,
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              assert length(hand_names(state, pid)) == 3
              assert length(gy_names(state, pid)) == 3
              assert length(lib_names(state, pid)) == 1
            end
          end
        end
      },
      %{
        id: :order_library_cards,
        module: EachPlayer.OrderLibraryCards,
        op:
          {:look_top_and_pick, :each_player, 2, :card,
           %{max: 0, rest_destination: :bottom_any_order}},
        mode: :reverse_cards,
        bad: [:bad],
        public?: false,
        det_before: {:error, :batched_private_choices},
        det_after: {:error, :batched_private_choices},
        check_board: fn state, live_participants ->
          for pid <- [:alice, :bob, :carol] do
            if pid in live_participants do
              [top, mid, bot] = lib_names(state, pid)
              assert top == "Relic"
              assert mid =~ "SecretLibB"
              assert bot =~ "SecretLibA"
            end
          end
        end
      }
    ]
  end

  defp bf_names(state, pid) do
    for oid <- state.zones.battlefield,
        state.objects[oid].controller_id == pid,
        do: state.objects[oid].base.name
  end

  defp hand_names(state, pid),
    do: Enum.map(Zones.ids(state, {:hand, pid}), &state.objects[&1].base.name)

  defp gy_names(state, pid),
    do: Enum.map(Zones.ids(state, {:graveyard, pid}), &state.objects[&1].base.name)

  defp lib_names(state, pid),
    do: Enum.map(Zones.ids(state, {:library, pid}), &state.objects[&1].base.name)

  defp start_op(state, op) do
    src =
      Enum.find(state.zones.battlefield, fn oid ->
        o = state.objects[oid]
        o.controller_id == :alice and o.base.name == "AliceBearA"
      end)

    VM.run(state, op, %{controller_id: :alice, source_object_id: src})
  end

  defp legal_answer(prompt, mode) do
    opts = prompt.options

    case {mode, prompt.kind} do
      {_, :order_graveyard_cards} -> opts.cards
      {:first_cand, _} -> [hd(opts.candidates)]
      {:first_hand, _} -> [hd(opts.hand)]
      {:keep_first, _} -> Map.new(opts.candidates_by_type, fn {t, [id | _]} -> {t, id} end)
      {:may_true, _} -> true
      {:lib_bottom, _} -> :bottom
      {:scry_bottom_first, _} -> %{top: tl(opts.cards), bottom: [hd(opts.cards)]}
      {:surveil_gy_first, _} -> %{top: tl(opts.cards), graveyard: [hd(opts.cards)]}
      {:reverse_cards, _} -> Enum.reverse(opts.cards)
      {:unless_alt, :choose_option} -> hd(opts.options)
      {:unless_alt, :sacrifice_objects} -> [hd(opts.candidates)]
      {:unless_alt, :discard} -> [hd(opts.hand)]
    end
  end

  defp finish_all({:ok, state, events}, _mode, acc_events), do: {state, acc_events ++ events}

  defp finish_all({:awaiting_input, pid, prompt, state, events}, mode, acc_events) do
    ans = legal_answer(prompt, mode)
    next = Engine.handle_action(state, pid, {:respond, prompt.id, ans})
    finish_all(next, mode, acc_events ++ events)
  end

  defp advance_one_seat({:awaiting_input, pid, prompt, state, _}, mode) do
    ans = legal_answer(prompt, mode)
    res = Engine.handle_action(state, pid, {:respond, prompt.id, ans})

    case res do
      {:awaiting_input, ^pid, p2, s2, _} when mode == :unless_alt ->
        ans2 = legal_answer(p2, mode)
        Engine.handle_action(s2, pid, {:respond, p2.id, ans2})

      other ->
        other
    end
  end

  defp determinize_tag(state, pid) do
    case Determinize.sample(state, pid, 7) do
      {:ok, sampled} -> {:ok, sampled}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect_object_ids(map) when is_map(map) do
    Enum.flat_map(map, fn
      {:object_id, id} when is_integer(id) -> [id]
      {:earlier_choices, v} -> collect_all_ints(v)
      {_k, v} -> collect_object_ids(v)
    end)
  end

  defp collect_object_ids(list) when is_list(list), do: Enum.flat_map(list, &collect_object_ids/1)

  defp collect_object_ids(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.flat_map(&collect_object_ids/1)

  defp collect_object_ids(_), do: []

  defp collect_all_ints(n) when is_integer(n), do: [n]
  defp collect_all_ints(list) when is_list(list), do: Enum.flat_map(list, &collect_all_ints/1)

  defp collect_all_ints(map) when is_map(map),
    do: Enum.flat_map(map, fn {k, v} -> collect_all_ints(k) ++ collect_all_ints(v) end)

  defp collect_all_ints(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.flat_map(&collect_all_ints/1)

  defp collect_all_ints(_), do: []

  describe "code discovery and contract completeness" do
    test "discovers every EachPlayer question module and enforces all required callbacks" do
      discovered = discovered_questions()
      assert length(discovered) == @expected_question_count

      covered = grid_specs() |> Enum.map(& &1.module) |> Enum.uniq() |> Enum.sort()
      assert discovered == covered

      for mod <- discovered do
        Code.ensure_loaded!(mod)

        for {fun, arity} <- EachPlayer.required_callbacks() do
          assert function_exported?(mod, fun, arity),
                 "#{inspect(mod)} must export #{fun}/#{arity}"
        end
      end
    end
  end

  describe "three-player grid over every discovered EachPlayer question" do
    test "exercises all 4 departure cases, illegal answer, binary save/load, and determinization" do
      specs = grid_specs()
      assert length(specs) == @expected_grid_cases

      cases_run =
        Enum.reduce(specs, 0, fn spec, count ->
          s0 = three_player_state(:alice)
          {:awaiting_input, p1_pid, p1, s1, init_evs} = start_op(s0, spec.op)
          assert {EachPlayer, :handle_answer, %{question: mod}} = p1.continuation
          assert mod == spec.module
          assert p1.options.earlier_choices == []

          # 1. Illegal answer refused without mutating state
          assert {:error, _} = Engine.handle_action(s1, p1_pid, {:respond, p1.id, spec.bad})

          # 2. Nobody leaves
          {done_all, _} = finish_all({:awaiting_input, p1_pid, p1, s1, init_evs}, spec.mode, [])
          assert done_all.pending_prompt == nil
          spec.check_board.(done_all, [:alice, :bob, :carol])

          # 3. Asked player leaves
          {done_asked, _} =
            Engine.handle_action(s1, p1_pid, :concede) |> finish_all(spec.mode, [])

          assert done_asked.pending_prompt == nil
          spec.check_board.(done_asked, [:alice, :bob, :carol] -- [p1_pid])

          # 4. Waiting player leaves
          waiting_pid =
            if Map.get(spec, :same_chooser?, false) or Map.get(spec, :single_seat?, false),
              do: :carol,
              else: :bob

          {done_waiting, _} =
            Engine.handle_action(s1, waiting_pid, :concede) |> finish_all(spec.mode, [])

          assert done_waiting.pending_prompt == nil
          spec.check_board.(done_waiting, [:alice, :bob, :carol] -- [waiting_pid])

          # 5. Determinize before first answer
          case {spec.det_before, determinize_tag(s1, p1_pid)} do
            {:ok, {:ok, sampled_before}} ->
              {done_det, _} =
                finish_all(
                  {:awaiting_input, p1_pid, sampled_before.pending_prompt, sampled_before, []},
                  spec.mode,
                  []
                )

              assert done_det.pending_prompt == nil

            {expected_err, actual} ->
              assert actual == expected_err,
                     "#{spec.id} det_before expected #{inspect(expected_err)}, got #{inspect(actual)}"
          end

          # 6. Advance past first answer -> binary save/load, earlier_choices, det_after, earlier player leaves
          case advance_one_seat({:awaiting_input, p1_pid, p1, s1, []}, spec.mode) do
            {:awaiting_input, p2_pid, p2, s2, _} ->
              # Binary save/load mid-loop resumes identically
              {:ok, restored} = GameState.from_binary(GameState.to_binary(s2))

              {done_rt, _} =
                finish_all(
                  {:awaiting_input, p2_pid, restored.pending_prompt, restored, []},
                  spec.mode,
                  []
                )

              assert done_rt.pending_prompt == nil
              spec.check_board.(done_rt, [:alice, :bob, :carol])

              # CR 101.4a / 101.4b: earlier public answers appear; hidden cards/IDs do not
              p2_view = Projection.for_player(s2, p2_pid)

              if spec.public? do
                assert [%{player_id: ^p1_pid, choice: _}] = p2.options.earlier_choices

                assert p2_view.pending_prompt.options.earlier_choices ==
                         p2.options.earlier_choices
              else
                assert p2.options.earlier_choices == []
                assert p2_view.pending_prompt.options.earlier_choices == []
                refute inspect(p2_view) =~ "AliceSecretHand"
                refute inspect(p2_view) =~ "AliceSecretLib"

                for hidden_oid <-
                      Zones.ids(s0, {:hand, :alice}) ++ Zones.ids(s0, {:library, :alice}) do
                  refute hidden_oid in collect_object_ids(p2_view)
                end
              end

              # Determinize after first answer
              case {spec.det_after, determinize_tag(s2, p2_pid)} do
                {:ok, {:ok, sampled_after}} ->
                  {done_det2, _} =
                    finish_all(
                      {:awaiting_input, p2_pid, sampled_after.pending_prompt, sampled_after, []},
                      spec.mode,
                      []
                    )

                  assert done_det2.pending_prompt == nil

                {expected_err, actual} ->
                  assert actual == expected_err,
                         "#{spec.id} det_after expected #{inspect(expected_err)}, got #{inspect(actual)}"
              end

              # Earlier player leaves while later player holds the prompt
              {done_earlier, _} =
                Engine.handle_action(s2, p1_pid, :concede) |> finish_all(spec.mode, [])

              assert done_earlier.pending_prompt == nil
              spec.check_board.(done_earlier, [:alice, :bob, :carol] -- [p1_pid])

            {:ok, _done, _} ->
              assert Map.get(spec, :single_seat?, false)
              {:ok, restored} = GameState.from_binary(GameState.to_binary(s1))

              {done_rt, _} =
                finish_all(
                  {:awaiting_input, p1_pid, restored.pending_prompt, restored, []},
                  spec.mode,
                  []
                )

              assert done_rt.pending_prompt == nil
              spec.check_board.(done_rt, [:alice, :bob, :carol])
          end

          count + 1
        end)

      assert cases_run == @expected_grid_cases
    end
  end

  describe "EachPlayer loop invariants (regression guards against weakening)" do
    test "APNAP order starts with the active player rather than turn_order head" do
      s0 = three_player_state(:bob)

      {:awaiting_input, p1_pid, p1, s1, _} =
        start_op(s0, {:choose_and_sacrifice, :each_player, {:type, :creature}, 1})

      assert p1_pid == :bob

      {:awaiting_input, p2_pid, p2, s2, _} =
        Engine.handle_action(s1, :bob, {:respond, p1.id, [hd(p1.options.candidates)]})

      assert p2_pid == :carol

      {:awaiting_input, p3_pid, p3, s3, _} =
        Engine.handle_action(s2, :carol, {:respond, p2.id, [hd(p2.options.candidates)]})

      assert p3_pid == :alice

      assert {:ok, done, _} =
               Engine.handle_action(s3, :alice, {:respond, p3.id, [hd(p3.options.candidates)]})

      assert done.pending_prompt == nil
    end

    test "leaving player's remaining effect frames still run for surviving players" do
      s0 = three_player_state(:alice)

      op =
        {:seq,
         [
           {:choose_and_sacrifice, :each_player, {:type, :creature}, 1},
           {:change_life, :gain, :each_player, 5}
         ]}

      {:awaiting_input, :alice, _p1, s1, _} = start_op(s0, op)
      {done, _} = Engine.handle_action(s1, :alice, :concede) |> finish_all(:first_cand, [])
      assert done.players.bob.life == 25
      assert done.players.carol.life == 25
    end

    test "options refresh immediately when a departing player owned a permanent controlled by the asked player" do
      s0 = three_player_state(:alice)

      # Give Alice control of a creature owned by Bob (CR 800.4a: leaves game when Bob concedes).
      bob_creature =
        Enum.find(s0.zones.battlefield, fn oid ->
          o = s0.objects[oid]
          o.owner_id == :bob and :creature in o.base.types
        end)

      borrowed = put_in(s0.objects[bob_creature].controller_id, :alice)

      {:awaiting_input, :alice, p1, s1, _} =
        start_op(borrowed, {:choose_and_sacrifice, :each_player, {:type, :creature}, 1})

      assert bob_creature in p1.options.candidates

      {:awaiting_input, :alice, p1_refreshed, _s2, _} = Engine.handle_action(s1, :bob, :concede)
      assert p1_refreshed.id == p1.id
      refute bob_creature in p1_refreshed.options.candidates
      assert length(p1_refreshed.options.candidates) == length(p1.options.candidates) - 1
    end

    test "departed earlier player's answer emits no completion event and has no effect" do
      s0 = three_player_state(:alice)
      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, {:scry, :each_player, 2})
      [a1, a2] = p1.options.cards

      {:awaiting_input, :bob, _p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, %{top: [a2], bottom: [a1]}})

      {:awaiting_input, :bob, p2_ref, s3, _} = Engine.handle_action(s2, :alice, :concede)
      [b1, b2] = p2_ref.options.cards

      {:awaiting_input, :carol, p3, s4, _} =
        Engine.handle_action(s3, :bob, {:respond, p2_ref.id, %{top: [b2], bottom: [b1]}})

      [c1, c2] = p3.options.cards

      assert {:ok, _done, events} =
               Engine.handle_action(s4, :carol, {:respond, p3.id, %{top: [c2], bottom: [c1]}})

      scry_players = for %Events.ScryCompleted{player_id: pid} <- events, do: pid
      assert scry_players == [:bob, :carol]
    end

    test "prior events and auto-skip events are kept exactly once in order" do
      s0 = three_player_state(:alice)
      # Remove Alice's hand so Alice cannot discard and must auto-decline :may discard.
      empty_alice_hand = put_in(s0.zones[{:hand, :alice}], [])

      op =
        {:seq,
         [
           {:change_life, :gain, :controller, 1},
           {:may, :each_player, {:discard_cards, :controller, 1}}
         ]}

      {:awaiting_input, :bob, _p_bob, _s1, events} = start_op(empty_alice_hand, op)

      assert [
               %Events.LifeChange{player_id: :alice, delta: 1},
               %Events.OptionalActionDeclined{player_id: :alice, action: :discard_cards}
             ] = events
    end

    test "determinization swaps waiting hidden library IDs in Scry and Surveil" do
      for {op, bucket} <- [
            {{:scry, :each_player, 2}, :bottom},
            {{:surveil, :each_player, 2}, :graveyard}
          ] do
        s0 = three_player_state(:alice)
        {:awaiting_input, :alice, p1, s1, _} = start_op(s0, op)

        # Find a seed that actually permutes Bob's library order relative to s1.
        {sampled, bob_orig_top} =
          Enum.find_value(1..50, fn seed ->
            {:ok, w} = Determinize.sample(s1, :alice, seed)
            orig_top = Enum.take(Zones.ids(s1, {:library, :bob}), 2)
            new_top = Enum.take(Zones.ids(w, {:library, :bob}), 2)
            if new_top != orig_top, do: {w, orig_top}, else: nil
          end)

        assert sampled != nil
        [a1, a2] = sampled.pending_prompt.options.cards

        {:awaiting_input, :bob, p_bob, _s2, _} =
          Engine.handle_action(sampled, :alice, {:respond, p1.id, %{bucket => [a1], top: [a2]}})

        expected_bob_top = Enum.take(Zones.ids(sampled, {:library, :bob}), 2)
        assert p_bob.options.cards == expected_bob_top
        refute p_bob.options.cards == bob_orig_top
      end
    end
  end
end
