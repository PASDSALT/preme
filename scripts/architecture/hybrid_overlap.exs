# Small independent enumerator for concrete costs and unrestricted pools.
alias Preme.{ManaCost, ManaPool, Oracle.ManaPlanning}
pools = for w <- 0..3, u <- 0..3, c <- 0..4, do: {w, u, c, ManaPool.from_map(%{W: w, U: u, C: c})}

counts =
  for a <- 0..2, b <- 0..2, g <- 0..1 do
    cost =
      %{{:hybrid, :W, :U} => a, {:hybrid_2, :W} => b, :generic => g}
      |> Map.reject(fn {_, v} -> v == 0 end)

    expected =
      for blue <- 0..a, generic_pairs <- 0..b do
        %{W: a - blue + b - generic_pairs, U: blue, generic: g + 2 * generic_pairs}
        |> Map.reject(fn {_, v} -> v == 0 end)
      end

    for actual <- [ManaCost.expand_hybrid_costs(cost), ManaPlanning.expand_hybrid_costs(cost)] do
      true = Enum.sort(actual) == Enum.sort(expected)
    end

    for {w, u, c, pool} <- pools do
      payable =
        Enum.any?(expected, fn option ->
          dw = w - Map.get(option, :W, 0)
          du = u - Map.get(option, :U, 0)
          dw >= 0 and du >= 0 and dw + du + c >= Map.get(option, :generic, 0)
        end)

      ^payable = ManaPool.can_pay?(pool, cost)
    end

    length(pools)
  end

IO.puts("#{length(counts)} hybrid expansions and #{Enum.sum(counts)} pool checks matched")
