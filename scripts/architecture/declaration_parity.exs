# Compare public combat callbacks in this fresh VM. Load the pre-extraction
# coordinator last so both runs use the same rules, including the company fix.
defmodule DeclarationReplay do
  alias Preme.{CardDefinition, Combat, Engine}

  defp card(id, keywords, rules) do
    keyword =
      if keywords == [],
        do: [],
        else: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: keywords}]

    static =
      if rules == [],
        do: [],
        else: [
          %{
            id: {:line, 2},
            line: 2,
            kind: :static,
            filter: :self,
            modifications: Enum.map(rules, &{:rule, &1})
          }
        ]

    %{
      card_def: %CardDefinition{
        oracle_id: "card#{id}",
        name: "card#{id}",
        layout: "normal",
        types: [:creature],
        power: id,
        toughness: 6,
        abilities: keyword ++ static,
        supported?: true
      }
    }
  end

  def run do
    for atk <- [[], [:menace], [:flying], [:skulk], [:fear], [:shadow]],
        req <- [
          [],
          [:must_attack],
          [:cant_attack_alone],
          [:must_be_blocked],
          [:must_be_blocked, :max_one_blocker]
        ],
        guard <- [[], [:reach], [:shadow], [:flying]],
        limits <- [
          [],
          [:cant_block_alone],
          [{:block_additional, 1}],
          [:cant_block_alone, {:block_additional, 1}]
        ] do
      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b, :c],
          active_player_id: :a,
          step: :declare_attackers,
          seed: 42,
          players: %{
            a: %{battlefield: [card(1, atk, req), card(2, [], [])]},
            b: %{battlefield: [card(3, guard, limits), card(4, [], [])]},
            c: %{}
          }
        })

      [a, b, x, y] = state.zones.battlefield
      start = Combat.enter_declare_attackers(state, [])
      {:awaiting_input, :a, prompt, s, _} = start

      attacks =
        for dest1 <- [nil, {:player, :b}, {:player, :c}, {:player, :a}],
            dest2 <- [nil, {:player, :b}, {:player, :c}] do
          answer = Map.reject(%{a => dest1, b => dest2}, fn {_, v} -> is_nil(v) end)
          Combat.handle_declare_attackers(s, prompt, answer, %{})
        end

      {:ok, declared, _} =
        Combat.handle_declare_attackers(s, prompt, %{a => {:player, :b}, b => {:player, :b}}, %{})

      block = Combat.enter_declare_blockers(%{declared | step: :declare_blockers}, [])
      {:awaiting_input, :b, %{continuation: {_, _, ctx}} = p, t, _} = block

      blocks =
        for left <- [nil, a, b, [a, b], [a, a], [], 999], right <- [nil, a, b, [b, a]] do
          answer = Map.reject(%{x => left, y => right}, fn {_, v} -> is_nil(v) end)
          Combat.handle_declare_blockers(t, p, answer, ctx)
        end

      ([start, block] ++ attacks ++ blocks)
      |> Enum.map(fn value ->
        :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      end)
    end
  end
end

current = DeclarationReplay.run()

{source, 0} =
  System.cmd("git", ["show", "1a0a6c4eb2c83b21f792efbbbe24a0db321d52b9:lib/preme/combat.ex"])

Code.put_compiler_option(:ignore_module_conflict, true)
Code.compile_string(source)
previous = DeclarationReplay.run()

unless length(previous) == length(current), do: raise("Board counts differ")

for {{before, after_run}, board} <- Enum.with_index(Enum.zip(previous, current)) do
  if before != after_run do
    index = Enum.find_index(Enum.zip(before, after_run), fn {x, y} -> x != y end)
    raise "Declaration replay differs on board #{board}, result #{inspect(index)}"
  end
end

IO.puts("#{length(current)} boards, #{Enum.sum_by(current, &length/1)} identical results")
