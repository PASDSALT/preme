defmodule Preme.Effects.Bindings do
  @moduledoc """
  Lexical variables in the effect VM. Only the binding and its target legality
  belong to the scope. Batch history and public zone moves outlive the body.
  """
  alias Preme.IR.Eval
  alias Preme.IR.Variables

  @illegal :"$illegal_vars"
  @stack :"$let_stack"

  def frames(env, var, body, rest) do
    var = Variables.key(var)
    saved = Map.take(env, [var, @illegal])
    [body, {:__restore_binding__, var, saved} | rest]
  end

  def restore(env, var, saved) do
    env |> Map.drop([var, @illegal]) |> Map.merge(saved)
  end

  def bind(env, var, value) do
    env
    |> Map.put(Variables.key(var), value)
    |> clear_illegal(var)
  end

  defp clear_illegal(%{@illegal => vars} = env, var),
    do: Map.put(env, @illegal, MapSet.delete(vars, var))

  defp clear_illegal(env, _var), do: env

  def bind_objects(state, ctx, env, var, subject) do
    refs = Eval.resolve_refs(state, subject, ctx, env)

    if Eval.illegal_target_subject?(subject, ctx, env) do
      env
      |> Map.put(Variables.key(var), refs)
      |> Map.update(@illegal, MapSet.new([var]), &MapSet.put(&1, var))
    else
      bind(env, var, refs)
    end
  end

  def start_capture(env), do: Map.update(env, @stack, [[]], &[[] | &1])

  def record(%{@stack => [top | tail]} = env, batch),
    do: Map.put(env, @stack, [top ++ batch | tail])

  def record(env, _batch), do: env

  # The nested producer also ran inside the parent producer. Transfer its
  # events once before the nested body starts recording into the parent.
  def finish_capture(%{@stack => [captured | tail]} = env) do
    parent = if tail == [], do: Map.delete(env, @stack), else: Map.put(env, @stack, tail)
    {captured, record(parent, captured)}
  end

  # A delayed effect runs in a fresh VM. Freeze free integers now, leaving
  # local references for that VM. The initializer still sees the outer scope.
  def capture_integers({op, var, init, body}, env) when op in [:let_int, :let, :let_objects] do
    local = Map.put(env, Variables.key(var), {:var_int, var})
    {op, var, capture_integers(init, env), capture_integers(body, local)}
  end

  def capture_integers({:var_int, key}, env) when is_atom(key) do
    Variables.get(env, key, 0)
  end

  def capture_integers(tuple, env) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.map(&capture_integers(&1, env))
    |> List.to_tuple()
  end

  def capture_integers(list, env) when is_list(list) do
    Enum.map(list, &capture_integers(&1, env))
  end

  def capture_integers(map, env) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, v} -> {k, capture_integers(v, env)} end)
  end

  def capture_integers(other, _env), do: other
end
