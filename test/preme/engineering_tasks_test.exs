defmodule Preme.EngineeringTasksTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO
  alias Mix.Tasks.Preme.{Candidates, Mutate, Mutations}

  @moduletag :tmp_dir

  defp card(id, blockers \\ []),
    do: %{"record" => "card", "oracle_id" => id, "blockers" => blockers}

  defp ability(id, text),
    do: %{"record" => "ability", "oracle_id" => id, "matched" => false, "normalized" => text}

  test "count each family once per card and distinguish other blockers" do
    rows = [
      ability(1, "Echoed 2"),
      card(1),
      ability(1, "Echoed 7"),
      card(2, ["layout"]),
      ability(2, "Echoed 3"),
      card(3),
      ability(3, "Alpha"),
      ability(3, "Beta"),
      card(4),
      ability(4, "Alpha"),
      %{ability(4, "Other") | "matched" => true}
    ]

    assert Candidates.rank(rows) == [{1, 2, "Alpha"}, {1, 2, "Echoed N"}, {0, 1, "Beta"}]
  end

  test "top zero preserves costs and sanitizes TSV fields", %{tmp_dir: dir} do
    file = Path.join(dir, "pool.jsonl")
    rows = [card(1), ability(1, "Pay {2}"), ability(1, "Test\tline\nbreak")]
    File.write!(file, Enum.map(rows, &[JSON.encode!(&1), "\n"]))

    assert capture_io(fn -> Candidates.run([file, "--top", "0"]) end) ==
             "potential_cards\taffected_cards\tunmatched_family\n0\t1\tPay {2}\n0\t1\tTest line break\n"

    assert_raise Mix.Error, fn -> Candidates.run([file, "--top", "-1"]) end
  end

  defp plan(dir, edits) do
    path = Path.join(dir, "plan.json")
    file = Path.join(dir, "source.ex")
    File.write!(file, "example")
    File.write!(path, ~s({"source":#{JSON.encode!(file)},"test":"sample","edits":[#{edits}]}))
    Mutations.read_plan(path)
  end

  test "preserve replacement order and allow deletion", %{tmp_dir: dir} do
    spec = plan(dir, ~s({"find":"example","replace":{"z":"other","a":""}}))
    assert spec.edits == [{"z", "example", "other"}, {"a", "example", ""}]
  end

  test "reject duplicate, reserved and unsafe labels", %{tmp_dir: dir} do
    for label <- ["baseline", "../outside", "UPPER"] do
      assert_raise Mix.Error, fn -> plan(dir, ~s({"find":"x","replace":{"#{label}":"a"}})) end
    end

    edit = ~s({"find":"x","replace":{"same":"a"}})
    assert_raise Mix.Error, fn -> plan(dir, edit <> "," <> edit) end
  end

  test "only completed assertion failures count as witnesses" do
    assert Mutations.classify(0, ["COMPLETE"]) == "passed"
    assert Mutations.classify(2, ["ASSERTION test", "COMPLETE"]) == "detected ASSERTION test"
    assert Mutations.classify(124, []) == "timeout"

    for lines <- [[], ["ASSERTION test"], ["ERROR", "ASSERTION test", "COMPLETE"], ["COMPLETE"]] do
      assert Mutations.classify(2, lines) == "error"
    end
  end

  test "prior reports supply unique hints only for their own mutation", %{tmp_dir: dir} do
    path = Path.join(dir, "report")

    File.write!(path, """
    a+1: 2 fail, 0 blocked
        oracle/scenarios/core/a.yaml#one | reason
        oracle/scenarios/core/a.yaml#two | reason
    b: SKIP
        oracle/decks/b.yaml#unrelated
    """)

    assert Mutate.read_hints([path, path]) == %{"a+1" => ["oracle/scenarios/core/a.yaml"]}
  end

  test "workers must agree on a passing baseline" do
    ready = %{"baseline_pass" => 8, "mismatch" => 0, "baseline_other" => 0}
    Mutate.Worker.validate!(ready, ready)

    for key <- Map.keys(ready) do
      assert_raise Mix.Error, fn -> Mutate.Worker.validate!(Map.put(ready, key, 1), ready) end
    end
  end

  test "distinguish caught bugs, crashes, infrastructure errors and survivors" do
    report = fn status, phase ->
      Mutate.format_result(%{
        "name" => "x",
        "status" => status,
        "phase" => phase,
        "detail" => "broken",
        "fails" => 1,
        "blocked" => 0,
        "examples" => [["case", "reason"]]
      })
    end

    assert report.("caught", "hint") == ["x: 1 fail, 0 blocked", "    case | reason"]
    assert report.("survived", "full") == ["x: 0 fail, 0 blocked <-- SURVIVED"]
    assert report.("error", "compile") == ["x: ERROR compile broken"]
    assert report.("error", "full") == ["x: CRASH in the full run, caught (broken)"]
    assert report.("skip", nil) == ["x: SKIP broken"]

    assert report.("timeout", "hint") == [
             "x: TIMEOUT in the hint run, caught (the engine does not finish)"
           ]
  end
end
