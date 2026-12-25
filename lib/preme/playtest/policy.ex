defmodule Preme.Playtest.Policy do
  @moduledoc """
  Behaviour for playtest player policies (`Preme.Playtest.Policy.Heuristic`,
  `Preme.Playtest.Policy.GeminiDecision`, `Preme.Playtest.Policy.LocalQwen`, or
  custom agents) plus shared combat-declaration helpers.

  Implementations receive only redacted views from
  `Preme.Projection.for_player/2`, `Preme.Projection.describe_prompt/2`, and
  `Preme.Projection.event_filter/3`, never the omniscient `%Preme.GameState{}`.
  """

  alias Preme.Engine

  @typedoc """
  Policy-owned state map threaded across `choose_action/4` and
  `answer_prompt/4` calls (such as RNG state, card store reference, API client
  configuration, and call statistics).
  """
  @type ctx :: map()

  @doc """
  Called synchronously for each nonempty player-filtered transition batch before
  the rolling history is trimmed. This is trusted host code. The policy context
  can contain the card store and credentials. Never forward it to a model.
  """
  @callback observe_events(term(), [map()], ctx()) :: :ok
  @optional_callbacks observe_events: 3

  @doc """
  Chooses one action from `legal_actions` when the player holds priority.

  Receives the player's redacted `proj` (`Preme.Projection.for_player/2`),
  filtered `legal_actions` (excluding recently cancelled root actions),
  redacted `recent_events`, and policy `ctx`. Returns `{action, updated_ctx}`.
  """
  @callback choose_action(
              proj :: map(),
              legal_actions :: [Engine.legal_action()],
              recent_events :: [map()],
              ctx :: ctx()
            ) :: {Engine.action(), ctx()}

  @doc """
  Answers a pending prompt described by `Preme.Projection.describe_prompt/2`.

  `prompt` includes the projected pending prompt fields plus `:stage`,
  `:trivial_answer`, and `:choice_spec` (including combat offers). Returns
  `{answer, updated_ctx}`.
  """
  @callback answer_prompt(
              proj :: map(),
              prompt :: map(),
              recent_events :: [map()],
              ctx :: ctx()
            ) :: {term(), ctx()}

  @doc """
  Returns the legal attack targets for attacker `id` from a `:declare_attackers`
  prompt's `opts` map.

  Reads `opts[:targets_by_attacker][id]` and falls back to `opts[:valid_targets]`
  for legacy prompts captured before per-attacker target lists existed.
  """
  # Saved prompts from before per-attacker choices have only :valid_targets.
  def attack_targets(opts, id),
    do: get_in(opts, [:targets_by_attacker, id]) || Map.get(opts, :valid_targets, [])

  @doc """
  Builds a valid `%{attacker_id => target}` declaration map from desired
  attacker `ids` and `:declare_attackers` prompt `opts`.

  Merges `:required_attackers`, satisfies single-attacker `:needs_company`
  restrictions (dropping an optional lone attacker or pairing a required lone
  attacker with another candidate), and assigns each attacker its first legal
  target from `attack_targets/2`.
  """
  def default_attacks(ids, opts) do
    required = Map.get(opts, :required_attackers, [])
    ids = with_companion(Enum.uniq(ids ++ required), required, opts)
    for id <- ids, [target | _] <- [attack_targets(opts, id)], into: %{}, do: {id, target}
  end

  defp with_companion([id] = ids, required, opts) do
    cond do
      id not in Map.get(opts, :needs_company, []) -> ids
      id not in required -> []
      true -> ids ++ Enum.take(opts.candidates -- ids, 1)
    end
  end

  defp with_companion(ids, _, _), do: ids
end
