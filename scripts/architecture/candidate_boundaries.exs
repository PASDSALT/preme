# Hash public results across boundaries extracted after revision B.
alias Preme.{CardDefinition, CardStore, Characteristics, Events, Prompt, Stack, Triggers}
alias Preme.Effects.VM
alias Preme.Oracle.Setup
alias Preme.Templates.Slots

record = fn key, rows ->
  digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
  IO.puts("#{key} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
end

types =
  ~w(damage_source damage_recipient damage_kind prevention_subject choice_kind ordinal spell_filter cast_player turn_timing return_dest prevention_damage_source gy_card_types_scope ability_source_filter sacrifice_player hand_cast_spell_filter)a

tables = Slots.manifest_tables()

slots =
  for type <- types do
    {:ok, %{regex: regex} = pattern} = Slots.compile_pattern("{value:#{type}}")
    values = Map.keys(Map.fetch!(tables, type)) |> Enum.sort()

    parsed =
      for raw <- values ++ Enum.map(values, &" #{&1} ") ++ ["", "unknown fixture"] do
        {raw, Regex.run(regex, raw), Slots.parse_value(type, raw, %{})}
      end

    {type, Slots.sample_value(type, 1), Map.delete(pattern, :regex), Regex.source(regex), parsed}
  end

record.(:closed_slots, slots)
record.(:clauses, [Slots.__manifest_clauses__(), Triggers.__manifest_clauses__()])
empty = %{"filler" => 0}

{:ok, state, _} =
  Setup.build(%{"setup" => %{"alice" => empty, "bob" => empty}}, CardStore.new([]))

resume = %{frames: [], ctx: %{controller_id: :alice}, env: %{}, on_complete: nil}

departures =
  for opponents <- [[], [:bob], [:bob, :alice], [:alice, :bob]],
      departed <- [:alice, :bob, :carol] do
    meta = Map.put(resume, :opponents, opponents)
    fun = :handle_choose_opponent_for_control

    prompt = %Prompt{
      id: 1,
      kind: :choose_player,
      player_id: :alice,
      options: %{players: opponents},
      message: "Choose",
      continuation: {VM, fun, meta}
    }

    VM.handle_other_player_departed(
      %{state | pending_prompt: prompt},
      prompt,
      fun,
      {departed, meta},
      []
    )
  end

record.(:departures, departures)

rows =
  for kind <- [:normal, :alternative_cost, :flashback],
      type <- [:instant, :sorcery],
      zone <- [:hand, :graveyard],
      active <- [:alice, :bob] do
    abilities =
      if kind == :normal,
        do: [],
        else: [%{id: {:line, 1}, line: 1, kind: kind, cost: [{:mana, %{G: 1}}]}]

    card = %CardDefinition{
      oracle_id: "sample",
      name: "Sample",
      types: [type],
      layout: "normal",
      mana_cost: %{generic: 2},
      mana_value: 2,
      supported?: true,
      abilities: abilities
    }

    alice = Map.put(empty, Atom.to_string(zone), ["Sample"])

    {:ok, st, _} =
      Setup.build(%{"setup" => %{"alice" => alice, "bob" => empty}}, CardStore.new([card]))

    st = %{st | active_player_id: active}
    [oid] = st.zones[{zone, :alice}]
    snap = Characteristics.snapshot(st)
    actions = Stack.candidate_cast_actions(st, :alice, st.objects[oid], snap.chars[oid], snap)

    results =
      for opts <- [%{}, %{using: :alternative}, %{using: :flashback}, %{as: :artifact}] do
        Stack.cast_spell(st, :alice, oid, opts)
      end

    triggers =
      Triggers.collect(
        st,
        [%Events.LifeChange{player_id: :alice, delta: -1, new_life: 19, reason: :cost}],
        st
      )

    {kind, type, zone, active, actions, results, triggers}
  end

record.(:casts, rows)
