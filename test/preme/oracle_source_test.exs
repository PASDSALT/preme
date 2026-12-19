defmodule Preme.Oracle.SourceTest do
  use ExUnit.Case, async: true
  alias Preme.Oracle.Source
  @moduletag :tmp_dir

  test "expanded files retain stable paths for reporting and pending keys", %{tmp_dir: root} do
    dir = Path.join(root, "data/oracle/revision")

    for rel <- ["oracle/scenarios/core/flying.yaml", "oracle/decks/*.yaml"] do
      file = Source.resolve(rel, root, dir)
      assert file == Path.join(dir, String.replace_prefix(rel, "oracle/", ""))
      assert Source.resolve(Path.join(root, rel), root, dir) == file
      assert Source.report_path(file, root, dir) == rel
    end

    assert Source.resolve("other/file.yaml", root, dir) == Path.join(root, "other/file.yaml")
  end

  test "a new pin cannot silently use unexpanded source", %{tmp_dir: root} do
    oracle = Path.join(root, "oracle")
    File.mkdir!(oracle)
    assert Source.directory!(root) == oracle
    File.touch!(Path.join(oracle, "mix.exs"))
    assert_raise RuntimeError, ~r/scripts.data.sh/, fn -> Source.directory!(root) end
  end

  test "changing a case invalidates the expanded tree without shelling out to git", %{
    tmp_dir: root
  } do
    oracle = Path.join(root, "oracle")
    local = Path.join(root, "data/oracle/current")
    File.mkdir_p!(Path.join(oracle, "scenarios/cards"))
    File.mkdir_p!(Path.join(local, "scenarios/cards"))
    File.touch!(Path.join(oracle, "mix.exs"))
    File.touch!(Path.join(local, "inputs.json"))
    File.write!(Path.join(local, "source.sha256"), Source.fingerprint(oracle))
    assert Source.directory!(root) == local
    File.touch!(Path.join(oracle, "scenarios/cards/new.yaml"))
    assert_raise RuntimeError, ~r/stale/, fn -> Source.directory!(root) end
  end
end
