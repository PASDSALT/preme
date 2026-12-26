defmodule Preme.Effects.Permissions do
  @moduledoc """
  Play-permission and cast-from-objects candidate filtering helpers for `Preme.Effects.VM`
  (CR 601.3e, CR 702.35, CR 702.127a, CR 709.3a, CR 712.8e, CR 716.3a).
  """
  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Predicate
  alias Preme.Predicate.Facts
  alias Preme.Stack
  alias Preme.Stack.CastPlans

  @doc """
  Resolves `target_subj` (following same-effect public zone moves) and returns object IDs
  currently in `from` (`:exile` or `pid`'s graveyard for `:your_graveyard`).
  """
  def play_permission_candidates(state, target_subj, from, pid, ctx, env) do
    state
    |> Eval.resolve_objects_tracking_zone_change(target_subj, ctx, env)
    |> Enum.filter(fn oid ->
      case Map.get(state.objects, oid) do
        %GameObject{zone: zone} -> play_permission_zone_matches?(from, zone, pid)
        _ -> false
      end
    end)
  end

  @doc """
  Filters `candidate_oids` to cards in the expected zone (`{:hand, pid}` or `:exile`) that
  `pid` may cast under `opts` and `eff`.

  When `:madness_cost` is present in `opts` (CR 702.35), any card in the expected zone passes.
  Otherwise at least one non-land castable face must simultaneously satisfy casting
  restrictions, the resolved mana-value ceiling, and `eff.spell_filter` (CR 601.3e,
  CR 702.127a, CR 709.3a, CR 712.8e, CR 716.3a).
  """
  def filter_eligible_cast_candidates(state, pid, candidate_oids, opts, ctx, eff) do
    is_madness? = Map.has_key?(opts, :madness_cost)
    expected_zone = if eff.from_zone == :hand, do: {:hand, pid}, else: :exile
    resolved_max_mv = resolve_cast_max_mv(opts, eff, ctx)

    Enum.filter(candidate_oids, fn oid ->
      with %GameObject{zone: ^expected_zone} = obj <- Map.get(state.objects, oid),
           {:ok, chars} <- Characteristics.get(state, oid) do
        is_madness? or
          has_eligible_cast_face?(state, obj, chars, pid, eff.spell_filter, resolved_max_mv, ctx)
      else
        _ -> false
      end
    end)
  end

  @doc """
  Resolves the maximum mana value ceiling for casting from `opts[:max_spell_mv]` or
  `eff.max_mana_value` (reading `:x` from `ctx[:x_value]`, defaulting to `0`), or `nil` when
  uncapped.
  """
  def resolve_cast_max_mv(opts, eff, ctx) do
    cond do
      is_integer(Map.get(opts, :max_spell_mv)) -> Map.get(opts, :max_spell_mv)
      eff.max_mana_value == :x -> Map.get(ctx, :x_value) || 0
      is_integer(eff.max_mana_value) -> eff.max_mana_value
      true -> nil
    end
  end

  @doc """
  Extracts non-`nil` `entity_id` values from `state.objects` for the given `hand_ids`.
  """
  def hand_entity_ids(state, hand_ids) do
    Enum.flat_map(hand_ids, fn oid ->
      case Map.get(state.objects, oid) do
        %GameObject{entity_id: eid} when not is_nil(eid) -> [eid]
        _ -> []
      end
    end)
  end

  # CR 601.3e / CR 709.3a / CR 712.8e / CR 716.3a: Evaluate spell filter and max MV per castable face.
  defp has_eligible_cast_face?(
         state,
         %GameObject{base: %Preme.CardDefinition{} = base} = obj,
         %Characteristics{} = chars,
         pid,
         spell_filter,
         max_mv,
         ctx
       ) do
    faces =
      if base.layout in ["adventure", "modal_dfc", "split"] do
        [1, 2]
      else
        [1]
      end

    norm_filter = if spell_filter == :any, do: :any, else: Predicate.normalize(spell_filter)

    pred_ctx =
      state
      |> ExecutionContext.facts(pid, ctx, chars_map: :none)
      |> Facts.object_context(obj)

    Enum.any?(faces, fn face ->
      # Check the zone restriction and mana value on the same half (CR 702.127a).
      face_chars = Stack.stack_face_characteristics(obj, chars, face)

      CastPlans.check_restrictions(state, pid, obj.zone, face_chars) == :ok and
        :land not in face_chars.types and
        (is_nil(max_mv) or face_chars.mana_value <= max_mv) and
        (norm_filter == :any or Predicate.matches_object?(face_chars, norm_filter, pred_ctx))
    end)
  end

  defp play_permission_zone_matches?(:exile, :exile, _pid), do: true
  defp play_permission_zone_matches?(:your_graveyard, {:graveyard, owner}, pid), do: owner == pid
  defp play_permission_zone_matches?(_, _, _), do: false
end
