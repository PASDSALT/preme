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

  defp determinize_tag(state, pid, seed) do
    case Determinize.sample(state, pid, seed) do
      {:ok, sampled} -> {:ok, sampled}
      {:error, reason} -> {:error, reason}
    end
  end

  defp assert_sampled_grid_board(spec, sampled, done_det) do
    assert done_det.pending_prompt == nil

    case spec.id do
      :scry ->
        for pid <- [:alice, :bob, :carol] do
          [s0_id, s1_id, s2_id] = Zones.ids(sampled, {:library, pid})
          assert Zones.ids(done_det, {:library, pid}) == [s1_id, s2_id, s0_id]
        end

      :surveil ->
        for pid <- [:alice, :bob, :carol] do
          [s0_id, s1_id, s2_id] = Zones.ids(sampled, {:library, pid})
          s0_entity = sampled.objects[s0_id].entity_id
          assert Zones.ids(done_det, {:library, pid}) == [s1_id, s2_id]
          assert s0_entity in zone_entities(done_det, {:graveyard, pid})
        end

      _ ->
        spec.check_board.(done_det, [:alice, :bob, :carol])
    end
  end

  defp zone_entities(state, zone) do
    Enum.map(Zones.ids(state, zone), &state.objects[&1].entity_id)
  end

  defp zone_identities(state, zone) do
    Enum.map(Zones.ids(state, zone), fn oid ->
      obj = state.objects[oid]
      {oid, obj.entity_id, obj.base.name, obj.zone}
    end)
  end

  defp four_card_library_state do
    c1 = card("BearA", [:creature])
    c2 = card("BearB", [:creature])
    art = card("Relic", [:artifact])
    deep = card("DeepRelic", [:artifact])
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
          %{card_def: art},
          %{card_def: deep}
        ]
      }
    end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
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
          for seed <- [1, 2, 7] do
            case {spec.det_before, determinize_tag(s1, p1_pid, seed)} do
              {:ok, {:ok, sampled_before}} ->
                {done_det, _} =
                  finish_all(
                    {:awaiting_input, p1_pid, sampled_before.pending_prompt, sampled_before, []},
                    spec.mode,
                    []
                  )

                assert_sampled_grid_board(spec, sampled_before, done_det)

              {expected_err, actual} ->
                assert actual == expected_err,
                       "#{spec.id} det_before expected #{inspect(expected_err)}, got #{inspect(actual)}"
            end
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
              for seed <- [1, 2, 7] do
                case {spec.det_after, determinize_tag(s2, p2_pid, seed)} do
                  {:ok, {:ok, sampled_after}} ->
                    {done_det2, _} =
                      finish_all(
                        {:awaiting_input, p2_pid, sampled_after.pending_prompt, sampled_after,
                         []},
                        spec.mode,
                        []
                      )

                    assert_sampled_grid_board(spec, sampled_after, done_det2)

                  {expected_err, actual} ->
                    assert actual == expected_err,
                           "#{spec.id} det_after expected #{inspect(expected_err)}, got #{inspect(actual)}"
                end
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

  describe "public-reveal and private-remapping determinization" do
    test "RevealHand discard preserves full revealed hands, offers, entities, and board at both stages while keeping libraries exchangeable" do
      s0 = three_player_state(:alice)
      op = {:reveal_hand_and_choose_discard, :controller, :each_opponent, {:type, :creature}}
      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, op)

      bob_hand = Zones.ids(s1, {:hand, :bob})
      carol_hand = Zones.ids(s1, {:hand, :carol})
      bob_identities = zone_identities(s1, {:hand, :bob})
      carol_identities = zone_identities(s1, {:hand, :carol})
      bob_cands = p1.options.candidates
      [bob_pick, bob_keep] = bob_hand
      bob_pick_entity = s1.objects[bob_pick].entity_id
      bob_keep_entity = s1.objects[bob_keep].entity_id

      {:awaiting_input, :alice, p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [bob_pick]})

      carol_cands = p2.options.candidates
      [carol_pick, carol_keep] = carol_hand
      carol_pick_entity = s2.objects[carol_pick].entity_id
      carol_keep_entity = s2.objects[carol_keep].entity_id

      # Stage 0 (before first answer): Bob current, Carol waiting.
      stage0_libs =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s1, :alice, seed)

          assert zone_identities(sampled, {:hand, :bob}) == bob_identities
          assert zone_identities(sampled, {:hand, :carol}) == carol_identities
          assert sampled.pending_prompt.options.revealed_hand == bob_hand
          assert sampled.pending_prompt.options.candidates == bob_cands

          {:awaiting_input, :alice, next_p2, next_s2, _} =
            Engine.handle_action(
              sampled,
              :alice,
              {:respond, sampled.pending_prompt.id, [bob_pick]}
            )

          assert next_p2.options.revealed_hand == carol_hand
          assert next_p2.options.candidates == carol_cands

          assert next_p2.options.earlier_choices == [
                   %{player_id: :alice, choice: %{victim_id: :bob, object_id: bob_pick}}
                 ]

          assert {:ok, done, _} =
                   Engine.handle_action(next_s2, :alice, {:respond, next_p2.id, [carol_pick]})

          assert done.pending_prompt == nil
          assert bob_pick_entity in zone_entities(done, {:graveyard, :bob})
          assert carol_pick_entity in zone_entities(done, {:graveyard, :carol})
          assert zone_entities(done, {:hand, :bob}) == [bob_keep_entity]
          assert zone_entities(done, {:hand, :carol}) == [carol_keep_entity]
          assert length(Zones.ids(done, {:hand, :alice})) == 2
          assert length(Zones.ids(done, {:graveyard, :bob})) == 3
          assert length(Zones.ids(done, {:graveyard, :carol})) == 3

          Map.new([:alice, :bob, :carol], &{&1, Zones.ids(sampled, {:library, &1})})
        end

      for pid <- [:alice, :bob, :carol] do
        distinct_libs = stage0_libs |> Enum.map(& &1[pid]) |> Enum.uniq()

        assert length(distinct_libs) > 1,
               "expected #{pid}'s library to remain exchangeable at stage 0"
      end

      # Stage 1 (after first answer): Bob answered, Carol current.
      stage1_libs =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s2, :alice, seed)

          assert zone_identities(sampled, {:hand, :bob}) == bob_identities
          assert zone_identities(sampled, {:hand, :carol}) == carol_identities
          assert sampled.objects[bob_pick].zone == {:hand, :bob}
          assert sampled.objects[bob_pick].entity_id == bob_pick_entity
          assert sampled.pending_prompt.options.revealed_hand == carol_hand
          assert sampled.pending_prompt.options.candidates == carol_cands

          assert sampled.pending_prompt.options.earlier_choices == [
                   %{player_id: :alice, choice: %{victim_id: :bob, object_id: bob_pick}}
                 ]

          assert {:ok, done, _} =
                   Engine.handle_action(
                     sampled,
                     :alice,
                     {:respond, sampled.pending_prompt.id, [carol_pick]}
                   )

          assert done.pending_prompt == nil
          assert bob_pick_entity in zone_entities(done, {:graveyard, :bob})
          assert carol_pick_entity in zone_entities(done, {:graveyard, :carol})
          assert zone_entities(done, {:hand, :bob}) == [bob_keep_entity]
          assert zone_entities(done, {:hand, :carol}) == [carol_keep_entity]
          assert length(Zones.ids(done, {:hand, :alice})) == 2
          assert length(Zones.ids(done, {:graveyard, :bob})) == 3
          assert length(Zones.ids(done, {:graveyard, :carol})) == 3

          Map.new([:alice, :bob, :carol], &{&1, Zones.ids(sampled, {:library, &1})})
        end

      for pid <- [:alice, :bob, :carol] do
        distinct_libs = stage1_libs |> Enum.map(& &1[pid]) |> Enum.uniq()

        assert length(distinct_libs) > 1,
               "expected #{pid}'s library to remain exchangeable at stage 1"
      end
    end

    test "RevealHand exile variant preserves full revealed hands, offers, exiled entities, and board at both stages" do
      s0 = three_player_state(:alice)
      op = {:reveal_hand_and_choose_exile, :controller, :each_opponent, {:type, :creature}}
      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, op)

      bob_hand = Zones.ids(s1, {:hand, :bob})
      carol_hand = Zones.ids(s1, {:hand, :carol})
      bob_identities = zone_identities(s1, {:hand, :bob})
      carol_identities = zone_identities(s1, {:hand, :carol})
      bob_cands = p1.options.candidates
      [bob_pick, bob_keep] = bob_hand
      bob_pick_entity = s1.objects[bob_pick].entity_id
      bob_keep_entity = s1.objects[bob_keep].entity_id

      {:awaiting_input, :alice, p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [bob_pick]})

      carol_cands = p2.options.candidates
      [carol_pick, carol_keep] = carol_hand
      carol_pick_entity = s2.objects[carol_pick].entity_id
      carol_keep_entity = s2.objects[carol_keep].entity_id

      # Stage 0
      for seed <- 1..25 do
        {:ok, sampled} = Determinize.sample(s1, :alice, seed)
        assert zone_identities(sampled, {:hand, :bob}) == bob_identities
        assert zone_identities(sampled, {:hand, :carol}) == carol_identities
        assert sampled.pending_prompt.options.reason == :choose_reveal_exile
        assert sampled.pending_prompt.options.candidates == bob_cands

        {:awaiting_input, :alice, next_p2, next_s2, _} =
          Engine.handle_action(sampled, :alice, {:respond, sampled.pending_prompt.id, [bob_pick]})

        assert next_p2.options.revealed_hand == carol_hand
        assert next_p2.options.candidates == carol_cands

        assert {:ok, done, _} =
                 Engine.handle_action(next_s2, :alice, {:respond, next_p2.id, [carol_pick]})

        assert done.pending_prompt == nil

        assert MapSet.new(zone_entities(done, :exile)) ==
                 MapSet.new([bob_pick_entity, carol_pick_entity])

        assert zone_entities(done, {:hand, :bob}) == [bob_keep_entity]
        assert zone_entities(done, {:hand, :carol}) == [carol_keep_entity]
        assert length(Zones.ids(done, {:graveyard, :bob})) == 2
        assert length(Zones.ids(done, {:graveyard, :carol})) == 2
      end

      # Stage 1
      stage1_libs =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s2, :alice, seed)
          assert zone_identities(sampled, {:hand, :bob}) == bob_identities
          assert zone_identities(sampled, {:hand, :carol}) == carol_identities
          assert sampled.objects[bob_pick].zone == {:hand, :bob}
          assert sampled.pending_prompt.options.revealed_hand == carol_hand
          assert sampled.pending_prompt.options.candidates == carol_cands

          assert {:ok, done, _} =
                   Engine.handle_action(
                     sampled,
                     :alice,
                     {:respond, sampled.pending_prompt.id, [carol_pick]}
                   )

          assert done.pending_prompt == nil

          assert MapSet.new(zone_entities(done, :exile)) ==
                   MapSet.new([bob_pick_entity, carol_pick_entity])

          assert zone_entities(done, {:hand, :bob}) == [bob_keep_entity]
          assert zone_entities(done, {:hand, :carol}) == [carol_keep_entity]
          assert length(Zones.ids(done, {:graveyard, :bob})) == 2
          assert length(Zones.ids(done, {:graveyard, :carol})) == 2

          Map.new([:alice, :bob, :carol], &{&1, Zones.ids(sampled, {:library, &1})})
        end

      for pid <- [:alice, :bob, :carol] do
        distinct_libs = stage1_libs |> Enum.map(& &1[pid]) |> Enum.uniq()
        assert length(distinct_libs) > 1
      end
    end

    test "RevealHand handles departing victims and skipped victims while preserving surviving reveals" do
      s0 = three_player_state(:alice)

      # Case 1: Answered victim (Bob) concedes at stage 1 under the exile variant.
      exile_op = {:reveal_hand_and_choose_exile, :controller, :each_opponent, {:type, :creature}}
      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, exile_op)
      [bob_pick | _] = p1.options.candidates

      {:awaiting_input, :alice, p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [bob_pick]})

      carol_hand = Zones.ids(s2, {:hand, :carol})
      carol_identities = zone_identities(s2, {:hand, :carol})
      carol_cands = p2.options.candidates
      [carol_pick, carol_keep] = carol_hand
      carol_pick_entity = s2.objects[carol_pick].entity_id
      carol_keep_entity = s2.objects[carol_keep].entity_id

      {:awaiting_input, :alice, p2_ref, s2_bob_gone, _} =
        Engine.handle_action(s2, :bob, :concede)

      assert p2_ref.id == p2.id

      surviving_libs =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s2_bob_gone, :alice, seed)
          assert zone_identities(sampled, {:hand, :carol}) == carol_identities
          assert sampled.pending_prompt.options.revealed_hand == carol_hand
          assert sampled.pending_prompt.options.candidates == carol_cands

          assert {:ok, done, _} =
                   Engine.handle_action(
                     sampled,
                     :alice,
                     {:respond, sampled.pending_prompt.id, [carol_pick]}
                   )

          assert done.pending_prompt == nil
          assert zone_entities(done, :exile) == [carol_pick_entity]
          assert zone_entities(done, {:hand, :carol}) == [carol_keep_entity]

          Map.new([:alice, :carol], &{&1, Zones.ids(sampled, {:library, &1})})
        end

      for pid <- [:alice, :carol] do
        distinct_libs = surviving_libs |> Enum.map(& &1[pid]) |> Enum.uniq()
        assert length(distinct_libs) > 1
      end

      # Case 2: Waiting victim (Carol) concedes at stage 0 under the discard variant.
      discard_op =
        {:reveal_hand_and_choose_discard, :controller, :each_opponent, {:type, :creature}}

      {:awaiting_input, :alice, dp1, ds1, _} = start_op(s0, discard_op)
      bob_hand = Zones.ids(ds1, {:hand, :bob})
      bob_identities = zone_identities(ds1, {:hand, :bob})
      [d_bob_pick, d_bob_keep] = bob_hand
      d_bob_pick_entity = ds1.objects[d_bob_pick].entity_id
      d_bob_keep_entity = ds1.objects[d_bob_keep].entity_id

      {:awaiting_input, :alice, dp1_ref, ds1_carol_gone, _} =
        Engine.handle_action(ds1, :carol, :concede)

      assert dp1_ref.id == dp1.id

      for seed <- 1..25 do
        {:ok, sampled} = Determinize.sample(ds1_carol_gone, :alice, seed)
        assert zone_identities(sampled, {:hand, :bob}) == bob_identities
        assert sampled.pending_prompt.options.revealed_hand == bob_hand

        assert {:ok, done, _} =
                 Engine.handle_action(
                   sampled,
                   :alice,
                   {:respond, sampled.pending_prompt.id, [d_bob_pick]}
                 )

        assert done.pending_prompt == nil
        assert d_bob_pick_entity in zone_entities(done, {:graveyard, :bob})
        assert zone_entities(done, {:hand, :bob}) == [d_bob_keep_entity]
      end

      # Case 3: Skipped victim (Bob has no creatures, only artifacts) keeps revealed hand intact.
      non_creature_bob =
        Enum.reduce(Zones.ids(s0, {:hand, :bob}), s0, fn oid, acc ->
          put_in(acc.objects[oid].base, card("BobRelic#{oid}", [:artifact]))
        end)

      {:awaiting_input, :alice, sp1, ss1, _} = start_op(non_creature_bob, discard_op)
      assert sp1.options.revealed_hand == Zones.ids(ss1, {:hand, :carol})
      skipped_bob_identities = zone_identities(ss1, {:hand, :bob})

      for seed <- 1..25 do
        {:ok, sampled} = Determinize.sample(ss1, :alice, seed)
        assert zone_identities(sampled, {:hand, :bob}) == skipped_bob_identities
        assert zone_identities(sampled, {:hand, :carol}) == zone_identities(ss1, {:hand, :carol})
      end

      # Case 4: Current victim (Bob) concedes at stage 0, auto-advancing to Carol.
      {:awaiting_input, :alice, cp1, cs1, _} = start_op(s0, exile_op)
      c_carol_hand = Zones.ids(cs1, {:hand, :carol})
      c_carol_identities = zone_identities(cs1, {:hand, :carol})
      [c_carol_pick, c_carol_keep] = c_carol_hand
      c_carol_pick_entity = cs1.objects[c_carol_pick].entity_id
      c_carol_keep_entity = cs1.objects[c_carol_keep].entity_id

      {:awaiting_input, :alice, cp_carol, cs_bob_gone, _} =
        Engine.handle_action(cs1, :bob, :concede)

      assert cp_carol.id != cp1.id or cp_carol.options.revealed_hand == c_carol_hand
      assert cp_carol.options.revealed_hand == c_carol_hand

      for seed <- 1..25 do
        {:ok, sampled} = Determinize.sample(cs_bob_gone, :alice, seed)
        assert zone_identities(sampled, {:hand, :carol}) == c_carol_identities

        assert {:ok, done, _} =
                 Engine.handle_action(
                   sampled,
                   :alice,
                   {:respond, sampled.pending_prompt.id, [c_carol_pick]}
                 )

        assert done.pending_prompt == nil
        assert zone_entities(done, :exile) == [c_carol_pick_entity]
        assert zone_entities(done, {:hand, :carol}) == [c_carol_keep_entity]
      end
    end

    test "LookTopAndPick with reveal_all? preserves revealed top cards in position, offers, entities, and board at both stages while keeping unrelated hidden cards exchangeable" do
      # Four-card libraries ensure even the viewer's own deeper library has 2+ exchangeable slots.
      s0 = four_card_library_state()

      op =
        {:look_top_and_pick, :each_player, 2, {:type, :creature},
         %{
           max: 1,
           up_to?: true,
           reveal_all?: true,
           destination: :hand,
           rest_destination: :graveyard
         }}

      {:awaiting_input, :alice, p_alice, s1, _} = start_op(s0, op)

      orig_top =
        Map.new([:alice, :bob, :carol], fn pid ->
          top2 = Enum.take(Zones.ids(s1, {:library, pid}), 2)

          identities =
            Enum.map(top2, fn oid ->
              obj = s1.objects[oid]
              {oid, obj.entity_id, obj.base.name, obj.zone}
            end)

          {pid, %{ids: top2, identities: identities}}
        end)

      [a_pick, a_rest] = orig_top[:alice].ids
      [b_pick, b_rest] = orig_top[:bob].ids
      [c_pick, c_rest] = orig_top[:carol].ids

      picked_entity = %{
        alice: s1.objects[a_pick].entity_id,
        bob: s1.objects[b_pick].entity_id,
        carol: s1.objects[c_pick].entity_id
      }

      rest_entity = %{
        alice: s1.objects[a_rest].entity_id,
        bob: s1.objects[b_rest].entity_id,
        carol: s1.objects[c_rest].entity_id
      }

      {:awaiting_input, :bob, _p_bob, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p_alice.id, [a_pick]})

      # Stage 0 (before Alice answers): Alice current, Bob & Carol waiting.
      stage0_hidden =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s1, :alice, seed)

          for pid <- [:alice, :bob, :carol] do
            top2 = Enum.take(Zones.ids(sampled, {:library, pid}), 2)
            assert top2 == orig_top[pid].ids

            actual_ids =
              Enum.map(top2, fn oid ->
                obj = sampled.objects[oid]
                {oid, obj.entity_id, obj.base.name, obj.zone}
              end)

            assert actual_ids == orig_top[pid].identities
          end

          assert sampled.pending_prompt.options.cards == orig_top[:alice].ids
          assert sampled.pending_prompt.options.candidates == orig_top[:alice].ids

          {:awaiting_input, :bob, next_p_bob, next_s2, _} =
            Engine.handle_action(
              sampled,
              :alice,
              {:respond, sampled.pending_prompt.id, [a_pick]}
            )

          assert next_p_bob.options.cards == orig_top[:bob].ids
          assert next_p_bob.options.candidates == orig_top[:bob].ids
          assert next_p_bob.options.earlier_choices == [%{player_id: :alice, choice: [a_pick]}]

          {:awaiting_input, :carol, next_p_carol, next_s3, _} =
            Engine.handle_action(next_s2, :bob, {:respond, next_p_bob.id, [b_pick]})

          assert next_p_carol.options.cards == orig_top[:carol].ids
          assert next_p_carol.options.candidates == orig_top[:carol].ids

          assert next_p_carol.options.earlier_choices == [
                   %{player_id: :alice, choice: [a_pick]},
                   %{player_id: :bob, choice: [b_pick]}
                 ]

          assert {:ok, done, _} =
                   Engine.handle_action(next_s3, :carol, {:respond, next_p_carol.id, [c_pick]})

          assert done.pending_prompt == nil

          for pid <- [:alice, :bob, :carol] do
            assert picked_entity[pid] in zone_entities(done, {:hand, pid})
            assert rest_entity[pid] in zone_entities(done, {:graveyard, pid})
            refute picked_entity[pid] in zone_entities(done, {:library, pid})
            refute rest_entity[pid] in zone_entities(done, {:library, pid})
            assert length(Zones.ids(done, {:hand, pid})) == 3
            assert length(Zones.ids(done, {:graveyard, pid})) == 3
            assert length(Zones.ids(done, {:library, pid})) == 2
          end

          %{
            alice_deep: Enum.drop(Zones.ids(sampled, {:library, :alice}), 2),
            bob_hidden:
              Zones.ids(sampled, {:hand, :bob}) ++
                Enum.drop(Zones.ids(sampled, {:library, :bob}), 2),
            carol_hidden:
              Zones.ids(sampled, {:hand, :carol}) ++
                Enum.drop(Zones.ids(sampled, {:library, :carol}), 2)
          }
        end

      for key <- [:alice_deep, :bob_hidden, :carol_hidden] do
        distinct = stage0_hidden |> Enum.map(& &1[key]) |> Enum.uniq()
        assert length(distinct) > 1, "expected #{key} to remain exchangeable at stage 0"
      end

      # Stage 1 (after Alice picked a_pick): Alice answered, Bob current, Carol waiting.
      stage1_hidden =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s2, :bob, seed)

          for pid <- [:alice, :bob, :carol] do
            top2 = Enum.take(Zones.ids(sampled, {:library, pid}), 2)
            assert top2 == orig_top[pid].ids

            actual_ids =
              Enum.map(top2, fn oid ->
                obj = sampled.objects[oid]
                {oid, obj.entity_id, obj.base.name, obj.zone}
              end)

            assert actual_ids == orig_top[pid].identities
          end

          assert sampled.objects[a_pick].zone == {:library, :alice}
          assert sampled.objects[a_rest].zone == {:library, :alice}
          assert sampled.pending_prompt.options.cards == orig_top[:bob].ids
          assert sampled.pending_prompt.options.candidates == orig_top[:bob].ids

          assert sampled.pending_prompt.options.earlier_choices == [
                   %{player_id: :alice, choice: [a_pick]}
                 ]

          {:awaiting_input, :carol, next_p_carol, next_s3, _} =
            Engine.handle_action(sampled, :bob, {:respond, sampled.pending_prompt.id, [b_pick]})

          assert next_p_carol.options.cards == orig_top[:carol].ids
          assert next_p_carol.options.candidates == orig_top[:carol].ids

          assert next_p_carol.options.earlier_choices == [
                   %{player_id: :alice, choice: [a_pick]},
                   %{player_id: :bob, choice: [b_pick]}
                 ]

          assert {:ok, done, _} =
                   Engine.handle_action(next_s3, :carol, {:respond, next_p_carol.id, [c_pick]})

          assert done.pending_prompt == nil

          for pid <- [:alice, :bob, :carol] do
            assert picked_entity[pid] in zone_entities(done, {:hand, pid})
            assert rest_entity[pid] in zone_entities(done, {:graveyard, pid})
            refute picked_entity[pid] in zone_entities(done, {:library, pid})
            refute rest_entity[pid] in zone_entities(done, {:library, pid})
            assert length(Zones.ids(done, {:hand, pid})) == 3
            assert length(Zones.ids(done, {:graveyard, pid})) == 3
            assert length(Zones.ids(done, {:library, pid})) == 2
          end

          %{
            alice_hidden:
              Zones.ids(sampled, {:hand, :alice}) ++
                Enum.drop(Zones.ids(sampled, {:library, :alice}), 2),
            bob_deep: Enum.drop(Zones.ids(sampled, {:library, :bob}), 2),
            carol_hidden:
              Zones.ids(sampled, {:hand, :carol}) ++
                Enum.drop(Zones.ids(sampled, {:library, :carol}), 2)
          }
        end

      for key <- [:alice_hidden, :bob_deep, :carol_hidden] do
        distinct = stage1_hidden |> Enum.map(& &1[key]) |> Enum.uniq()
        assert length(distinct) > 1, "expected #{key} to remain exchangeable at stage 1"
      end
    end

    test "private Scry and Surveil do not pin other seats and complete accurately against sampled slots" do
      for {op, bucket} <- [
            {{:scry, :each_player, 2}, :bottom},
            {{:surveil, :each_player, 2}, :graveyard}
          ] do
        s0 = three_player_state(:alice)
        {:awaiting_input, :alice, p1, s1, _} = start_op(s0, op)
        orig_alice_top = Enum.take(Zones.ids(s1, {:library, :alice}), 2)
        orig_bob_top = Enum.take(Zones.ids(s1, {:library, :bob}), 2)
        orig_carol_top = Enum.take(Zones.ids(s1, {:library, :carol}), 2)

        sampled_tops =
          for seed <- 1..25 do
            {:ok, sampled} = Determinize.sample(s1, :alice, seed)

            # Viewer's own looked cards stay pinned.
            assert Enum.take(Zones.ids(sampled, {:library, :alice}), 2) == orig_alice_top
            assert sampled.pending_prompt.options.cards == orig_alice_top

            [a0, a1, a2] = Zones.ids(sampled, {:library, :alice})
            [b0, b1, b2] = Zones.ids(sampled, {:library, :bob})
            [c0, c1, c2] = Zones.ids(sampled, {:library, :carol})

            {:awaiting_input, :bob, p_bob, s2, _} =
              Engine.handle_action(
                sampled,
                :alice,
                {:respond, sampled.pending_prompt.id, %{bucket => [a0], top: [a1]}}
              )

            assert p_bob.options.cards == [b0, b1]

            {:awaiting_input, :carol, p_carol, s3, _} =
              Engine.handle_action(
                s2,
                :bob,
                {:respond, p_bob.id, %{bucket => [b0], top: [b1]}}
              )

            assert p_carol.options.cards == [c0, c1]

            assert {:ok, done, _} =
                     Engine.handle_action(
                       s3,
                       :carol,
                       {:respond, p_carol.id, %{bucket => [c0], top: [c1]}}
                     )

            assert done.pending_prompt == nil

            for {pid, [x0, x1, x2]} <- [
                  alice: [a0, a1, a2],
                  bob: [b0, b1, b2],
                  carol: [c0, c1, c2]
                ] do
              x0_entity = sampled.objects[x0].entity_id

              if bucket == :bottom do
                assert Zones.ids(done, {:library, pid}) == [x1, x2, x0]
              else
                assert Zones.ids(done, {:library, pid}) == [x1, x2]
                assert x0_entity in zone_entities(done, {:graveyard, pid})
              end
            end

            {[b0, b1], [c0, c1]}
          end

        bob_differs? = Enum.any?(sampled_tops, fn {b_top, _} -> b_top != orig_bob_top end)
        carol_differs? = Enum.any?(sampled_tops, fn {_, c_top} -> c_top != orig_carol_top end)

        assert bob_differs?,
               "expected other seat :bob private #{inspect(op)} plan not to be pinned"

        assert carol_differs?,
               "expected other seat :carol private #{inspect(op)} plan not to be pinned"

        # After Alice answers, hidden answer must still refuse determinization.
        [a0, a1] = p1.options.cards

        {:awaiting_input, :bob, _p2, s2, _} =
          Engine.handle_action(s1, :alice, {:respond, p1.id, %{bucket => [a0], top: [a1]}})

        assert {:error, :batched_private_choices} = Determinize.sample(s2, :bob, 1)
      end
    end

    test "EachPlayer.determinize_prompt fails closed if moves touch any pinned public-reveal card" do
      s0 = three_player_state(:alice)

      {:awaiting_input, :alice, rp, rs, _} =
        start_op(
          s0,
          {:reveal_hand_and_choose_discard, :controller, :each_opponent, {:type, :creature}}
        )

      [carol_hand_card | _] = Zones.ids(rs, {:hand, :carol})
      [carol_lib_card | _] = Zones.ids(rs, {:library, :carol})

      assert {:error, :incompatible_checkpoint} =
               EachPlayer.determinize_prompt(rs, rp, %{
                 carol_hand_card => carol_lib_card,
                 carol_lib_card => carol_hand_card
               })

      {:awaiting_input, :alice, lp, ls, _} =
        start_op(
          s0,
          {:look_top_and_pick, :each_player, 2, {:type, :creature},
           %{
             max: 1,
             up_to?: true,
             reveal_all?: true,
             destination: :hand,
             rest_destination: :graveyard
           }}
        )

      [bob_top_card | _] = Zones.ids(ls, {:library, :bob})
      [bob_hand_card | _] = Zones.ids(ls, {:hand, :bob})

      assert {:error, :incompatible_checkpoint} =
               EachPlayer.determinize_prompt(ls, lp, %{
                 bob_top_card => bob_hand_card,
                 bob_hand_card => bob_top_card
               })
    end

    test "one chooser privately picking across two opponent libraries refuses simulation at both stages" do
      s0 = three_player_state(:alice)

      op =
        {:look_top_and_pick, :controller, 2, {:type, :creature},
         %{
           library_owner: :each_opponent,
           max: 1,
           up_to?: true,
           reveal_all?: false,
           destination: :hand,
           rest_destination: :graveyard
         }}

      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, op)

      assert {EachPlayer, :handle_answer, %{question: EachPlayer.LookTopAndPick}} =
               p1.continuation

      # Stage 0: Alice holds Bob's prompt while Carol's private top cards wait for Alice.
      for seed <- 1..25 do
        assert {:error, :batched_private_choices} = Determinize.sample(s1, :alice, seed)
      end

      # Stage 1: After Alice answers Bob, Alice holds Carol's prompt with a private answer recorded.
      {:awaiting_input, :alice, _p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [hd(p1.options.candidates)]})

      for seed <- 1..10 do
        assert {:error, :batched_private_choices} = Determinize.sample(s2, :alice, seed)
      end
    end

    test "one chooser privately ordering across two opponent libraries refuses simulation at both stages" do
      s0 = three_player_state(:alice)

      op =
        {:look_top_and_pick, :controller, 2, {:type, :creature},
         %{
           library_owner: :each_opponent,
           max: 0,
           up_to?: true,
           reveal_all?: false,
           destination: :hand,
           rest_destination: :bottom_any_order
         }}

      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, op)
      assert p1.kind == :order_library_cards

      assert {EachPlayer, :handle_answer, %{question: EachPlayer.OrderLibraryCards}} =
               p1.continuation

      # Stage 0: Alice holds Bob's ordering prompt while Carol's private order plan waits for Alice.
      for seed <- 1..25 do
        assert {:error, :batched_private_choices} = Determinize.sample(s1, :alice, seed)
      end

      # Stage 1: After Alice orders Bob's cards, Alice holds Carol's ordering prompt.
      {:awaiting_input, :alice, _p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, Enum.reverse(p1.options.cards)})

      for seed <- 1..10 do
        assert {:error, :batched_private_choices} = Determinize.sample(s2, :alice, seed)
      end
    end

    test "one chooser publicly picking across two opponent libraries and single-library private controls still simulate cleanly" do
      s0 = four_card_library_state()

      public_op =
        {:look_top_and_pick, :controller, 2, {:type, :creature},
         %{
           library_owner: :each_opponent,
           max: 1,
           up_to?: true,
           reveal_all?: true,
           destination: :hand,
           rest_destination: :graveyard
         }}

      {:awaiting_input, :alice, p1, s1, _} = start_op(s0, public_op)
      bob_top = Enum.take(Zones.ids(s1, {:library, :bob}), 2)
      carol_top = Enum.take(Zones.ids(s1, {:library, :carol}), 2)
      [b_pick, b_rest] = bob_top
      [c_pick, c_rest] = carol_top
      b_pick_entity = s1.objects[b_pick].entity_id
      b_rest_entity = s1.objects[b_rest].entity_id
      c_pick_entity = s1.objects[c_pick].entity_id
      c_rest_entity = s1.objects[c_rest].entity_id

      {:awaiting_input, :alice, _p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [b_pick]})

      # Stage 0 (public pick control): both opponent libraries keep top 2 intact; unrelated hidden slots remain exchangeable.
      stage0_hidden =
        for seed <- 1..25 do
          {:ok, sampled} = Determinize.sample(s1, :alice, seed)
          assert Enum.take(Zones.ids(sampled, {:library, :bob}), 2) == bob_top
          assert Enum.take(Zones.ids(sampled, {:library, :carol}), 2) == carol_top
          assert sampled.pending_prompt.options.cards == bob_top

          {:awaiting_input, :alice, next_p, next_s, _} =
            Engine.handle_action(sampled, :alice, {:respond, sampled.pending_prompt.id, [b_pick]})

          assert next_p.options.cards == carol_top
          assert next_p.options.candidates == carol_top
          refute Enum.any?(next_p.options.cards, &(&1 in Zones.ids(sampled, {:hand, :carol})))
          assert next_p.options.earlier_choices == [%{player_id: :alice, choice: [b_pick]}]

          assert {:ok, done, _} =
                   Engine.handle_action(next_s, :alice, {:respond, next_p.id, [c_pick]})

          assert done.pending_prompt == nil
          # CR 400.3: A card moving to hand goes to its owner's hand.
          assert b_pick_entity in zone_entities(done, {:hand, :bob})
          assert c_pick_entity in zone_entities(done, {:hand, :carol})
          assert b_rest_entity in zone_entities(done, {:graveyard, :bob})
          assert c_rest_entity in zone_entities(done, {:graveyard, :carol})
          assert length(Zones.ids(done, {:hand, :alice})) == 2
          assert length(Zones.ids(done, {:hand, :bob})) == 3
          assert length(Zones.ids(done, {:hand, :carol})) == 3
          assert length(Zones.ids(done, {:library, :bob})) == 2
          assert length(Zones.ids(done, {:library, :carol})) == 2

          %{
            alice_lib: Zones.ids(sampled, {:library, :alice}),
            bob_hidden:
              Zones.ids(sampled, {:hand, :bob}) ++
                Enum.drop(Zones.ids(sampled, {:library, :bob}), 2),
            carol_hidden:
              Zones.ids(sampled, {:hand, :carol}) ++
                Enum.drop(Zones.ids(sampled, {:library, :carol}), 2)
          }
        end

      for key <- [:alice_lib, :bob_hidden, :carol_hidden] do
        assert length(stage0_hidden |> Enum.map(& &1[key]) |> Enum.uniq()) > 1
      end

      # Stage 1 (public pick control after Bob pick): Bob's chosen/unpicked top cards stay in Bob's library.
      for seed <- 1..25 do
        {:ok, sampled} = Determinize.sample(s2, :alice, seed)
        assert Enum.take(Zones.ids(sampled, {:library, :bob}), 2) == bob_top
        assert Enum.take(Zones.ids(sampled, {:library, :carol}), 2) == carol_top
        assert sampled.objects[b_pick].zone == {:library, :bob}
        assert sampled.pending_prompt.options.cards == carol_top

        assert {:ok, done, _} =
                 Engine.handle_action(
                   sampled,
                   :alice,
                   {:respond, sampled.pending_prompt.id, [c_pick]}
                 )

        assert done.pending_prompt == nil
        assert b_pick_entity in zone_entities(done, {:hand, :bob})
        assert c_pick_entity in zone_entities(done, {:hand, :carol})
        assert b_rest_entity in zone_entities(done, {:graveyard, :bob})
        assert c_rest_entity in zone_entities(done, {:graveyard, :carol})
        assert length(Zones.ids(done, {:hand, :bob})) == 3
        assert length(Zones.ids(done, {:hand, :carol})) == 3
      end

      # Single-item private controls (waiting == []) must continue to simulate cleanly.
      single_pick_op =
        {:look_top_and_pick, :controller, 2, {:type, :creature},
         %{
           max: 1,
           up_to?: true,
           reveal_all?: false,
           destination: :hand,
           rest_destination: :graveyard
         }}

      {:awaiting_input, :alice, sp, ss, _} = start_op(s0, single_pick_op)
      [sa0, sa1] = Enum.take(Zones.ids(ss, {:library, :alice}), 2)
      {:ok, sampled_sp} = Determinize.sample(ss, :alice, 1)
      assert Enum.take(Zones.ids(sampled_sp, {:library, :alice}), 2) == [sa0, sa1]

      assert {:ok, done_sp, _} =
               Engine.handle_action(sampled_sp, :alice, {:respond, sp.id, [sa0]})

      assert ss.objects[sa0].entity_id in zone_entities(done_sp, {:hand, :alice})
      assert ss.objects[sa1].entity_id in zone_entities(done_sp, {:graveyard, :alice})

      single_order_op =
        {:look_top_and_pick, :controller, 2, {:type, :creature},
         %{
           max: 0,
           up_to?: true,
           reveal_all?: false,
           destination: :hand,
           rest_destination: :bottom_any_order
         }}

      {:awaiting_input, :alice, so, sos, _} = start_op(s0, single_order_op)
      assert so.kind == :order_library_cards
      {:ok, sampled_so} = Determinize.sample(sos, :alice, 1)
      [oa0, oa1, oa2, oa3] = Zones.ids(sampled_so, {:library, :alice})
      assert [oa0, oa1] == Enum.take(Zones.ids(sos, {:library, :alice}), 2)

      assert {:ok, done_so, _} =
               Engine.handle_action(sampled_so, :alice, {:respond, so.id, [oa1, oa0]})

      assert Zones.ids(done_so, {:library, :alice}) == [oa2, oa3, oa1, oa0]
    end
  end
end
