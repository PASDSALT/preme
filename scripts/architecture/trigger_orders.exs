# Replay synthetic pending batches through both explicit and target-derived ordering.
defmodule TriggerOrders do
  alias Preme.Oracle.ChoicePool
  @labels %{"s" => 1, "g" => 2, "a" => 3, "b" => 4}

  def run(module) do
    own = %{source_entity_id: 1, line: 1, for_entity_id: nil}
    grant = Map.merge(own, %{from_entity_id: 2, from_line: 3})

    triggers = [
      own,
      %{own | line: 2},
      %{own | line: nil},
      %{own | source_entity_id: 2},
      grant,
      %{grant | from_line: 4},
      %{grant | from_entity_id: 1}
    ]

    variants = for trigger <- triggers, eid <- [nil, 3, 4], do: %{trigger | for_entity_id: eid}

    entries =
      for attrs <- [
            %{},
            %{"line" => 1},
            %{"line" => 2},
            %{"from" => "g"},
            %{"from" => "s", "line" => 3},
            %{"from" => "g", "line" => 3}
          ],
          event <- [%{}, %{"for" => "a"}, %{"for" => "b"}],
          do: Map.merge(attrs, event) |> Map.put("trigger", "s")

    invalid = [
      %{"trigger" => "missing"},
      %{"trigger" => "s", "line" => 0},
      %{"trigger" => "s", "for" => 7},
      %{"trigger" => "s", "from" => "missing"},
      %{"trigger" => "s", "for" => "missing"},
      %{"trigger" => "s", "extra" => 1}
    ]

    explicit = ["s", "g", "missing", 1 | entries ++ invalid]

    orders =
      [nil, [], ["s"], ["s", "s", "s"]] ++
        for a <- explicit, b <- ["s" | entries], do: [a, b]

    targets =
      [[], [hd(entries)]] ++ for a <- entries ++ invalid, b <- entries, do: [a, b]

    batches = for a <- variants, b <- variants, do: [Map.put(a, :id, 11), Map.put(b, :id, 22)]
    pools = Enum.map(targets, &ChoicePool.new(%{"alice" => %{"trigger_targets" => &1}}))

    record(
      :explicit,
      for batch <- batches, order <- orders do
        module.translate_trigger_order(@labels, batch, order)
      end
    )

    record(
      :inferred,
      for batch <- batches, pool <- pools do
        module.order_from_trigger_targets(batch, pool, :alice, @labels)
      end
    )
  end

  defp record(name, results) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(results, [:deterministic]))
    IO.puts("#{name} #{length(results)} #{Base.encode16(digest, case: :lower)}")
  end
end
TriggerOrders.run(Preme.Oracle.TriggerOrder)
