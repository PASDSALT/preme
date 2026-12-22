defmodule Preme.Triggers.DamageBatch do
  @moduledoc """
  One simultaneous batch of executed hits (CR 120.4b, 120.9, 510.2, 603.2c).
  A hit's position in the event stream distinguishes identical hits.
  A query names a subset of those positions. Source totals separate
  combat and noncombat damage. Recipient totals span all sources.

  Queries determine what an ability observes. Queue order is a separate
  concern, with hits in place, then objects by ID, then sources by first hit.
  """

  @type target :: {:object, integer()} | {:player, term()}
  @type hit :: %{
          required(:source_id) => integer() | nil,
          required(:target) => target(),
          required(:combat?) => boolean(),
          required(:amount) => integer(),
          optional(atom()) => term()
        }
  @type query ::
          {:hit, non_neg_integer()} | {:received, integer()} | {:dealt, integer(), boolean()}
  @opaque t :: %__MODULE__{
            hits: %{non_neg_integer() => hit()},
            groups: %{query() => [non_neg_integer()]}
          }
  defstruct hits: %{}, groups: %{}

  @doc "Index positive damage after prevention. Positions follow execution order."
  @spec new([{non_neg_integer(), hit()}]) :: t()
  def new(indexed) do
    positive = for {i, %{amount: n} = hit} <- indexed, is_integer(n) and n > 0, do: {i, hit}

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
  Select candidate observations once per ability. Collection checks each
  subject and its filter, including the combat condition on source totals.
  Distinct views in an alternative keep their historical separate matches.
  """
  @spec candidates(t(), term()) :: [query()]
  def candidates(batch, {:any_of, arms}) when is_list(arms) do
    arms |> Enum.flat_map(&candidates(batch, &1)) |> Enum.uniq()
  end

  def candidates(batch, :is_dealt_damage),
    do: for({:received, _} = key <- Map.keys(batch.groups), do: key)

  def candidates(batch, event) when event in [:deals_damage, :deals_combat_damage],
    do: for({:dealt, _, _} = key <- Map.keys(batch.groups), do: key)

  def candidates(batch, :deals_combat_damage_to_player), do: hits_to(batch, :player, true)
  def candidates(batch, :deals_combat_damage_to_creature), do: hits_to(batch, :object, true)
  def candidates(batch, :deals_noncombat_damage_to_opponent), do: hits_to(batch, :player, false)
  def candidates(_, _), do: []

  defp hits_to(batch, kind, combat?) do
    for {i, %{target: {^kind, _}, combat?: ^combat?}} <- batch.hits, do: {:hit, i}
  end

  @doc "Return the ordered constituent hits, including repeated identical hits."
  @spec hits(t(), query()) :: [hit()]
  def hits(batch, key), do: Enum.map(Map.get(batch.groups, key, []), &Map.fetch!(batch.hits, &1))

  @spec amount(t(), query()) :: non_neg_integer()
  def amount(batch, key), do: Enum.sum_by(hits(batch, key), & &1.amount)

  @spec dealt_by(t(), integer()) :: non_neg_integer()
  def dealt_by(batch, src),
    do: amount(batch, {:dealt, src, true}) + amount(batch, {:dealt, src, false})

  @spec received_by(t(), target()) :: non_neg_integer()
  def received_by(batch, {:object, id}), do: amount(batch, {:received, id})

  def received_by(batch, {:player, _} = target) do
    Enum.sum(for {_, %{target: ^target, amount: n}} <- batch.hits, do: n)
  end

  @spec between(t(), integer(), target()) :: non_neg_integer()
  def between(batch, src, target) do
    Enum.sum(for %{target: ^target, amount: n} <- from_source(batch, src), do: n)
  end

  @spec recipients(t(), integer()) :: [target()]
  def recipients(batch, src), do: for(hit <- from_source(batch, src), uniq: true, do: hit.target)

  defp from_source(batch, src) do
    ids =
      for combat? <- [true, false], i <- Map.get(batch.groups, {:dealt, src, combat?}, []), do: i

    Enum.map(Enum.sort(ids), &Map.fetch!(batch.hits, &1))
  end

  @doc "Separate in-place matches from ordered totals, preserving observer order for ties."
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
