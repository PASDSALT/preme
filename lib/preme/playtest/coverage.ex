defmodule Preme.Playtest.Coverage do
  @moduledoc """
  Persistent JSON-backed campaign coverage tracker for playtesting.

  Records cumulative counts of games played, cards included in decks, cards
  cast or played, prompt kinds seen, and finding kinds emitted across games so
  `Preme.Playtest.DeckBuilder` can bias sampling toward under-tested cards.
  """

  @typedoc """
  Cumulative playtest coverage counters:

    * `:games` — total games recorded.
    * `:decked` — `%{card_name => count}` of games in which a card appeared in
      at least one player's deck.
    * `:played` — `%{card_name => count}` of games in which a card appeared in
      `result.cards_cast` (spells cast and lands played).
    * `:prompts` — `%{prompt_kind_string => count}` of games observing each
      prompt kind.
    * `:findings` — `%{finding_kind_string => count}` of emitted findings by
      kind.
  """
  @type t :: %{
          games: non_neg_integer(),
          decked: %{optional(String.t()) => non_neg_integer()},
          played: %{optional(String.t()) => non_neg_integer()},
          prompts: %{optional(String.t()) => non_neg_integer()},
          findings: %{optional(String.t()) => non_neg_integer()}
        }

  @doc """
  Returns an empty coverage tracker with zero games and empty count maps.
  """
  @spec empty() :: t()
  def empty do
    %{games: 0, decked: %{}, played: %{}, prompts: %{}, findings: %{}}
  end

  @doc """
  Loads coverage counters from a JSON file at `path`.

  Returns `empty/0` if the file does not exist, cannot be read, or does not
  decode to a JSON object.
  """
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

  @doc """
  Encodes `cov` as JSON and writes it to `path`, creating parent directories as
  needed.
  """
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

  @doc """
  Updates `cov` with one completed game's `decks` (`%{player_id => [card]}`)
  and `Preme.Playtest.Runner.play_game/3` `result`.

  Each unique card name present across `decks` increments `:decked` by `1` per
  game; `result.cards_cast`, `result.prompt_kinds_seen`, and `result.findings`
  increment `:played`, `:prompts`, and `:findings` respectively.
  """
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

  @doc """
  Combines `:decked` and `:played` counts into a single card-exposure map for
  `Preme.Playtest.DeckBuilder.build_deck/3` (`:coverage_counts` option).

  Cards present in both maps are weighted as `decked + played * 3` so actually
  played cards decay faster than cards that merely sat in a deck.
  """
  @spec weights_map(t()) :: %{optional(String.t()) => non_neg_integer()}
  def weights_map(cov) do
    Map.merge(cov.decked, cov.played, fn _k, d, p -> d + p * 3 end)
  end
end
