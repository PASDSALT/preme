defmodule Preme.Prompt do
  @moduledoc """
  Serializable player-input prompt stored inside `%Preme.GameState{}`.

  The `continuation` is always a pure `{module, function, context_map}` MFA tuple
  so `%Preme.GameState{}` remains inspectable and `:safe`-serializable.
  """

  alias Preme.Player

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

  @type continuation :: {module(), atom(), map()}
  @type visibility :: :public | :acting_player_only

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

  Delegates to `mod.cancellable_continuation?(fun, ctx)` on the continuation module
  so cancellability is computed from the engine's own rollback rules rather than
  guessed from `prompt.kind`.
  """
  @spec cancellable?(t()) :: boolean()
  def cancellable?(%__MODULE__{continuation: {mod, fun, ctx}})
      when is_atom(mod) and is_atom(fun) and is_map(ctx) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :cancellable_continuation?, 2) and
      mod.cancellable_continuation?(fun, ctx)
  end

  def cancellable?(_prompt), do: false

  @doc "Ask the prompt owner to resume after its player leaves (CR 800.4)."
  def owner_departed(state, %__MODULE__{continuation: {mod, fun, ctx}} = prompt, events) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_player_departed, 5),
      do: mod.handle_player_departed(state, prompt, fun, ctx, events),
      else: :fallback
  end

  @doc "Check a distinct selection against the offered IDs and inclusive count bounds."
  def valid_selection?(chosen, candidates, minimum, maximum) when is_list(chosen) do
    offered = MapSet.new(candidates)

    not List.improper?(chosen) and length(chosen) >= minimum and length(chosen) <= maximum and
      length(Enum.uniq(chosen)) == length(chosen) and
      Enum.all?(chosen, &MapSet.member?(offered, &1))
  end

  @doc "Describe the current question to its owner. Other viewers and absent questions return nil."
  def describe(%Preme.GameState{pending_prompt: %__MODULE__{player_id: pid}} = state, pid) do
    snapshot = Preme.Characteristics.snapshot(state)
    projected = Preme.Projection.for_player_with_snapshot(state, snapshot, pid).pending_prompt
    Preme.Prompt.Choices.describe(state, projected, snapshot)
  end

  def describe(%Preme.GameState{}, _), do: nil
end
