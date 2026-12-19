defmodule Preme.ManaCost do
  @moduledoc """
  Pure mana-cost parsing, canonicalization, merging, color derivation (CR 202.2),
  and mana value calculation (CR 202.3).

  Mana types use `:W | :U | :B | :R | :G | :C`; card colors derived from a mana
  cost use `:white | :blue | :black | :red | :green` (CR 105.1 vs CR 106.1b).
  """

  @mana_colors [:W, :U, :B, :R, :G]
  @color_rank %{W: 0, U: 1, B: 2, R: 3, G: 4}
  # CR 107.4 canonical hybrid mana symbol order and notation.
  @cr107_hybrid_symbols %{
    {:W, :U} => {0, "W/U"},
    {:W, :B} => {1, "W/B"},
    {:U, :B} => {2, "U/B"},
    {:U, :R} => {3, "U/R"},
    {:B, :R} => {4, "B/R"},
    {:B, :G} => {5, "B/G"},
    {:R, :G} => {6, "R/G"},
    {:W, :R} => {7, "R/W"},
    {:W, :G} => {8, "G/W"},
    {:U, :G} => {9, "G/U"}
  }
  @mana_types [:W, :U, :B, :R, :G, :C]
  @concrete_keys [:generic, :S | @mana_types]

  @mana_to_card_color %{
    W: :white,
    U: :blue,
    B: :black,
    R: :red,
    G: :green
  }

  @card_color_order [:white, :blue, :black, :red, :green]

  @symbol_map %{
    "W" => :W,
    "U" => :U,
    "B" => :B,
    "R" => :R,
    "G" => :G,
    "C" => :C,
    "S" => :S,
    "X" => :X
  }

  @type mana_color :: :W | :U | :B | :R | :G
  @type mana_type :: mana_color() | :C
  @type card_color :: :white | :blue | :black | :red | :green
  @type hybrid_key :: {:hybrid, mana_color(), mana_color()} | {:hybrid_2, mana_color()}
  @type cost_key :: mana_type() | :generic | :S | :X | hybrid_key()
  @type t :: %{optional(cost_key()) => non_neg_integer()} | nil
  @type normalized :: %{optional(cost_key()) => pos_integer()}

  @spec mana_types() :: [mana_type()]
  def mana_types, do: @mana_types

  @spec card_color_order() :: [card_color()]
  def card_color_order, do: @card_color_order

  @doc """
  Parses a Scryfall mana cost string such as `"{3}{G}{G}{G}"`, `"{G/W}"`,
  `"{X}{R}"`, or `""` without raising. Unsupported symbols (e.g. Phyrexian,
  snow, 2-brid) return `{:error, {:unsupported_mana_symbol, sym}}`.
  """
  @spec parse(String.t() | nil) :: {:ok, normalized()} | {:error, term()}
  def parse(nil), do: {:ok, %{}}
  def parse(""), do: {:ok, %{}}

  def parse(str) when is_binary(str) do
    tokens = Regex.scan(~r/\{([^}]+)\}/, str)
    reconstructed = Enum.map_join(tokens, "", fn [full, _] -> full end)

    if reconstructed != str do
      {:error, {:invalid_mana_cost_string, str}}
    else
      parse_tokens(tokens)
    end
  end

  def parse(other), do: {:error, {:invalid_mana_cost_string, other}}

  defp parse_tokens(tokens) do
    Enum.reduce_while(tokens, {:ok, %{}}, fn [_full, sym], {:ok, acc} ->
      case parse_symbol(sym) do
        {:ok, :zero} ->
          {:cont, {:ok, acc}}

        {:ok, {:generic, n}} ->
          {:cont, {:ok, Map.update(acc, :generic, n, &(&1 + n))}}

        {:ok, key} ->
          {:cont, {:ok, Map.update(acc, key, 1, &(&1 + 1))}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp parse_symbol(sym) do
    case Map.fetch(@symbol_map, sym) do
      {:ok, key} -> {:ok, key}
      :error -> parse_generic_or_hybrid_symbol(sym)
    end
  end

  defp parse_generic_or_hybrid_symbol(sym) do
    if Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, sym) do
      case String.to_integer(sym) do
        0 -> {:ok, :zero}
        n -> {:ok, {:generic, n}}
      end
    else
      parse_hybrid_symbol(sym)
    end
  end

  defp parse_hybrid_symbol(sym) do
    case String.split(sym, "/") do
      ["2", b_str] ->
        case Map.fetch(@symbol_map, b_str) do
          {:ok, b} when b in @mana_colors -> {:ok, {:hybrid_2, b}}
          _ -> {:error, {:unsupported_mana_symbol, sym}}
        end

      [a_str, b_str] ->
        with {:ok, a} when a in @mana_colors <- Map.fetch(@symbol_map, a_str),
             {:ok, b} when b in @mana_colors <- Map.fetch(@symbol_map, b_str),
             true <- a != b,
             {:ok, key} <- canonicalize_hybrid(a, b) do
          {:ok, key}
        else
          _ -> {:error, {:unsupported_mana_symbol, sym}}
        end

      _ ->
        {:error, {:unsupported_mana_symbol, sym}}
    end
  end

  @spec zero?(t()) :: boolean()
  def zero?(nil), do: true
  def zero?(%{} = cost), do: not Enum.any?(cost, fn {_k, v} -> is_integer(v) and v > 0 end)

  @spec has_x?(t()) :: boolean()
  def has_x?(cost) when is_map(cost) do
    case Map.get(cost, :X) do
      v when is_integer(v) and v > 0 -> true
      _ -> false
    end
  end

  def has_x?(_), do: false

  @doc """
  CR 202.2 / CR 202.2d: Derives card colors from `cost` in WUBRG order.
  """
  @spec colors(t()) :: [card_color()]
  def colors(nil), do: []

  def colors(cost) when is_map(cost) do
    present =
      Enum.reduce(cost, MapSet.new(), fn
        {k, v}, acc when is_integer(v) and v > 0 ->
          MapSet.union(acc, MapSet.new(symbol_card_colors(k)))

        _, acc ->
          acc
      end)

    Enum.filter(@card_color_order, &MapSet.member?(present, &1))
  end

  @doc """
  CR 202.3: Computes the mana value of a mana cost map.
  """
  @spec mana_value(t(), keyword()) :: non_neg_integer()
  def mana_value(cost, opts \\ [])
  def mana_value(nil, _opts), do: 0

  def mana_value(cost, opts) when is_map(cost) do
    x_value = Keyword.get(opts, :x_value, 0)

    Enum.reduce(cost, 0, fn
      {:X, v}, acc when is_integer(v) and v > 0 -> acc + v * x_value
      # CR 202.3f: Monocolored {2/C} hybrid uses its largest component (2).
      {{:hybrid_2, _c}, v}, acc when is_integer(v) and v > 0 -> acc + 2 * v
      {_k, v}, acc when is_integer(v) and v > 0 -> acc + v
      _, acc -> acc
    end)
  end

  @spec substitute_x(t(), non_neg_integer()) :: normalized()
  def substitute_x(nil, _x_value), do: %{}

  def substitute_x(cost, x_value)
      when is_map(cost) and is_integer(x_value) and x_value >= 0 do
    case Map.pop(cost, :X, 0) do
      {n, rest} when is_integer(n) and n > 0 and x_value > 0 ->
        merge(rest, %{generic: n * x_value})

      {_n, rest} ->
        rest
        |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
        |> Map.new()
    end
  end

  @spec normalize(term()) :: {:ok, normalized()} | {:error, term()}
  def normalize(nil), do: {:ok, %{}}

  def normalize(cost) when is_map(cost) and not is_struct(cost) do
    Enum.reduce_while(cost, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case canonicalize_key(k) do
        {:ok, _} when v === 0 ->
          {:cont, {:ok, acc}}

        {:ok, canon_k} when is_integer(v) and v > 0 ->
          {:cont, {:ok, Map.update(acc, canon_k, v, &(&1 + v))}}

        _ ->
          {:halt, {:error, {:invalid_mana_cost, cost}}}
      end
    end)
  end

  def normalize(other), do: {:error, {:invalid_mana_cost, other}}

  @spec canonicalize_key(term()) :: {:ok, cost_key()} | :error
  def canonicalize_key(k) when k in @concrete_keys or k == :X, do: {:ok, k}
  def canonicalize_key({:hybrid, a, b}), do: canonicalize_hybrid(a, b)
  def canonicalize_key({:hybrid_2, c}) when c in @mana_colors, do: {:ok, {:hybrid_2, c}}
  def canonicalize_key(_), do: :error

  @doc "Multiplies every positive component in `cost` by non-negative integer `k` (CR 702.24a)."
  @spec scale(t(), non_neg_integer()) :: normalized()
  def scale(_cost, 0), do: %{}
  def scale(nil, _k), do: %{}

  def scale(cost, k) when is_map(cost) and is_integer(k) and k > 0 do
    cost
    |> Enum.filter(fn {_key, v} -> is_integer(v) and v > 0 end)
    |> Map.new(fn {key, v} -> {key, v * k} end)
  end

  @spec merge(t(), t()) :: normalized()
  def merge(cost_a, cost_b) do
    a = cost_a || %{}
    b = cost_b || %{}

    Map.merge(a, b, fn _k, v1, v2 -> v1 + v2 end)
    |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
    |> Map.new()
  end

  @doc "Returns `true` if `cost` contains any hybrid (`{:hybrid, _, _}` or `{:hybrid_2, _}`) symbol with positive count."
  @spec has_hybrid?(t()) :: boolean()
  def has_hybrid?(nil), do: false

  def has_hybrid?(cost) when is_map(cost) do
    Enum.any?(cost, fn
      {{:hybrid, _, _}, v} when is_integer(v) and v > 0 -> true
      {{:hybrid_2, _}, v} when is_integer(v) and v > 0 -> true
      _ -> false
    end)
  end

  @doc "Returns `true` if `cost` contains any `{:hybrid_2, _}` monocolored 2-brid symbol."
  @spec has_hybrid_2?(t()) :: boolean()
  def has_hybrid_2?(nil), do: false

  def has_hybrid_2?(cost) when is_map(cost) do
    Enum.any?(cost, fn
      {{:hybrid_2, _}, v} when is_integer(v) and v > 0 -> true
      _ -> false
    end)
  end

  @doc """
  Formats a `ManaCost.t()` map into standard mana symbol notation (CR 107.4),
  such as `"{3}{B}"`, `"{X}{R}"`, `"{W/U}"`, or `"{0}"` for an empty cost.
  """
  @spec format(t()) :: String.t()
  def format(nil), do: "{0}"

  def format(cost) when is_map(cost) do
    x_part = repeat_symbol("X", Map.get(cost, :X, 0))
    generic = Map.get(cost, :generic, 0)
    generic_part = if is_integer(generic) and generic > 0, do: "{#{generic}}", else: ""
    colorless_part = repeat_symbol("C", Map.get(cost, :C, 0))

    hybrids_2_part =
      Enum.map_join(@mana_colors, "", fn c ->
        repeat_symbol("2/#{c}", Map.get(cost, {:hybrid_2, c}, 0))
      end)

    hybrids_part =
      cost
      |> Enum.filter(fn
        {{:hybrid, _, _}, v} -> is_integer(v) and v > 0
        _ -> false
      end)
      |> Enum.sort_by(fn {{:hybrid, a, b}, _} -> elem(hybrid_cr107_info(a, b), 0) end)
      |> Enum.map_join("", fn {{:hybrid, a, b}, n} ->
        {_rank, sym} = hybrid_cr107_info(a, b)
        repeat_symbol(sym, n)
      end)

    colors_part =
      Enum.map_join(@mana_colors, "", fn c ->
        repeat_symbol(Atom.to_string(c), Map.get(cost, c, 0))
      end)

    snow_part = repeat_symbol("S", Map.get(cost, :S, 0))

    joined =
      x_part <>
        generic_part <>
        colorless_part <> hybrids_2_part <> hybrids_part <> colors_part <> snow_part

    if joined == "", do: "{0}", else: joined
  end

  defp repeat_symbol(sym, n) when is_integer(n) and n > 0 do
    String.duplicate("{#{sym}}", n)
  end

  defp repeat_symbol(_sym, _n), do: ""

  defp hybrid_cr107_info(a, b) do
    case canonicalize_hybrid(a, b) do
      {:ok, {:hybrid, ca, cb}} ->
        Map.get(@cr107_hybrid_symbols, {ca, cb}, {99, "#{ca}/#{cb}"})

      :error ->
        {99, "#{a}/#{b}"}
    end
  end

  @doc """
  CR 107.4e / CR 601.2b: Expands any `{:hybrid, a, b}` and `{:hybrid_2, c}` symbols in
  `cost` into the deduplicated list of concrete nonhybrid equivalent mana costs.
  """
  @spec expand_hybrid_costs(t()) :: [normalized()]
  def expand_hybrid_costs(nil), do: [%{}]

  def expand_hybrid_costs(cost) when is_map(cost) do
    {hybrids, base_pairs} =
      Enum.split_with(cost, fn
        {{:hybrid, _, _}, v} when is_integer(v) and v > 0 -> true
        {{:hybrid_2, _}, v} when is_integer(v) and v > 0 -> true
        _ -> false
      end)

    base =
      base_pairs
      |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
      |> Map.new()

    if hybrids == [] do
      [base]
    else
      hybrids
      |> Enum.sort()
      |> Enum.reduce([base], &expand_hybrid_entry/2)
      |> Enum.uniq()
    end
  end

  @doc """
  Expands only `{:hybrid_2, c}` symbols in `cost` into `{c}` vs `{generic: 2}` branches,
  preserving any two-color `{:hybrid, a, b}` symbols for fixed-demand flow solvers.
  """
  @spec expand_hybrid_2_costs(t()) :: [normalized()]
  def expand_hybrid_2_costs(nil), do: [%{}]

  def expand_hybrid_2_costs(cost) when is_map(cost) do
    {hybrids2, base_pairs} =
      Enum.split_with(cost, fn
        {{:hybrid_2, _}, v} when is_integer(v) and v > 0 -> true
        _ -> false
      end)

    base =
      base_pairs
      |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
      |> Map.new()

    if hybrids2 == [] do
      [base]
    else
      hybrids2
      |> Enum.sort()
      |> Enum.reduce([base], &expand_hybrid_entry/2)
      |> Enum.uniq()
    end
  end

  defp expand_hybrid_entry({{:hybrid, a, b}, count}, acc) do
    for acc_map <- acc, k <- 0..count do
      acc_map
      |> add_opt_mana(a, count - k)
      |> add_opt_mana(b, k)
    end
  end

  defp expand_hybrid_entry({{:hybrid_2, c}, count}, acc) do
    for acc_map <- acc, k <- 0..count do
      acc_map
      |> add_opt_mana(c, count - k)
      |> add_opt_mana(:generic, 2 * k)
    end
  end

  defp add_opt_mana(map, _key, 0), do: map
  defp add_opt_mana(map, key, n) when n > 0, do: Map.update(map, key, n, &(&1 + n))

  defp canonicalize_hybrid(a, b) when a in @mana_colors and b in @mana_colors and a != b do
    if Map.fetch!(@color_rank, a) <= Map.fetch!(@color_rank, b) do
      {:ok, {:hybrid, a, b}}
    else
      {:ok, {:hybrid, b, a}}
    end
  end

  defp canonicalize_hybrid(_, _), do: :error

  defp symbol_card_colors(c) when c in @mana_colors, do: [Map.fetch!(@mana_to_card_color, c)]

  defp symbol_card_colors({:hybrid, a, b}),
    do: [Map.fetch!(@mana_to_card_color, a), Map.fetch!(@mana_to_card_color, b)]

  defp symbol_card_colors({:hybrid_2, c}), do: [Map.fetch!(@mana_to_card_color, c)]

  defp symbol_card_colors(_), do: []

  @doc """
  CR 118.7 / CR 118.7a–d: Subtracts `delta` from `mana`.
  Generic reductions affect only `:generic`, flooring at `0`.
  Colored/colorless reductions (when `reduces_colored?` is true) reduce that
  component first and spill any excess into `:generic`.
  """
  @spec subtract(normalized(), map(), boolean()) :: normalized()
  def subtract(mana, delta, reduces_colored? \\ false) do
    if reduces_colored? and has_hybrid?(mana) do
      raise ArgumentError,
            "CR 601.2b violation: colored/colorless cost reduction cannot be applied to unexpanded hybrid mana cost #{inspect(mana)}"
    end

    Enum.reduce(delta, mana, fn
      {:generic, amt}, acc when is_integer(amt) and amt > 0 ->
        cur = Map.get(acc, :generic, 0)
        put_non_zero(acc, :generic, max(cur - amt, 0))

      # CR 118.7g: A cost reduction by {S} reduces only generic mana (never {S}).
      {:S, amt}, acc when is_integer(amt) and amt > 0 ->
        cur = Map.get(acc, :generic, 0)
        put_non_zero(acc, :generic, max(cur - amt, 0))

      {type, amt}, acc
      when reduces_colored? and type in @mana_types and is_integer(amt) and amt > 0 ->
        cur = Map.get(acc, type, 0)
        spill = max(amt - cur, 0)
        cur_gen = Map.get(acc, :generic, 0)

        acc
        |> put_non_zero(type, max(cur - amt, 0))
        |> put_non_zero(:generic, max(cur_gen - spill, 0))

      _, acc ->
        acc
    end)
  end

  defp put_non_zero(map, key, 0), do: Map.delete(map, key)
  defp put_non_zero(map, key, val) when val > 0, do: Map.put(map, key, val)
end
