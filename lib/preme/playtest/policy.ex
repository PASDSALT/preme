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

  @doc """
  Answers the player's redacted `Preme.Projection.describe_prompt/2` result.
  The prompt includes the projected pending prompt fields plus `stage`,
  `trivial_answer` and `choice_spec` (including combat offers).
  """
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
