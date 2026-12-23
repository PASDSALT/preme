defmodule Preme do
  @moduledoc """
  Pure functional, deterministic *Magic: The Gathering* rules engine.

  PREME runs as an immutable state machine with no background processes or
  hidden global state. Every transition takes a `t:Preme.GameState.t/0`, a
  player ID, and an action through `Preme.Engine.handle_action/4`, returning:

    * `{:ok, next_state, events}` — the action completed.
    * `{:awaiting_input, player_id, prompt, next_state, events}` — the rules
      require a decision (such as choosing targets, ordering triggers, or
      paying a cost); reply with `{:respond, answer}` or
      `{:respond, prompt.id, answer}`.
    * `{:error, reason}` — the action is illegal; keep the prior state.

  ## Core modules

    * `Preme.Engine` — primary entry point for starting games (`new_game/1`,
      `begin_game/1`, `from_setup/1`), querying legal actions
      (`legal_actions/2`, `legal_actions_with_stats/2`), checking rollout
      quiescence (`quiescent?/1`), and applying actions (`handle_action/4`).
    * `Preme.GameState` — immutable, `:safe`-serializable game state with an
      explicit `:exsss` PRNG so games reproduce identically from a seed.
      Callers treat it as opaque rather than inspecting struct fields directly.
    * `Preme.Projection` — hidden-information boundary (`for_player/2`,
      `for_players/2`, `filter_events/4`, `describe_prompt/2`, `visible_to/2`,
      `omniscient/1`) that redacts opponent hands, libraries, face-down cards,
      other players' prompts, and internal entity identifiers before presenting
      state or events to players or spectators.
    * `Preme.CardLoader` and `Preme.Templates` — load local card data at run
      time, normalize rules text, and compile abilities declaratively from YAML
      templates into validated `Preme.IR` instructions. No card data or
      card-specific rules are hardcoded in engine code. `Preme.Deck` validates
      constructed decks against a card pool and expands them for
      `Preme.Engine.new_game/1`.

  ## Example

      alias Preme.{Engine, Projection}

      {:ok, state, _labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 42,
          players: %{alice: %{name: "Alice"}, bob: %{name: "Bob"}}
        })

      Engine.legal_actions(state, :alice)
      #=> [:pass_priority, :concede]

      {:ok, finished, events} = Engine.handle_action(state, :alice, :concede)

      Projection.for_player(finished, :bob) |> Map.take([:status, :outcome])
      #=> %{status: :finished, outcome: {:win, :bob}}

      Projection.filter_events(events, state, finished, :bob)
  """
end
