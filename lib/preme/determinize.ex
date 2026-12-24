defmodule Preme.Determinize do
  @moduledoc """
  Hidden-information-safe world sampling (determinization) for open-decklist simulation
  and tree search.

  Given a live `%Preme.GameState{}`, a `viewer` seat, and an arbitrary `seed`, `sample/4`
  produces a consistent concrete world private to the simulator in which `viewer`'s full
  projection (`Preme.Projection.for_player/2`) is unchanged while unobserved cards are
  deterministically resampled.

  ## Guarantees and invariants

    * **Exchangeable slots:** Independently per player, only face-up `:card` objects in
      `{:hand, pid}` or `{:library, pid}` that are unobserved by `viewer` (not visible
      under CR 400.2 / CR 401.5, not revealed by the pending prompt except during
      `:search_library`, and not pinned by a continuation owner's
      `determinize_pinned_ids/2` callback for earlier or waiting public reveals) may
      exchange slots. Objects outside those zones, non-cards, and face-down cards always
      retain their identity.
    * **Observational invariance:** Each player's free card IDs are sorted before
      shuffling with a SHA-256-derived seed and mapped onto the free slot positions, so
      two underlying worlds indistinguishable to `viewer` map to the exact same sampled
      world for a given `seed`.
    * **Continuation-owner delegation (fail-closed):** Every active `%Preme.Prompt{}` —
      and every enclosing prompt reachable through `mode: {:prompt, outer}`, nested
      callbacks (`:on_complete`, `:k`, `:on_illegal_filtered_discard`), or nested action
      contexts — must be owned by a module exporting `determinize_prompt/3`. Owners
      reject batched multi-seat private state (`:batched_private_choices`) or unknown
      shapes (`:incompatible_checkpoint`) and remap owner-private hidden references.
    * **Rollback and RNG isolation:** The identical permutation is applied to
      `frozen_library_tops` and recursively to every saved `%Preme.GameState{}` checkpoint
      inside `pending_prompt` so CR 734.1 cancellations restore the sampled world rather
      than real hidden cards. Both `seed` and `rng` are replaced from `{:play, seed}` so
      future shuffles do not leak the live RNG stream.
    * **Post-condition verification:** Before returning `{:ok, sampled}`, the module
      verifies `Preme.Projection.for_player(sampled, viewer) == before`, failing closed
      with `{:error, :observation_changed}` on any discrepancy.

  ## Example

      {:ok, sampled_state} = Preme.Determinize.sample(state, :alice, 42)
  """

  alias Preme.{Characteristics, GameState, Projection, Prompt, Zones}
  alias Preme.Projection.View

  @doc """
  Samples a hidden-information-consistent `%Preme.GameState{}` for `viewer` using `seed`.

  ## Options

    * `:open_decklists?` — must be `true` (default `true`). Any other value returns
      `{:error, :unsupported_pool}`.
    * `:pool_override` — currently unsupported; passing this key returns
      `{:error, :unsupported_pool}`.

  ## Failure modes

    * `{:error, :unknown_viewer}` — `viewer` is not a seat in `state.players`.
    * `{:error, :unsupported_pool}` — closed-decklist or custom-pool options were passed.
    * `{:error, :other_player_choice}` — `state.pending_prompt` belongs to another player
      and is not a public combat prompt (`:declare_attackers`, `:declare_blockers`,
      `:assign_combat_damage`).
    * `{:error, :batched_private_choices}` — a continuation owner rejected the prompt
      because private decisions from multiple seats are buffered or pending together.
    * `{:error, :incompatible_checkpoint}` — a prompt owner does not export
      `determinize_prompt/3`, has an unrecognized checkpoint format, or holds a saved
      `%Preme.GameState{}` checkpoint whose permuted card IDs lie outside `:hand`/`:library`.
    * `{:error, :observation_changed}` — post-condition check failed because
      `Preme.Projection.for_player/2` changed after applying the permutation.
  """
  @spec sample(GameState.t(), Preme.Player.id(), term(), keyword()) ::
          {:ok, GameState.t()} | {:error, term()}
  def sample(state, viewer, seed, opts \\ []) do
    cond do
      not Map.has_key?(state.players, viewer) ->
        {:error, :unknown_viewer}

      Keyword.get(opts, :open_decklists?, true) != true or Keyword.has_key?(opts, :pool_override) ->
        {:error, :unsupported_pool}

      true ->
        sample_world(state, viewer, seed)
    end
  catch
    {:unsupported, why} -> {:error, why}
  end

  defp sample_world(state, viewer, seed) do
    check_prompt_viewer(state.pending_prompt, viewer)
    snapshot = Characteristics.snapshot(state)
    before = Projection.for_player_with_snapshot(state, snapshot, viewer)
    revealed = get_in(before, [:pending_prompt, :revealed_cards]) || []
    prompt_revealed = MapSet.new(revealed, & &1.object_id)
    owner_pinned = prompt_pinned_ids(state, state.pending_prompt)

    moves =
      for pid <- state.turn_order, reduce: %{} do
        acc ->
          ids = Zones.ids(state, {:hand, pid}) ++ Zones.ids(state, {:library, pid})

          # During `:search_library`, the searching player views the entire library, so
          # pinned cards remain exchangeable by slot while the multiset stays identical.
          free =
            Enum.reject(ids, fn id ->
              obj = state.objects[id]

              obj.kind != :card or obj.face_down? or
                MapSet.member?(owner_pinned, id) or
                (MapSet.member?(prompt_revealed, id) and not search?(state.pending_prompt)) or
                viewer in View.visible_to_with_rules(state, id, snapshot.rules)
            end)

          # Sort `free` before shuffling so the output permutation depends only on the
          # set of hidden IDs and `seed`, not on the secret pre-sample slot order.
          rng = GameState.init_rng(random_seed({:shuffle, pid, seed}))
          {shuffled, _} = GameState.shuffle_list(%{state | rng: rng}, Enum.sort(free))
          Map.merge(acc, Map.new(Enum.zip(free, shuffled)))
      end

    state = prepare_prompt(state, moves)
    sampled = apply_moves(state, moves, random_seed({:play, seed}))

    if Projection.for_player(sampled, viewer) == before,
      do: {:ok, sampled},
      else: {:error, :observation_changed}
  end

  defp random_seed(term) do
    <<n::unsigned-64, _::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

    n
  end

  defp search?(%{kind: :search_library}), do: true
  defp search?(_), do: false

  defp check_prompt_viewer(nil, _), do: :ok

  # Combat declarations and damage assignment operate purely on public battlefield state.
  defp check_prompt_viewer(%{kind: k}, _)
       when k in [:declare_attackers, :declare_blockers, :assign_combat_damage], do: :ok

  defp check_prompt_viewer(%Prompt{player_id: viewer}, viewer), do: :ok
  defp check_prompt_viewer(_, _), do: throw({:unsupported, :other_player_choice})

  @nested_context_keys [:cast_ctx, :act_ctx, :mana_ctx, :pay_ctx, :action_ctx]
  @nested_callback_keys [:on_complete, :k, :on_illegal_filtered_discard]

  # Collect hidden-zone object IDs pinned by the active prompt's continuation owner
  # (and any enclosing prompt reachable through `mode: {:prompt, outer}`, nested
  # callbacks, or nested action contexts), such as hands or top library cards
  # publicly revealed across earlier, waiting, or skipped seats before the loop
  # started. Runs before exchangeable slots are computed.
  defp prompt_pinned_ids(_state, nil), do: MapSet.new()

  defp prompt_pinned_ids(state, %Prompt{} = prompt) do
    prompt_pinned_ids_tree(state, prompt, MapSet.new())
  end

  defp prompt_pinned_ids_tree(state, %Prompt{continuation: {mod, _fun, ctx}} = prompt, acc)
       when is_atom(mod) do
    acc =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :determinize_pinned_ids, 2) do
        Enum.reduce(mod.determinize_pinned_ids(state, prompt), acc, &MapSet.put(&2, &1))
      else
        acc
      end

    if is_map(ctx) and not is_struct(ctx) do
      prompt_pinned_ids_in_map(state, ctx, acc)
    else
      acc
    end
  end

  defp prompt_pinned_ids_tree(_state, _prompt, acc), do: acc

  defp prompt_pinned_ids_in_map(state, map, acc) when is_map(map) and not is_struct(map) do
    acc =
      case Map.get(map, :mode) do
        {:prompt, %Prompt{} = outer} ->
          prompt_pinned_ids_tree(state, outer, acc)

        _ ->
          acc
      end

    acc =
      Enum.reduce(@nested_callback_keys, acc, fn key, inner_acc ->
        case Map.get(map, key) do
          {_cb_mod, _cb_fun, cb_arg} when is_map(cb_arg) and not is_struct(cb_arg) ->
            prompt_pinned_ids_in_map(state, cb_arg, inner_acc)

          _ ->
            inner_acc
        end
      end)

    Enum.reduce(@nested_context_keys, acc, fn key, inner_acc ->
      case Map.get(map, key) do
        sub when is_map(sub) and not is_struct(sub) ->
          prompt_pinned_ids_in_map(state, sub, inner_acc)

        _ ->
          inner_acc
      end
    end)
  end

  defp prompt_pinned_ids_in_map(_state, _other, acc), do: acc

  # Ask the prompt's continuation owner (and any live enclosing prompt reached
  # through `mode: {:prompt, outer}`, nested callbacks, or nested action contexts)
  # to reject batched/unsupported private state and remap owner-private hidden
  # references. Unknown owners or shapes fail closed.
  defp prepare_prompt(%GameState{pending_prompt: nil} = state, _moves), do: state

  defp prepare_prompt(%GameState{pending_prompt: %Prompt{} = prompt} = state, moves) do
    %{state | pending_prompt: prepare_prompt_tree(state, prompt, moves)}
  end

  defp prepare_prompt_tree(state, %Prompt{continuation: {mod, _, _}} = prompt, moves)
       when is_atom(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :determinize_prompt, 3) do
      case mod.determinize_prompt(state, prompt, moves) do
        {:ok, %Prompt{} = updated} ->
          prepare_nested_prompt(state, updated, moves)

        {:error, reason} ->
          throw({:unsupported, reason})
      end
    else
      throw({:unsupported, :incompatible_checkpoint})
    end
  end

  defp prepare_prompt_tree(_, _, _), do: throw({:unsupported, :incompatible_checkpoint})

  defp prepare_nested_prompt(state, %Prompt{continuation: {mod, fun, ctx}} = prompt, moves)
       when is_map(ctx) do
    %{prompt | continuation: {mod, fun, prepare_nested_in_map(state, ctx, moves)}}
  end

  defp prepare_nested_prompt(_state, prompt, _moves), do: prompt

  defp prepare_nested_in_map(state, map, moves) when is_map(map) and not is_struct(map) do
    map =
      case Map.get(map, :mode) do
        {:prompt, %Prompt{} = outer} ->
          Map.put(map, :mode, {:prompt, prepare_prompt_tree(state, outer, moves)})

        _ ->
          map
      end

    map =
      Enum.reduce(@nested_callback_keys, map, fn key, acc ->
        case Map.get(acc, key) do
          {cb_mod, cb_fun, cb_arg} when is_map(cb_arg) and not is_struct(cb_arg) ->
            Map.put(acc, key, {cb_mod, cb_fun, prepare_nested_in_map(state, cb_arg, moves)})

          _ ->
            acc
        end
      end)

    Enum.reduce(@nested_context_keys, map, fn key, acc ->
      case Map.get(acc, key) do
        sub when is_map(sub) and not is_struct(sub) ->
          Map.put(acc, key, prepare_nested_in_map(state, sub, moves))

        _ ->
          acc
      end
    end)
  end

  defp prepare_nested_in_map(_state, other, _moves), do: other

  # CR 734.1 cancellations must restore the sampled cards too. Apply the identical
  # slot permutation to every saved `%GameState{}` checkpoint, failing closed if any
  # permuted card was outside `:hand` or `:library` in that checkpoint.
  defp apply_moves(state, moves, seed) do
    {zones, objects} =
      Enum.reduce(state.zones, {state.zones, state.objects}, fn
        {{zone, _} = key, ids}, {zs, os} when zone in [:hand, :library] ->
          sampled = Enum.map(ids, &Map.get(moves, &1, &1))

          os =
            Enum.reduce(sampled, os, fn id, acc ->
              case state.objects[id] do
                %{zone: {old, _}} when old in [:hand, :library] ->
                  Map.update!(acc, id, &%{&1 | zone: key})

                _ ->
                  throw({:unsupported, :incompatible_checkpoint})
              end
            end)

          {Map.put(zs, key, sampled), os}

        _, acc ->
          acc
      end)

    objects =
      Enum.reduce(Zones.ids(state, :stack), objects, fn oid, acc ->
        Map.update!(acc, oid, fn obj ->
          %{obj | stack_data: sample_trigger(obj.stack_data, moves, objects)}
        end)
      end)

    frozen = Map.new(state.frozen_library_tops, fn {pid, id} -> {pid, Map.get(moves, id, id)} end)

    %{
      state
      | zones: zones,
        objects: objects,
        frozen_library_tops: frozen,
        pending_triggers: Enum.map(state.pending_triggers, &sample_trigger(&1, moves, objects)),
        seed: seed,
        rng: GameState.init_rng(seed),
        pending_prompt: rewrite(state.pending_prompt, moves, seed)
    }
  end

  # Trigger payloads refer to slots in the sampled world. Never rewrite
  # unrelated integers such as draw counts, amounts, turns or player ids.
  defp sample_trigger(%{triggering_event: event} = data, moves, objects) when is_map(event) do
    %{data | triggering_event: sample_event(event, moves, objects)}
  end

  defp sample_trigger(data, _, _), do: data

  defp sample_event(event, moves, objects) do
    sampled =
      Enum.reduce(Map.to_list(event), event, fn
        {k, id}, acc when k in [:object_id, :new_object_id, :revealed_card_id, :source_id] ->
          Map.put(acc, k, Map.get(moves, id, id))

        {k, ids}, acc when k in [:top, :bottom, :graveyard, :object_ids] and is_list(ids) ->
          Map.put(acc, k, Enum.map(ids, &Map.get(moves, &1, &1)))

        {k, %_{} = child}, acc when k in [:move, :event] ->
          Map.put(acc, k, sample_event(child, moves, objects))

        _, acc ->
          acc
      end)

    id = Map.get(sampled, :new_object_id) || Map.get(sampled, :object_id)

    if Map.has_key?(sampled, :entity_id) and Map.has_key?(moves, id) do
      %{sampled | entity_id: Map.fetch!(objects, id).entity_id}
    else
      sampled
    end
  end

  # Walk nested prompt continuations to re-apply `apply_moves/3` to every embedded
  # `%GameState{}` rollback snapshot without touching opaque `MapSet` internals.
  defp rewrite(%GameState{} = s, m, seed), do: apply_moves(s, m, seed)

  defp rewrite(%Prompt{continuation: {mod, fun, ctx}} = p, m, seed) do
    %{p | continuation: {mod, fun, rewrite(ctx, m, seed)}}
  end

  defp rewrite(t, m, s) when is_tuple(t),
    do: t |> Tuple.to_list() |> rewrite(m, s) |> List.to_tuple()

  defp rewrite(l, m, s) when is_list(l), do: Enum.map(l, &rewrite(&1, m, s))
  defp rewrite(%MapSet{} = set, _, _), do: set

  defp rewrite(map, m, s) when is_map(map),
    do: Map.new(Map.to_list(map), fn {k, v} -> {k, rewrite(v, m, s)} end)

  defp rewrite(x, _, _), do: x
end
