# Compare complete collection results in a standalone VM. This checks
# compatibility, for accepted alternatives. It does not set rules.
revision = "814fbdea8a8b6b2f734fe859cb4263db8d7e4e37"

Code.require_file("prior_triggers.exs", __DIR__)
PriorTriggers.load(revision)

alias Preme.{Engine, CardDefinition, Events}

abilities =
  for {event, id} <-
        Enum.with_index(
          [
            {:damage, {:either, :any}},
            {:damage, {:combat, :any}},
            {:damage, {:either, :self}},
            {:damage, {:combat, :player}},
            {:damage, {:combat, :creature}},
            {:damage, {:noncombat, :opponent}},
            :becomes_tapped,
            {:any_of, [{:damage, {:either, :any}}, {:damage, {:combat, :any}}]},
            {:any_of, [{:damage, {:combat, :player}}, {:damage, {:combat, :creature}}]}
          ],
          1
        ) do
    ab = %{
      kind: :triggered,
      id: id,
      line: id,
      event: event,
      filter: if(event == {:damage, {:noncombat, :opponent}}, do: :controller, else: :self),
      effect: {:change_life, :gain, :controller, 1}
    }

    :ok = Preme.IR.Validator.validate_ability(ab)
    ab
  end

hit = Enum.find(abilities, &(&1.event == {:damage, {:combat, :player}}))
limited = Map.merge(hit, %{id: :limited, line: length(abilities) + 1, max_triggers_per_turn: 1})
:ok = Preme.IR.Validator.validate_ability(limited)

card = %CardDefinition{
  oracle_id: "a",
  name: "A",
  layout: "normal",
  types: [:creature],
  power: 4,
  toughness: 4,
  abilities: abilities ++ [limited],
  supported?: true
}

{:ok, s, _} =
  Engine.from_setup(%{
    turn_order: [:a, :b],
    players: Map.new([:a, :b], &{&1, %{battlefield: [%{card_def: card}]}})
  })

hits =
  for {src, t, n, c} <- [
        {1, {:player, :b}, 1, true},
        {2, {:player, :a}, 3, false},
        {1, {:object, 2}, 2, true},
        {1, {:object, 1}, 1, false},
        {2, {:object, 1}, 1, true},
        {nil, {:object, 1}, 2, false},
        {1, {:player, :b}, 0, true},
        {1, {:player, :b}, 1, false}
      ],
      do: %Events.DealDamage{source_id: src, target: t, amount: n, combat?: c}

pool = [%Events.TapPermanent{player_id: :a, object_id: 1} | hits]

# The archived controller filter carried the victim in the subject too.
# Translate only that redundant copy after checking it against the actual hit.
translate = fn
  %{
    triggering_subject: {:noncombat_damage, src, victim},
    triggering_event: %Events.DealDamage{source_id: src, target: {:player, victim}}
  } = trigger ->
    %{trigger | triggering_subject: {:object, src}}

  trigger ->
    trigger
end

for a <- pool, b <- pool, c <- pool do
  events = [a, b, c]
  {prior, emitted} = Prior.Collection.collect(s, events, s)
  old = {%{prior | pending_triggers: Enum.map(prior.pending_triggers, translate)}, emitted}
  new = Preme.Triggers.Collection.collect(s, events, s)
  if old !== new, do: raise("collection differs for #{inspect(events)}")
end

IO.puts("#{Integer.pow(length(pool), 3)} ordered batches matched")

# Count observer enumerations on one batch with two sources, two
# damaged objects and one damaged player. No timing threshold.
for mod <- [Prior.Collection, Preme.Triggers.Collection] do
  mfa = {mod, :candidate_trigger_oids, 1}
  :erlang.trace_pattern(mfa, true, [:call_count])
  mod.collect(s, [Enum.at(hits, 0), Enum.at(hits, 2), Enum.at(hits, 4)], s)
  IO.inspect({mod, :erlang.trace_info(mfa, :call_count)})
  :erlang.trace_pattern(mfa, false, [:call_count])
end
