defmodule Preme.Templates.Decoder.Fields do
  @moduledoc """
  Shared map-field, closed-table lookup, `$slot` reference, and template-ID
  helpers for the YAML template decoder subsystem.

  Used by `Preme.Templates.Loader`, `Preme.Templates.SubjectGrammar`, and the
  sibling `Preme.Templates.Decoder.*` modules to enforce two loader invariants:

  - Every YAML string-to-atom conversion goes through a closed compile-time map
    (`fetch_closed/3`), avoiding runtime atom creation.
  - Structured YAML maps reject unexpected keys (`check_allowed_keys/3`) and
    distinguish `$slot` placeholders (`decode_slot_ref/1`) from literal values.
  """
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  @doc """
  Verifies that `map` contains only keys listed in `allowed`.

  Returns `:ok` when no extra keys are present, or `{:error, {err_tag, extra}}`
  listing the unexpected keys.
  """
  def check_allowed_keys(map, allowed, err_tag) when is_map(map) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> {:error, {err_tag, extra}}
    end
  end

  @doc """
  Parses a non-empty `"$<name>"` placeholder string into `{:ok, {:slot_ref, name}}`.

  Returns `:not_ref` for any other value, including a bare `"$"`.
  """
  def decode_slot_ref("$" <> name) when byte_size(name) > 0, do: {:ok, {:slot_ref, name}}
  def decode_slot_ref(_), do: :not_ref

  @doc """
  Decodes an optional YAML value that may be `nil`, a `$slot` reference, or a
  string key in the closed lookup `map`.
  """
  def decode_optional_closed_or_ref(nil, _map, _err), do: {:ok, nil}

  def decode_optional_closed_or_ref(str, map, err) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(map, str, err)
    end
  end

  def decode_optional_closed_or_ref(other, _map, err), do: {:error, {err, other}}

  @doc """
  Fetches required `key` from `map`, returning `{:ok, val}` or
  `{:error, {tag, key}}` when absent.
  """
  def fetch_required_key(map, key, tag) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {tag, key}}
    end
  end

  @doc """
  Looks up `key` in a closed compile-time lookup table `map`, returning
  `{:ok, val}` or `{:error, {tag, key}}` without minting atoms at runtime.
  """
  def fetch_closed(map, key, tag) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {tag, key}}
    end
  end

  @doc """
  Inserts `key => val` into `map` unless `val` is `nil`.
  """
  def maybe_put_non_nil(map, _key, nil), do: map
  def maybe_put_non_nil(map, key, val), do: Map.put(map, key, val)

  @doc """
  Inserts `key => true` into `map` only when the flag is `true`.
  """
  def maybe_put_true(map, _key, false), do: map
  def maybe_put_true(map, key, true), do: Map.put(map, key, true)

  @doc """
  Decodes an optional field from `map` with `decoder` when `key` is present.

  Returns `{:ok, nil}` when `key` is absent from `map`.
  """
  def decode_optional_map_field(map, key, decoder) do
    case Map.fetch(map, key) do
      :error -> {:ok, nil}
      {:ok, raw} -> decoder.(raw)
    end
  end

  @valid_template_id_regex ~r/\A[a-z0-9_]+\z/

  @doc """
  Returns `true` iff `id` is a valid YAML template ID (`~r/\\A[a-z0-9_]+\\z/`),
  ensuring `Preme.Templates.Matcher.normalize_template_id/1` cannot merge two
  distinct templates.
  """
  @spec valid_template_id?(term()) :: boolean()
  def valid_template_id?(id) when is_binary(id), do: Regex.match?(@valid_template_id_regex, id)
  def valid_template_id?(_), do: false

  @doc """
  Walks a decoded IR term (lists, tuples, and map values) and returns the
  deduplicated list of slot names referenced by `{:slot_ref, name}` nodes.
  """
  @spec collect_slot_refs(term()) :: [String.t()]
  def collect_slot_refs(term) do
    term
    |> do_collect_slot_refs([])
    |> Enum.uniq()
  end

  defp do_collect_slot_refs({:slot_ref, name}, acc) when is_binary(name), do: [name | acc]

  defp do_collect_slot_refs(list, acc) when is_list(list),
    do: Enum.reduce(list, acc, &do_collect_slot_refs/2)

  defp do_collect_slot_refs(tuple, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.reduce(acc, &do_collect_slot_refs/2)

  defp do_collect_slot_refs(map, acc) when is_map(map),
    do: map |> Map.values() |> Enum.reduce(acc, &do_collect_slot_refs/2)

  defp do_collect_slot_refs(_other, acc), do: acc
end
