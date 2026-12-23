defmodule Preme.Oracle.Pending do
  @moduledoc """
  Checked pending-scenario manifest for post-Foundations oracle runs
  (`baselines/oracle_pending.tsv`).

  Scenarios beyond the Foundations baseline may depend on a card that does not
  compile yet, or may be under an active rules or scenario-format challenge.
  Each row in `baselines/oracle_pending.tsv` maps `<rel_path>#<id>` to one
  checked reason:

    * `card <name>` — the scenario fails only because `<name>` does not compile
      yet;
    * `unresolved activation <spec>` — exact legacy absence assertion awaiting a format change.
    * `blocked <reason>` — only the specified blocker is pending.
    * `challenge` — the scenario fails on a contested rule or scenario-format
      issue (never a card-compilation failure, parse/setup error, exception, or
      engine invariant violation).

  Pending entries never suppress Tier 1, Tier 2, or deck-level checks
  (`:tier1`, `:tier2`, `:deck`). Any listed scenario that passes, unexpectedly blocks, fails
  for a different reason than recorded, or disappears from a full run fails the
  run so the manifest stays exact.
  """

  @default_rel Path.join(["baselines", "oracle_pending.tsv"])

  @typedoc "Expected failure category recorded for a pending scenario entry."
  @type reason ::
          {:card, String.t()} | {:activation, String.t()} | {:blocked, String.t()} | :challenge

  @typedoc "Map from `<rel_path>#<id>` scenario keys to their expected pending `reason()`."
  @type entries :: %{optional(String.t()) => reason()}

  @doc "Default path of the committed pending-scenarios TSV."
  @spec default_path(Path.t()) :: Path.t()
  def default_path(root \\ File.cwd!()), do: Path.join(root, @default_rel)

  @doc """
  Reads and validates a pending-scenarios TSV file.

  Returns `{:ok, entries}` (empty map if the file does not exist when
  `allow_missing?: true` is passed) or `{:error, reason}`.
  """
  @spec read(Path.t(), keyword()) :: {:ok, entries()} | {:error, term()}
  def read(path \\ default_path(), opts \\ []) when is_binary(path) and is_list(opts) do
    allow_missing? = Keyword.get(opts, :allow_missing?, false)

    case File.read(path) do
      {:ok, content} ->
        parse(content)

      {:error, :enoent} when allow_missing? ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, {:pending_read_error, path, reason}}
    end
  end

  @doc "Parses TSV content into a validated `entries()` map."
  @spec parse(String.t()) :: {:ok, entries()} | {:error, term()}
  def parse(content) when is_binary(content) do
    content
    |> String.split(~r/\r?\n/)
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, &parse_line/2)
  end

  @doc "Formats a parsed pending reason back to its TSV string representation."
  @spec format_reason(reason()) :: String.t()
  def format_reason({:card, name}), do: "card #{name}"
  def format_reason({:activation, spec}), do: "unresolved activation " <> spec
  def format_reason({:blocked, reason}), do: "blocked " <> reason
  def format_reason(:challenge), do: "challenge"

  @doc """
  Applies `pending` entries to a list of runner `results`.

  Options:
    * `:check_stale?` — when `true` (default `false`), any entry in `pending`
      not matched by a result in `results` produces a `:fail` entry so removed
      or renamed scenarios cannot rot in the TSV.
  """
  @spec apply_to_results([map()], entries(), keyword()) :: [map()]
  def apply_to_results(results, pending, opts \\ [])
      when is_list(results) and is_map(pending) and is_list(opts) do
    check_stale? = Keyword.get(opts, :check_stale?, false)

    {rev_applied, seen} =
      Enum.reduce(results, {[], MapSet.new()}, fn res, {acc, seen_acc} ->
        {next_res, next_seen} = apply_one(res, pending, seen_acc)
        {[next_res | acc], next_seen}
      end)

    applied = Enum.reverse(rev_applied)

    if check_stale? do
      applied ++ stale_entry_failures(pending, seen)
    else
      applied
    end
  end

  @doc """
  Returns `true` iff `actual_reason` matches the expected pending `reason()`.
  """
  @spec failure_matches_reason?(String.t() | nil, reason()) :: boolean()
  def failure_matches_reason?(actual, {:activation, _} = reason),
    do: actual == format_reason(reason)

  def failure_matches_reason?(actual_reason, {:card, card_name})
      when is_binary(actual_reason) and is_binary(card_name) do
    actual_reason == "card does not compile: #{card_name}" or
      String.starts_with?(actual_reason, "card does not compile: #{card_name} (") or
      String.starts_with?(actual_reason, "cites.card #{card_name} does not compile in full (") or
      String.starts_with?(actual_reason, "cites.card #{card_name} does not compile in full;") or
      String.starts_with?(actual_reason, "token of #{card_name} does not compile:")
  end

  def failure_matches_reason?(actual_reason, :challenge) when is_binary(actual_reason) do
    not disallowed_challenge_failure?(actual_reason)
  end

  def failure_matches_reason?(_actual_reason, _expected), do: false

  # --- Parsing helpers ---

  defp parse_line({raw, line_no}, {:ok, acc}) do
    line = String.trim(raw)

    if line == "" or String.starts_with?(line, "#") or line == "scenario\treason" do
      {:cont, {:ok, acc}}
    else
      parse_data_row(line, line_no, acc)
    end
  end

  defp parse_data_row(line, line_no, acc) do
    case String.split(line, "\t") do
      [key, raw_reason] ->
        with :ok <- validate_scenario_key(key, line_no),
             {:ok, reason} <- parse_reason(raw_reason, line_no),
             :ok <- reject_duplicate_key(acc, key, line_no) do
          {:cont, {:ok, Map.put(acc, key, reason)}}
        else
          {:error, _} = err -> {:halt, err}
        end

      _other ->
        {:halt, {:error, {:invalid_pending_row, line_no, line}}}
    end
  end

  defp validate_scenario_key(key, line_no) do
    case String.split(key, "#") do
      [file, id] when file != "" and id != "" ->
        if String.contains?(file, [" ", "\t"]) or String.contains?(id, [" ", "\t"]) do
          {:error, {:invalid_pending_key, line_no, key}}
        else
          :ok
        end

      _ ->
        {:error, {:invalid_pending_key, line_no, key}}
    end
  end

  defp parse_reason("unresolved activation " <> spec, _) when spec != "",
    do: {:ok, {:activation, spec}}

  defp parse_reason("blocked " <> reason, _) when reason != "", do: {:ok, {:blocked, reason}}
  defp parse_reason("challenge", _line_no), do: {:ok, :challenge}

  defp parse_reason("card " <> name, line_no) do
    trimmed = String.trim(name)

    if trimmed != "" and trimmed == name do
      {:ok, {:card, trimmed}}
    else
      {:error, {:invalid_pending_reason, line_no, "card " <> name}}
    end
  end

  defp parse_reason(other, line_no), do: {:error, {:invalid_pending_reason, line_no, other}}

  defp reject_duplicate_key(acc, key, line_no) do
    if Map.has_key?(acc, key) do
      {:error, {:duplicate_pending_entry, line_no, key}}
    else
      :ok
    end
  end

  # --- Result application helpers ---

  defp apply_one(%{file: file, id: id} = res, pending, seen) do
    key = "#{file}##{id}"

    case Map.fetch(pending, key) do
      :error ->
        {res, seen}

      {:ok, expected} ->
        {evaluate_pending_match(res, key, expected), MapSet.put(seen, key)}
    end
  end

  defp evaluate_pending_match(%{kind: kind} = res, key, _expected)
       when kind in [:tier1, :tier2, :deck] do
    %{
      res
      | status: :fail,
        reason:
          "pending entry #{key} cannot suppress a #{kind} check; " <>
            "remove it from baselines/oracle_pending.tsv"
    }
  end

  defp evaluate_pending_match(%{status: :pass} = res, key, expected) do
    %{
      res
      | status: :fail,
        reason:
          "pending scenario passed (listed as #{format_reason(expected)}); " <>
            "remove #{key} from baselines/oracle_pending.tsv"
    }
  end

  defp evaluate_pending_match(%{status: :fail, reason: actual} = res, _key, expected) do
    if failure_matches_reason?(actual, expected) do
      res
      |> Map.put(:status, :pending)
      |> Map.put(:pending_reason, format_reason(expected))
    else
      %{
        res
        | status: :fail,
          reason:
            "pending scenario failed for a different reason than listed " <>
              "(expected #{format_reason(expected)}, got: #{actual}); " <>
              "update baselines/oracle_pending.tsv"
      }
    end
  end

  defp evaluate_pending_match(
         %{status: :blocked, reason: reason} = res,
         _,
         {:blocked, reason} = expected
       ) do
    res |> Map.put(:status, :pending) |> Map.put(:pending_reason, format_reason(expected))
  end

  defp evaluate_pending_match(%{status: :blocked, reason: actual} = res, _key, expected) do
    %{
      res
      | status: :fail,
        reason:
          "pending scenario was blocked instead of failing as listed " <>
            "(expected #{format_reason(expected)}, got blocked: #{actual}); " <>
            "update baselines/oracle_pending.tsv"
    }
  end

  defp stale_entry_failures(pending, seen) do
    pending
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(seen, &1))
    |> Enum.sort()
    |> Enum.map(fn key ->
      [file, id] = String.split(key, "#", parts: 2)
      expected = Map.fetch!(pending, key)

      %{
        file: file,
        id: id,
        kind: :scenario,
        status: :fail,
        reason:
          "stale pending entry (#{format_reason(expected)}): scenario not found in run; " <>
            "remove #{key} from baselines/oracle_pending.tsv"
      }
    end)
  end

  @disallowed_challenge_prefixes [
    "card does not compile:",
    "cites.card ",
    "token of ",
    "YAML parse error:",
    "template file ",
    "invalid non-map",
    "missing or invalid",
    "empty scenarios",
    "exception:",
    "setup failed:",
    "unknown card in setup:",
    "cannot resolve token_of ",
    "ambiguous token_of ",
    "filler basic land ",
    "oracle check failed:",
    "lands_only payment violation:",
    "retarget kept_division check",
    "CR 401.2 ",
    "CR 400.6 ",
    "projection check ",
    "prompt cancellable? check",
    "choose_targets bounds check",
    "event leak ",
    "plain-data check",
    "plain data",
    "engine failed to cancel"
  ]

  defp disallowed_challenge_failure?(reason) do
    Enum.any?(@disallowed_challenge_prefixes, &String.starts_with?(reason, &1))
  end
end
