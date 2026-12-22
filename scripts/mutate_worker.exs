# Planted-bug worker: one long-lived VM that runs many planted bugs.
#
#   mix run --no-compile --no-deps-check scripts/mutate_worker.exs TMPDIR TIMEOUT_MS
#
# mix preme.mutate starts and drives these workers.
#
# Startup: load the full card store once (for card names and a cross-check), keep the raw
# Scryfall records of the cards the oracle can reach (every string in oracle/ YAML that names a
# card, every Foundations card, every token and emblem), and build a small store from them.
# Then a baseline run of the whole oracle on the small store, which must have no failures or blocked cases.
#
# Then one JSON request per stdin line: {name, file, old, new, all, hints}. The worker applies
# the planted bug in memory only:
#   - lib/**.ex: the file's modules are recompiled from the changed source and loaded; after the
#     run the original .beam files are loaded again from _build;
#   - templates/**: the template library is loaded from a changed copy of templates/.
# Either way the template library and the small store are rebuilt, so a bug that changes how
# cards compile takes effect. Then the hint files run first (first-failure); if none of their
# baseline-passing cases fails or blocks, the whole oracle runs. One JSON reply per request.

Code.put_compiler_option(:ignore_module_conflict, true)
Logger.configure(level: :error)

alias Preme.{CardLoader, CardStore, Templates}
alias Preme.Oracle.{Runner, TokenIndex}

[tmp, timeout_ms] = System.argv()
timeout_ms = String.to_integer(timeout_ms)
root = File.cwd!()
t0 = System.monotonic_time(:millisecond)
ms = fn -> System.monotonic_time(:millisecond) - t0 end

{:ok, full} = CardLoader.load_default(root)
{:ok, token_index} = TokenIndex.load_default(root)

# Every scalar string in the oracle's YAML files: card names among them select the records.
directory = Preme.Oracle.Source.directory!(root)

yaml_strings =
  Path.wildcard(Path.join(directory, "{scenarios,decks}/**/*.yaml"))
  |> Enum.flat_map(fn path ->
    walk = fn
      walk, m when is_map(m) ->
        Enum.flat_map(m, fn {k, v} -> walk.(walk, k) ++ walk.(walk, v) end)

      walk, l when is_list(l) ->
        Enum.flat_map(l, &walk.(walk, &1))

      _walk, s when is_binary(s) ->
        [s]

      _walk, _ ->
        []
    end

    case YamlElixir.read_all_from_file(path) do
      {:ok, docs} -> walk.(walk, docs)
      _ -> []
    end
  end)
  |> MapSet.new()

fdn_ids = MapSet.new(token_index.card_oracle_ids)

[scry] =
  Path.wildcard(Path.join(root, "data/scryfall/oracle-cards-*.jsonl.gz"))
  |> Enum.sort()
  |> Enum.take(-1)

raws =
  scry
  |> File.stream!(:line, [:compressed])
  |> Enum.flat_map(fn line ->
    case String.trim(line) do
      "" ->
        []

      t ->
        raw = JSON.decode!(t)

        keep =
          raw["layout"] in ["token", "emblem"] or MapSet.member?(fdn_ids, raw["oracle_id"]) or
            MapSet.member?(yaml_strings, raw["name"]) or
            Enum.any?(raw["card_faces"] || [], &MapSet.member?(yaml_strings, &1["name"]))

        if keep, do: [raw], else: []
    end
  end)

valid_names = full.valid_card_names

build_store = fn lib ->
  raws
  |> Enum.map(&CardLoader.parse_card(&1, lib))
  |> CardStore.new()
  |> Map.put(:valid_card_names, valid_names)
end

templates_dir = Templates.default_dir(root)
{:ok, lib0} = Templates.load(templates_dir)
small = build_store.(lib0)

# Cross-check: the small store's cards are exactly the full store's.
mismatch =
  Enum.count(small.by_oracle_id, fn {oid, d} -> Map.get(full.by_oracle_id, oid) != d end) +
    Enum.count(small.by_name, fn {n, d} -> Map.get(full.by_name, n) != d end) +
    Enum.count(small.predefined_tokens, fn {k, d} -> Map.get(full.predefined_tokens, k) != d end) +
    if(map_size(small.predefined_tokens) == map_size(full.predefined_tokens), do: 0, else: 1)

full = nil
_ = full
:erlang.garbage_collect()

# A runaway planted bug must not take the VM down with it.
:erlang.system_flag(:max_heap_size, %{size: 400_000_000, kill: true, error_logger: false})

key = fn r -> "#{r.file}##{r.id}" end

cleanup_terms = fn ->
  for {{Runner, _} = k, _} <- :persistent_term.get(), do: :persistent_term.erase(k)
end

run_oracle = fn paths, store, lib, timeout ->
  task =
    Task.async(fn ->
      Runner.run(paths, card_store: store, token_index: token_index, library: lib)
    end)

  case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
    {:ok, {:ok, results}} ->
      {:ok, results}

    {:ok, other} ->
      {:error, inspect(other)}

    {:exit, reason} ->
      cleanup_terms.()
      {:error, "exit: " <> inspect(reason, limit: 5)}

    nil ->
      cleanup_terms.()
      :timeout
  end
end

tb = ms.()
{:ok, base} = run_oracle.([], small, lib0, :infinity)
base_secs = (ms.() - tb) / 1000
passing = for r <- base, r.status == :pass, into: MapSet.new(), do: key.(r)
# Runner has already checked the pending allowlist and rejected stale entries.
not_passing = Enum.count(base, &(&1.status not in [:pass, :pending]))

