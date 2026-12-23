defmodule Preme.ContinuationFrame do
  @moduledoc """
  Typed, `:safe`-serializable continuation frame stored in
  `%Preme.GameState{}.suspended_prompts`.

  Each frame stores a plain `{module, function, context}` tuple (never a
  closure) so `%Preme.GameState{}` remains serializable via
  `Preme.GameState.to_binary/1`. When `Preme.Engine` resumes a frame, it calls
  `apply(mod, fun, [state, ctx, events])` with the frame popped from
  `suspended_prompts`.

  ## Ownership and multiplayer departures

  When a player concedes (CR 800.4a), `Preme.Engine` prunes
  `suspended_prompts` using `owner_ids`:

    * `owner_ids: []` marks an unowned or shared frame that is always kept.
    * Non-empty `owner_ids` is filtered to live players; once every listed
      owner has left the game, the frame is dropped.

  `Preme.GameState.prune_lki/1` treats `suspended_prompts` as a live root so
  last-known information referenced by queued frames is preserved.
  """

  alias Preme.Player

  @typedoc "Subsystem tag classifying what work a suspended continuation resumes."
  @type role ::
          :cost_session
          | :stack_resolution
          | :combat
          | :turn
          | :sba
          | :custom

  @typedoc "Serializable continuation frame with owning player IDs, role tag, and MFA callback."
  @type t :: %__MODULE__{
          owner_ids: [Player.id()],
          role: role(),
          mfa: {module(), atom(), map()}
        }

  @enforce_keys [:mfa]
  defstruct [
    :mfa,
    owner_ids: [],
    role: :custom
  ]

  @doc """
  Builds a `%Preme.ContinuationFrame{}` for `{mod, fun, ctx}`.

  ## Options

    * `:owner_ids` — list of player IDs whose presence keeps this frame alive;
      `nil` entries are discarded and duplicates removed. Defaults to `[]`
      (unowned/shared frame).
    * `:role` — subsystem tag (`t:role/0`). Defaults to `:custom`.
  """
  @spec new({module(), atom(), map()}, keyword()) :: t()
  def new({mod, fun, ctx} = mfa, opts \\ [])
      when is_atom(mod) and is_atom(fun) and is_map(ctx) do
    owners =
      opts
      |> Keyword.get(:owner_ids, [])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    %__MODULE__{
      owner_ids: owners,
      role: Keyword.get(opts, :role, :custom),
      mfa: mfa
    }
  end
end
