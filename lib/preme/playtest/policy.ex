defmodule Preme.Playtest.Policy do
  @moduledoc """
  Behaviour for playtest player policies (heuristic, Gemini Decision 2, etc.).
  """

  alias Preme.Engine

  @type ctx :: map()

  @callback choose_action(
              proj :: map(),
              legal_actions :: [Engine.legal_action()],
              recent_events :: [map()],
              ctx :: ctx()
            ) :: {Engine.action(), ctx()}

  @callback answer_prompt(
              proj :: map(),
              prompt :: map(),
              recent_events :: [map()],
              ctx :: ctx()
            ) :: {term(), ctx()}

  # Saved prompts from before per-attacker choices have only valid_targets.
  def attack_targets(opts, id),
    do: get_in(opts, [:targets_by_attacker, id]) || Map.get(opts, :valid_targets, [])

  def default_attacks(ids, opts) do
    ids = ids ++ Map.get(opts, :required_attackers, [])
    for id <- ids, [target | _] <- [attack_targets(opts, id)], into: %{}, do: {id, target}
  end
end
