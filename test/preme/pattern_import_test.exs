defmodule Preme.PatternImportTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../../scripts/import_patterns.exs", __DIR__)

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "templates"))
    first = "Sample \"quoted\" text."
    second = "A synthetic second face."

    for {name, text} <- [{"abilities", first}, {"clauses", second}] do
      digest = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

      File.write!(
        Path.join(dir, "templates/#{name}.yaml.in"),
        "    local_pattern_sha256: #{digest}\n"
      )
    end

    {:ok, first: first, second: second}
  end

  defp run_import(dir, record) do
    File.write!(Path.join(dir, "sample.gz"), :zlib.gzip(JSON.encode!(record) <> "\n"))

    System.cmd("elixir", [@script, "sample.gz"],
      cd: dir,
      stderr_to_stdout: true,
      env: [{"ERL_FLAGS", "+S 2"}]
    )
  end

  test "restores exact lines and face text, escapes YAML and accepts repeat imports", c do
    record = %{oracle_text: "Unrelated\n" <> c.first, card_faces: [%{oracle_text: c.second}]}
    assert {_, 0} = run_import(c.tmp_dir, record)
    assert {_, 0} = run_import(c.tmp_dir, record)

    for {name, text} <- [{"abilities", c.first}, {"clauses", c.second}] do
      path = Path.join(c.tmp_dir, "templates/#{name}.yaml")
      assert File.read!(path) == "    pattern: " <> JSON.encode!(text) <> "\n"

      stamp =
        :crypto.hash(:sha256, [File.read!(path <> ".in"), 0, File.read!(path)])
        |> Base.encode16(case: :lower)

      assert File.read!(path <> ".sha256") == stamp
    end
  end

  test "restores an embedded clause without changing internal capitals", c do
    full = "Prefix: record Sample X. More."
    digest = :crypto.hash(:sha256, full) |> Base.encode16(case: :lower)
    path = Path.join(c.tmp_dir, "templates/clauses.yaml")
    File.write!(path <> ".in", "    local_pattern_sha256: #{digest} 8 16 upper\n")
    assert {_, 0} = run_import(c.tmp_dir, %{oracle_text: c.first <> "\n" <> full})
    assert File.read!(path) == ~s(    pattern: "Record Sample X."\n)
  end

  test "an incomplete input cannot install a partial library", c do
    assert {error, 1} = run_import(c.tmp_dir, %{oracle_text: c.first})
    assert error =~ "Missing local patterns"
    assert Path.wildcard(Path.join(c.tmp_dir, "templates/*.yaml")) == []
  end

  test "protects an existing file before writing either output", c do
    path = Path.join(c.tmp_dir, "templates/clauses.yaml")
    File.write!(path, "local edit")
    assert {error, 1} = run_import(c.tmp_dir, %{oracle_text: c.first <> "\n" <> c.second})
    assert error =~ "Move templates/clauses.yaml aside"
    assert File.read!(path) == "local edit"
    refute File.exists?(Path.join(c.tmp_dir, "templates/abilities.yaml"))
  end
end
