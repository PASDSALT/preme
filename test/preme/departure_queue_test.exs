defmodule Preme.DepartureQueueTest do
  use ExUnit.Case, async: true
  alias Preme.{Combat, CombatState, Engine, EventPipeline, Events, Prompt}
  alias Preme.Effects.{EachPlayer, LibraryActions, VM}
  import Preme.Test.Vintage

  setup do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c, :d],
        active_player_id: :a,
        step: :precombat_main,
        players: %{
          a: %{battlefield: [entry("Bear Cub")], hand: [entry("Valgavoth's Lair")]},
          b: %{hand: [entry("Bear Cub")]},
          c: %{library: [entry("Bear Cub")]},
          d: %{}
        }
      })

    # A resumed queue can include an earlier loss as well as today's concession.
    lost =
      state
      |> put_in([Access.key(:players), :c, Access.key(:lost?)], true)
      |> put_in([Access.key(:players), :d, Access.key(:lost?)], true)

    %{state: state, lost: lost}
  end

  defp prompt(pid, owner, handler, meta) do
    %Prompt{
      id: 1,
      player_id: pid,
      kind: :choose_objects,
      options: %{},
      message: "",
      continuation: {owner, handler, meta}
    }
  end

  test "reveal-discard and pile prompts skip lost participants, including prior losses", %{
    lost: s
  } do
    # Pile prompt on LibraryActions
    pile_meta = %{
      pile_acc: %{pending_moves: []},
      chooser_id: :b,
      rest_choosers: [:c, :d],
      frames: [],
      ctx: %{controller_id: :a},
      env: %{},
      on_complete: nil
    }

    p = prompt(:a, LibraryActions, :handle_choose_pile, pile_meta)

    assert {:awaiting_input, :a, updated, _, _} =
             LibraryActions.handle_other_player_departed(
               s,
               p,
               :handle_choose_pile,
               {:d, pile_meta},
               []
             )

    {_, _, next} = updated.continuation
    assert next.rest_choosers == []
    departed = Map.put(next, :chooser_id, :c)

    assert {:ok, %{pending_prompt: nil}, _} =
             LibraryActions.handle_other_player_departed(
               s,
               p,
               :handle_choose_pile,
               {:d, departed},
               []
             )

    # Reveal-hand prompt on EachPlayer.RevealHand
    reveal_meta = %{
      question: EachPlayer.RevealHand,
      current: {:a, :b},
      waiting: [{:a, :c}, {:a, :d}],
      answers: [],
      params: %{pred: :card, hand_action: :reveal_hand_and_choose_discard},
      frames: [],
      ctx: %{controller_id: :a},
      env: %{},
      on_complete: nil
    }

    rp = prompt(:a, EachPlayer, :handle_answer, reveal_meta)

    assert {:awaiting_input, :a, updated_rp, paused_rp, _} =
             EachPlayer.handle_other_player_departed(
               s,
               rp,
               :handle_answer,
               {:d, reveal_meta},
               []
             )

    [cub] = updated_rp.options.candidates

    assert {:ok, %{pending_prompt: nil}, _} =
             Engine.handle_action(paused_rp, :a, {:respond, updated_rp.id, [cub]})

    departed_reveal = %{reveal_meta | current: {:a, :c}}

    assert {:ok, %{pending_prompt: nil}, _} =
             EachPlayer.handle_other_player_departed(
               s,
               rp,
               :handle_answer,
               {:d, departed_reveal},
               []
             )
  end

  test "block declaration keeps only live defenders in its continuation", %{lost: s} do
    [bear] = s.zones.battlefield
    combat = %CombatState{attackers: %{bear => {:player, :b}}, attacker_defenders: %{bear => :b}}
    meta = %{def_pid: :b, remaining: [:c, :d]}
    p = %{prompt(:b, Combat, :handle_declare_blockers, meta) | kind: :declare_blockers}

    assert {:awaiting_input, :b, updated, _, _} =
             Combat.handle_other_player_departed(
               %{s | combat: combat},
               p,
               :handle_declare_blockers,
               {:d, meta},
               []
             )

    assert {Combat, :handle_declare_blockers, %{remaining: []}} = updated.continuation
  end

  test "a resumed look cannot move cards from a lost library owner's library", %{lost: s} do
    pick = %{player_id: :a, library_owner_id: :c, chosen: [], looked: s.zones[{:library, :c}]}

    meta = %{
      live_picks: [pick],
      rest_dest: :graveyard,
      dest: :hand,
      frames: [],
      ctx: %{controller_id: :a},
      env: %{},
      on_complete: nil
    }

    assert {:ok, ^s, []} = LibraryActions.after_look_pick_chosen_moves(s, meta, [], [])
  end

  test "cascade stops before exiling the lost caster's next card", %{lost: s} do
    meta = %{
      pid: :c,
      spell_mv: 4,
      exiled_oids: [],
      frames: [],
      ctx: %{controller_id: :c},
      env: %{},
      on_complete: nil
    }

    assert {:ok, ^s, []} = VM.resume_cascade_exile_step(s, meta, [], [])
  end

  def done(s, _, evs), do: {:ok, s, evs}

  # Resume a real paused replacement plan as a derived batch. Ordinary damage
  # sub-batches do not currently generate moves, and draws rarely generate losses.
  defp resume_batch(s, extra, draw?) do
    [oid] = s.zones[{:hand, :a}]

    move = %Events.MoveZone{
      object_id: oid,
      controller_id: :a,
      to: :battlefield,
      reason: :effect,
      position: :bottom
    }

    {:awaiting_input, :a, p, paused, _} =
      EventPipeline.apply_all_and_continue(s, [move | extra], {__MODULE__, :done, %{}}, [])

    {_, _, ctx} = p.continuation
    ctx = Map.put(ctx, :batch, EventPipeline.Batch.new(s, %{}, [], [], 456))

    ctx =
      if draw?,
        do: Map.put(ctx, :draw_completion, %Events.DrawCard{player_id: :a, object_id: oid}),
        else: ctx

    EventPipeline.handle_replacement_choice(paused, p, :red, ctx)
  end

  test "ordinary sub-batch moves carry the parent batch id", %{state: s} do
    assert {:ok, final, events} = resume_batch(s, [], false)

    assert [%Events.MoveZone{batch_id: 456, new_object_id: oid}] =
             Enum.filter(events, &is_struct(&1, Events.MoveZone))

    assert final.objects[oid].meta.move_batch_id == 456
  end

  test "a loss during a draw sub-batch ends the game", %{lost: s} do
    assert {:ok, final, events} =
             resume_batch(s, [%Events.PlayerLost{player_id: :b, reason: :effect}], true)

    assert final.outcome == {:win, :a}

    assert [%Events.GameEnded{outcome: {:win, :a}}] =
             Enum.filter(events, &is_struct(&1, Events.GameEnded))
  end
end
