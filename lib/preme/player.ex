defmodule Preme.Player do
  @moduledoc """
  Player state within a match (CR 102, CR 122.1f, CR 305.2, CR 402.2).
  """

  alias Preme.ManaPool

  @type id :: atom() | String.t()
  @type max_hand_size :: non_neg_integer() | :infinity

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
end
