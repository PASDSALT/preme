defmodule Preme.CombatAssignmentDepartureTest do
  use ExUnit.Case
  alias Preme.{CardDefinition, Combat, CombatState, Engine, Events}

  defp card(n, a),
    do: struct!(CardDefinition, [oracle_id: n, name: n, layout: "normal", supported?: true] ++ a)

  defp cr(n, p, t), do: card(n, types: [:creature], power: p, toughness: t)

  # Alice attacks Carol's planeswalker (controlled by Bob); 4/4 blocked by two Bob creatures. Alice splits 2/2,
  # Bob's multi-blocker prompt opens, Carol leaves with the planeswalker. Alice's 2/2 split is still legal.
  test "planeswalker owner departs with blockers prompt open" do
    {:ok, s, l} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :combat_damage,
        seed: 1,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: cr("Big", 4, 4), label: "big"},
              %{card_def: cr("SA", 1, 2), label: "sa"},
              %{card_def: cr("SB", 1, 2), label: "sb"}
            ]
          },
          bob: %{
            battlefield: [
              %{card_def: cr("B1", 2, 4), label: "b1"},
              %{card_def: cr("B2", 2, 4), label: "b2"},
              %{card_def: cr("BM", 3, 3), label: "bm"}
            ]
          },
          carol: %{
            battlefield: [
              %{card_def: card("PW", types: [:planeswalker], loyalty: 5), label: "pw"}
            ]
          }
        }
      })

    o = fn lab ->
      e = Map.fetch!(l, lab)
      Enum.find_value(s.objects, fn {i, ob} -> if ob.entity_id == e, do: i end)
    end

    [big, sa, sb, b1, b2, bm, pw] = Enum.map(~w(big sa sb b1 b2 bm pw), o)
    s = put_in(s.objects[pw].controller_id, :bob)

    c = %CombatState{
      attackers: %{big => {:object, pw}, sa => {:player, :bob}, sb => {:player, :bob}},
      attacker_defenders: %{big => :bob, sa => :bob, sb => :bob},
      blockers: %{b1 => [big], b2 => [big], bm => [sa, sb]},
      blocked_by: %{big => [b1, b2], sa => [bm], sb => [bm]},
      blocked_attackers: MapSet.new([big, sa, sb]),
      blockers_declared?: true
    }

    {:awaiting_input, :alice, p, s1, _} = Combat.enter_combat_damage(%{s | combat: c}, [])

    {:awaiting_input, :bob, pb, s2, _} =
      Engine.handle_action(s1, :alice, {:respond, p.id, %{big => %{b1 => 2, b2 => 2}}})

    {:awaiting_input, who, p3, s3, _} = Engine.handle_action(s2, :carol, :concede)
    assert who == :bob
    assert p3.id == pb.id

    {:awaiting_input, :alice, %{kind: :order_graveyard_cards}, _, evs} =
      Engine.handle_action(s3, :bob, {:respond, p3.id, %{bm => %{sa => 2, sb => 1}}})

    assert damage(evs, big) == %{{:object, b1} => 2, {:object, b2} => 2}
  end

  # 6/6 blocked by b1, b2 (Bob) and cb (Carol's, controlled by Bob). Carol leaves during Bob's blocker prompt.
  # 510.1c: the 6 damage must be divided again between b1 and b2.
  test "one of three blockers departs" do
    {:ok, s, l} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :combat_damage,
        seed: 1,
        players: %{
          alice: %{
            battlefield: [
              %{card_def: cr("Big", 6, 9), label: "big"},
              %{card_def: cr("SA", 1, 2), label: "sa"},
              %{card_def: cr("SB", 1, 2), label: "sb"}
            ]
          },
          bob: %{
            battlefield: [
              %{card_def: cr("B1", 1, 9), label: "b1"},
              %{card_def: cr("B2", 1, 9), label: "b2"},
              %{card_def: cr("BM", 3, 3), label: "bm"}
            ]
          },
          carol: %{battlefield: [%{card_def: cr("CB", 1, 9), label: "cb"}]}
        }
      })

    o = fn lab ->
      e = Map.fetch!(l, lab)
      Enum.find_value(s.objects, fn {i, ob} -> if ob.entity_id == e, do: i end)
    end

    [big, sa, sb, b1, b2, bm, cb] = Enum.map(~w(big sa sb b1 b2 bm cb), o)
    s = put_in(s.objects[cb].controller_id, :bob)

    c = %CombatState{
      attackers: Map.new([big, sa, sb], &{&1, {:player, :bob}}),
      attacker_defenders: Map.new([big, sa, sb], &{&1, :bob}),
      blockers: %{b1 => [big], b2 => [big], cb => [big], bm => [sa, sb]},
      blocked_by: %{big => [b1, b2, cb], sa => [bm], sb => [bm]},
      blocked_attackers: MapSet.new([big, sa, sb]),
      blockers_declared?: true
    }

    {:awaiting_input, :alice, p, s, _} = Combat.enter_combat_damage(%{s | combat: c}, [])

    {:awaiting_input, :bob, _, s, _} =
      Engine.handle_action(s, :alice, {:respond, p.id, %{big => %{b1 => 2, b2 => 2, cb => 2}}})

    {:awaiting_input, who, p, s, _} = Engine.handle_action(s, :carol, :concede)
    assert who == :alice

    {:awaiting_input, :bob, p, s, _} =
      Engine.handle_action(s, :alice, {:respond, p.id, %{big => %{b1 => 3, b2 => 3}}})

    {:ok, _, evs} = Engine.handle_action(s, :bob, {:respond, p.id, %{bm => %{sa => 2, sb => 1}}})
    assert damage(evs, big) == %{{:object, b1} => 3, {:object, b2} => 3}
  end

  defp damage(events, source) do
    for %Events.DealDamage{source_id: ^source} = d <- events, into: %{}, do: {d.target, d.amount}
  end
end