IO.puts(
  "READY " <>
    JSON.encode!(%{
      cards: length(raws),
      mismatch: mismatch,
      baseline_pass: MapSet.size(passing),
      baseline_other: not_passing,
      baseline_secs: base_secs,
      startup_secs: ms.() / 1000
    })
)

tmp_templates = Path.join(tmp, "templates")
File.rm_rf!(tmp_templates)
File.cp_r!(templates_dir, tmp_templates)

judge = fn results ->
  bad =
    for r <- results, MapSet.member?(passing, key.(r)), r.status != :pass do
      {r.status, key.(r), String.slice(to_string(r.reason), 0, 120)}
    end

  fails = Enum.count(bad, &(elem(&1, 0) == :fail))
  {fails, length(bad) - fails, Enum.take(bad, 2)}
end

run_bug = fn req, store, lib ->
  hints =
    Enum.filter(
      req["hints"] || [],
      &File.regular?(Preme.Oracle.Source.resolve(&1, root, directory))
    )

  timeout = max(timeout_ms, ceil(base_secs * 2_000))

  hint_result =
    if hints == [] do
      :none
    else
      case run_oracle.(hints, store, lib, timeout) do
        {:ok, res} ->
          case judge.(res) do
            {0, 0, _} -> :none
            j -> {:caught, "hint", j}
          end

        other ->
          {:other, "hint", other}
      end
    end

  case hint_result do
    :none ->
      case run_oracle.([], store, lib, timeout) do
        {:ok, res} ->
          case judge.(res) do
            {0, 0, _} -> {:survived, "full", {0, 0, []}}
            j -> {:caught, "full", j}
          end

        other ->
          {:other, "full", other}
      end

    done ->
      done
  end
end

restore_beams = fn mods ->
  for mod <- mods do
    :code.purge(mod)
    :code.delete(mod)
    :code.purge(mod)
    {:module, ^mod} = :code.load_file(mod)
    # The module now running must be the one in _build, byte for byte.
    {^mod, beam, _} = :code.get_object_code(mod)
    {:ok, {^mod, disk_md5}} = :beam_lib.md5(beam)
    ^disk_md5 = mod.module_info(:md5)
  end
end

loop = fn loop ->
  case IO.gets(:stdio, "") do
    :eof ->
      :ok

    line ->
      req = JSON.decode!(line)
      t = System.monotonic_time(:millisecond)
      file = req["file"]
      path = Path.join(root, file)
      src = File.read!(path)
      n = length(:binary.matches(src, req["old"]))

      reply =
        cond do
          n == 0 or (n > 1 and not req["all"]) ->
            %{status: "skip", detail: "pattern count #{n}"}

          String.starts_with?(file, "templates/") ->
            tpath = Path.join(tmp, file)
            # The baseline was verified above. Stamp only the deliberate edit
            # in this worker's private copy and restore both files after the run.
            write_copy = fn yaml ->
              File.write!(tpath, yaml)

              if File.exists?(tpath <> ".in") do
                stamp = Templates.Loader.generated_stamp(File.read!(tpath <> ".in"), yaml)
                File.write!(tpath <> ".sha256", stamp)
              end
            end

            write_copy.(String.replace(src, req["old"], req["new"]))

            try do
              case Templates.load(tmp_templates) do
                {:ok, lib} -> run_bug.(req, build_store.(lib), lib)
                {:error, e} -> {:other, "load", {:error, "templates: " <> inspect(e, limit: 5)}}
              end
            rescue
              e -> {:other, "load", {:error, "templates: " <> Exception.message(e)}}
            after
              write_copy.(src)
            end

          String.ends_with?(file, ".ex") ->
            mutated = String.replace(src, req["old"], req["new"])

            mods =
              try do
                # The planted text may leave a variable unused: keep its warnings quiet.
                {compiled, _diagnostics} =
                  Code.with_diagnostics(fn -> Code.compile_string(mutated, path) end)

                {:ok, Enum.map(compiled, &elem(&1, 0))}
              rescue
                e -> {:error, Exception.message(e) |> String.slice(0, 300)}
              end

            case mods do
              {:error, msg} ->
                {:other, "compile", {:error, msg}}

              {:ok, mods} ->
                try do
                  {:ok, lib} = Templates.load(templates_dir)
                  run_bug.(req, build_store.(lib), lib)
                rescue
                  e -> {:other, "load", {:error, "store: " <> Exception.message(e)}}
                after
                  restore_beams.(mods)
                end
            end

          true ->
            %{status: "skip", detail: "unsupported file type"}
        end

      reply =
        case reply do
          %{} = m ->
            m

          {:caught, phase, {f, b, ex}} ->
            %{
              status: "caught",
              phase: phase,
              fails: f,
              blocked: b,
              examples: Enum.map(ex, fn {_, k, r} -> [k, r] end)
            }

          {:survived, phase, _} ->
            %{status: "survived", phase: phase}

          {:other, phase, :timeout} ->
            %{status: "timeout", phase: phase}

          {:other, phase, {:error, msg}} ->
            %{status: "error", phase: phase, detail: String.slice(to_string(msg), 0, 300)}
        end

      reply =
        Map.merge(reply, %{
          name: req["name"],
          secs: (System.monotonic_time(:millisecond) - t) / 1000
        })

      IO.puts("RESULT " <> JSON.encode!(reply))
      loop.(loop)
  end
end

loop.(loop)
