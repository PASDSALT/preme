defmodule Preme.VintageDiscardRollbackTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events, ManaPool, ReplacementEffect}

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, t, ev} -> {t, ev}
      {:awaiting_input, _, _, t, ev} -> {t, ev}
      other -> flunk(inspect(other, limit: 10))
    end
  end

  defp setup_ask do
    a = %{graveyard: [entry("Flame Jab")], hand: [entry("Mountain")]}
    b = %{battlefield: [entry("Bear Cub")]}
    c = %{battlefield: [entry("Leyline of the Void")]}

    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b, :c, :d],
        players: %{a: a, b: b, c: c, d: %{}}
      })

    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :R, 1))

    # Synthetic CR 701.9c replacement. A hidden destination without
    # revealing the discarded card makes the filtered cost illegal.
    effect = %ReplacementEffect{
      id: 50,
      controller_id: :b,
      source_object_id: hd(s.zones.battlefield),
      text: "Put on bottom without revealing",
      timestamp: 5,
      kind: :replacement,
      duration: :permanent,
      pattern: {:zone_move, %{object: :any, from: :any, to: :graveyard}},
      modification: {:redirect, :owner_library, %{position: :bottom, reveal?: false}}
    }

    s = %{s | replacement_effects: [effect]}
    [oid] = s.zones[{:graveyard, :a}]
    [land] = s.zones[{:hand, :a}]
    {choose, _} = act(s, :a, {:cast_spell, oid})
    {pay, _} = act(choose, :a, {:respond, [{:player, :b}]})
    {pick, _} = act(pay, :a, {:respond, %{pay: %{R: 1}}})
    {ask, _} = act(pick, :a, {:respond, [land]})
    assert %{kind: :choose_replacement, options: %{candidates: [_, _]}} = ask.pending_prompt
    {s, ask}
  end

  test "losing the public option rolls back an unprovable land discard but preserves concession" do
    {s, ask} = setup_ask()
    {out, ev} = act(ask, :c, :concede)

    assert is_nil(out.pending_prompt)
    assert out.players.c.lost?
    assert out.zones.stack == []
    assert out.zones[{:graveyard, :a}] == s.zones[{:graveyard, :a}]
    assert out.zones[{:hand, :a}] == s.zones[{:hand, :a}]
    assert out.players.a.mana_pool == s.players.a.mana_pool
    assert single_event!(ev, Events.PlayerConceded).player_id == :c
    assert single_event!(ev, Events.ActionCancelled).player_id == :a

    assert Enum.find_index(ev, &is_struct(&1, Events.PlayerConceded)) <
             Enum.find_index(ev, &is_struct(&1, Events.ActionCancelled))

    refute Enum.any?(ev, &is_struct(&1, Events.DiscardCard))
    refute Enum.any?(ev, &is_struct(&1, Events.CastSpell))
  end

  test "a concession already delivered at the refreshed prompt is never replayed" do
    {s, ask} = setup_ask()
    {kept, before} = act(ask, :d, :concede)
    assert single_event!(before, Events.PlayerConceded).player_id == :d

    for item <- kept.pending_prompt.options.candidates do
      {out, events} = act(kept, :a, {:respond, kept.pending_prompt.id, item.id})
      assert out.players.d.lost?
      refute Enum.any?(events, &is_struct(&1, Events.PlayerConceded))

      if item.source_name == "Leyline of the Void" do
        assert single_event!(events, Events.CastSpell).player_id == :a
        assert out.zones[{:hand, :a}] == []
        assert length(out.zones.exile) == 1
      else
        assert single_event!(events, Events.ActionCancelled).player_id == :a
        assert out.zones[{:hand, :a}] == s.zones[{:hand, :a}]
        assert out.zones.stack == []
      end
    end
  end

  test "CR 701.9c rolls back a turn-face-up filtered discard redirected to a hidden zone without reveal" do
    morph_card = %Preme.CardDefinition{
      oracle_id: "morph-filtered-discard",
      name: "Filtered Morph",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      mana_cost: %{generic: 2},
      mana_value: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :morph,
          cost: [{:discard, {:type, :land}, 1}],
          megamorph?: false
        }
      ],
      supported?: true
    }

    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b],
        players: %{
          a: %{
            battlefield: [%{card_def: morph_card, face_down?: true, face_down_kind: :morph}],
            hand: [entry("Mountain")]
          },
          b: %{battlefield: [entry("Bear Cub")]}
        }
      })

    morph_oid = Enum.find(s.zones.battlefield, &(s.objects[&1].controller_id == :a))
    [land_oid] = s.zones[{:hand, :a}]

    s =
      update_in(s.objects[morph_oid], fn obj ->
        %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
      end)

    hide_replacement = %ReplacementEffect{
      id: 60,
      controller_id: :b,
      source_object_id: Enum.find(s.zones.battlefield, &(s.objects[&1].controller_id == :b)),
      text: "Put on bottom without revealing",
      timestamp: 5,
      kind: :replacement,
      duration: :permanent,
      pattern: {:zone_move, %{object: :any, from: :any, to: :graveyard}},
      modification: {:redirect, :owner_library, %{position: :bottom, reveal?: false}}
    }

    s = %{s | replacement_effects: [hide_replacement]}

    assert {:awaiting_input, :a, %{kind: :pay_cost_objects} = pr, ask, _} =
             Engine.handle_action(s, :a, {:special_action, morph_oid, :turn_face_up})

    assert {:ok, rolled_back, evs} =
             Engine.handle_action(ask, :a, {:respond, pr.id, [land_oid]})

    assert rolled_back.objects[morph_oid].face_down?
    assert rolled_back.zones[{:hand, :a}] == [land_oid]

    assert single_event!(evs, Events.ActionCancelled).action ==
             {:special, s.objects[morph_oid].entity_id}

    refute Enum.any?(evs, &is_struct(&1, Events.TurnedFaceUp))
  end
end
