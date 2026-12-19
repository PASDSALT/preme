defmodule Preme.Effects.CounterMove do
  @moduledoc false
  alias Preme.Events.MoveCounter
  alias Preme.GameObject
  alias Preme.IR.Eval

  # CR 122.5. A move needs two distinct permanents, including at the
  # point where a player is offered the option to move a counter.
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
