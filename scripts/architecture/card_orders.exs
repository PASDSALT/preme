# Exercise public adapter entry points, including answers that bypass preflight.
defmodule CardOrders do
  alias Preme.{CardDefinition, CardStore}
  alias Preme.Oracle.{Setup, StepExecutor}

  defp card(name, abilities, cost \\ %{}) do
    %CardDefinition{
      oracle_id: name,
      name: name,
      mana_cost: cost,
      mana_value: map_size(cost),
      types: [:artifact],
      layout: "normal",
      supported?: true,
      abilities: abilities
    }
  end

  defp source(path) do
    {cost, effect} =
      case path do
        :mill ->
          {[:tap], {:mill, :controller, 2}}

        side when side in [:top, :bottom] ->
          dest = if side == :top, do: :top_any_order, else: :bottom_any_order

          {[:tap],
           {:look_top_and_pick, :controller, 2, :any,
            %{max: 0, reveal?: false, destination: :hand, rest_destination: dest}}}

        _ ->
          {[:tap, :discard_hand], {:add_mana_choice, [:R, :G], 1}}
      end

    card("Source", [
      %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        source_zones: [:battlefield],
        cost: cost,
        effect: effect,
        targets: []
      }
    ])
  end

  def run(path, scenario) do
    store =
      CardStore.new([source(path), card("A", []), card("B", []), card("Spell", [], %{R: 1})])

    pair = if scenario == :identical, do: ["A", "A"], else: [%{"a" => "A"}, %{"b" => "B"}]

    {hand, library} =
      case path do
        :pay -> {[%{"spell" => "Spell"} | pair], []}
        :activate -> {pair, []}
        _ -> {[], pair}
      end

    alice = %{
      "filler" => 0,
      "hand" => hand,
      "library" => library,
      "battlefield" => [%{"src" => "Source"}]
    }

    {:ok, state, labels} =
      Setup.build(%{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}, store)

    key = if path in [:top, :bottom], do: "library_order", else: "graveyard_order"
    order = ["b", "a"]

    choice =
      case scenario do
        :reverse -> %{key => order}
        :illegal_rejected -> %{"illegal" => %{key => ["a"]}, key => order}
        :illegal_accepted -> %{"illegal" => %{key => order}}
        :bad_label -> %{key => ["missing", "a"]}
        :partial -> %{key => ["b"]}
        :duplicate -> %{key => ["b", "b"]}
        :malformed -> %{key => "bad"}
        :side -> %{key => %{Atom.to_string(path) => order}}
        _ -> %{}
      end

    choices = %{"alice" => choice}
    activate = %{"card" => "src", "line" => 1}

    steps =
      case path do
        :activate ->
          [%{"activate" => Map.put(activate, "mana", "R"), "choices" => choices}]

        :pay ->
          [
            %{
              "cast" => %{"card" => "spell", "pay" => [%{"ability" => "src", "line" => 1}]},
              "choices" => choices
            }
          ]

        _ ->
          [%{"activate" => activate}, %{"pass_until" => "stack_empty", "choices" => choices}]
      end

    zone = if key == "library_order", do: "library", else: "graveyard"
    edge = if path == :bottom, do: "bottom", else: "top"

    checks =
      if scenario in [:reverse, :illegal_rejected, :side],
        do: %{edge => order},
        else: %{"count" => 2}

    expect = %{zone => checks}
    expect = if path == :activate, do: Map.put(expect, "mana_pool", %{"R" => 1}), else: expect
    StepExecutor.run_steps(state, steps ++ [%{"expect" => %{"alice" => expect}}], labels)
  end
end

for path <- [:mill, :activate, :pay, :top, :bottom] do
  extra = if path in [:top, :bottom], do: [:identical, :side], else: [:malformed]

  for scenario <-
        [
          :reverse,
          :default,
          :illegal_rejected,
          :illegal_accepted,
          :bad_label,
          :partial,
          :duplicate
        ] ++ extra do
    IO.puts("#{path} #{scenario} #{inspect(CardOrders.run(path, scenario))}")
  end
end
