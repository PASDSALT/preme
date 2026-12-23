defmodule Preme.Effects.CounterMove do
  @moduledoc """
  Validation and event resolution for moving a single counter between permanents (CR 122.5).

  Shared by `Preme.Effects.VM`, `Preme.Effects.OptionalAction` (impossible-action guarding),
  and `Preme.Projection.Details` so execution, optional-action legality, and UI inspection
  agree on when a counter move is legal.
  """
  alias Preme.Events.MoveCounter
  alias Preme.GameObject
  alias Preme.IR.Eval

  @doc """
  Resolves `{:move_counter, from, to, kind}` into a `%Preme.Events.MoveCounter{}` event, or
  `nil` if the move is impossible (CR 122.5).

  Both `from` and `to` must resolve to single, distinct live battlefield permanents and the
  source permanent must currently have at least one counter of `kind`.
  """
  def resolve(state, {:move_counter, from, to, kind}, ctx, env) do
    with [source] <- Eval.resolve_objects(state, from, ctx, env),
         [recipient] <- Eval.resolve_objects(state, to, ctx, env),
         move = %MoveCounter{
           from: source,
           to: recipient,
           kind: kind,
           by_player_id: ctx.controller_id
         },
         true <- possible?(state, move) do
      move
    else
      _ -> nil
    end
  end

  @doc """
  Returns `true` when `move` targets two distinct battlefield permanents and the source
  permanent currently holds at least one counter of the requested kind (CR 122.5).
  """
  def possible?(state, %MoveCounter{from: from, to: to, kind: kind}) do
    with true <- from != to,
         %GameObject{zone: :battlefield, counters: counters} <- state.objects[from],
         %GameObject{zone: :battlefield} <- state.objects[to] do
      Map.get(counters, kind, 0) > 0
    else
      _ -> false
    end
  end
end
