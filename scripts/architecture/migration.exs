defmodule MigrationReplay do
  alias Preme.ContinuousEffect

  def run do
    base = %ContinuousEffect{
      id: 1,
      controller_id: :alice,
      timestamp: 1,
      source_entity_id: 71,
      modifications: [{:layer6, {:grant_keyword, :haste}}]
    }

    for source <- [nil, 7, 12],
        targets <- [nil, [], [7], [12], [7, 12], [7, 8, 12]],
        duration <- [:permanent, :until_end_of_turn, {:until_control_changes, :alice}],
        controller <- [:alice, :bob],
        mode <- [:prospective, :committed] do
      ce = %{
        base
        | source_object_id: source,
          duration: duration,
          affected_object_ids: if(targets, do: MapSet.new(targets))
      }

      effects = [base, %{ce | id: 2}, %{base | id: 3}]

      apply(ContinuousEffect, :on_spell_entry, [effects, 7, 8, controller, mode])
    end
  end
end

rows = MigrationReplay.run()
digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
IO.puts("migration #{Base.encode16(digest, case: :lower)} #{length(rows)}")
