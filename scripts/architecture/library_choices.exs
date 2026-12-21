Code.require_file("release_projection.exs", __DIR__)

# Exercise the real VM pause and resume paths, including the event lists and
# complete pending prompts for both players. Use only synthetic library cards.
defmodule LibraryReplay do
  alias Preme.{CardDefinition, CardStore, Engine}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Effects.VM
  alias Preme.Oracle.Setup

  def run(kind, scenario) do
    card = %CardDefinition{
      oracle_id: "test",
      name: "Card",
      layout: "normal",
      types: [:artifact],
      supported?: true
    }

    full = %{"library" => ["Card", "Card", "Card"], "filler" => 0}
    empty = %{"filler" => 0}

    setup =
      case scenario do
        :empty_first -> %{"alice" => empty, "bob" => full}
        :empty_last -> %{"alice" => full, "bob" => empty}
        :empty_both -> %{"alice" => empty, "bob" => empty}
        _ -> %{"alice" => full, "bob" => full}
      end

    {:ok, state, _} = Setup.build(%{"setup" => setup}, CardStore.new([card]))

    result =
      VM.run(state, {kind, :each_player, 2}, %{controller_id: :alice, source_object_id: nil})

    walk(result, scenario)
  end

  defp walk({:ok, state, _events} = result, _), do: {result, views(state)}

  defp walk({:awaiting_input, pid, prompt, state, _events} = result, scenario) do
    [one, two] = prompt.options.cards
    second = if prompt.kind == :surveil, do: :graveyard, else: :bottom

    invalid =
      for {left, right} <- [{[one], [one]}, {[], [two]}, {[one | :bad], [two]}, {[], [two, -1]}] do
        {:error, _} = Engine.handle_action(state, pid, {:respond, %{second => right, top: left}})
      end

    next_state =
      case {pid, scenario} do
        {:alice, :leaves_before_choice} -> put_in(state.players.bob.lost?, true)
        {:bob, :leaves_after_choice} -> put_in(state.players.alice.lost?, true)
        _ -> state
      end

    reply =
      if scenario == :reorder,
        do: %{second => [], top: [two, one]},
        else: %{second => [one], top: [two]}

    next = Engine.handle_action(next_state, pid, {:respond, reply})
    {result, views(state), invalid, walk(next, scenario)}
  end

  defp views(state), do: for(pid <- [:alice, :bob], do: Projection.for_player(state, pid))
end

for kind <- [:scry, :surveil],
    scenario <- [
      :both,
      :reorder,
      :empty_first,
      :empty_last,
      :empty_both,
      :leaves_before_choice,
      :leaves_after_choice
    ] do
  row = LibraryReplay.run(kind, scenario)
  digest = :crypto.hash(:sha256, :erlang.term_to_binary(row, [:deterministic]))
  IO.puts("#{kind} #{scenario} #{Base.encode16(digest, case: :lower)}")
end
