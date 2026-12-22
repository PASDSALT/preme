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
    check_prompt(state.pending_prompt, viewer)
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

    state = resample_library_choice(state, moves)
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

  defp check_prompt(nil, _), do: :ok

  defp check_prompt(%{kind: k}, _)
       when k in [:declare_attackers, :declare_blockers, :assign_combat_damage], do: :ok

  defp check_prompt(%Prompt{kind: kind, player_id: viewer}, viewer)
       when kind in [:scry, :surveil], do: :ok

  defp check_prompt(%Prompt{player_id: viewer, continuation: {_, _, ctx}}, viewer) do
    # A submitted private decision cannot be inferred from the new cards.
    if Enum.any?(
         [
           :pending_players,
           :pending_plans,
           :chosen_scries,
           :chosen_surveils,
           :chosen_picks,
           :chosen_searches
         ],
         &(Map.get(ctx, &1, []) != [])
       ) or
         (get_in(ctx, [:pile_acc, :pending_moves]) || []) != [] do
      throw({:unsupported, :batched_private_choices})
    end
  end

  defp check_prompt(_, _), do: throw({:unsupported, :other_player_choice})

  defp resample_library_choice(%{pending_prompt: %Prompt{kind: kind} = prompt} = state, moves)
       when kind in [:scry, :surveil] do
    case Preme.Effects.LibraryChoice.resample(state, prompt, moves) do
      {:ok, updated} -> %{state | pending_prompt: updated}
      {:error, reason} -> throw({:unsupported, reason})
    end
  end

  defp resample_library_choice(state, _moves), do: state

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

  defp rewrite(%Prompt{} = p, m, seed) do
    {mod, fun, ctx} = p.continuation
    ctx = rewrite(ctx, m, seed)

    {options, ctx} =
      case p.kind do
        :search_library ->
          {%{
             p.options
             | library: Enum.sort(p.options.library),
               candidates: Enum.sort(p.options.candidates)
           }, ctx}

        :choose_pile ->
          {p.options,
           Map.update!(ctx, :face_down, fn ids -> Enum.map(ids, &Map.get(m, &1, &1)) end)}

        _ ->
          {p.options, ctx}
      end

    %{p | continuation: {mod, fun, ctx}, options: options}
  end

  defp rewrite(t, m, s) when is_tuple(t),
    do: t |> Tuple.to_list() |> rewrite(m, s) |> List.to_tuple()

  defp rewrite(l, m, s) when is_list(l), do: Enum.map(l, &rewrite(&1, m, s))
  defp rewrite(%MapSet{} = set, _, _), do: set

  defp rewrite(map, m, s) when is_map(map),
    do: Map.new(Map.to_list(map), fn {k, v} -> {k, rewrite(v, m, s)} end)

  defp rewrite(x, _, _), do: x
end
