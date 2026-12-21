defmodule Preme.Combat.DeclarationsTest do
  use ExUnit.Case, async: true
  alias Preme.Combat.{AttackDeclaration, Evasion}

  test "offers and validation match the highest-scoring legal two-creature attacks" do
    targets = [player: :a, player: :b, object: 9]

    facts =
      for legal <- subsets(targets),
          must <- [true, false],
          specific <- [[], [:a], [:a, :b]],
          do: {legal, must, MapSet.new(specific)}

    answers =
      for a <- [nil | targets], b <- [nil | targets] do
        for {id, dest} <- [{1, a}, {2, b}], dest != nil, into: %{}, do: {id, dest}
      end

    for left <- facts, right <- facts, alone <- subsets([1, 2]) do
      inputs = [Tuple.insert_at(left, 0, 1), Tuple.insert_at(right, 0, 2)]
      restricted = MapSet.new(alone)
      plan = AttackDeclaration.new(inputs, targets, restricted)

      legal =
        for answer <- answers,
            not (map_size(answer) == 1 and hd(Map.keys(answer)) in restricted),
            Enum.all?(inputs, fn {id, allowed, _, _} ->
              not Map.has_key?(answer, id) or answer[id] in allowed
            end) do
          # Each applicable requirement earns one point. No dependency on
          # the implementation's ordering of restrictions and requirements.
          score =
            for {id, _, must, players} <- inputs, Map.has_key?(answer, id), reduce: 0 do
              n ->
                n + if(must, do: 1, else: 0) + Enum.count(players, &(answer[id] == {:player, &1}))
            end

          {answer, score}
        end

      best = legal |> Enum.map(&elem(&1, 1)) |> Enum.max()
      winners = for {answer, ^best} <- legal, do: answer
      accepted = Enum.filter(answers, &(AttackDeclaration.validate(plan, &1) == :ok))
      assert accepted == winners

      expected =
        for id <- [1, 2],
            destinations = Enum.filter(targets, fn t -> Enum.any?(winners, &(&1[id] == t)) end),
            destinations != [],
            into: %{},
            do: {id, destinations}

      assert plan.options.targets_by_attacker == expected
      assert plan.options.candidates == Enum.sort(Map.keys(expected))
      # Required attackers are explicit demands. An optional partner may
      # also be needed to make the entire declaration legal.
      for id <- plan.options.required_attackers,
          do: assert(Enum.all?(winners, &Map.has_key?(&1, id)))
    end
  end

  test "evasion keywords compose, including asymmetric shadow exceptions and power ties" do
    attacks = subsets([:flying, :horsemanship, :shadow, :skulk, :intimidate, :fear])
    blocks = subsets([:flying, :reach, :horsemanship, :shadow])

    for a <- attacks,
        b <- blocks,
        power <- [1, 2, 3],
        artifact <- [true, false],
        colors <- [[], [:black], [:red], [:red, :black]],
        ignore <- [true, false],
        as_shadow <- [true, false] do
      attacker = %{keywords: MapSet.new(a), power: 2, colors: [:red]}

      blocker = %{
        keywords: MapSet.new(b),
        power: power,
        colors: colors,
        types: if(artifact, do: [:artifact, :creature], else: [:creature])
      }

      shadow_ok =
        case {:shadow in a and not ignore, :shadow in b} do
          {true, false} -> as_shadow
          {false, true} -> false
          _ -> true
        end

      reasons = [
        cannot_block_flying: :flying in a and :flying not in b and :reach not in b,
        cannot_block_fear: :fear in a and not artifact and :black not in colors,
        cannot_block_intimidate: :intimidate in a and not artifact and :red not in colors,
        cannot_block_skulk: :skulk in a and power == 3,
        cannot_block_shadow: not shadow_ok,
        cannot_block_horsemanship: :horsemanship in a and :horsemanship not in b
      ]

      expected = Enum.find_value(reasons, :ok, fn {reason, applies} -> applies && reason end)

      assert Evasion.check(attacker, blocker, %{ignore?: ignore, as_shadow?: as_shadow}) ==
               expected
    end
  end

  defp subsets([]), do: [[]]

  defp subsets([first | rest]) do
    tail = subsets(rest)
    tail ++ Enum.map(tail, &[first | &1])
  end
end
