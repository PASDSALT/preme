defmodule Preme.Oracle.Source do
  @moduledoc """
  Resolves the read-only `oracle/` checkout to its expanded local YAML build
  and translates file paths between reporting keys and build paths.

  Used by `Preme.Oracle.Runner` so expanded builds under `data/oracle/current`
  are verified against the exact fingerprint of `oracle/`, while standalone YAML
  fixtures without a Mix project are read directly.
  """

  @doc """
  Returns the directory containing expanded oracle scenarios and decks under
  `root`.

  When `oracle/mix.exs` is present, verifies that `data/oracle/current` exists,
  contains `inputs.json` and `scenarios/cards`, and matches the SHA-256
  `fingerprint/1` recorded in `source.sha256`; raises if the build is missing
  or stale. Raises if `.gitmodules` is present without an initialized
  `oracle/scenarios` directory. Otherwise returns the expanded `oracle/` path
  directly.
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

  @doc """
  Computes a deterministic lowercase hex SHA-256 digest of the oracle source
  tree at `source`.

  Hashes both relative paths and file contents across `mix.exs`, `mix.lock`,
  `lib/**/*.ex`, `scenarios/*/*.yaml`, and `decks/*.yaml` so moving or editing
  any source file invalidates a stale build without relying on Git.
  """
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

  @doc """
  Resolves a user-supplied scenario or deck `path` relative to `root` into the
  expanded oracle build `directory` when it points under `oracle/`.

  Paths outside `oracle/` (such as temporary fixtures) are returned expanded
  unchanged.
  """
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

  @doc """
  Converts an absolute or build-directory `path` into a canonical reporting
  path (`"oracle/scenarios/..."` or `"oracle/decks/..."`), or relative to
  `root` if outside `directory`.
  """
  def report_path(path, root, directory) do
    case Path.relative_to(path, directory) do
      "scenarios/" <> _ = rel -> Path.join("oracle", rel)
      "decks/" <> _ = rel -> Path.join("oracle", rel)
      _ -> Path.relative_to(path, root)
    end
  end
end
