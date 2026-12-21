# MIX_ENV=test mix run scripts/architecture/rollout.exs
# Report medians, with no timing assertions. Each sample starts at the same
# main phase, submits two passes and observes each transition from both seats.
alias Preme.{CardDefinition, CardStore, Engine, Projection}
alias Preme.Playtest.Attempt

card = %CardDefinition{
  oracle_id: "sample",
  name: "Sample",
  layout: "normal",
  types: [:land],
  subtypes: ["Forest"],
  supported?: true
}

seat = %{
  "library" => List.duplicate("Sample", 20),
  "hand" => ["Sample"],
  "battlefield" => List.duplicate("Sample", 6),
  "filler" => 0
}

{:ok, initial, _} =
  Preme.Oracle.Setup.build(%{"setup" => %{"alice" => seat, "bob" => seat}}, CardStore.new([card]))

seats = [:alice, :bob]

run = fn mode ->
  Enum.map_reduce(seats, initial, fn pid, state ->
    {actions, _} = Engine.legal_actions_with_stats(state, pid)
    true = :pass_priority in actions
    {:ok, next, events} = Attempt.run(state, pid, :pass_priority, [])

    views =
      case mode do
        :independent -> Map.new(seats, &{&1, Projection.for_player(next, &1)})
        :transitions -> nil
        _ -> Projection.for_players(next, seats)
      end

    observed =
      if mode in [:independent, :shared] do
        filter = Projection.event_filter(events, state, next)
        Enum.map(seats, filter)
      end

    {{views, observed, events}, next}
  end)
end

true = run.(:independent) == run.(:shared)

for mode <- [:transitions, :independent, :shared, :shared_without_event_filter] do
  run.(mode)

  times =
    for _ <- 1..5 do
      {us, _} =
        :timer.tc(fn -> for _ <- 1..100, do: run.(mode) |> elem(1) |> Map.fetch!(:step) end)

      us
    end

  median = Enum.at(Enum.sort(times), 2)
  IO.puts("#{mode} #{round(200_000_000 / median)} transitions/s")
end
