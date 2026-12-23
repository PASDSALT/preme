defmodule Preme.Effects.Copy do
  @moduledoc """
  Token-copy and spell-copy preparation helpers for `Preme.Effects.VM`.

  Resolves copiable values (including last-known information and tracked same-effect zone
  changes per CR 400.7j and CR 707.2), constructs uncommitted stack-spell copy templates
  (CR 707.10), and enumerates or validates "choose new targets" answers (CR 115.7d–e).
  """
  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Layers
  alias Preme.Targeting
  alias Preme.TargetSpec

  @doc """
  Resolves `%Preme.CardDefinition{}` templates for creating token copies of `obj_subj`.

  Prefers live objects, then objects tracked across public zone changes within the same effect
  (CR 400.7j), falling back to last-known information through `Preme.Layers.copiable_values/2`.
  Applies any copy exceptions in `exc` and omits instant and sorcery definitions, which cannot
  be created as tokens on the battlefield (CR 111.5).
  """
  def resolve_copy_token_definitions(state, obj_subj, exc, ctx, env) do
    tracked = Eval.resolve_objects_tracking_zone_change(state, obj_subj, ctx, env)
    raw_oids = for {:object, oid} <- Eval.resolve_refs(state, obj_subj, ctx, env), do: oid

    prev_to_live =
      Enum.reduce(tracked, %{}, fn live_oid, acc ->
        case Map.get(state.objects, live_oid) do
          %GameObject{previous_object_id: prev} when is_integer(prev) ->
            Map.put(acc, prev, live_oid)

          _ ->
            acc
        end
      end)

    oids =
      case raw_oids do
        [] ->
          tracked

        _ ->
          raw_oids
          |> Enum.map(&resolve_copy_oid(state.objects, prev_to_live, &1))
          |> Enum.uniq()
      end

    Enum.flat_map(oids, &copy_token_definition_for_oid(state, &1, exc, ctx))
  end

  defp resolve_copy_oid(objects, prev_to_live, oid) do
    cond do
      Map.has_key?(objects, oid) -> oid
      Map.has_key?(prev_to_live, oid) -> Map.fetch!(prev_to_live, oid)
      true -> oid
    end
  end

  defp copy_token_definition_for_oid(state, oid, exc, ctx) do
    case Layers.copiable_values(state, oid) do
      %CardDefinition{} = base ->
        final_def = apply_copy_exceptions(base, exc, state, ctx)
        if :instant in final_def.types or :sorcery in final_def.types, do: [], else: [final_def]

      _ ->
        []
    end
  end

  @doc """
  Evaluates `count_expr` and returns the copy count when positive, or `0` otherwise.
  """
  def eval_positive_copy_count(state, count_expr, ctx, env) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  @doc """
  Finds the first stack spell matching `subj` to copy, returning
  `{oid, base_def, stack_data, copy_flags}` or `nil`.

  Immediately returns `nil` when `count <= 0`. Checks live stack objects (`:card` or `:copy`)
  first and falls back to stack last-known information when the original spell has already left
  the stack (CR 707.10b).
  """
  def resolve_original_spell_for_copy(_state, _subj, count, _ctx, _env) when count <= 0, do: nil

  def resolve_original_spell_for_copy(state, subj, _count, ctx, env) do
    state
    |> Eval.resolve_refs(subj, ctx, env)
    |> Enum.find_value(fn
      {:object, oid} -> lookup_stack_or_lki_spell(state, oid)
      _ -> nil
    end)
  end

  defp lookup_stack_or_lki_spell(state, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{
        zone: :stack,
        kind: kind,
        base: base,
        stack_data: sd,
        bestowed?: bestowed?,
        active_face: active_face,
        face_down?: face_down?,
        meta: %{face_down_kind: face_down_kind}
      }
      when kind in [:card, :copy] ->
        {oid, base, sd,
         %{
           bestowed?: bestowed?,
           active_face: active_face,
           face_down?: face_down?,
           face_down_kind: face_down_kind
         }}

      _ ->
        lookup_lki_stack_spell(state, oid)
    end
  end

  defp lookup_lki_stack_spell(state, oid) do
    case Preme.ObjectInfo.record(state, oid) do
      %{zone: :stack, base: base, stack_data: sd} = lki when not is_nil(base) ->
        {oid, base, sd,
         %{
           bestowed?: Map.get(lki, :bestowed?, false),
           active_face: Map.get(lki, :active_face, 1),
           face_down?: Map.get(lki, :face_down?, false),
           face_down_kind: Map.get(lki, :face_down_kind)
         }}

      _ ->
        nil
    end
  end

  @doc """
  Builds an uncommitted `%Preme.GameObject{kind: :copy, zone: :stack}` template for a spell copy.

  Placeholder `object_id: 0`, `timestamp: 0`, and `entity_id: nil` values are populated when
  the copy is placed onto the stack. Preserves copiable choices in `sd` while resetting
  cast-only fields (`leave_stack_replacement`, `was_foretold?`, `cast_from_zone`,
  `snow_mana_spent`) and recording `caster_id: controller` and `copy?: true` (CR 707.10).
  """
  def build_spell_copy_template(orig_oid, base, sd, controller, copy_flags) do
    %GameObject{
      object_id: 0,
      entity_id: nil,
      kind: :copy,
      definition_id: base.oracle_id,
      owner_id: controller,
      controller_id: controller,
      observed_controller_id: controller,
      zone: :stack,
      base: base,
      bestowed?: Map.get(copy_flags, :bestowed?, false),
      active_face: Map.get(copy_flags, :active_face, 1),
      face_down?: Map.get(copy_flags, :face_down?, false),
      meta: %GameObject.Meta{face_down_kind: Map.get(copy_flags, :face_down_kind)},
      stack_data:
        Map.merge(sd || %{}, %{
          caster_id: controller,
          copy?: true,
          copied_from_object_id: orig_oid,
          leave_stack_replacement: nil,
          was_foretold?: false,
          cast_from_zone: nil,
          snow_mana_spent: 0
        }),
      timestamp: 0
    }
  end

  defp copy_target_ctx(copy, controller) do
    sd = copy.stack_data || %{}

    %{
      controller_id: controller,
      source_object_id: nil,
      stack_object_id: nil,
      source_chars: Layers.fast_characteristics(copy),
      triggering_player_id: Map.get(sd, :triggering_player_id),
      x_value: Map.get(sd, :x_value)
    }
  end

  @doc """
  Enumerates active target slots on `copy` for a "choose new targets" prompt (CR 115.7d–e).

  Includes each slot's current targets in `legal_targets` alongside relaxed alternative targets,
  and preserves any existing damage/counter division metadata in `:kept_division`.
  """
  def copy_target_slots(state, copy, controller) do
    sd = copy.stack_data || %{}
    targets = Map.get(sd, :targets, %{})
    target_ctx = copy_target_ctx(copy, controller)
    chars_map = Characteristics.all(state)

    active_slots =
      sd
      |> Map.get(:target_specs, [])
      |> Enum.flat_map(fn %TargetSpec{id: slot_id} = spec ->
        case Map.get(targets, slot_id, []) do
          [] -> []
          current -> [{spec, current}]
        end
      end)

    divisions = Map.get(sd, :divisions)

    state
    |> Targeting.enumerate_relaxed_slots(active_slots, target_ctx, chars_map,
      include_current?: true
    )
    |> Enum.map(fn slot ->
      slot
      |> Map.take([:slot_id, :spec, :current, :legal_targets])
      |> Map.put(
        :kept_division,
        Targeting.slot_kept_division(divisions, slot.slot_id, slot.current)
      )
    end)
  end

  @doc """
  Validates a player's answer to a spell-copy "choose new targets" prompt (CR 115.7d–e).

  Accepts `:keep` (retaining each slot's current targets) or a proper flat list matching the
  total number of active targets across `slots`. Returns `{:ok, slot_target_map}` or
  `{:error, {:invalid_new_targets, answer}}`.
  """
  def new_targets_from_answer(_state, _copy, slots, :keep, _pid),
    do: {:ok, Map.new(slots, &{&1.slot_id, &1.current})}

  def new_targets_from_answer(state, copy, slots, answer, pid) when is_list(answer) do
    expected = Enum.sum(Enum.map(slots, &length(&1.current)))

    if List.improper?(answer) or length(answer) != expected do
      {:error, {:invalid_new_targets, answer}}
    else
      validate_new_target_slots(state, copy, slots, answer, pid)
    end
  end

  def new_targets_from_answer(_state, _copy, _slots, answer, _pid),
    do: {:error, {:invalid_new_targets, answer}}

  defp validate_new_target_slots(state, copy, slots, answer, pid) do
    # CR 115.7d–e: Partition the full final target map first so cross-slot predicates
    # (`{:not_in_slot, s}`, `{:attached_to_slot, s}`) evaluate against the final set.
    {slot_pairs, _rest} =
      Enum.map_reduce(slots, answer, fn slot, remaining ->
        {mine, others} = Enum.split(remaining, length(slot.current))
        {{slot, mine}, others}
      end)

    final_map = Map.new(slot_pairs, fn {slot, mine} -> {slot.slot_id, mine} end)

    changed_slots =
      for {slot, mine} <- slot_pairs,
          Targeting.slot_targets_changed?(slot.spec, mine, slot.current),
          into: MapSet.new(),
          do: slot.slot_id

    target_ctx =
      copy
      |> copy_target_ctx(pid)
      |> Map.merge(%{chosen_targets: final_map, changed_slots: changed_slots})

    Enum.reduce_while(slot_pairs, {:ok, final_map}, fn {slot, mine}, {:ok, acc} ->
      case Targeting.validate_changed_targets(state, slot.spec, mine, slot.current, target_ctx) do
        :ok -> {:cont, {:ok, acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp apply_copy_exceptions(%CardDefinition{} = base, exc, _state, _ctx)
       when map_size(exc) == 0,
       do: base

  defp apply_copy_exceptions(%CardDefinition{} = base, exc, state, ctx) when is_map(exc) do
    src_oid = Map.get(ctx, :source_object_id)

    Layers.apply_copy_exceptions(base, exc,
      source_object_id: src_oid,
      source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
      line: Map.get(ctx, :line, 1)
    )
  end
end
