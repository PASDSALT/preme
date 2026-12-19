defmodule Preme.VintageAftermathReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardDefinition, CardLoader, Characteristics, Engine, Events, ManaPool, Templates}

  # CR 601.3, 702.127a and 709.3. The entries are the two possible sets
  # of halves before timing, without and with a grant to A respectively.
  @origins [
    {{:hand, :a}, [1], [1]},
    {{:graveyard, :a}, [2], [1, 2]},
    {{:graveyard, :b}, [], [1, 2]},
    {:exile, [], [1]},
    {{:library, :a}, [], [1]}
  ]

  setup_all do
    %{lib: Templates.load!()}
  end

  test "Consign and Oblivion obey both the zone and the timing of the chosen half" do
    for {origin, inherent, granted} <- @origins,
        grant? <- [false, true],
        step <- [:upkeep, :precombat_main] do
      {s, id} = board(card("Consign // Oblivion"), origin, grant?, step)
      faces = if grant?, do: granted, else: inherent
      expected = if step == :upkeep, do: faces -- [2], else: faces
      assert actions(s, id) == expected, inspect({origin, grant?, step, actions(s, id), expected})

      for face <- [1, 2] do
        opts = method(s, origin, grant?, face)
        result = checked_action(s, :a, {:cast_spell, id, opts})

        if face in expected do
          assert {:awaiting_input, :a, %{kind: :choose_targets}, pending, _} = result
          [spell] = pending.zones.stack

          assert Characteristics.get!(pending, spell).name ==
                   Enum.at(["Consign", "Oblivion"], face - 1)
        else
          assert {:error, _} = result
        end
      end
    end
  end

  test "an ordinary split second half is available from hand and lacks inherent graveyard access",
       %{lib: lib} do
    split = fixture(lib, false)
    {hand, id} = board(split, {:hand, :a}, false)
    assert actions(hand, id) == [1, 2]
    {grave, id} = board(split, {:graveyard, :a}, false)
    assert actions(grave, id) == []
    assert {:error, _} = checked_action(grave, :a, {:cast_spell, id, %{face: 2}})
  end

  test "an instant Aftermath half can be paid for on upkeep, with exactly its printed mana", %{
    lib: lib
  } do
    {s, id} = board(fixture(lib, true, "Instant"), {:graveyard, :a}, false, :upkeep)

    for {mana, legal} <- [{%{U: 1, C: 1}, [2]}, {%{U: 1}, []}, {%{B: 2}, []}] do
      assert actions(fund(s, mana), id) == legal
    end

    for using <- [:flashback, :without_paying] do
      assert {:error, _} = checked_action(s, :a, {:cast_spell, id, %{face: 2, using: using}})
    end

    s = fund(s, %{U: 1, C: 1})
    {stacked, _} = cast(s, id, %{face: 2}, victim(s), %{U: 1, C: 1})
    assert stacked.players.a.mana_pool == ManaPool.new()
  end

  test "cancelling at targets or mana restores the exact graveyard object and permits retry", %{
    lib: lib
  } do
    {s, id} = board(fixture(lib), {:graveyard, :a}, false)

    assert {:awaiting_input, :a, %{kind: :choose_targets}, choose, _} =
             checked_action(s, :a, {:cast_spell, id, %{face: 2}})

    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(choose, :a, {:respond, [{:object, victim(s)}]})

    for pending <- [choose, pay] do
      assert {:ok, rolled, [%Events.ActionCancelled{}]} =
               checked_action(pending, :a, {:respond, :cancel})

      assert rolled == s
      {retry, _} = cast(rolled, id, %{face: 2}, victim(s), %{U: 1, C: 1})
      assert length(retry.zones.stack) == 1
    end
  end

  # CR 608.2b, 702.127a. The departure rule follows the spell, even if
  # the cast used an outside permission or the destination would be hand.
  test "one physical card leaves the stack once, independent of permission and exit", %{lib: lib} do
    split = fixture(lib)

    for {origin, grant?, face} <- [
          {{:hand, :a}, false, 1},
          {{:graveyard, :a}, true, 1},
          {{:graveyard, :b}, true, 1},
          {{:graveyard, :a}, false, 2},
          {{:graveyard, :a}, true, 2},
          {{:graveyard, :b}, true, 2}
        ],
        exit <- [:resolve, :counter, :lost_target, :bounce] do
      {s, id} = board(split, origin, grant?, :precombat_main, response(exit))
      owner = s.objects[id].owner_id
      entity = s.objects[id].entity_id
      target = victim(s)
      creature = s.objects[target].entity_id
      twin = Enum.at(s.zones[origin], 1)
      refute twin == id
      payment = if face == 2, do: %{U: 1, C: 1}, else: %{B: 1}
      {stacked, spell} = cast(s, id, method(s, origin, grant?, face), target, payment)
      assert stacked.objects[spell].entity_id == entity
      assert stacked.objects[spell].controller_id == :a
      assert stacked.objects[spell].active_face == face
      refute Map.has_key?(stacked.objects, id)

      {out, events} = leave(stacked, spell, target, exit)

      destination =
        cond do
          face == 2 -> :exile
          exit == :bounce -> {:hand, owner}
          true -> {:graveyard, owner}
        end

      assert [{^destination, new_id}] =
               for(
                 %Events.MoveZone{object_id: ^spell, from: :stack, to: dest, new_object_id: new} <-
                   events,
                 do: {dest, new}
               )

      assert new_id not in [id, spell]
      assert out.objects[new_id].entity_id == entity
      assert out.objects[new_id].owner_id == owner
      assert out.zones.stack == []
      assert new_id in out.zones[destination]
      assert out.objects[twin] == s.objects[twin]
      assert Enum.sort(Characteristics.get!(out, new_id).names) == ["Break", "Restore"]

      target_zone =
        case {exit, face} do
          {:resolve, 2} -> {:hand, :b}
          {:resolve, 1} -> {:graveyard, :b}
          {:lost_target, _} -> {:graveyard, :b}
          _ -> :battlefield
        end

      assert Enum.any?(out.zones[target_zone], &(out.objects[&1].entity_id == creature))
    end
  end

  defp actions(s, id) do
    {all, stats} = Engine.legal_actions_with_stats(s, :a)
    assert stats.unsure_actions == []

    for({:cast_spell, ^id, opts} <- all, do: Map.get(opts, :face, 1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp method(_s, {:hand, :a}, true, face), do: %{using: :without_paying, face: face}
  defp method(s, _, true, face), do: %{using: :normal, face: face, with: hd(s.zones.battlefield)}
  defp method(_, _, false, face), do: %{using: :normal, face: face}

  defp cast(s, id, method, target, mana) do
    assert {:awaiting_input, :a, %{kind: :choose_targets}, choose, _} =
             checked_action(s, :a, {:cast_spell, id, method})

    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(choose, :a, {:respond, [{:object, target}]})

    assert {:ok, stacked, events} = checked_action(pay, :a, {:respond, %{pay: mana}})
    spell = hd(stacked.zones.stack)
    assert %Events.CastSpell{object_id: ^spell} = single_event!(events, Events.CastSpell)
    {stacked, spell}
  end

  defp leave(s, _, _, :resolve), do: resolve(s)

  defp leave(s, spell, target, exit) do
    answer = List.last(s.zones[{:hand, :a}])
    ref = if exit == :lost_target, do: target, else: spell
    mana = if exit == :lost_target, do: %{B: 3}, else: %{U: 2}
    {responded, _} = cast(s, answer, %{}, ref, mana)
    {out, events} = resolve(responded)
    if exit == :lost_target, do: resolve(out), else: {out, events}
  end

  defp resolve(s) do
    assert {:ok, s, _} = checked_action(s, :a, :pass_priority)
    assert {:ok, out, events} = checked_action(s, :b, :pass_priority)
    {out, events}
  end

  defp response(:resolve), do: []
  defp response(:lost_target), do: [entry("Murder")]
  defp response(:counter), do: [entry("Counterspell")]

  defp response(:bounce) do
    # Keep Counterspell's target restriction but request a different zone.
    c = card("Counterspell")
    [ability] = c.abilities
    [slot] = ability.targets
    bounce = %{ability | effect: {:move_zone, {:slot, slot.id}, :hand, %{}}}
    [%{card_def: %{c | name: "Return a spell", abilities: [bounce]}}]
  end

  defp victim(s), do: List.last(s.zones.battlefield)

  defp board(split, origin, granted, step \\ :precombat_main, answers \\ []) do
    {zone, owner} = if origin == :exile, do: {:exile, :a}, else: origin
    grants = if granted, do: [grant(zone)], else: []
    players = %{a: %{battlefield: grants, hand: answers}, b: %{battlefield: [entry("Bear Cub")]}}

    twins = List.duplicate(%{card_def: split}, 2)
    players = update_in(players[owner][zone], &(twins ++ (&1 || [])))

    assert {:ok, s, _} = Engine.from_setup(%{turn_order: [:a, :b], players: players, step: step})

    {fund(s, %{B: 5, U: 4, C: 4}), hd(s.zones[origin])}
  end

  defp fund(s, mana) do
    pool =
      Enum.reduce(mana, ManaPool.new(), fn {type, amount}, pool ->
        ManaPool.add(pool, type, amount)
      end)

    put_in(s.players.a.mana_pool, pool)
  end

  defp grant(:hand), do: entry("Omniscience")

  defp grant(zone) do
    from = if zone == :library, do: :your_top_of_library, else: zone
    permission = %{from: from, filter: :card, allow_lands?: false}

    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :static,
      filter: {:player, :you},
      modifications: [{:rule, {:play_permission, permission}}],
      source_zones: [:battlefield]
    }

    %{
      card_def: %CardDefinition{
        oracle_id: "test-grant",
        name: "Grant",
        layout: "normal",
        types: [:artifact],
        abilities: [ability],
        supported?: true
      }
    }
  end

  # Matching targets isolate the chosen effect and allow the same response
  # trace on either half. These test cards do not contribute to pool coverage.
  defp fixture(lib, aftermath \\ true, type \\ "Sorcery") do
    prefix = if aftermath, do: "Aftermath\n", else: ""

    split =
      CardLoader.parse_card(
        %{
          "oracle_id" => "test-split",
          "name" => "Break // Restore",
          "layout" => "split",
          "card_faces" => [
            %{
              "name" => "Break",
              "type_line" => "Instant",
              "mana_cost" => "{B}",
              "oracle_text" => "Destroy target creature."
            },
            %{
              "name" => "Restore",
              "type_line" => type,
              "mana_cost" => "{1}{U}",
              "oracle_text" => prefix <> Preme.TestText.line!(:bounce_creature)
            }
          ]
        },
        lib
      )

    assert split.supported?, inspect(split.unsupported_reason)
    split
  end
end
