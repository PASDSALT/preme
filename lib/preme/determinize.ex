defmodule Preme.Determinize do
  @moduledoc """
  Seeded open-decklist sampling. Only unobserved hand/library slots are
  exchangeable. Objects outside these zones (including face-down cards)
  keep their identity. The sampled state is private to the simulator.
  """
  alias Preme.{Characteristics, GameState, Projection, Prompt, Zones}
  alias Preme.Projection.View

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
    check_suspended(state)
    check_prompt_viewer(state.pending_prompt, viewer)
    snapshot = Characteristics.snapshot(state)
    before = Projection.for_player_with_snapshot(state, snapshot, viewer)
    revealed = get_in(before, [:pending_prompt, :revealed_cards]) || []
    pinned = MapSet.new(revealed, & &1.object_id)

    moves =
      for pid <- state.turn_order, reduce: %{} do
        acc ->
          ids = Zones.ids(state, {:hand, pid}) ++ Zones.ids(state, {:library, pid})

          free =
            Enum.reject(ids, fn id ->
              obj = state.objects[id]

              obj.kind != :card or obj.face_down? or
                (id in pinned and not search?(state.pending_prompt)) or
                viewer in View.visible_to_with_rules(state, id, snapshot.rules)
            end)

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

  defp check_suspended(%GameState{suspended_prompts: []}), do: :ok
  defp check_suspended(%GameState{}), do: throw({:unsupported, :suspended_prompts})

  defp check_prompt_viewer(nil, _), do: :ok

  defp check_prompt_viewer(%{kind: k}, _)
       when k in [:declare_attackers, :declare_blockers, :assign_combat_damage], do: :ok

  defp check_prompt_viewer(%Prompt{player_id: viewer}, viewer), do: :ok
  defp check_prompt_viewer(_, _), do: throw({:unsupported, :other_player_choice})

  # Ask the prompt's continuation owner (and any live enclosing prompt reached
  # through `mode: {:prompt, outer}` or `on_complete` chains) to reject
  # batched/unsupported private state and remap owner-private hidden references.
  # Unknown owners or shapes fail closed.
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

  @nested_context_keys [:cast_ctx, :act_ctx, :mana_ctx, :pay_ctx, :action_ctx]
  @nested_callback_keys [:on_complete, :k, :on_illegal_filtered_discard]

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

  # A cancellation must restore the sampled cards too. Apply the identical
  # slot permutation to every checkpoint or reject incompatible histories.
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

    frozen = Map.new(state.frozen_library_tops, fn {pid, id} -> {pid, Map.get(moves, id, id)} end)

    %{
      state
      | zones: zones,
        objects: objects,
        frozen_library_tops: frozen,
        seed: seed,
        rng: GameState.init_rng(seed),
        pending_prompt: rewrite(state.pending_prompt, moves, seed)
    }
  end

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
