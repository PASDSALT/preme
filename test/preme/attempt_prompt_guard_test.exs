defmodule Preme.AttemptPromptGuardTest do
  @moduledoc """
  Regression suite for execution-boundary prompt identity, seat, and payment-kind
  guards in `Preme.Playtest.Attempt` and `Preme.Prompt.PaymentSpec`.

  Covers S21 (stale prompt ID against a second live prompt of the same kind),
  ordinary payments, optional-X payments, wrong player, no prompt, stale
  responses, malformed actions, CR 734.1 rollback interactions, zero mutation on
  rejection, and backward compatibility for omitted identity and v4 replay.
  """
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    CardStore,
    Effects.VM,
    Engine,
    Events,
    ManaCost,
    PaymentPlanner,
    Prompt
  }

  alias Preme.Playtest.{Attempt, Reproducer, Session}

  @moduletag :tmp_dir

  defp card(name, opts) do
    mc = Keyword.get(opts, :mana_cost, %{})
    mv = Keyword.get(opts, :mana_value, if(is_map(mc), do: ManaCost.mana_value(mc), else: 0))

    %CardDefinition{
      oracle_id: "guard-#{name}",
      name: name,
      layout: "normal",
      mana_cost: mc,
      mana_value: mv,
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: Keyword.get(opts, :power),
      toughness: Keyword.get(opts, :toughness),
      loyalty: nil,
      station_pt: nil,
      abilities: Keyword.get(opts, :abilities, []),
      faces: [],
      supported?: true
    }
  end

  defp basic_land(name, subtype),
    do: card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])

  defp synthetic_tomb do
    card("Synthetic Tomb",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 2}, {:deal_damage, :controller, 2}]},
          text: "{T}: Add {C}{C}. Synthetic Tomb deals 2 damage to you."
        }
      ]
    )
  end

  defp gain_sorcery(name, cost) do
    card(name,
      types: [:sorcery],
      mana_cost: cost,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect: {:change_life, :gain, :controller, 3}
        }
      ]
    )
  end

  defp setup_state(p1_opts, p2_opts \\ %{}) do
    {:ok, gs, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: Map.merge(%{name: "Alice", life: 20}, p1_opts),
          bob: Map.merge(%{name: "Bob", life: 20}, p2_opts)
        }
      })

    {gs, labels}
  end

  defp oid(state, labels, label),
    do: Preme.Projection.omniscient(state).entity_to_object[labels[label]]

  defp open_optional_x(state, pid, costs \\ [{:mana, %{X: 1}}]) do
    {:awaiting_input, ^pid, %Prompt{kind: :pay_optional_cost} = prompt, next, _} =
      VM.run(
        state,
        {:may_pay_cost, :controller, costs,
         %{
           if_paid:
             {:seq,
              [{:change_life, :gain, :controller, 1}, {:change_life, :gain, :controller, :x}]},
           if_not_paid: {:change_life, :lose, :controller, 5}
         }},
        %{controller_id: pid, source_object_id: nil}
      )

    {prompt, next}
  end

  defp open_fixed_optional(state, pid, costs \\ [{:mana, %{generic: 1}}]) do
    {:awaiting_input, ^pid, %Prompt{kind: :pay_optional_cost} = prompt, next, _} =
      VM.run(
        state,
        {:may_pay_cost, :controller, costs,
         %{
           if_paid: {:change_life, :gain, :controller, 4},
           if_not_paid: {:change_life, :lose, :controller, 2}
         }},
        %{controller_id: pid, source_object_id: nil}
      )

    {prompt, next}
  end

  describe "S21: stale prompt_id against a second live prompt of the same kind" do
    test "rejects stale prompt_id on optional-X payment without effects while allowing the live prompt_id" do
      {gs, labels} =
        setup_state(%{
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :p2, card_def: basic_land("Plains", "Plains")},
            %{label: :tomb, card_def: synthetic_tomb()}
          ]
        })

      {prompt1, st1} = open_optional_x(gs, :alice)

      {:ok, st_after_decline, _} =
        Engine.handle_action(st1, :alice, {:respond, prompt1.id, false})

      {prompt2, st2} = open_optional_x(st_after_decline, :alice)

      assert prompt2.kind == prompt1.kind
      assert prompt2.id != prompt1.id

      # Stale prompt1.id against live prompt2 must fail closed before any mana taps or life changes.
      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 1, :auto}, prompt_id: prompt1.id)

      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 2, :all_sources},
                 prompt_id: prompt1.id
               )

      assert {:error, :prompt_id_mismatch} ==
               PaymentPlanner.auto_pay(st2, :alice,
                 sources: :auto,
                 x_value: 1,
                 require_optional_x?: true,
                 prompt_id: prompt1.id
               )

      # Live prompt2.id succeeds cleanly.
      assert {:ok, paid, events} =
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 1, :auto}, prompt_id: prompt2.id)

      assert paid.pending_prompt == nil
      assert paid.players.alice.life == 17
      assert Enum.count(events, &match?(%Events.TapPermanent{}, &1)) == 1
      refute paid.objects[oid(gs, labels, :tomb)].tapped?
    end

    test "rejects stale prompt_id on fixed :auto_pay_optional against a second live optional prompt" do
      {gs, _} =
        setup_state(%{
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :p2, card_def: basic_land("Plains", "Plains")}
          ]
        })

      {prompt1, st1} = open_fixed_optional(gs, :alice)
      {:ok, st_mid, _} = Engine.handle_action(st1, :alice, {:respond, prompt1.id, false})
      {prompt2, st2} = open_fixed_optional(st_mid, :alice)

      assert prompt1.id != prompt2.id

      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, :auto_pay_optional, prompt_id: prompt1.id)

      assert {:ok, paid, _} =
               Attempt.run(st2, :alice, :auto_pay_optional,
                 prompt_id: prompt2.id,
                 prompt_kind: :pay_optional_cost
               )

      assert paid.pending_prompt == nil
      assert paid.players.alice.life == 22
    end

    test "rejects stale prompt_id on ordinary :auto_pay_mana and :auto_pay_all_sources against a second live :pay_mana prompt" do
      {gs, labels} =
        setup_state(%{
          hand: [
            %{label: :s1, card_def: gain_sorcery("Sorc A", %{generic: 1})},
            %{label: :s2, card_def: gain_sorcery("Sorc B", %{generic: 1})}
          ],
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :tomb, card_def: synthetic_tomb()}
          ]
        })

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pm1, st_pm1, _} =
        Engine.handle_action(gs, :alice, {:cast_spell, oid(gs, labels, :s1)})

      # Complete first cast so the second spell cast allocates a distinct :pay_mana prompt ID.
      {:ok, st_after_s1, _} = Attempt.run(st_pm1, :alice, :auto_pay_mana, prompt_id: pm1.id)
      {:ok, st_after_p1, _} = Engine.handle_action(st_after_s1, :alice, :pass_priority)
      {:ok, st_after_res, _} = Engine.handle_action(st_after_p1, :bob, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pm2, st_pm2, _} =
        Engine.handle_action(st_after_res, :alice, {:cast_spell, oid(st_after_res, labels, :s2)})

      assert pm2.kind == :pay_mana
      assert pm2.id != pm1.id

      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st_pm2, :alice, :auto_pay_mana, prompt_id: pm1.id)

      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st_pm2, :alice, :auto_pay_all_sources, prompt_id: pm1.id)

      # Valid live prompt_id succeeds.
      assert {:ok, paid, _} =
               Attempt.run(st_pm2, :alice, :auto_pay_all_sources,
                 prompt_id: pm2.id,
                 prompt_kind: :pay_mana
               )

      assert paid.pending_prompt == nil
      assert length(paid.zones.stack) == 1
    end
  end

  describe "payment kind, seat, no-prompt, stale response, and malformed action guards" do
    test "enforces payment kind on :auto_pay_optional and explicit :prompt_kind option" do
      {gs, labels} =
        setup_state(%{
          hand: [%{label: :s1, card_def: gain_sorcery("Sorc A", %{generic: 1})}],
          battlefield: [%{label: :p1, card_def: basic_land("Plains", "Plains")}]
        })

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pm, st_pm, _} =
        Engine.handle_action(gs, :alice, {:cast_spell, oid(gs, labels, :s1)})

      # :auto_pay_optional must NEVER pay an ordinary :pay_mana prompt, even when prompt_id is omitted.
      assert {:error, :prompt_kind_mismatch} ==
               Attempt.run(st_pm, :alice, :auto_pay_optional, [])

      assert {:error, :prompt_kind_mismatch} ==
               Attempt.run(st_pm, :alice, :auto_pay_optional, prompt_id: pm.id)

      assert {:error, :prompt_kind_mismatch} ==
               Attempt.run(st_pm, :alice, :auto_pay_optional, prompt_kind: :pay_mana)

      # Explicit prompt_kind mismatch rejects ordinary payment before effects.
      assert {:error, :prompt_kind_mismatch} ==
               Attempt.run(st_pm, :alice, :auto_pay_mana, prompt_kind: :pay_optional_cost)

      assert {:error, :invalid_prompt_kind} ==
               Attempt.run(st_pm, :alice, :auto_pay_mana, prompt_kind: "pay_mana")

      # Optional-X payment rejects wrong prompt kind.
      {opt_prompt, opt_st} = open_optional_x(gs, :alice)

      assert {:error, :prompt_kind_mismatch} ==
               Attempt.run(opt_st, :alice, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: opt_prompt.id,
                 prompt_kind: :pay_mana
               )

      assert {:error, :not_optional_x_payment} ==
               Attempt.run(st_pm, :alice, {:auto_pay_optional_x, 1, :auto}, prompt_id: pm.id)
    end

    test "rejects wrong player, lost player, finished game, missing prompt, and malformed IDs" do
      {gs, _} =
        setup_state(%{battlefield: [%{label: :p1, card_def: basic_land("Plains", "Plains")}]})

      {opt_prompt, opt_st} = open_optional_x(gs, :alice)

      assert {:error, :wrong_prompt_player} ==
               Attempt.run(opt_st, :bob, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: opt_prompt.id
               )

      assert {:error, :wrong_prompt_player} ==
               Attempt.run(opt_st, :bob, :auto_pay_mana, prompt_id: opt_prompt.id)

      lost_st = put_in(opt_st.players.alice.lost?, true)

      assert {:error, :player_lost} ==
               Attempt.run(lost_st, :alice, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: opt_prompt.id
               )

      finished_st = %{opt_st | status: :finished}

      assert {:error, :game_finished} ==
               Attempt.run(finished_st, :alice, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: opt_prompt.id
               )

      # No pending prompt.
      assert {:error, :no_pending_payment} ==
               Attempt.run(gs, :alice, {:auto_pay_optional_x, 1, :auto}, prompt_id: opt_prompt.id)

      assert {:error, :no_pending_payment} ==
               Attempt.run(gs, :alice, :auto_pay_mana, prompt_id: opt_prompt.id)

      assert {:error, :no_pending_prompt} ==
               Attempt.run(gs, :alice, {:respond, false}, prompt_id: opt_prompt.id)

      # Malformed prompt_id values.
      for bad_id <- [0, -5, "1", :bad, 1.5] do
        assert {:error, :invalid_prompt_id} ==
                 Attempt.run(opt_st, :alice, {:auto_pay_optional_x, 1, :auto}, prompt_id: bad_id)

        assert {:error, :invalid_prompt_id} ==
                 Attempt.run(opt_st, :alice, :auto_pay_mana, prompt_id: bad_id)

        assert {:error, :invalid_prompt_id} ==
                 Attempt.run(opt_st, :alice, {:respond, false}, prompt_id: bad_id)
      end
    end

    test "blocks stale responses, stale manual mana activations, and malformed actions before effects" do
      {gs, labels} =
        setup_state(%{
          battlefield: [%{label: :p1, card_def: basic_land("Plains", "Plains")}]
        })

      p1_oid = oid(gs, labels, :p1)
      {prompt1, st1} = open_optional_x(gs, :alice)
      {:ok, st_mid, _} = Engine.handle_action(st1, :alice, {:respond, prompt1.id, false})
      {prompt2, st2} = open_optional_x(st_mid, :alice)

      # 2-tuple {:respond, answer} with stale opts[:prompt_id].
      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, {:respond, false}, prompt_id: prompt1.id)

      # 3-tuple {:respond, live_id, answer} with conflicting stale opts[:prompt_id].
      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, {:respond, prompt2.id, false}, prompt_id: prompt1.id)

      # 3-tuple {:respond, stale_id, answer} with omitted opts[:prompt_id].
      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, {:respond, prompt1.id, false}, [])

      # Manual mana activation carrying stale opts[:prompt_id].
      {:activate_mana_ability, ^p1_oid, mana_ab_id} =
        Enum.find(
          Engine.legal_actions(st2, :alice),
          &match?({:activate_mana_ability, ^p1_oid, _}, &1)
        )

      assert {:error, :prompt_id_mismatch} ==
               Attempt.run(st2, :alice, {:activate_mana_ability, p1_oid, mana_ab_id},
                 prompt_id: prompt1.id
               )

      assert {:ok, tapped_st, _} =
               Attempt.run(st2, :alice, {:activate_mana_ability, p1_oid, mana_ab_id},
                 prompt_id: prompt2.id
               )

      assert tapped_st.objects[p1_oid].tapped?

      # Malformed actions and non-replayable/invalid exclusions.
      assert {:error, :invalid_optional_x_action} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x}, prompt_id: prompt2.id)

      assert {:error, :invalid_x_value} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, -1, :auto}, prompt_id: prompt2.id)

      assert {:error, :invalid_source_policy} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 1, :bogus}, prompt_id: prompt2.id)

      assert {:error, :non_replayable_source_filter} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: prompt2.id,
                 source_filter: fn _, _, _ -> false end
               )

      assert {:error, :non_replayable_source_filter} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: prompt2.id,
                 source_filter: :not_a_fun
               )

      assert {:error, :invalid_exclusion} ==
               Attempt.run(st2, :alice, {:auto_pay_optional_x, 1, :auto},
                 prompt_id: prompt2.id,
                 manland_exclude_oid: "1"
               )

      # Session.run rejects non-replayable :source_filter before entering the recording path.
      owner = self()
      sess = Session.new(on_attempt: &send(owner, {:sink, &1}))

      assert_raise ArgumentError, ~r/non-replayable :source_filter/, fn ->
        Session.run(sess, st2, :alice, {:auto_pay_optional_x, 1, :auto},
          source_filter: fn _, _, _ -> false end
        )
      end

      refute_received {:sink, _}
    end
  end

  describe "rollback, session immutability on rejection, and omitted-identity replay" do
    test "stale cancel never triggers rollback, and post-rollback stale payment is rejected" do
      {gs, labels} =
        setup_state(%{
          hand: [%{label: :s1, card_def: gain_sorcery("Sorc A", %{generic: 2})}],
          battlefield: [
            %{label: :p1, card_def: basic_land("Plains", "Plains")},
            %{label: :p2, card_def: basic_land("Plains", "Plains")}
          ]
        })

      p1_oid = oid(gs, labels, :p1)
      s1_oid = oid(gs, labels, :s1)

      sess0 = Session.new()
      {{:ok, st_pm1, _}, _r1, sess1} = Session.run(sess0, gs, :alice, {:cast_spell, s1_oid})
      pm1 = st_pm1.pending_prompt
      assert pm1.kind == :pay_mana

      # Tap one Plains during the payment window.
      {:activate_mana_ability, ^p1_oid, mana_ab_id} =
        Enum.find(
          Engine.legal_actions(st_pm1, :alice),
          &match?({:activate_mana_ability, ^p1_oid, _}, &1)
        )

      {{:ok, st_tapped, _}, _r2, sess2} =
        Session.run(sess1, st_pm1, :alice, {:activate_mana_ability, p1_oid, mana_ab_id},
          prompt_id: pm1.id
        )

      assert st_tapped.objects[p1_oid].tapped?

      # Stale cancel must fail closed without rolling back or advancing session step/frames.
      {{:error, :prompt_id_mismatch}, rej_rec, sess_after_rej} =
        Session.run(sess2, st_tapped, :alice, {:respond, :cancel}, prompt_id: pm1.id + 99)

      assert rej_rec.outcome == {:error, :prompt_id_mismatch}
      assert rej_rec.step_before == sess2.step
      assert rej_rec.step_after == sess2.step
      assert sess_after_rej.step == sess2.step
      assert sess_after_rej.frames == sess2.frames
      assert st_tapped.objects[p1_oid].tapped?
      assert st_tapped.pending_prompt.id == pm1.id

      # Valid cancel rolls back the announcement cleanly (CR 734.1).
      {{:ok, st_rolled_back, cancel_events}, cancel_rec, sess3} =
        Session.run(sess_after_rej, st_tapped, :alice, {:respond, pm1.id, :cancel},
          prompt_id: pm1.id
        )

      assert Events.cancelled?(cancel_events)
      assert match?({:cancelled, _}, cancel_rec.outcome)
      assert st_rolled_back.pending_prompt == nil
      refute st_rolled_back.objects[p1_oid].tapped?

      # Stale payment carrying the rolled-back prompt ID fails on closed state.
      {{:error, :no_pending_payment}, stale_closed, sess4} =
        Session.run(sess3, st_rolled_back, :alice, :auto_pay_mana, prompt_id: pm1.id)

      assert stale_closed.outcome == {:error, :no_pending_payment}
      assert sess4.step == sess3.step

      # Re-casting opens a fresh :pay_mana prompt; a stale ID is rejected with zero mutation.
      {{:ok, st_pm2, _}, _r3, sess5} =
        Session.run(sess4, st_rolled_back, :alice, {:cast_spell, s1_oid})

      pm2 = st_pm2.pending_prompt

      {{:error, :prompt_id_mismatch}, stale_recast, sess6} =
        Session.run(sess5, st_pm2, :alice, :auto_pay_mana, prompt_id: pm2.id + 10)

      assert stale_recast.outcome == {:error, :prompt_id_mismatch}
      assert sess6.step == sess5.step
      assert sess6.frames == sess5.frames
      refute st_pm2.objects[p1_oid].tapped?

      # Omitted prompt_id still works for valid callers and historical replay.
      {{:ok, st_paid, _}, paid_rec, _sess7} =
        Session.run(sess6, st_pm2, :alice, :auto_pay_mana)

      assert paid_rec.outcome == :ok
      assert st_paid.pending_prompt == nil
    end

    test "preserves historical v4 bundle replay when prompt_id is omitted", %{tmp_dir: dir} do
      plains = basic_land("Plains", "Plains")
      sorc = gain_sorcery("Replay Gain", %{generic: 1})
      store = CardStore.new([plains, sorc])

      decks = %{
        alice: [plains, plains, plains, plains, sorc, sorc, sorc, plains, plains, plains],
        bob: List.duplicate(plains, 10)
      }

      {:awaiting_input, chooser, p0, st0, _} = Attempt.new_game(store, decks, [:alice, :bob], 42)
      sess = Session.new()
      {{:ok, st1, _}, r1, sess} = Session.run(sess, st0, chooser, {:respond, p0.id, :alice})

      {{:ok, st2, _}, r2, sess} =
        Session.run(sess, st1, :alice, {:respond, st1.pending_prompt.id, :keep})

      {{:ok, st3, _}, r3, sess} =
        Session.run(sess, st2, :bob, {:respond, st2.pending_prompt.id, :keep})

      # Advance through opening-hand prompts and turn-1 upkeep/draw to Alice's precombat main.
      {st_main, recs, sess} =
        Enum.reduce_while(1..20, {st3, [r1, r2, r3], sess}, fn _, {st, acc, s} ->
          cond do
            st.phase == :precombat_main and st.active_player_id == :alice and
              st.priority_player_id == :alice and st.pending_prompt == nil ->
              {:halt, {st, acc, s}}

            match?(%Prompt{}, st.pending_prompt) ->
              p = st.pending_prompt
              {:ok, ans} = Preme.Prompt.Choices.trivial_answer(p)

              {{:ok, next, _}, r, s2} =
                Session.run(s, st, p.player_id, {:respond, p.id, ans}, card_store: store)

              {:cont, {next, acc ++ [r], s2}}

            true ->
              pid = st.priority_player_id
              {{:ok, next, _}, r, s2} = Session.run(s, st, pid, :pass_priority, card_store: store)
              {:cont, {next, acc ++ [r], s2}}
          end
        end)

      hand = st_main.zones[{:hand, :alice}]
      land_id = Enum.find(hand, &(st_main.objects[&1].base.name == "Plains"))
      sorc_id = Enum.find(hand, &(st_main.objects[&1].base.name == "Replay Gain"))
      assert land_id && sorc_id

      {{:ok, st4, _}, r4, sess} =
        Session.run(sess, st_main, :alice, {:play_land, land_id}, card_store: store)

      {{:ok, st5, _}, r5, sess} =
        Session.run(sess, st4, :alice, {:cast_spell, sorc_id}, card_store: store)

      assert st5.pending_prompt.kind == :pay_mana

      # Omitted prompt_id on :auto_pay_mana (exact historical v4 recording shape).
      {{:ok, st6, _}, r6, sess} =
        Session.run(sess, st5, :alice, :auto_pay_mana, card_store: store)

      {{:ok, st7, _}, r7, _sess} = Session.run(sess, st6, :bob, :concede, card_store: store)

      attempts = recs ++ [r4, r5, r6, r7]
      action_log = for a <- attempts, a.outcome == :ok, do: {a.player_id, a.action}

      result = %{
        seed: 42,
        turn_order: [:alice, :bob],
        attempts: attempts,
        action_log: action_log,
        status: st7.status,
        outcome: st7.outcome,
        turns: st7.turn_number,
        steps: length(action_log),
        findings: [],
        audit_flags: [],
        transcript: []
      }

      etf =
        Reproducer.save_bundle(dir, decks, result, %{
          card_store_digest: CardStore.snapshot_digest(store)
        })

      assert {:clean, _} = Reproducer.verify_bundle(etf, store)
    end

    test "records and replays guarded rejections followed by valid retry with recovery linkage and detects tampering",
         %{tmp_dir: dir} do
      island = basic_land("Island", "Island")

      opt_sorc =
        card("Guarded Optional Sorc",
          types: [:sorcery],
          mana_cost: %{},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect:
                {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
                 %{
                   if_paid:
                     {:seq,
                      [
                        {:change_life, :gain, :controller, 1},
                        {:change_life, :gain, :controller, :x}
                      ]},
                   if_not_paid: {:change_life, :lose, :controller, 5}
                 }}
            }
          ]
        )

      store = CardStore.new([island, opt_sorc])

      decks = %{
        alice: [
          island,
          island,
          island,
          island,
          opt_sorc,
          opt_sorc,
          opt_sorc,
          island,
          island,
          island
        ],
        bob: List.duplicate(island, 10)
      }

      {:awaiting_input, chooser, p0, st0, _} = Attempt.new_game(store, decks, [:alice, :bob], 77)
      sess = Session.new()
      {{:ok, st1, _}, r1, sess} = Session.run(sess, st0, chooser, {:respond, p0.id, :alice})

      {{:ok, st2, _}, r2, sess} =
        Session.run(sess, st1, :alice, {:respond, st1.pending_prompt.id, :keep})

      {{:ok, st3, _}, r3, sess} =
        Session.run(sess, st2, :bob, {:respond, st2.pending_prompt.id, :keep})

      {st_main, recs, sess} =
        Enum.reduce_while(1..20, {st3, [r1, r2, r3], sess}, fn _, {st, acc, s} ->
          cond do
            st.phase == :precombat_main and st.active_player_id == :alice and
              st.priority_player_id == :alice and st.pending_prompt == nil ->
              {:halt, {st, acc, s}}

            match?(%Prompt{}, st.pending_prompt) ->
              p = st.pending_prompt
              {:ok, ans} = Preme.Prompt.Choices.trivial_answer(p)

              {{:ok, next, _}, r, s2} =
                Session.run(s, st, p.player_id, {:respond, p.id, ans}, card_store: store)

              {:cont, {next, acc ++ [r], s2}}

            true ->
              pid = st.priority_player_id
              {{:ok, next, _}, r, s2} = Session.run(s, st, pid, :pass_priority, card_store: store)
              {:cont, {next, acc ++ [r], s2}}
          end
        end)

      hand = st_main.zones[{:hand, :alice}]
      land_id = Enum.find(hand, &(st_main.objects[&1].base.name == "Island"))
      sorc_id = Enum.find(hand, &(st_main.objects[&1].base.name == "Guarded Optional Sorc"))
      assert land_id && sorc_id

      {{:ok, st4, _}, r4, sess} =
        Session.run(sess, st_main, :alice, {:play_land, land_id}, card_store: store)

      {{:ok, st5, _}, r5, sess} =
        Session.run(sess, st4, :alice, {:cast_spell, sorc_id}, card_store: store)

      {{:ok, st6, _}, r6, sess} =
        Session.run(sess, st5, :alice, :pass_priority, card_store: store)

      {{:ok, st_opt, _}, r7, sess} =
        Session.run(sess, st6, :bob, :pass_priority, card_store: store)

      opt_prompt = st_opt.pending_prompt
      assert opt_prompt.kind == :pay_optional_cost
      bf_island = hd(st_opt.zones.battlefield)
      life_before = st_opt.players.alice.life
      step_before = sess.step

      # 1. Stale prompt_id rejected without advancing step or mutating resources.
      {{:error, :prompt_id_mismatch}, r_stale, sess} =
        Session.run(sess, st_opt, :alice, {:auto_pay_optional_x, 1, :auto},
          card_store: store,
          prompt_id: opt_prompt.id + 1
        )

      assert r_stale.prompt_id == opt_prompt.id
      assert r_stale.expected_prompt_id == opt_prompt.id + 1
      assert r_stale.outcome == {:error, :prompt_id_mismatch}
      assert r_stale.step_before == step_before
      assert r_stale.step_after == step_before
      assert r_stale.recovery_of == nil
      assert sess.step == step_before
      refute st_opt.objects[bf_island].tapped?
      assert st_opt.players.alice.life == life_before

      # 2. Wrong prompt_kind rejected without advancing step or mutating resources, linked via recovery_of.
      {{:error, :prompt_kind_mismatch}, r_kind, sess} =
        Session.run(sess, st_opt, :alice, {:auto_pay_optional_x, 1, :auto},
          card_store: store,
          prompt_kind: :pay_mana
        )

      assert r_kind.prompt_kind == :pay_optional_cost
      assert r_kind.expected_prompt_kind == :pay_mana
      assert r_kind.outcome == {:error, :prompt_kind_mismatch}
      assert r_kind.step_before == step_before
      assert r_kind.step_after == step_before
      assert r_kind.recovery_of == r_stale.attempt_index
      assert sess.step == step_before

      # 3. Valid guarded retry succeeds and links recovery_of to the preceding rejected attempt.
      {{:ok, st_paid, _}, r_ok, sess} =
        Session.run(sess, st_opt, :alice, {:auto_pay_optional_x, 1, :auto},
          card_store: store,
          prompt_id: opt_prompt.id,
          prompt_kind: :pay_optional_cost
        )

      assert r_ok.prompt_id == opt_prompt.id
      assert r_ok.expected_prompt_id == opt_prompt.id
      assert r_ok.expected_prompt_kind == :pay_optional_cost
      assert r_ok.outcome == :ok
      assert r_ok.step_before == step_before
      assert r_ok.step_after == step_before + 1
      assert r_ok.recovery_of == r_kind.attempt_index
      assert st_paid.pending_prompt == nil
      assert st_paid.objects[bf_island].tapped?
      assert st_paid.players.alice.life == life_before + 2

      # Verify Attempt.replay_opts/2 restores the guarded options cleanly.
      assert Keyword.get(Attempt.replay_opts(r_stale, card_store: store), :prompt_id) ==
               opt_prompt.id + 1

      assert Keyword.get(Attempt.replay_opts(r_kind, card_store: store), :prompt_kind) ==
               :pay_mana

      assert Keyword.has_key?(Attempt.replay_opts(r4, card_store: store), :prompt_id) == false

      {{:ok, st_done, _}, r_end, _sess} =
        Session.run(sess, st_paid, :bob, :concede, card_store: store)

      attempts = recs ++ [r4, r5, r6, r7, r_stale, r_kind, r_ok, r_end]
      action_log = for a <- attempts, a.outcome == :ok, do: {a.player_id, a.action}

      result = %{
        seed: 77,
        turn_order: [:alice, :bob],
        attempts: attempts,
        action_log: action_log,
        status: st_done.status,
        outcome: st_done.outcome,
        turns: st_done.turn_number,
        steps: length(action_log),
        findings: [],
        audit_flags: [],
        transcript: []
      }

      etf =
        Reproducer.save_bundle(dir, decks, result, %{
          card_store_digest: CardStore.snapshot_digest(store)
        })

      assert {:clean, _} = Reproducer.verify_bundle(etf, store)

      # Dropping expected_prompt_id from the saved bundle causes divergence on replay.
      bundle = etf |> File.read!() |> :erlang.binary_to_term()

      tampered = %{
        bundle
        | attempts:
            Enum.map(bundle.attempts, fn a ->
              if a.attempt_index == r_stale.attempt_index,
                do: Map.delete(a, :expected_prompt_id),
                else: a
            end)
      }

      tampered_path = Path.join(dir, "tampered_expected_id.etf")
      File.write!(tampered_path, :erlang.term_to_binary(tampered))

      assert {:error, {:diverged, _, _, :ok}} = Reproducer.verify_bundle(tampered_path, store)
    end
  end
end
