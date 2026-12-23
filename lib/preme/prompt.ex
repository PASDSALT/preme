defmodule Preme.Prompt do
  @moduledoc """
  Serializable player-input prompt stored in `%Preme.GameState{}` under `:pending_prompt`.

  Whenever rules execution requires a player decision — pregame choices, spell or ability
  announcements, mana and non-mana cost payments, combat declarations, state-based choices,
  or interactive resolution effects — the engine suspends and stores a `%Preme.Prompt{}`
  struct.

  ## Continuation contract

  `continuation` is always a plain `{module, function, context_map}` MFA tuple (never an
  anonymous function) so `%Preme.GameState{}` remains inspectable and `:safe`-serializable.
  When a player responds, `Preme.Engine` validates prompt ownership and invokes
  `apply(mod, fun, [state, prompt, answer, ctx])`.

  Prompt-owning modules participate in two lifecycle protocols delegated by this module:

    * `cancellable_continuation?(fun, ctx)` — computes CR 734.1 rollback availability
      for `cancellable?/1`.
    * `handle_player_departed(state, prompt, fun, ctx, events)` — resumes or cleans up
      when the prompted player leaves the game under CR 800.4 (`owner_departed/3`).

  ## Struct fields

    * `:id` — monotonic positive integer allocated by `Preme.GameState.allocate_prompt_id/1`
      and echoed back in `{:respond, id, answer}` actions.
    * `:player_id` — seat that must answer the prompt.
    * `:kind` — decision discriminator (`t:kind/0`) determining the option and answer format.
    * `:message` — human-readable prompt text (may contain `{SELF}`/`{GRANTOR}` placeholders
      rendered during projection).
    * `:options` — kind-specific payload consumed by continuations, `Preme.Projection`, and
      `Preme.Prompt.Choices`.
    * `:continuation` — pure MFA tuple (`t:continuation/0`) resumed on answer.
    * `:allow_mana_abilities?` — whether CR 605.3a mana abilities may be activated while
      this prompt is pending (defaults to `false`).
    * `:visibility` — visibility tag (`t:visibility/0`, defaults to `:public`). Projection
      currently redacts every prompt to a waiting stub for non-acting viewers regardless of
      this value.
  """

  alias Preme.Player

  @typedoc """
  Decision discriminator identifying the prompt's option payload and expected answer format.
  """
  @type kind ::
          :assign_combat_damage
          | :choose_additional_cost
          | :choose_attach
          | :choose_buyback
          | :choose_card_name
          | :choose_cast_from_exile
          | :choose_cast_plan
          | :choose_color
          | :choose_creature_type
          | :choose_hybrid
          | :choose_keep_per_type
          | :choose_squad
          | :choose_kicker
          | :choose_mana
          | :choose_modes
          | :choose_new_targets
          | :proliferate
          | :choose_objects
          | :choose_option
          | :choose_pile
          | :choose_play_permission
          | :choose_player
          | :choose_prevention_split
          | :choose_replacement
          | :choose_starting_player
          | :choose_targets
          | :choose_x
          | :cleanup_discard
          | :confirm_may
          | :declare_attackers
          | :declare_blockers
          | :discard
          | :divide_among_targets
          | :legend_rule
          | :mulligan_bottom
          | :mulligan_decision
          | :opening_hand
          | :order_graveyard_cards
          | :order_library_cards
          | :order_triggers
          | :pay_cost_objects
          | :pay_mana
          | :pay_optional_cost
          | :remove_counters
          | :retarget_stack_object
          | :sacrifice_objects
          | :scry
          | :search_library
          | :separate_piles
          | :surveil

  @typedoc """
  Serializable `{module, function, context}` MFA tuple resumed with
  `(state, prompt, answer, context)` when the prompted player answers.
  """
  @type continuation :: {module(), atom(), map()}

  @typedoc """
  Visibility tag stored on the prompt struct (`:public` or `:acting_player_only`).
  """
  @type visibility :: :public | :acting_player_only

  @typedoc """
  Pending player-input prompt stored on `%Preme.GameState{}`.
  """
  @type t :: %__MODULE__{
          id: pos_integer(),
          player_id: Player.id(),
          kind: kind(),
          message: String.t(),
          options: map(),
          continuation: continuation(),
          allow_mana_abilities?: boolean(),
          visibility: visibility()
        }

  @enforce_keys [:id, :player_id, :kind, :message, :options, :continuation]
  defstruct [
    :id,
    :player_id,
    :kind,
    :message,
    :options,
    :continuation,
    allow_mana_abilities?: false,
    visibility: :public
  ]

  @doc """
  CR 734.1: Returns `true` iff `prompt`'s continuation accepts `{:respond, id, :cancel}`.

  Delegates to `mod.cancellable_continuation?(fun, ctx)` on the continuation module so
  cancellability is derived from the engine's own rollback metadata rather than inferred
  from `prompt.kind`. Returns `false` for non-prompt values or modules that do not export
  `cancellable_continuation?/2`.
  """
  @spec cancellable?(t()) :: boolean()
  def cancellable?(%__MODULE__{continuation: {mod, fun, ctx}})
      when is_atom(mod) and is_atom(fun) and is_map(ctx) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :cancellable_continuation?, 2) and
      mod.cancellable_continuation?(fun, ctx)
  end

  def cancellable?(_prompt), do: false

  @doc """
  CR 800.4: Notifies `prompt`'s continuation owner that its player has left the game.

  Calls `mod.handle_player_departed(state, prompt, fun, ctx, events)` when exported, and
  returns `:fallback` otherwise so the caller can resume any next suspended prompt or pass
  priority.
  """
  @spec owner_departed(Preme.GameState.t(), t(), list()) :: term()
  def owner_departed(state, %__MODULE__{continuation: {mod, fun, ctx}} = prompt, events) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_player_departed, 5),
      do: mod.handle_player_departed(state, prompt, fun, ctx, events),
      else: :fallback
  end

  @doc """
  Checks that `chosen` is a proper list of distinct elements drawn from `candidates`
  whose count lies within the inclusive range `minimum..maximum`.

  Returns `false` for non-lists, improper lists, duplicate selections, out-of-range
  counts, or elements absent from `candidates`.
  """
  @spec valid_selection?(term(), [term()], non_neg_integer(), non_neg_integer()) :: boolean()
  def valid_selection?(chosen, candidates, minimum, maximum) when is_list(chosen) do
    offered = MapSet.new(candidates)

    # Guard against improper lists before calling `length/1` or `Enum`, which would raise.
    not List.improper?(chosen) and length(chosen) >= minimum and length(chosen) <= maximum and
      length(Enum.uniq(chosen)) == length(chosen) and
      Enum.all?(chosen, &MapSet.member?(offered, &1))
  end

  def valid_selection?(_chosen, _candidates, _minimum, _maximum), do: false
end
