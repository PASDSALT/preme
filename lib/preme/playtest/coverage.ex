defmodule Preme.Playtest.Coverage do
  @moduledoc """
  Tracks persistent card, prompt-kind, and finding coverage across playtest
  campaigns so `DeckBuilder` systematically explores untested cards.
  """

  @type t :: %{
          games: non_neg_integer(),
          decked: %{optional(String.t()) => non_neg_integer()},
          played: %{optional(String.t()) => non_neg_integer()},
          prompts: %{optional(String.t()) => non_neg_integer()},
          findings: %{optional(String.t()) => non_neg_integer()}
        }

  @spec empty() :: t()
  def empty do
    %{games: 0, decked: %{}, played: %{}, prompts: %{}, findings: %{}}
  end

  @spec load(Path.t()) :: t()
  def load(path) do
    case File.read(path) do
      {:ok, bin} ->
        case JSON.decode(bin) do
          {:ok, map} when is_map(map) ->
            %{
              games: Map.get(map, "games", 0),
              decked: Map.get(map, "decked", %{}),
              played: Map.get(map, "played", %{}),
              prompts: Map.get(map, "prompts", %{}),
              findings: Map.get(map, "findings", %{})
            }

          _ ->
            empty()
        end

      {:error, _} ->
        empty()
    end
  end

  @spec save(t(), Path.t()) :: :ok
  def save(cov, path) do
    File.mkdir_p!(Path.dirname(path))

    payload = %{
      "games" => cov.games,
      "decked" => cov.decked,
      "played" => cov.played,
      "prompts" => cov.prompts,
      "findings" => cov.findings
    }

    File.write!(path, JSON.encode!(payload))
  end

  @spec record_game(t(), map(), map()) :: t()
  def record_game(cov, decks, result) do
    deck_names =
      decks
      |> Map.values()
      |> List.flatten()
      |> Enum.map(& &1.name)
      |> Enum.uniq()

    decked =
      Enum.reduce(deck_names, cov.decked, fn n, acc -> Map.update(acc, n, 1, &(&1 + 1)) end)

    played =
      Enum.reduce(result.cards_cast, cov.played, fn n, acc -> Map.update(acc, n, 1, &(&1 + 1)) end)

    prompts =
      Enum.reduce(result.prompt_kinds_seen, cov.prompts, fn k, acc ->
        Map.update(acc, Atom.to_string(k), 1, &(&1 + 1))
      end)

    findings =
      Enum.reduce(result.findings, cov.findings, fn f, acc ->
        Map.update(acc, Atom.to_string(f.kind), 1, &(&1 + 1))
      end)

    %{
      cov
      | games: cov.games + 1,
        decked: decked,
        played: played,
        prompts: prompts,
        findings: findings
    }
  end

  @doc "Combined count map (`played` weighted higher than merely `decked`) for `DeckBuilder`."
  @spec weights_map(t()) :: %{optional(String.t()) => non_neg_integer()}
  def weights_map(cov) do
    Map.merge(cov.decked, cov.played, fn _k, d, p -> d + p * 3 end)
  end
end
