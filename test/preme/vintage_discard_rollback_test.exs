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
end
