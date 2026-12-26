defmodule Preme.Effects.ExecutionContext do
  @moduledoc """
  Shared execution-context and environment helpers for `Preme.Effects.VM` and sibling
  `Preme.Effects.*` modules.

  Maintains `:let` batch capture recording, public zone-move identity tracking (CR 400.7j),
  effect non-reversibility flags (CR 730.1), predicate evaluation contexts, and live-player
  checks.
  """
  alias Preme.Effects.Bindings
  alias Preme.IR.Eval
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Predicate.Facts

  defdelegate after_batch(ctx, env, caller_events, batch_events), to: Bindings

  @doc """
  Uses the source entity id saved in the context, then asks `Preme.ObjectInfo`
  for the live or departed source. Returns `nil` when neither supplies an id.
  """
  def resolve_source_entity_id(state, src_oid, ctx) do
    Map.get(ctx, :source_entity_id) || Preme.ObjectInfo.entity_id(state, src_oid)
  end

  @doc """
  Builds a `%Preme.Predicate.Facts{}` for effect execution under observer `pid`,
  reusing `chars_map` when passed in `opts` or `ctx`.
  """
  def facts(state, pid, ctx, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:controller_id, pid)
      |> Keyword.put_new_lazy(:triggering_player_id, fn ->
        Eval.eval_triggering_player_id(state, ctx)
      end)

    Facts.from_eval_ctx(state, ctx, opts)
  end

  @doc """
  Builds the base predicate evaluation context map for checking object predicates during
  effect execution (`controller_id`, source identity, triggering player, `x_value`, `targets`,
  and effective `choices`).
  """
  def predicate_base_ctx(state, pid, ctx) do
    facts(state, pid, ctx, chars_map: :none)
  end

  def battlefield_pred_ctx(_state, obj, %Facts{} = facts, _ctx),
    do: Facts.object_context(facts, obj)

  def battlefield_pred_ctx(state, obj, base_ctx, _ctx),
    do: Predicate.context_for_object(state, obj, base_ctx)

  @doc """
  Merges saved choices on the source object (or its last-known snapshot) with overrides in
  `ctx[:choices]`.
  """
  def effective_vm_choices(state, src_oid, ctx) do
    src_choices = Preme.ObjectInfo.choices(state, src_oid) || %{}
    Map.merge(src_choices, Map.get(ctx, :choices) || %{})
  end

  @doc """
  Returns `true` when `pid` is still a live player in `state`.
  """
  def live_player?(state, pid) do
    Player.live?(state.players, pid)
  end
end
