defmodule Preme.Player do
  @moduledoc """
  Per-player state within a game (CR 102, CR 104.3, CR 106.4, CR 122.1f,
  CR 305.2, CR 402.2).

  Stores each player's identity, current and starting life totals, player
  counters (such as poison or energy), mana pool, one-shot empty-library draw
  flag (checked and cleared during state-based actions per CR 704.5b), base
  land-play and maximum hand-size limits, upkeep count (used by echo,
  CR 702.30a), and loss/concession flags.

  Continuous rule-modifying effects (such as additional land plays or having no
  maximum hand size) are evaluated separately via `Preme.RuleEffects` and
  combined with these base fields by the engine and turn structure.

  Use `status/2`, `live?/2`, and `lost?/2` to inspect player liveness safely
  when a player ID may not exist in the `players` map.
  """

  alias Preme.ManaPool

  @typedoc "Unique identifier for a player in a game (atom or string)."
  @type id :: atom() | String.t()

  @typedoc "Base maximum hand size enforced during the cleanup step (CR 402.2, CR 514.1)."
  @type max_hand_size :: non_neg_integer() | :infinity

  @typedoc "Player state struct stored in `state.players`, keyed by `t:id/0`."
  @type t :: %__MODULE__{
          id: id(),
          name: String.t(),
          life: integer(),
          starting_life: integer(),
          counters: %{optional(String.t()) => pos_integer()},
          drew_from_empty_library?: boolean(),
          mana_pool: ManaPool.t(),
          lands_played_this_turn: non_neg_integer(),
          max_lands_per_turn: non_neg_integer(),
          max_hand_size: max_hand_size(),
          upkeeps_begun: non_neg_integer(),
          lost?: boolean(),
          conceded?: boolean()
        }

  @enforce_keys [:id, :name]
  defstruct [
    :id,
    :name,
    life: 20,
    starting_life: 20,
    counters: %{},
    drew_from_empty_library?: false,
    mana_pool: %ManaPool{},
    lands_played_this_turn: 0,
    max_lands_per_turn: 1,
    max_hand_size: 7,
    upkeeps_begun: 0,
    lost?: false,
    conceded?: false
  ]

  @doc """
  Returns the three-state status of player `id` in `players`:

    * `:live` - present and `lost?: false`
    * `:lost` - present and `lost?: true`
    * `:missing` - not present in `players` (neither live nor recorded as lost)
  """
  @spec status(map(), term()) :: :live | :lost | :missing
  def status(players, id) do
    case Map.get(players, id) do
      %__MODULE__{lost?: false} -> :live
      %__MODULE__{lost?: true} -> :lost
      _ -> :missing
    end
  end

  @doc "Returns `true` if `id` is present in `players` and has not lost (`status/2 == :live`)."
  @spec live?(map(), term()) :: boolean()
  def live?(players, id), do: status(players, id) == :live

  @doc "Returns `true` if `id` is present in `players` and has lost (`status/2 == :lost`)."
  @spec lost?(map(), term()) :: boolean()
  def lost?(players, id), do: status(players, id) == :lost
end
