defmodule Preme.Templates.Decoder.Fields do
  @moduledoc false
  use Preme.Templates.ClauseRecorder, prefixes: ["decode_", "do_decode_"]

  def check_allowed_keys(map, allowed, err_tag) when is_map(map) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> {:error, {err_tag, extra}}
    end
  end

  def decode_slot_ref("$" <> name) when byte_size(name) > 0, do: {:ok, {:slot_ref, name}}
  def decode_slot_ref(_), do: :not_ref

  def decode_optional_closed_or_ref(nil, _map, _err), do: {:ok, nil}

  def decode_optional_closed_or_ref(str, map, err) when is_binary(str) do
    case decode_slot_ref(str) do
      {:ok, ref} -> {:ok, ref}
      :not_ref -> fetch_closed(map, str, err)
    end
  end

  def decode_optional_closed_or_ref(other, _map, err), do: {:error, {err, other}}

  def fetch_required_key(map, key, tag) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {tag, key}}
    end
  end

  def fetch_closed(map, key, tag) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {tag, key}}
    end
  end

  def maybe_put_non_nil(map, _key, nil), do: map
  def maybe_put_non_nil(map, key, val), do: Map.put(map, key, val)

  def maybe_put_true(map, _key, false), do: map
  def maybe_put_true(map, key, true), do: Map.put(map, key, true)

  def decode_optional_map_field(map, key, decoder) do
    case Map.fetch(map, key) do
      :error -> {:ok, nil}
      {:ok, raw} -> decoder.(raw)
    end
  end

  @valid_template_id_regex ~r/\A[a-z0-9_]+\z/

  @doc """
  Returns `true` iff `id` is a valid YAML template ID (`~r/\\A[a-z0-9_]+\\z/`),
  ensuring `Matcher.normalize_template_id/1` cannot merge two templates.
  """
  @spec valid_template_id?(term()) :: boolean()
  def valid_template_id?(id) when is_binary(id), do: Regex.match?(@valid_template_id_regex, id)
  def valid_template_id?(_), do: false

  @doc false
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
