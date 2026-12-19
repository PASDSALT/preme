defmodule Preme.Oracle.Runner do
  @moduledoc """
  Loads and executes oracle scenario YAML files against `Preme.Engine`,
  reporting every scenario as `:pass`, `{:fail, reason}`, or `{:blocked, reason}`.
  """

  alias Preme.CardLoader
  alias Preme.CardStore
  alias Preme.Deck
  alias Preme.Deck.Pool
  alias Preme.Oracle.FileChecks
  alias Preme.Oracle.Pending
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.Source
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.Templates
  alias Preme.Templates.Baseline
  alias Preme.Templates.Loader.Library

  @deck_top_keys ~w(deck intent cites cards legal reason)
  @deck_entry_keys ~w(card count)
  @deck_reason_map %{
    "too_few_cards" => :too_few_cards,
    "too_many_copies" => :too_many_copies,
    "not_in_scope" => :not_in_scope
  }

  @type result_kind :: :scenario | :template_scenario | :tier1 | :tier2 | :deck

  @type scenario_result :: %{
          required(:file) => String.t(),
          required(:id) => String.t(),
          required(:kind) => result_kind(),
          required(:status) => :pass | :fail | :pending | :blocked,
          required(:reason) => String.t() | nil,
          optional(:pending_reason) => String.t()
        }

  @spec run([Path.t()], keyword()) :: {:ok, [scenario_result()]} | {:error, term()}
  def run(paths \\ [], opts \\ []) do
    root = Keyword.get(opts, :root, File.cwd!())

    with {:ok, store} <- load_store(opts, root),
         {:ok, token_index} <- load_token_index(opts, root),
         {:ok, library} <- load_library(opts, root),
         {:ok, pending} <- load_pending(opts, root) do
      deck_pool = load_deck_pool(opts, store, token_index)
      baseline_result = load_baseline(opts, root)
      directory = Source.directory!(root)
      files = discover_files(paths, root, directory)
      concurrency = Keyword.get(opts, :max_concurrency, System.schedulers_online())

      ctx = %{
        store: store,
        token_index: token_index,
        deck_pool: deck_pool,
        library: library,
        baseline_result: baseline_result
      }

      raw_results = run_files(files, root, directory, ctx, concurrency)
      check_stale? = Keyword.get(opts, :check_stale_pending?, paths == [])
      {:ok, Pending.apply_to_results(raw_results, pending, check_stale?: check_stale?)}
    end
  end

  # Scenarios are independent: each builds its own state from its own seed, and the engine is
  # pure. So files run in parallel, and the results keep the files' order. The card store is
  # large, so the tasks read it from :persistent_term instead of each getting a copy.
  defp run_files(files, root, directory, ctx, concurrency) when concurrency <= 1 do
    Enum.flat_map(files, &run_file(&1, Source.report_path(&1, root, directory), ctx))
  end

  defp run_files(files, root, directory, ctx, concurrency) do
    key = {__MODULE__, make_ref()}
    :persistent_term.put(key, ctx)

    try do
      files
      |> Task.async_stream(
        fn path ->
          run_file(path, Source.report_path(path, root, directory), :persistent_term.get(key))
        end,
        max_concurrency: concurrency,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, results} -> results end)
    after
      :persistent_term.erase(key)
    end
  end

  @spec run_scenario(term(), String.t(), CardStore.t(), TokenIndex.t() | nil) :: scenario_result()
  def run_scenario(scenario, rel_path, store, token_index \\ nil)

  def run_scenario(scenario, rel_path, %CardStore{} = store, token_index) when is_map(scenario) do
    id = scenario["id"] || "?"
    tidx = token_index || default_token_index()

    try do
      execute_scenario(scenario, rel_path, id, store, tidx)
    rescue
      e ->
        %{
          file: rel_path,
          id: id,
          kind: :scenario,
          status: :fail,
          reason: "exception: #{Exception.message(e)}"
        }
    end
  end

  def run_scenario(other, rel_path, %CardStore{}, _token_index) do
    %{
      file: rel_path,
      id: "<format>",
      kind: :scenario,
      status: :fail,
      reason: "invalid non-map scenario entry: #{inspect(other)}"
    }
  end

  defp execute_scenario(scenario, rel_path, id, store, tidx) do
    with :ok <- Preflight.check(scenario, store, tidx),
         {:ok, state, labels} <- Setup.build(scenario, store, tidx),
         :ok <-
           StepExecutor.run_steps(
             state,
             scenario["steps"] || [],
             labels,
             valid_card_names: store.valid_card_names
           ) do
      %{file: rel_path, id: id, kind: :scenario, status: :pass, reason: nil}
    else
      {:blocked, reason} ->
        %{file: rel_path, id: id, kind: :scenario, status: :blocked, reason: reason}

      {:fail, reason} ->
        %{file: rel_path, id: id, kind: :scenario, status: :fail, reason: reason}

      {:error, reason} ->
        %{
          file: rel_path,
          id: id,
          kind: :scenario,
          status: :fail,
          reason: "setup failed: #{inspect(reason)}"
        }
    end
  end

  @doc """
  Validates a single oracle deck case YAML map against `deck_pool`, reporting
  `:pass` or `:fail` in the same `scenario_result()` shape as scenarios (D14).
  """
  @spec run_deck_case(map(), String.t(), Pool.t()) :: scenario_result()
  def run_deck_case(deck_case, rel_path, %Pool{} = deck_pool) when is_map(deck_case) do
    id = Path.basename(rel_path, ".yaml")

    try do
      execute_deck_case(deck_case, rel_path, id, deck_pool)
    rescue
      e ->
        %{
          file: rel_path,
          id: id,
          kind: :deck,
          status: :fail,
          reason: "exception: #{Exception.message(e)}"
        }
    end
  end

  defp execute_deck_case(deck_case, rel_path, id, deck_pool) do
    with :ok <- validate_deck_case_schema(deck_case),
         {:ok, entries} <- parse_deck_case_entries(deck_case["cards"]),
         {:ok, expected} <- parse_deck_case_expectation(deck_case) do
      check_deck_case_result(Deck.validate(entries, deck_pool), expected, rel_path, id)
    else
      {:fail, reason} ->
        %{file: rel_path, id: id, kind: :deck, status: :fail, reason: reason}
    end
  end

  defp validate_deck_case_schema(deck_case) do
    bad_keys = Map.keys(deck_case) -- @deck_top_keys

    cond do
      bad_keys != [] ->
        {:fail, "unknown deck case key(s): #{Enum.join(bad_keys, ", ")}"}

      not (is_binary(deck_case["deck"]) and deck_case["deck"] != "") ->
        {:fail, "missing or invalid deck description"}

      not is_list(deck_case["cards"]) ->
        {:fail, "missing or invalid cards list"}

      not is_boolean(deck_case["legal"]) ->
        {:fail, "missing or non-boolean legal field"}

      true ->
        :ok
    end
  end

  defp parse_deck_case_entries(cards) do
    Enum.reduce_while(cards, {:ok, []}, fn entry, {:ok, acc} ->
      case parse_deck_case_entry(entry) do
        {:ok, pair} -> {:cont, {:ok, [pair | acc]}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:fail, _} = f -> f
    end
  end

  defp parse_deck_case_entry(%{"card" => name, "count" => count} = entry)
       when is_binary(name) and name != "" and is_integer(count) and count >= 1 do
    bad_keys = Map.keys(entry) -- @deck_entry_keys

    if bad_keys == [] do
      {:ok, {name, count}}
    else
      {:fail, "unknown deck card entry key(s): #{Enum.join(bad_keys, ", ")}"}
    end
  end

  defp parse_deck_case_entry(other),
    do: {:fail, "invalid deck card entry: #{inspect(other)}"}

  defp parse_deck_case_expectation(%{"legal" => true} = deck_case) do
    if Map.has_key?(deck_case, "reason") do
      {:fail, "legal deck case must not specify reason"}
    else
      {:ok, :legal}
    end
  end

  defp parse_deck_case_expectation(%{"legal" => false} = deck_case) do
    case Map.fetch(@deck_reason_map, deck_case["reason"]) do
      {:ok, reason_atom} ->
        {:ok, {:illegal, reason_atom}}

      :error ->
        {:fail,
         "illegal deck case has missing or unknown reason: #{inspect(deck_case["reason"])}"}
    end
  end

  defp check_deck_case_result(:ok, :legal, rel_path, id) do
    %{file: rel_path, id: id, kind: :deck, status: :pass, reason: nil}
  end

  defp check_deck_case_result({:error, violations}, :legal, rel_path, id) do
    %{
      file: rel_path,
      id: id,
      kind: :deck,
      status: :fail,
      reason: "expected legal deck, got violations: #{inspect(violations)}"
    }
  end

  defp check_deck_case_result(:ok, {:illegal, expected}, rel_path, id) do
    %{
      file: rel_path,
      id: id,
      kind: :deck,
      status: :fail,
      reason: "expected illegal deck (#{expected}), but validator accepted it"
    }
  end

  defp check_deck_case_result({:error, [{expected, _detail}]}, {:illegal, expected}, rel_path, id) do
    %{file: rel_path, id: id, kind: :deck, status: :pass, reason: nil}
  end

  defp check_deck_case_result({:error, violations}, {:illegal, expected}, rel_path, id) do
    actual_reasons = Enum.map(violations, &elem(&1, 0))

    %{
      file: rel_path,
      id: id,
      kind: :deck,
      status: :fail,
      reason: "expected reason #{expected}, got #{inspect(actual_reasons)}"
    }
  end

  defp load_deck_pool(opts, store, token_index) do
    case Keyword.get(opts, :deck_pool) do
      %Pool{} = pool ->
        pool

      # D14 (2026-12-10): deck scope is membership in the Vintage pool, not Foundations.
      nil ->
        ids = Map.get(token_index, :pool_oracle_ids) || Map.get(token_index, :card_oracle_ids, [])
        Pool.from_oracle_ids(store, ids)
    end
  end

  defp load_store(opts, root) do
    case Keyword.get(opts, :card_store) do
      %CardStore{} = store -> {:ok, store}
      nil -> CardLoader.load_default(root)
    end
  end

  defp load_token_index(opts, root) do
    case Keyword.get(opts, :token_index) do
      %{} = idx -> {:ok, idx}
      nil -> TokenIndex.load_default(root)
    end
  end

  defp load_library(opts, root) do
    case Keyword.get(opts, :library) do
      %Library{} = lib -> {:ok, lib}
      nil -> Templates.load(Templates.default_dir(root))
    end
  end

  defp load_baseline(opts, root) do
    case Keyword.fetch(opts, :baseline) do
      {:ok, %{} = doc} ->
        {:ok, doc}

      {:ok, {:error, _} = err} ->
        err

      _ ->
        path = Keyword.get(opts, :baseline_path, Baseline.default_path(root))
        Baseline.read(path)
    end
  end

  defp load_pending(opts, root) do
    case Keyword.fetch(opts, :pending) do
      {:ok, :none} ->
        {:ok, %{}}

      {:ok, %{} = entries} ->
        {:ok, entries}

      :error ->
        case Keyword.fetch(opts, :pending_path) do
          {:ok, path} -> Pending.read(path, allow_missing?: false)
          :error -> Pending.read(Pending.default_path(root), allow_missing?: true)
        end
    end
  end

  defp default_token_index do
    case TokenIndex.load_default() do
      {:ok, idx} -> idx
      {:error, _} -> %{by_maker: %{}, token_meta: %{}, card_oracle_ids: [], pool_oracle_ids: []}
    end
  end

  defp discover_files([], _root, directory) do
    scenario_base = Path.join([directory, "scenarios"])

    scenario_files =
      for sub <- ~w(cards core interactions templates),
          path <- Path.wildcard(Path.join([scenario_base, sub, "*.yaml"])) do
        path
      end

    deck_files = Path.wildcard(Path.join([directory, "decks", "*.yaml"]))

    (scenario_files ++ deck_files)
    |> Enum.sort()
  end

  defp discover_files(paths, root, directory) do
    paths
    |> Enum.flat_map(fn p ->
      expanded = Source.resolve(p, root, directory)

      cond do
        File.dir?(expanded) ->
          Path.wildcard(Path.join([expanded, "**", "*.yaml"]))

        File.regular?(expanded) ->
          [expanded]

        true ->
          Path.wildcard(expanded)
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp run_file(path, rel, ctx) do
    template_dir? = template_file_path?(path)

    case YamlElixir.read_from_file(path) do
      {:ok, doc} ->
        dispatch_parsed_doc(doc, rel, template_dir?, ctx)

      {:error, reason} ->
        [
          %{
            file: rel,
            id: "<parse>",
            kind: if(template_dir?, do: :template_scenario, else: :scenario),
            status: :fail,
            reason: "YAML parse error: #{inspect(reason)}"
          }
        ]
    end
  end

  defp dispatch_parsed_doc(doc, rel, true, ctx), do: run_template_doc(doc, rel, ctx)

  defp dispatch_parsed_doc(%{"family" => _} = doc, rel, false, ctx),
    do: run_template_doc(doc, rel, ctx)

  defp dispatch_parsed_doc(%{"tier" => _} = doc, rel, false, ctx) do
    FileChecks.run_tiered_card_file(
      doc,
      rel,
      ctx.store,
      ctx.token_index,
      ctx.library,
      ctx.baseline_result,
      &run_scenario/4
    )
  end

  defp dispatch_parsed_doc(%{"scenarios" => []}, rel, false, _ctx) do
    [
      %{
        file: rel,
        id: "<format>",
        kind: :scenario,
        status: :fail,
        reason: "empty scenarios list"
      }
    ]
  end

  defp dispatch_parsed_doc(%{"scenarios" => [_ | _] = scenarios}, rel, false, ctx) do
    Enum.map(scenarios, &run_scenario(&1, rel, ctx.store, ctx.token_index))
  end

  defp dispatch_parsed_doc(%{"deck" => _} = deck_case, rel, false, ctx) do
    [run_deck_case(deck_case, rel, ctx.deck_pool)]
  end

  defp dispatch_parsed_doc(_other, rel, false, _ctx) do
    [
      %{
        file: rel,
        id: "<format>",
        kind: :scenario,
        status: :fail,
        reason: "missing or invalid scenarios list"
      }
    ]
  end

  defp run_template_doc(doc, rel, ctx) when is_map(doc) do
    FileChecks.run_template_file(
      doc,
      rel,
      ctx.store,
      ctx.token_index,
      ctx.library,
      &run_scenario/4
    )
  end

  defp run_template_doc(_other, rel, _ctx) do
    [
      %{
        file: rel,
        id: "<format>",
        kind: :template_scenario,
        status: :fail,
        reason: "template file root must be a map"
      }
    ]
  end

  defp template_file_path?(path) when is_binary(path) do
    path
    |> Path.expand()
    |> Path.split()
    |> has_consecutive_segments?("scenarios", "templates")
  end

  defp has_consecutive_segments?([a, b | _rest], a, b), do: true
  defp has_consecutive_segments?([_ | rest], a, b), do: has_consecutive_segments?(rest, a, b)
  defp has_consecutive_segments?([], _a, _b), do: false
end
