alias Preme.{CardDefinition, Engine, Effects.VM}
# Compare the pre-extraction VM and the current VM against the same
# engine services. These inputs resolve synchronously without prompts.
revision = "f2a9fa7272e24c76dcdcef1025dae00a9cff77d4"
{source, 0} = System.cmd("git", ["show", revision <> ":lib/preme/effects/vm.ex"])

Code.compile_string(
  String.replace(source, "defmodule Preme.Effects.VM do", "defmodule BeforeDamage do")
)

[one, two, other] =
  for id <- 1..3 do
    %{
      card_def: %CardDefinition{
        oracle_id: "card#{id}",
        name: "card#{id}",
        layout: "normal",
        types: if(id == 3, do: [:land], else: [:creature]),
        power: id,
        toughness: 9,
        supported?: true
      }
    }
  end

ref = {:slot, :refs}
src = {:slot, :sources}

n =
  for active <- [:a, :b, :c], mask <- 0..63, amount <- [-1, 0, 1, 3], reduce: 0 do
    count ->
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c],
          active_player_id: active,
          players: %{a: %{battlefield: [one]}, b: %{battlefield: [two, other]}, c: %{}}
        })

      [first, second, land] = s.zones.battlefield
      refs = [object: second, player: :c, object: first, player: :a, object: land, player: :b]

      chosen =
        for {r, i} <- Enum.with_index(refs), Bitwise.band(mask, Bitwise.bsl(1, i)) != 0, do: r

      ctx = %{
        controller_id: :a,
        source_object_id: first,
        targets: %{sources: [object: second, object: first], refs: chosen},
        divisions: %{refs: Map.new(Enum.with_index(refs, 1))}
      }

      ops = [
        {:deal_damage, ref, amount},
        {:deal_damage, ref, {:divided, :refs}},
        {:deal_damage_from, src, ref, amount},
        {:deal_damage_batch, [{ref, amount}, {src, 1}]},
        {:fight, src, ref}
      ]

      for op <- ops do
        result = VM.run(s, op, ctx)
        previous = BeforeDamage.run(s, op, ctx)
        if result !== previous, do: raise("VM mismatch for #{inspect({active, ctx, op})}")
      end

      count + length(ops)
  end

IO.puts("Identical VM results for #{n} runs.")
