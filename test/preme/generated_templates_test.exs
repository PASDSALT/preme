defmodule Preme.GeneratedTemplatesTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "rejects a missing stamp or stale generated template before decoding templates", %{
    tmp_dir: dir
  } do
    for file <- Path.wildcard("templates/*.yaml*"), File.regular?(file) do
      File.cp!(file, Path.join(dir, Path.basename(file)))
    end

    for name <- ["abilities.yaml", "clauses.yaml"] do
      path = Path.join(dir, name)
      yaml = File.read!(path)
      File.rm!(path)
      assert {:error, {:stale_template, ^path, help}} = Preme.Templates.Loader.load(dir)
      assert help =~ "scripts/import_patterns.exs"
      File.write!(path, yaml <> "\n# edited")
      assert {:error, {:stale_template, ^path, _}} = Preme.Templates.Loader.load(dir)
      source = File.read!(path <> ".in")
      File.rm!(path <> ".in")
      assert {:error, {:stale_template, ^path, _}} = Preme.Templates.Loader.load(dir)
      File.write!(path, yaml)
      File.write!(path <> ".in", source <> "\n# changed")
      assert {:error, {:stale_template, ^path, message}} = Preme.Templates.Loader.load(dir)
      assert message =~ "scripts/import_patterns.exs"
      File.write!(path <> ".in", source)
      stamp = File.read!(path <> ".sha256")
      File.rm!(path <> ".sha256")
      assert {:error, {:stale_template, ^path, _}} = Preme.Templates.Loader.load(dir)
      File.write!(path <> ".sha256", stamp)
    end
  end
end
