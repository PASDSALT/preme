Code.require_file("release_projection.exs", __DIR__)

# Replay saved VM callbacks including the next instruction, private views and invalid answers.
defmodule FaceDownReplay do
  alias Preme.{CardDefinition, CardStore, Engine}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Effects.VM
  alias Preme.Oracle.Setup

  def run(op, count, pick) do
    card = %CardDefinition{
      oracle_id: "test",
      name: "Card",
      layout: "normal",
      types: [:artifact],
      supported?: true
    }

    cards = List.duplicate("Card", count)
    player = %{"library" => cards, "hand" => cards, "filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => player, "bob" => player}}, CardStore.new([card]))

    VM.run(state, {:seq, [op, {:change_life, :gain, :controller, 1}]}, %{
      controller_id: :alice,
      source_object_id: nil
    })
    |> walk(pick)
  end

  defp walk({:ok, state, _} = result, _), do: {result, views(state)}

  defp walk({:awaiting_input, pid, prompt, state, _} = result, pick) do
    {VM, _, _} = prompt.continuation
    {:error, _} = invalid = Engine.handle_action(state, pid, {:respond, [-1]})
    chosen = Enum.at(prompt.options.candidates, pick)
    next = Engine.handle_action(state, pid, {:respond, [chosen]})
    {result, views(state), invalid, walk(next, pick)}
  end

  defp views(state), do: for(pid <- [:alice, :bob], do: Projection.for_player(state, pid))
end

for op <- [
      {:manifest, :each_player, :hand, %{}},
      {:cloak, :each_player, :hand},
      {:manifest_dread, :each_player, %{}},
      {:manifest, :each_player, {:library_top, 2}, %{then_put_counters: {"+1/+1", 1}}},
      {:cloak, :each_player, {:library_top, 2}}
    ] do
  rows = for n <- 0..3, pick <- [0, -1], do: FaceDownReplay.run(op, n, pick)
  hash = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
  IO.puts("#{inspect(op)} #{length(rows)} #{Base.encode16(hash, case: :lower)}")
end
