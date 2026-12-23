defmodule Preme.ManaCost do
  @moduledoc """
  Pure mana-cost parsing, normalization, formatting, algebra, color derivation
  (CR 202.2), mana value calculation (CR 202.3), hybrid expansion (CR 107.4e),
  and cost reduction subtraction (CR 118.7).

  ## Representation

  A mana cost (`t:t/0`) is a map from `t:cost_key/0` to non-negative integer
  counts, or `nil` for an absent/zero cost. Normalized costs (`t:normalized/0`)
  omit zero entries and canonicalize two-color hybrid keys `{:hybrid, a, b}` in
  WUBRG order (`rank(a) < rank(b)`).

  Concrete mana types use `:W | :U | :B | :R | :G | :C` (CR 106.1b), whereas
  derived card colors use `:white | :blue | :black | :red | :green` (CR 105.1).

  ## Examples

      iex> {:ok, cost} = Preme.ManaCost.parse("{2}{G/W}{R}")
      iex> Preme.ManaCost.colors(cost)
      [:white, :red, :green]
      iex> Preme.ManaCost.mana_value(cost)
      4
      iex> Preme.ManaCost.format(cost)
      "{2}{G/W}{R}"
  """

  @mana_colors Preme.ManaTypes.colored_symbols()
  # CR 107.4e canonical two-color hybrid symbol sort rank and display notation
  # (enemy pairs display clockwise around the color wheel, e.g. `{R/W}`, `{G/W}`, `{G/U}`).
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
  @mana_types Preme.ManaTypes.types()
  @concrete_keys [:generic, :S | @mana_types]

  @mana_to_card_color Preme.ManaTypes.by_symbol()

  @card_color_order Preme.ManaTypes.colors()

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

  @typedoc "Colored mana symbol atom (`:W`, `:U`, `:B`, `:R`, or `:G`; CR 106.1a)."
  @type mana_color :: :W | :U | :B | :R | :G

  @typedoc "Concrete mana type atom — the five colors plus colorless `:C` (CR 106.1b)."
  @type mana_type :: mana_color() | :C

  @typedoc "Card color atom derived from colored or hybrid mana symbols (CR 105.1)."
  @type card_color :: :white | :blue | :black | :red | :green

  @typedoc "Hybrid mana symbol key: two-color `{:hybrid, a, b}` or two-generic `{:hybrid_2, c}` (CR 107.4e)."
  @type hybrid_key :: {:hybrid, mana_color(), mana_color()} | {:hybrid_2, mana_color()}

  @typedoc "Any valid key in a mana cost map, including cost-only requirements (`:generic`, `:S`, `:X`)."
  @type cost_key :: mana_type() | :generic | :S | :X | hybrid_key()

  @typedoc "Mana cost map (possibly containing zero counts) or `nil` for no cost."
  @type t :: %{optional(cost_key()) => non_neg_integer()} | nil

  @typedoc "Canonical mana cost map with strictly positive counts and WUBRG-ordered hybrid keys."
  @type normalized :: %{optional(cost_key()) => pos_integer()}

  @doc "Returns all six concrete mana types in canonical WUBRG+C order (CR 106.1b)."
  @spec mana_types() :: [mana_type()]
  def mana_types, do: @mana_types

  @doc "Returns the five card colors in canonical WUBRG order (CR 105.1)."
  @spec card_color_order() :: [card_color()]
  def card_color_order, do: @card_color_order

  @doc """
  Parses a bracketed mana cost string (CR 107.4) into a normalized cost map
  without raising.

  Accepts `nil` or `""` (returning `{:ok, %{}}`) and sequences of `{...}` tokens
  for colored (`{W}`..`{G}`), colorless (`{C}`), snow (`{S}`), variable (`{X}`),
  generic integers (`{0}`, `{1}`, `{2}`, ...), two-color hybrid (`{W/U}`,
  `{G/W}`, ...), and monocolored two-generic hybrid (`{2/W}`..`{2/G}`) symbols.
  `{0}` contributes no key.

  Returns `{:error, {:invalid_mana_cost_string, input}}` for non-strings or text
  outside `{...}` braces, and `{:error, {:unsupported_mana_symbol, sym}}` for
  unrecognized symbols (such as phyrexian `{W/P}` or colorless hybrid `{C/W}`).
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

  @doc "Returns `true` if `cost` is `nil` or has no positive mana components."
  @spec zero?(t()) :: boolean()
  def zero?(nil), do: true
  def zero?(%{} = cost), do: not Enum.any?(cost, fn {_k, v} -> is_integer(v) and v > 0 end)

  @doc "Returns `true` if `cost` contains a positive `:X` variable component."
  @spec has_x?(t()) :: boolean()
  def has_x?(cost) when is_map(cost) do
    case Map.get(cost, :X) do
      v when is_integer(v) and v > 0 -> true
      _ -> false
    end
  end

  def has_x?(_), do: false

  @doc """
  Derives card colors from `cost` in canonical WUBRG order (CR 202.2,
  CR 202.2d).

  Colored symbols (`:W`..`:G`), two-color hybrid symbols (`{:hybrid, a, b}`),
  and two-generic hybrid symbols (`{:hybrid_2, c}`) contribute their respective
  colors; `:C`, `:S`, `:generic`, `:X`, and `nil` contribute no colors.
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
  Computes the mana value of `cost` (CR 202.3).

  ## Options

  - `:x_value` (`non_neg_integer()`, default `0`) — value assigned to each `:X`
    symbol on the stack (CR 202.3e; outside the stack `X` is `0`).

  Each `{:hybrid_2, _}` symbol contributes `2` (CR 202.3f); every other symbol
  (`:W`..`:G`, `:C`, `:S`, `:generic`, `{:hybrid, _, _}`) contributes `1` per
  unit. Returns `0` for `nil`.
  """
  @spec mana_value(t(), keyword()) :: non_neg_integer()
  def mana_value(cost, opts \\ [])
  def mana_value(nil, _opts), do: 0

  def mana_value(cost, opts) when is_map(cost) do
    x_value = Keyword.get(opts, :x_value, 0)

    Enum.reduce(cost, 0, fn
      {:X, v}, acc when is_integer(v) and v > 0 -> acc + v * x_value
      # CR 202.3f: Monocolored `{2/c}` hybrid contributes its larger component (2).
      {{:hybrid_2, _c}, v}, acc when is_integer(v) and v > 0 -> acc + 2 * v
      {_k, v}, acc when is_integer(v) and v > 0 -> acc + v
      _, acc -> acc
    end)
  end

  @doc """
  Replaces `:X` in `cost` with `n * x_value` added to `:generic` and removes
  `:X` and any non-positive entries (CR 107.3a).
  """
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

  @doc """
  Validates and canonicalizes a mana cost map into `t:normalized/0`.

  Drops zero-count entries and merges unordered two-color hybrid keys into
  canonical WUBRG order (`{:hybrid, a, b}` with `rank(a) < rank(b)`). Returns
  `{:ok, %{}}` for `nil` and `{:error, {:invalid_mana_cost, input}}` for
  structs, non-maps, invalid keys, or negative/non-integer values.
  """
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

  @doc """
  Validates a single mana-cost key and canonicalizes `{:hybrid, a, b}` into
  WUBRG order. Returns `{:ok, canonical_key}` or `:error`.
  """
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

  @doc """
  Sums matching mana components across `cost_a` and `cost_b`, dropping any
  non-positive entries.

  Assumes hybrid keys in both inputs are already canonicalized (e.g. via
  `normalize/1` or `parse/1`).
  """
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

  @doc "Returns `true` if `cost` contains any positive `{:hybrid_2, _}` monocolored two-generic hybrid symbol."
  @spec has_hybrid_2?(t()) :: boolean()
  def has_hybrid_2?(nil), do: false

  def has_hybrid_2?(cost) when is_map(cost) do
    Enum.any?(cost, fn
      {{:hybrid_2, _}, v} when is_integer(v) and v > 0 -> true
      _ -> false
    end)
  end

  @doc """
  Formats `cost` into standard bracketed mana symbol notation (CR 107.4),
  ordering symbols as `{X}`, `{N}`, `{C}`, `{2/c}` (WUBRG), `{a/b}` (CR 107.4e
  order), `{W}`..`{G}`, and `{S}`, or returning `"{0}"` for an empty or `nil`
  cost.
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
  Expands all `{:hybrid, a, b}` and `{:hybrid_2, c}` symbols in `cost` into a
  deduplicated list of concrete non-hybrid mana costs (CR 107.4e, CR 601.2b).

  Hybrid symbol groups are sorted deterministically before expansion via
  `Preme.HybridMana.expand/2`. Returns `[%{}]` for `nil`.
  """
  @spec expand_hybrid_costs(t()) :: [normalized()]
  def expand_hybrid_costs(cost), do: expand_cost(cost, :all)

  @doc """
  Expands only `{:hybrid_2, c}` symbols in `cost` into `{c}` versus
  `{generic: 2}` branches while preserving `{:hybrid, a, b}` symbols for
  fixed-demand flow solvers (CR 107.4e).
  """
  @spec expand_hybrid_2_costs(t()) :: [normalized()]
  def expand_hybrid_2_costs(cost), do: expand_cost(cost, :hybrid_2)

  defp expand_cost(nil, _mode), do: [%{}]

  defp expand_cost(cost, mode) when is_map(cost) do
    {groups, base} =
      cost
      |> Enum.filter(fn {_, n} -> is_integer(n) and n > 0 end)
      |> Enum.split_with(fn
        {{:hybrid, _, _}, _} -> mode == :all
        {{:hybrid_2, _}, _} -> true
        _ -> false
      end)

    groups
    |> Enum.sort()
    |> Enum.reduce([Map.new(base)], &Preme.HybridMana.expand/2)
    |> Enum.uniq()
  end

  @doc """
  Applies cost reduction map `delta` to `cost`, automatically enabling colored
  and colorless reduction (with spillover to `:generic`) when `delta` contains
  any concrete mana type per `Preme.ManaTypes.typed_reduction?/1` (CR 118.7a–d).
  """
  def apply_reduction(cost, delta),
    do: subtract(cost, delta, Preme.ManaTypes.typed_reduction?(delta))

  defp canonicalize_hybrid(a, b) when a in @mana_colors and b in @mana_colors and a != b do
    if Preme.ManaTypes.rank(a) <= Preme.ManaTypes.rank(b) do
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
  Subtracts reduction `delta` from `mana` (CR 118.7, CR 118.7a–d, CR 118.7g).

  - `:generic` and `:S` entries in `delta` reduce only `:generic`, flooring at
    `0` (CR 118.7a, CR 118.7g: a `{S}` reduction never reduces `{S}`).
  - When `reduces_colored?` is `true`, positive entries for concrete mana types
    (`:W`..`:G`, `:C`) reduce that component first and spill any excess into
    `:generic` (CR 118.7b–d). When `false`, concrete mana entries in `delta` are
    ignored.

  Raises `ArgumentError` if `reduces_colored?` is `true` and `mana` still
  contains unexpanded hybrid symbols (hybrid choices must be expanded first per
  CR 601.2b).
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
