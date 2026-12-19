defmodule Preme.ContinuationFrame do
  @moduledoc """
  Typed, serializable continuation frame stored on `%Preme.GameState{}.suspended_prompts`.
  """

  alias Preme.Player

  @type role ::
          :cost_session
          | :stack_resolution
          | :combat
          | :turn
          | :sba
          | :custom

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
