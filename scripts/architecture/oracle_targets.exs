# Reference hashes use an in-memory copy of the t07 StepExecutor with seven helpers exposed.
alias Preme.Oracle.{NewTargets, TargetDivision, TargetRefs, TargetSlots}
alias Preme.TargetSpec

record = fn name, rows ->
  digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
  IO.puts("#{name} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
end

divisions =
  for count <- 0..6,
      total <- [-1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 24, 257, 258],
      repeated <- [false, true] do
    ids = Enum.take([1, 2, 3, 4, 5, 6], count)
    targets = if repeated, do: ids ++ Enum.take(ids, 1), else: ids

    {targets, total, TargetDivision.single(targets, total),
     TargetDivision.enumerate(targets, total)}
  end

record.(:divisions, divisions)

slots =
  for count <- [0, 1, 2, {:up_to, 2}, {:range, 1, 3}],
      divide <- [nil, 3, :x],
      rest <- [
        [],
        [%{min: 1, max: 1}],
        [%{min: 0, max: 2}],
        [%{min: 1, max: 1}, %{min: 2, max: 2}]
      ],
      len <- 0..5,
      shares <- [nil, %{}, %{"a" => 1}, %{"a" => 1, "b" => 2}, %{"b" => 3}],
      idx <- [1, 2] do
    choices = Enum.take(~w(a b c d e), len)
    spec = %TargetSpec{id: :t1, filter: :any, count: count, divide: divide}
    opts = %{spec: spec, remaining_slot_bounds: rest}

    {TargetSlots.trigger_slot(choices, idx, 2, 5, opts, shares),
     TargetSlots.illegal_trigger_slot(choices, idx, 2, 5, opts, shares)}
  end

record.(:slots, slots)

modes = [%{id: 1, targets: [:a]}, %{id: 2, targets: []}, %{id: 3, targets: [:a, :b]}]

queues =
  for a <- 1..4, b <- 1..4, x <- [[], ["a"], ["a", "b"]], y <- [[], ["b"], ["c", "d"]] do
    TargetSlots.mode_queues(modes, [a, b], [x, y])
  end

record.(:queues, queues)

labels = %{"s" => 1, "other" => 2}

references =
  for kind <- [:ability, :trigger],
      copies <- 0..2,
      origin <- [nil, 2],
      line <- [1, 2],
      from <- [nil, "other", "missing"],
      missing <- [false, true] do
    ids = Enum.take([9, 10], copies)
    data = %{kind: kind, source_entity_id: 1, line: 1, from_line: 2, from_entity_id: origin}
    view = %{objects: Map.new(ids, &{&1, %{stack_data: data}}), stack: ids}
    ref = %{Atom.to_string(kind) => "s", "line" => line}
    ref = if from, do: Map.put(ref, "from", from), else: ref
    TargetRefs.list(view, labels, ["bob", ref], allow_missing_stack?: missing)
  end

record.(:references, references)

choices =
  for orders <- [%{}, %{1 => [1, 2]}],
      choice <- ["keep", [], ["bob"], [["bob"], ["alice"]], nil] do
    NewTargets.translate(
      %{labels: labels, cast_mode_orders: orders},
      %{},
      %{options: %{copied_from_object_id: 1}},
      choice
    )
  end

record.(:retarget, choices)
