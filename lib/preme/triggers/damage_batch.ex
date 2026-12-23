defmodule Preme.Triggers.DamageBatch do
  @moduledoc """
  Indexed batch of simultaneous executed damage hits (CR 120.4b, CR 120.9,
  CR 510.2, CR 603.2c).

  Used by `Preme.Triggers.Collection` and `Preme.Triggers.Damage` to group
  positive post-prevention damage events into three observation granularities:

    * `{:hit, index}` — an individual hit keyed by its stream position so
      repeated identical hits remain distinct.
    * `{:received, oid}` — all damage received by permanent `oid` across all
      sources in the batch.
    * `{:dealt, src_oid, combat?}` — all combat or noncombat damage dealt by
      source `src_oid` in the batch (combat and noncombat totals stay separate).

  Query keys govern what an ability observes; `schedule/2` handles queue order
  separately, placing individual hits in their original stream positions, then
  recipient totals by ascending object ID, then source totals by first hit.
  """

  @typedoc "Damage recipient: a permanent or other object, or a player."
  @type target :: {:object, integer()} | {:player, term()}

  @typedoc "Executed damage event map carrying source, target, combat flag, and amount."
  @type hit :: %{
          required(:source_id) => integer() | nil,
          required(:target) => target(),
          required(:combat?) => boolean(),
          required(:amount) => integer(),
          optional(atom()) => term()
        }

  @typedoc """
  Batch observation key: an individual hit position, a permanent recipient
  total, or a combat-partitioned source total.
  """
  @type query ::
          {:hit, non_neg_integer()} | {:received, integer()} | {:dealt, integer(), boolean()}

  @typedoc "Opaque index of positive damage hits and their grouped query positions."
  @opaque t :: %__MODULE__{
            hits: %{non_neg_integer() => hit()},
            groups: %{query() => [non_neg_integer()]}
          }
  defstruct hits: %{}, groups: %{}

  @doc """
  Indexes `{stream_index, hit}` pairs after prevention, keeping only hits with a
  strictly positive integer amount. Positions within each query group preserve
  execution order.
  """
  @spec new([{non_neg_integer(), hit()}]) :: t()
  def new(indexed) do
    positive = for {i, %{amount: n} = hit} <- indexed, is_integer(n) and n > 0, do: {i, hit}

    # Iterate in reverse and prepend so each group's index list stays in ascending order.
    groups =
      for {i, hit} <- Enum.reverse(positive), key <- keys(hit, i), reduce: %{} do
        acc -> Map.update(acc, key, [i], &[i | &1])
      end

    %__MODULE__{hits: Map.new(positive), groups: groups}
  end

  defp keys(%{source_id: src, target: target, combat?: combat?}, i) do
    received =
      case target do
        {:object, id} -> [{:received, id}]
        _ -> []
      end

    dealt = if is_integer(src), do: [{:dealt, src, combat?}], else: []
    [{:hit, i} | received ++ dealt]
  end

  @doc """
  Returns the query keys in `batch` matching any requested unit in `units`
  (`:recipient`, `:source`, or `:hit`).

  Callers then materialize each key with `Preme.Triggers.Damage.payload/2` and
  apply the ability's combat condition and subject filter.
  """
  @spec candidates(t(), [atom()]) :: [query()]
  def candidates(_, []), do: []

  def candidates(batch, units) do
    for key <- Map.keys(batch.groups), requested?(key, units), do: key
  end

  defp requested?({:received, _}, units), do: :recipient in units
  defp requested?({:dealt, _, _}, units), do: :source in units
  defp requested?({:hit, _}, units), do: :hit in units

  @doc "Returns the ordered constituent hits for `key`, preserving repeated identical hits."
  @spec hits(t(), query()) :: [hit()]
  def hits(batch, key), do: Enum.map(Map.get(batch.groups, key, []), &Map.fetch!(batch.hits, &1))

  @doc "Returns the total damage amount across all constituent hits for `key`."
  @spec amount(t(), query()) :: non_neg_integer()
  def amount(batch, key), do: Enum.sum_by(hits(batch, key), & &1.amount)

  @doc "Returns the total combat and noncombat damage dealt by source object `src` in `batch`."
  @spec dealt_by(t(), integer()) :: non_neg_integer()
  def dealt_by(batch, src),
    do: amount(batch, {:dealt, src, true}) + amount(batch, {:dealt, src, false})

  @doc "Returns the total damage received by object or player `target` across all sources."
  @spec received_by(t(), target()) :: non_neg_integer()
  def received_by(batch, {:object, id}), do: amount(batch, {:received, id})

  def received_by(batch, {:player, _} = target) do
    Enum.sum(for {_, %{target: ^target, amount: n}} <- batch.hits, do: n)
  end

  @doc "Returns the total damage dealt by source object `src` specifically to `target`."
  @spec between(t(), integer(), target()) :: non_neg_integer()
  def between(batch, src, target) do
    Enum.sum(for %{target: ^target, amount: n} <- from_source(batch, src), do: n)
  end

  @doc "Returns the distinct recipients dealt damage by `src`, in execution order."
  @spec recipients(t(), integer()) :: [target()]
  def recipients(batch, src), do: for(hit <- from_source(batch, src), uniq: true, do: hit.target)

  defp from_source(batch, src) do
    ids =
      for combat? <- [true, false], i <- Map.get(batch.groups, {:dealt, src, combat?}, []), do: i

    Enum.map(Enum.sort(ids), &Map.fetch!(batch.hits, &1))
  end

  @doc """
  Separates in-place `{:hit, index}` matches from ordered total matches.

  Returns `{matches_by_hit_index, ordered_total_matches}` where recipient
  totals precede source totals (`{:received, id}` by ascending `id`, then
  `{:dealt, src, combat?}` by ascending first-hit index), preserving observer
  order on ties.
  """
  @spec schedule(t(), [{query(), a}]) :: {%{non_neg_integer() => [a]}, [a]} when a: term()
  def schedule(batch, matches) do
    {hits, totals} = Enum.split_with(matches, &match?({{:hit, _}, _}, &1))
    by_hit = Enum.group_by(hits, fn {{:hit, i}, _} -> i end, &elem(&1, 1))

    ordered =
      totals |> Enum.sort_by(fn {key, _} -> order(batch, key) end) |> Enum.map(&elem(&1, 1))

    {by_hit, ordered}
  end

  defp order(_, {:received, id}), do: {0, id}
  defp order(batch, {:dealt, _, _} = key), do: {1, hd(Map.fetch!(batch.groups, key))}
end
