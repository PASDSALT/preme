defmodule Preme.Effects.Bindings do
  @moduledoc """
  Lexical variable scoping, event-batch capture, and integer freezing for `Preme.Effects.VM`.

  Only the bound variable entry and the illegal-target variable set (`:"$illegal_vars"`) are
  saved and restored across a lexical scope. Recorded producer event history (`:"$let_stack"`)
  and public zone-move tracking (`:"$moved_objects"`) intentionally outlive the inner body.
  """
  alias Preme.Events
  alias Preme.IR.Eval
  alias Preme.IR.Variables

  @illegal :"$illegal_vars"
  @stack :"$let_stack"

  @doc """
  Wraps `body` in a lexical scope for `var`, appending a restore sentinel frame before `rest`.

  Normalizes `var` with `Preme.IR.Variables.key/1` and snapshots the prior value of `var`
  alongside the current illegal-target variable set so `restore/3` can roll back only those
  keys when `body` finishes.
  """
  def frames(env, var, body, rest) do
    var = Variables.key(var)
    saved = Map.take(env, [var, @illegal])
    [body, {:__restore_binding__, var, saved} | rest]
  end

  @doc """
  Restores `var` (already normalized by `frames/4`) and `:"$illegal_vars"` to `saved`.

  Drops both keys before merging so a newly introduced binding or illegal-target flag cannot
  leak into the enclosing scope.
  """
  def restore(env, var, saved) do
    env |> Map.drop([var, @illegal]) |> Map.merge(saved)
  end

  @doc """
  Binds `var` to `value` in `env` and clears any prior illegal-target flag for `var`.
  """
  def bind(env, var, value) do
    env
    |> Map.put(Variables.key(var), value)
    |> clear_illegal(var)
  end

  defp clear_illegal(%{@illegal => vars} = env, var),
    do: Map.put(env, @illegal, MapSet.delete(vars, var))

  defp clear_illegal(env, _var), do: env

  @doc """
  Resolves `subject` to object/player references and binds `var` in `env`.

  If `subject` refers to an illegal target (CR 608.2b), `var` is also recorded in
  `:"$illegal_vars"` so downstream instructions can distinguish an illegal-target binding from
  an empty legal set.
  """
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

  @doc """
  Pushes an empty event accumulator onto `:"$let_stack"` to capture a `:let` producer's batch.
  """
  def start_capture(env), do: Map.update(env, @stack, [[]], &[[] | &1])

  defp record_batch_events(env, batch_events) when is_list(batch_events) do
    env
    |> record(batch_events)
    |> record_public_zone_moves(batch_events)
  end

  @doc """
  Updates `{ctx, env}` after an `EventPipeline` batch completes.

  Records `batch_events` in `env` via `record_batch_events/2` and sets
  `ctx[:effect_non_reversible?]` to `true` if either `caller_events` or `batch_events`
  contains a non-reversible event (CR 730.1).
  """
  def after_batch(ctx, env, caller_events, batch_events) do
    env = record_batch_events(env, batch_events)
    {mark_ctx_non_reversible_if_needed(ctx, caller_events, batch_events), env}
  end

  defp mark_ctx_non_reversible_if_needed(ctx, caller_events, batch_events) do
    if Map.get(ctx, :effect_non_reversible?, false) or Events.non_reversible?(batch_events) or
         Events.non_reversible?(caller_events) do
      Map.put(ctx, :effect_non_reversible?, true)
    else
      ctx
    end
  end

  # CR 400.7j: Record public-zone object identity transitions caused by this effect
  # so subsequent instructions in the same effect can find the new object.
  defp record_public_zone_moves(env, []), do: env

  defp record_public_zone_moves(env, batch_events) when is_list(batch_events) do
    updates =
      Enum.reduce(batch_events, %{}, fn
        %Events.MoveZone{object_id: old_oid, new_object_id: new_oid, to: to}, acc
        when is_integer(old_oid) and is_integer(new_oid) and new_oid != old_oid ->
          if public_zone_dest?(to), do: Map.put(acc, old_oid, new_oid), else: acc

        _, acc ->
          acc
      end)

    if map_size(updates) == 0 do
      env
    else
      existing = Map.get(env, :"$moved_objects", %{})
      Map.put(env, :"$moved_objects", Map.merge(existing, updates))
    end
  end

  defp public_zone_dest?(:battlefield), do: true
  defp public_zone_dest?(:stack), do: true
  defp public_zone_dest?(:exile), do: true
  defp public_zone_dest?({:graveyard, _}), do: true
  defp public_zone_dest?(_), do: false

  defp record(%{@stack => [top | tail]} = env, batch),
    do: Map.put(env, @stack, [top ++ batch | tail])

  defp record(env, _batch), do: env

  @doc """
  Pops the innermost `:let` capture frame and returns `{captured, next_env}`.

  Because a nested producer also executes inside its enclosing producer, the captured events
  are forwarded once into the parent capture frame (if any) before the nested body begins
  recording into the parent.
  """
  def finish_capture(%{@stack => [captured | tail]} = env) do
    parent = if tail == [], do: Map.delete(env, @stack), else: Map.put(env, @stack, tail)
    {captured, record(parent, captured)}
  end

  @doc """
  Substitutes free `{:var_int, key}` references in an IR term with their current integer values.

  Used before storing a delayed effect or trigger that will execute later in a fresh VM.
  Initializers of nested `:let_int`, `:let`, and `:let_objects` forms see the outer `env`,
  while their bodies keep shadowed local variable names symbolic for the delayed VM.
  """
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
