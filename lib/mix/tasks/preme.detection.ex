defmodule Mix.Tasks.Preme.Detection do
  @shortdoc "Summarize observed Vintage defects at the first candidate of each batch"
  @moduledoc """
      mix preme.detection [PATH]

  Validate the prospective register and separate completed five-cycle
  follow-up from provisional observations. See docs/vintage-detection.md.
  """
  use Mix.Task

  @impl true
  def run([]), do: run(["docs/vintage-detection.json"])

  def run([path]) do
    path |> File.read!() |> JSON.decode!() |> report() |> IO.write()
  end

  def run(_), do: Mix.raise("Expected at most one register path")

  @doc false
  def report(%{"through_cycle" => through, "batches" => batches})
      when is_integer(through) and through >= 25 and is_list(batches) do
    Enum.each(batches, &validate_batch!(&1, through))
    covered = MapSet.new(batches, & &1["cycle"])
    for cycle <- 26..through//1, cycle not in covered, do: Mix.raise("Missing cycle #{cycle}")
    unique!(batches, "batch")
    unique!(Enum.flat_map(batches, & &1["defects"]), "id")
    {closed, open} = Enum.split_with(batches, &(&1["cycle"] + 5 <= through))

    [
      "Observed first-candidate defects through cycle #{through}\n",
      summary("Completed", closed),
      summary("Provisional", open)
    ]
  end

  def report(_), do: Mix.raise("Expected through_cycle and batches")

  defp validate_batch!(
         %{"cycle" => cycle, "defects" => defects, "frozen" => sha} = batch,
         through
       )
       when is_integer(cycle) and cycle >= 26 and cycle <= through + 1 and is_list(defects) do
    required!(batch, ~w(batch evidence frozen))
    unless Regex.match?(~r/\A[0-9a-f]{7,40}\z/, sha), do: Mix.raise("Invalid frozen revision")
    Enum.each(defects, &validate_defect!(&1, cycle, through))
  end

  defp validate_batch!(_, _), do: Mix.raise("Invalid batch or cycle")

  defp validate_defect!(
         %{"first" => first, "result" => result, "seen" => seen} = defect,
         cycle,
         through
       )
       when first in ~w(suite review game later other) and result in ~w(caught missed unknown) and
              is_integer(seen) and seen >= cycle and seen <= cycle + 5 and
              seen <= max(through, cycle) do
    required!(defect, ~w(id evidence))

    if first == "suite" and (result == "missed" or seen != cycle),
      do: Mix.raise("A suite discovery must be at the freeze and cannot be a miss")
  end

  defp validate_defect!(_, _, _), do: Mix.raise("Invalid defect or observation window")

  defp required!(row, keys) do
    for key <- keys,
        not is_binary(row[key]) or String.trim(row[key]) == "",
        do: Mix.raise("Missing #{key}")
  end

  defp unique!(rows, key) do
    ids = Enum.map(rows, & &1[key])
    if Enum.uniq(ids) != ids, do: Mix.raise("Duplicate #{key}")
  end

  defp summary(label, batches) do
    defects = Enum.flat_map(batches, & &1["defects"])
    total = length(defects)
    first = Enum.count(defects, &(&1["first"] == "suite"))
    caught = Enum.count(defects, &(&1["result"] == "caught"))
    unknown = Enum.count(defects, &(&1["result"] == "unknown"))

    "#{label} | batches #{length(batches)} | known defects #{total} | " <>
      "suite first #{ratio(first, total)} | frozen suite #{ratio(caught, total - unknown)} | " <>
      "unknown #{unknown}" <> bounds(caught, unknown, total) <> "\n"
  end

  defp bounds(_, 0, _), do: ""

  defp bounds(caught, unknown, total),
    do: " | including unknowns #{caught}/#{total} to #{caught + unknown}/#{total}"

  defp ratio(_, 0), do: "unmeasured"
  defp ratio(n, d), do: "#{n}/#{d}"
end
