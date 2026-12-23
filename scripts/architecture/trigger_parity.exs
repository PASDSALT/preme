# MIX_ENV=test mix run scripts/architecture/trigger_parity.exs
# Replay the same synthetic observations on the two collectors. These are
# inputs to Collection, so the executor does not need to produce every ordering.
revision = "569870802f8549b6f3f897ee8e9e5a2c85bbc3da"

Code.require_file("prior_triggers.exs", __DIR__)
PriorTriggers.load(revision)

alias Preme.{CardDefinition, Engine, Events, IR.Validator, Triggers.Collection}

# Compare the clause inventory independent of module order. The last-time
# test now consumes a map with counters, a projection of the object.
old = Prior.Collection.__manifest_clauses__()
new = Collection.__manifest_clauses__()
true = old["look_back_matcher?/1"] == new["look_back_matcher?/1"]

expected =
  Enum.map(old["extract_subjects/3"], fn
    %{head: [":last_time_counter_removed" | _], body_patterns: []} = record ->
      %{record | body_patterns: ["%{counters: counters}"]}

    record ->
      record
  end)

# Six literal predicates became three observation shapes. Compare the
# unchanged inventory separately from the behavioral parity check below.
partition = fn records ->
  Enum.split_with(records, fn %{head: [tag | _]} -> String.starts_with?(tag, "{:damage,") end)
end

{before_damage, expected} = partition.(expected)
{after_damage, actual} = partition.(new["extract_subjects/3"])
{6, 3} = {length(before_damage), length(after_damage)}
true = Enum.sort(expected) == Enum.sort(actual)
IO.puts("Matched #{length(expected)} predicate records")

abilities =
  for {{event, filter}, id} <-
        Enum.with_index(
          [
            {:sacrificed_batch, {:predicate, :any}},
            {{:any_of, [:dies, :leaves_battlefield, :sacrificed]}, {:predicate, :any}},
            {{:any_of, [:enters_battlefield, :leaves_battlefield]}, :self},
            {{:any_of, [:blocks_creature, :becomes_blocked_by]}, :self},
            {{:any_of, [:blocks, :becomes_blocked]}, :self},
            {{:any_of, [:attacks, :attacks_alone]}, :self},
            {{:any_of, [:draws_card, {:nth_card_drawn, 2}]}, :any},
            {{:any_of, [:time_counter_removed, :last_time_counter_removed]}, :self},
            {{:damage, {:either, :any}}, :self},
            {{:damage, {:either, :self}}, :self},
            {{:damage, {:combat, :player}}, :self},
            {:becomes_tapped, :self},
            {:cast_spell, :any},
            {:life_gained, :any},
            {:cycled, :controller},
            {:discards_card, :controller}
          ],
          1
        ) do
    ability = %{
      kind: :triggered,
      id: id,
      line: id,
      event: event,
      filter: filter,
      effect: {:change_life, :gain, :controller, 1}
    }

    :ok = Validator.validate_ability(ability)
    ability
  end

card = %CardDefinition{
  oracle_id: "watch",
  name: "Watch",
  layout: "normal",
  types: [:creature],
  power: 3,
  toughness: 3,
  abilities: abilities,
  supported?: true
}

{:ok, state, _} =
  Engine.from_setup(%{
    turn_order: [:a, :b],
    players: %{
      a: %{battlefield: [%{card_def: card}]},
      b: %{battlefield: List.duplicate(%{card_def: card}, 2)}
    }
  })

[1, 2, 3] = state.zones.battlefield

sacrifice = %Events.MoveZone{
  object_id: 1,
  from: :battlefield,
  to: {:graveyard, :a},
  reason: :sacrifice
}

hit = %Events.DealDamage{source_id: 1, target: {:player, :b}, amount: 2, combat?: true}

events = [
  sacrifice,
  %{sacrifice | object_id: 2, to: {:graveyard, :b}},
  %{sacrifice | object_id: 3, to: :exile},
  %{sacrifice | reason: :destroy},
  hit,
  %{hit | target: {:object, 2}},
  %Events.DeclareBlockers{player_id: :b, blockers: %{2 => [1], 3 => [1]}},
  %Events.DeclareAttackers{player_id: :a, attackers: %{1 => {:player, :b}}},
  %Events.TapPermanent{player_id: :a, object_id: 1},
  %Events.DrawCard{player_id: :a, draw_number: 2},
  %Events.RemoveCounter{object_id: 2, kind: "time", amount: 2},
  %Events.LifeChange{player_id: :a, delta: 2, new_life: 22},
  %Events.CastSpell{player_id: :b, object_id: 3},
  %Events.DiscardCard{player_id: :a, object_id: 4, new_object_id: 5, reason: :cycling},
  %Events.CardCycled{player_id: :a, object_id: 4, new_object_id: 5, cycle_number: 1}
]

for a <- events, b <- events, c <- events do
  batch = [a, b, c]

  if Prior.Collection.collect(state, batch, state) !== Collection.collect(state, batch, state),
    do: raise("Different collection results for #{inspect(batch)}")
end

IO.puts("Matched #{Integer.pow(length(events), 3)} ordered batches")
