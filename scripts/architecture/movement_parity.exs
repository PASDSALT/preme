# Run in a fresh process. Reload the original modules under their real
# names so saved prompt callbacks run against the matching implementation.
defmodule MovementReplay do
  alias Preme.{CardDefinition, Engine, Effects.VM}

  def run do
    card = %{
      card_def: %CardDefinition{
        oracle_id: "one",
        name: "one",
        layout: "normal",
        types: [:land],
        supported?: true
      }
    }

    marked = Map.put(card, :counters, %{"charge" => 2, "luck" => 1})

    for active <- [:a, :b, :c], mask <- 0..15, answer <- [:top, :bottom], into: %{} do
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c],
          active_player_id: active,
          players: %{
            a: %{battlefield: [marked], counters: %{"energy" => 1}},
            b: %{battlefield: [marked], hand: [card]},
            c: %{graveyard: [card]}
          }
        })

      ids = s.zones.battlefield ++ s.zones[{:hand, :b}] ++ s.zones[{:graveyard, :c}]

      refs =
        for {id, i} <- Enum.with_index(ids),
            Bitwise.band(mask, Bitwise.bsl(1, i)) != 0,
            do: {:object, id}

      ctx = %{
        controller_id: :a,
        targets: %{t: refs},
        divisions: %{t: Map.new(Enum.with_index(Enum.take(refs, 2), 1))}
      }

      ref = {:slot, :t}

      ops = [
        {:move_zone, ref, :library, %{position: :owner_choice}},
        {:move_zone, ref, :hand, %{}},
        {:move_zone, ref, :exile, %{from: :battlefield}},
        {:move_zone, ref, :battlefield, %{controller: :owner, tapped?: true}},
        {:move_zone, ref, :battlefield, %{}},
        {:modify_counters, :add, ref, "charge", {:divided, :t}},
        {:modify_counters, :remove, ref, "charge", 1},
        {:double_counters, ref, :each},
        {:proliferate}
      ]

      outcomes =
        for op <- ops do
          seq = {:seq, [op, {:change_life, :gain, :controller, 1}]}
          trace = resolve(VM.run(s, seq, ctx), answer)
          :crypto.hash(:sha256, :erlang.term_to_binary(trace, [:deterministic]))
        end

      {{active, mask, answer}, outcomes}
    end
  end

  defp resolve({:ok, _, _} = result, _), do: result

  defp resolve({:awaiting_input, pid, prompt, state, _} = step, answer) do
    reply =
      case prompt.kind do
        :proliferate -> if answer == :top, do: prompt.options.candidates, else: []
        _ -> answer
      end

    [step | resolve(Engine.handle_action(state, pid, {:respond, prompt.id, reply}), answer)]
  end
end

current = MovementReplay.run()
Code.put_compiler_option(:ignore_module_conflict, true)
revision = "c5c36f4a3c7d88b7e1e3bbd950cb5447fbd8f278"

for file <- ["optional_action", "vm"] do
  {source, 0} = System.cmd("git", ["show", revision <> ":lib/preme/effects/" <> file <> ".ex"])
  Code.compile_string(source)
end

previous = MovementReplay.run()

for {key, outcomes} <- current,
    outcomes != Map.fetch!(previous, key),
    do: raise("Mismatch at #{inspect(key)}")

IO.puts(
  "Matched #{Enum.sum(Enum.map(Map.values(current), &length/1))} counter and movement traces"
)
