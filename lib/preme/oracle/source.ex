defmodule Preme.Oracle.Source do
  @moduledoc """
  Resolve a read-only oracle checkout to the expansion for its exact revision.
  Test fixtures and older checkouts have standalone YAML and no Mix project.
  """

  def directory!(root) do
    source = Path.expand("oracle", root)

    cond do
      File.regular?(Path.join(source, "mix.exs")) ->
        local = Path.expand("data/oracle/current", root)

        with {:ok, hash} <- File.read(Path.join(local, "source.sha256")),
             true <- hash == fingerprint(source),
             true <- File.regular?(Path.join(local, "inputs.json")),
             true <- File.dir?(Path.join(local, "scenarios/cards")) do
          local
        else
          _ -> raise "Missing or stale oracle build. Run scripts/data.sh"
        end

      File.regular?(Path.expand(".gitmodules", root)) and
          not File.dir?(Path.join(source, "scenarios")) ->
        raise "Initialize the oracle submodule and run scripts/data.sh"

      true ->
        source
    end
  end

  # Agent workspaces can read the checkout but cannot run Git. Include filenames
  # as well as content so a moved scenario invalidates its old reporting key.
  def fingerprint(source) do
    ~w(mix.exs mix.lock lib/**/*.ex scenarios/*/*.yaml decks/*.yaml)
    |> Enum.flat_map(&Path.wildcard(Path.join(source, &1)))
    |> Enum.sort()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn path, acc ->
      :crypto.hash_update(acc, [
        Path.relative_to(path, source),
        0,
        :crypto.hash(:sha256, File.read!(path))
      ])
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  def resolve(path, root, directory) do
    expanded = Path.expand(path, root)

    case Path.relative_to(expanded, Path.expand("oracle", root)) do
      "scenarios/" <> _ = rel -> Path.join(directory, rel)
      "decks/" <> _ = rel -> Path.join(directory, rel)
      "scenarios" -> Path.join(directory, "scenarios")
      "decks" -> Path.join(directory, "decks")
      "." -> directory
      _ -> expanded
    end
  end

  def report_path(path, root, directory) do
    case Path.relative_to(path, directory) do
      "scenarios/" <> _ = rel -> Path.join("oracle", rel)
      "decks/" <> _ = rel -> Path.join("oracle", rel)
      _ -> Path.relative_to(path, root)
    end
  end
end
