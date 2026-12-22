# Resume an object payment and inspect the subsequent prompt before commitment.
alias Preme.{CardDefinition, CardStore, Events, Prompt, SpecialActions}
alias Preme.Oracle.Setup

card = %CardDefinition{
  oracle_id: "candidate",
  name: "Candidate",
  layout: "normal",
  types: [:creature],
  power: 1,
  toughness: 1,
  abilities: [],
  supported?: true
}

cards = List.duplicate("Candidate", 3)
alice = %{"filler" => 0, "hand" => cards, "battlefield" => cards, "graveyard" => cards}

{:ok, state, _} =
  Setup.build(%{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}, CardStore.new([card]))

[source | _] = state.zones.battlefield

action = %{
  object_id: source,
  entity_id: state.objects[source].entity_id,
  card_name: "Candidate",
  selected_cost_oids: MapSet.new(),
  selected_cost_events: [
    %Events.LifeChange{player_id: :alice, delta: -1, new_life: 19, reason: :cost}
  ],
  pre_action_state: state,
  mana_abilities_activated: [],
  non_reversible?: false
}

prompt = %Prompt{
  id: 1,
  player_id: :alice,
  kind: :pay_cost_objects,
  options: %{},
  message: "",
  continuation: nil
}

for {kind, zone} <- [
      sacrifice: :battlefield,
      return: :battlefield,
      exile_permanent: :battlefield,
      discard: {:hand, :alice},
      reveal_from_hand: {:hand, :alice},
      exile_from_graveyard: {:graveyard, :alice}
    ] do
  [_, a, b] = state.zones[zone]
  next_kind = if kind == :return, do: :return_to_hand, else: kind

  rows =
    for filtered <- [false, true], amount <- [2, 20], answer <- [[b, a], [a, a], [], [b, -1]] do
      data = %{
        action_ctx: action,
        cost_kind: kind,
        filtered_cost?: filtered,
        count: 2,
        candidates: [a, b],
        remaining_non_mana: [{:pay_life, amount}, {next_kind, :any, 1}]
      }

      result = SpecialActions.handle_pay_cost_objects(state, prompt, answer, data)

      if answer == [b, a] and amount == 2 do
        expected =
          if kind == :reveal_from_hand, do: state.zones[zone], else: [hd(state.zones[zone])]

        {:awaiting_input, :alice, %Prompt{options: %{candidates: ^expected}}, _, []} = result
      end

      {filtered, amount, answer, result}
    end

  digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
  IO.puts("#{kind} #{length(rows)} #{Base.encode16(digest)}")
end
