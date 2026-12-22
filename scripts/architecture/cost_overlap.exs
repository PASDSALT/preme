# Compare each parsed cost with the exact same IR repeated twice.
alias Preme.{Templates.Slots, IR.Validator}

examples = [
  "{T}",
  "Tap {GRANTOR}",
  "Sacrifice {SELF}",
  "Sacrifice a creature",
  "Discard {SELF}",
  "Discard your hand",
  "Discard a card",
  "Discard a card at random",
  "{1}",
  "Pay 1 life",
  "Pay {E}",
  "Exile {SELF}",
  "Exile {SELF} from your graveyard",
  "Return {SELF} to its owner's hand",
  "Return a creature you control to its owner's hand",
  "Reveal a red card from your hand",
  "Put a +1/+1 counter on {SELF}",
  "Remove a +1/+1 counter from {SELF}"
]

status = fn
  :ok -> :ok
  {:ok, _} -> :ok
  {:error, {tag, _}} -> tag
end

singles =
  for text <- examples do
    {:ok, [one]} = Slots.parse_value(:cost_list, text, %{})
    :ok = Validator.validate_cost_list([one])
    {text, one}
  end

pairs =
  for {left, a} <- singles, {right, b} <- singles do
    parsed = Slots.parse_value(:cost_list, left <> ", " <> right, %{})

    case parsed do
      {:ok, costs} -> true = costs == [a, b]
      {:error, _} -> :ok
    end

    validated = Validator.validate_cost_list([a, b])
    x = status.(parsed)
    y = status.(validated)
    if x != y, do: IO.puts("#{left} + #{right}\t#{x}\t#{y}")

    cond do
      x != y -> :different
      x == :ok -> :accepted
      true -> :same_rejection
    end
  end

IO.inspect(Enum.frequencies(pairs), label: "Ordered pairs")

# Trace parser-only rejections through direct activated abilities on a
# synthetic board. Keep the samples separate from published-card coverage.
defmodule CostOverlap do
  alias Preme.{CardDefinition, Engine, Stack}

  def trace(one) do
    zone = if one == {:exile_from_graveyard, :self}, do: :graveyard, else: :battlefield

    ability = %{
      kind: :activated,
      id: {:line, 1},
      line: 1,
      cost: [one, one],
      source_zones: [zone],
      effect: {:change_life, :gain, :controller, 1}
    }

    :ok = Validator.validate_ability(ability)
    player = %{hand: [entry("Red")], battlefield: [entry("A"), entry("B")], graveyard: []}
    player = Map.update!(player, zone, &[entry("Source", [ability]) | &1])

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: player, b: %{}}
      })

    source =
      Enum.find_value(state.objects, fn {id, obj} -> if obj.definition_id == "Source", do: id end)

    state = put_in(state.objects[source].counters, %{"+1/+1" => 2})
    state |> Engine.handle_action(:a, {:activate_ability, source, ability.id}) |> follow(source)
  end

  defp follow({:awaiting_input, :a, %{kind: :pay_cost_objects} = p, state, _}, source) do
    {:ok, ids} = Stack.solve_pending_cost_prompt(state, p)
    state |> Engine.handle_action(:a, {:respond, ids}) |> follow(source)
  end

  defp follow({:ok, state, _}, source),
    do:
      {:committed, length(state.zones[{:hand, :a}]),
       get_in(state.objects, [source, Access.key(:counters)])}

  defp follow({:error, reason}, _), do: {:rejected, reason}

  defp entry(name, abilities \\ []) do
    %{
      card_def: %CardDefinition{
        oracle_id: name,
        name: name,
        layout: "normal",
        mana_cost: %{R: 1},
        mana_value: 1,
        colors: [:red],
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: abilities,
        supported?: true
      }
    }
  end
end

for {text, one} <- singles,
    Validator.validate_cost_list([one, one]) == :ok,
    match?({:error, _}, Slots.parse_value(:cost_list, text <> ", " <> text, %{})) do
  IO.inspect(CostOverlap.trace(one), label: text)
end
