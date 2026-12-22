defmodule Preme.BatchExcessTest do
  use ExUnit.Case
  alias Preme.{Engine, Events, EventPipeline, CardDefinition}
  import Preme.Test.Vintage

  def done(s, _c, e), do: {:ok, s, e}
  # CR 120.10: 3+3 to loyalty 4 => total excess 2.
  test "public engine: two attackers on one planeswalker" do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :beginning_of_combat,
        players: %{
          a: %{
            battlefield: [entry("Hill Giant"), entry("Hill Giant")],
            library: List.duplicate(entry("Island"), 5)
          },
          b: %{
            battlefield: [Map.put(entry("Vivien Reid"), :counters, %{"loyalty" => 4})],
            library: List.duplicate(entry("Island"), 5)
          }
        }
      })

    {as, [p]} = Enum.split_with(s.zones.battlefield, &(s.objects[&1].controller_id == :a))

    {:ok, s, _} = Engine.handle_action(s, :a, :pass_priority)
    {:awaiting_input, :a, _, s, _} = Engine.handle_action(s, :b, :pass_priority)
    r = Engine.handle_action(s, :a, {:respond, Map.new(as, &{&1, {:object, p}})})
    evs = run(r, [])
    assert_excess(evs)
  end

  defp run(r, acc) do
    case r do
      {:ok, s, e} ->
        acc = acc ++ e

        if Enum.any?(acc, &match?(%Events.DealDamage{}, &1)),
          do: acc,
          else: run(Engine.handle_action(s, s.priority_player_id, :pass_priority), acc)

      {:awaiting_input, p, _pr, s, e} ->
        run(Engine.handle_action(s, p, {:respond, %{}}), acc ++ e)
    end
  end

  test "pending wither damage counts towards lethal before counters are placed" do
    for {second, amount, excess} <- [{"Sickle Ripper", 2, 1}, {"Hill Giant", 3, 2}] do
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :a,
          step: :combat_damage,
          players: %{
            a: %{battlefield: [entry("Hill Giant")]},
            b: %{battlefield: [entry("Sickle Ripper"), entry(second)]}
          }
        })

      [giant, first, last] = s.zones.battlefield

      hits =
        for {source, n} <- [{first, 2}, {last, amount}],
            do: %Events.DealDamage{
              source_id: source,
              target: {:object, giant},
              amount: n,
              combat?: true
            }

      {:ok, final, events} =
        EventPipeline.apply_all_and_continue(s, hits, {__MODULE__, :done, %{}}, [])

      assert for(%Events.DealDamage{excess: n} <- events, do: n) == [0, excess]
      assert final.objects[giant].damage_marked == if(second == "Hill Giant", do: 3, else: 0)
      assert final.objects[giant].counters["-1/-1"] == if(second == "Hill Giant", do: 2, else: 4)
    end
  end

  test "one point of deathtouch is lethal across all simultaneous combat hits" do
    for other <- ["Hill Giant", "Typhoid Rats"] do
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :a,
          step: :combat_damage,
          players: %{
            a: %{battlefield: [entry("Hill Giant")]},
            b: %{battlefield: [entry("Typhoid Rats"), entry(other)]}
          }
        })

      [target, rat, second] = s.zones.battlefield

      for sources <- [[rat, second], [second, rat]] do
        hits =
          for src <- sources,
              do: %Events.DealDamage{
                source_id: src,
                target: {:object, target},
                amount: 3,
                combat?: true
              }

        {_, events} = EventPipeline.apply_all(s, hits)
        assert Enum.sum(for %Events.DealDamage{excess: n} <- events, do: n) == 5
      end
    end
  end

  test "battle batch" do
    b = %CardDefinition{
      oracle_id: "bt",
      name: "Bt",
      layout: "normal",
      supported?: true,
      types: [:battle]
    }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{
          a: %{battlefield: [entry("Hill Giant"), entry("Hill Giant")]},
          b: %{battlefield: [%{card_def: b, counters: %{"defense" => 4}}]}
        }
      })

    [x, y, t] = s.zones.battlefield

    {:ok, _, evs} =
      EventPipeline.apply_all_and_continue(
        s,
        for(i <- [x, y], do: %Events.DealDamage{source_id: i, target: {:object, t}, amount: 3}),
        {__MODULE__, :done, %{}},
        []
      )

    assert_excess(evs)
  end

  defp assert_excess(events) do
    assert for(%Events.DealDamage{} = d <- events, do: {d.amount, d.excess}) == [{3, 0}, {3, 2}]
  end
end
