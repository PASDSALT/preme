defmodule Preme.Stack.SpellPayment do
  @moduledoc """
  Cost-helper discovery and explicit payment validation for spell casting
  (CR 601.2h), covering convoke (CR 702.51), improvise (CR 702.126), and delve
  (CR 702.66).

  Invoked by `Preme.Stack`, `Preme.Stack.CastCost`, and
  `Preme.Prompt.PaymentResume`. Helper payments produce deferred cost events
  (permanent taps and graveyard exiles) stored on `cast_ctx.selected_cost_events`
  so `Preme.Stack` commits them only after all remaining costs are selected.
  """

  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Layers
  alias Preme.ManaPool

  @doc """
  CR 702.51, CR 702.126, CR 702.66: Computes keyword flags and eligible
  candidate object IDs for a spell's `:pay_mana` prompt so the offered objects
  match what `validate/6` accepts.
  """
  def helper_options(state, player_id, spell_id, chars) do
    keywords =
      case Map.get(chars, spell_id) do
        %Characteristics{keywords: keywords} -> keywords
        _ -> MapSet.new()
      end

    convoke? = MapSet.member?(keywords, :convoke)
    improvise? = MapSet.member?(keywords, :improvise)
    delve? = MapSet.member?(keywords, :delve)

    %{
      has_convoke?: convoke?,
      has_improvise?: improvise?,
      has_delve?: delve?,
      convoke_candidates:
        candidates(
          convoke?,
          state,
          &(check_convoke_object(state, chars, player_id, &1) != :error)
        ),
      improvise_candidates:
        candidates(improvise?, state, &valid_improvise_object?(state, chars, player_id, &1)),
      delve_candidates:
        if(delve?, do: Map.get(state.zones, {:graveyard, player_id}, []), else: [])
    }
  end

  defp candidates(true, state, eligible?), do: Enum.filter(state.zones.battlefield, eligible?)
  defp candidates(false, _, _), do: []

  @doc """
  Validates an explicit `%{pay: allocation}` spell payment answer (with
  optional `:convoke`, `:improvise`, and `:delve` object-ID lists) against
  `ctx.cost` and `pool`.

  Returns `{:ok, %{allocation: map | nil, tags: term, units: term, context: map, convoked_by: list}}`
  or `{:error, reason}`. When cost helpers are present, deferred tap and exile
  events plus delve exclusions and `:convoked_by` are merged into
  `ctx.cast_ctx`, and `allocation` is `nil` if helpers cover the entire cost.
  """
  def validate(state, player_id, pool, ctx, %{pay: allocation} = answer, mana_opts) do
    helpers =
      {Map.get(answer, :convoke, []), Map.get(answer, :improvise, []),
       Map.get(answer, :delve, [])}

    if helpers == {[], [], []} do
      # CR 106.6 / CR 118.3a: Keep unit preferences separate from tags.
      with {:ok, validated, units} <-
             ManaPool.validate_payment_with_units(pool, ctx.cost, allocation, mana_opts),
           {:ok, tags} <- ManaPool.answer_tags(answer) do
        {:ok, %{allocation: validated, tags: tags, units: units, context: ctx, convoked_by: []}}
      end
    else
      with_helpers(state, player_id, pool, ctx, answer, mana_opts, helpers)
    end
  end

  defp with_helpers(
         state,
         player_id,
         pool,
         ctx,
         %{pay: allocation} = answer,
         mana_opts,
         {convoke_oids, improvise_oids, delve_oids}
       ) do
    snap = Layers.evaluate_snapshot(state)
    spell_chars = Map.get(snap.chars, ctx.spell_id)

    with :ok <- validate_helper_lists(convoke_oids, improvise_oids, delve_oids),
         :ok <- validate_helper_keywords(spell_chars, convoke_oids, improvise_oids, delve_oids),
         {:ok, convoke_colors} <-
           validate_convoke_objects(state, snap.chars, player_id, convoke_oids),
         :ok <- validate_improvise_objects(state, snap.chars, player_id, improvise_oids),
         :ok <- validate_delve_objects(state, player_id, delve_oids),
         {:ok, alloc_totals, pinned} <- ManaPool.parse_payment_allocation(allocation),
         snow_pool =
           effective_snow_in_helper_allocation(
             alloc_totals,
             ManaPool.usable_snow_by_type(pool, Keyword.fetch!(mana_opts, :spend_context)),
             pinned
           ),
         {:ok, residual_cost} <-
           CostSolver.validate_cost_helpers(
             ctx.cost,
             convoke_colors,
             length(improvise_oids),
             length(delve_oids),
             alloc_totals,
             any_type?: Keyword.fetch!(mana_opts, :any_type?),
             snow_pool: snow_pool
           ),
         {:ok, validated, prefer_units} <-
           validate_residual_mana(pool, residual_cost, allocation, mana_opts),
         {:ok, prefer_tags} <- ManaPool.answer_tags(answer) do
      helper_events =
        build_helper_payment_events(state, player_id, convoke_oids, improvise_oids, delve_oids)

      updated_cast_ctx = %{
        ctx.cast_ctx
        | selected_cost_events: ctx.cast_ctx.selected_cost_events ++ helper_events,
          selected_cost_oids:
            Enum.reduce(delve_oids, ctx.cast_ctx.selected_cost_oids, &MapSet.put(&2, &1)),
          convoked_by: convoke_oids
      }

      # CR 601.2h: a helper can still be sacrificed, but cannot tap again for conspire.
      taps = MapSet.new(convoke_oids ++ improvise_oids)

      updated_cast_ctx =
        Map.update(updated_cast_ctx, :selected_tap_oids, taps, &MapSet.union(&1, taps))

      mana_payment = if map_size(validated) == 0, do: nil, else: validated

      {:ok,
       %{
         allocation: mana_payment,
         tags: prefer_tags,
         units: prefer_units,
         context: %{ctx | cast_ctx: updated_cast_ctx},
         convoked_by: convoke_oids
       }}
    end
  end

  defp build_helper_payment_events(state, player_id, convoke_oids, improvise_oids, delve_oids) do
    tap_events =
      Enum.map(convoke_oids ++ improvise_oids, fn oid ->
        %Events.TapPermanent{object_id: oid, player_id: player_id}
      end)

    delve_events =
      Enum.map(delve_oids, fn oid ->
        owner_id = Map.fetch!(state.objects, oid).owner_id

        %Events.MoveZone{
          object_id: oid,
          to: :exile,
          controller_id: owner_id,
          reason: :delve,
          position: :bottom
        }
      end)

    tap_events ++ delve_events
  end

  defp validate_residual_mana(_pool, residual_cost, allocation, _mana_opts)
       when is_map(residual_cost) and map_size(residual_cost) == 0 and
              is_map(allocation) and map_size(allocation) == 0 do
    {:ok, %{}, nil}
  end

  defp validate_residual_mana(pool, residual_cost, allocation, mana_opts) do
    ManaPool.validate_payment_with_units(pool, residual_cost, allocation, mana_opts)
  end

  defp validate_helper_lists(convoke_oids, improvise_oids, delve_oids)
       when is_list(convoke_oids) and is_list(improvise_oids) and is_list(delve_oids) do
    with :ok <- check_all_int_oids(convoke_oids ++ improvise_oids ++ delve_oids),
         :ok <- check_unique_oids(convoke_oids, :duplicate_convoke_creature),
         :ok <- check_unique_oids(improvise_oids, :duplicate_improvise_artifact),
         :ok <- check_unique_oids(delve_oids, :duplicate_delve_card) do
      if MapSet.disjoint?(MapSet.new(convoke_oids), MapSet.new(improvise_oids)) do
        :ok
      else
        {:error, :cost_helper_tap_conflict}
      end
    end
  end

  defp validate_helper_lists(_, _, _), do: {:error, :invalid_cost_helper}

  defp check_all_int_oids(oids) do
    if Enum.all?(oids, &is_integer/1), do: :ok, else: {:error, :invalid_cost_helper}
  end

  defp check_unique_oids(oids, err) do
    if length(Enum.uniq(oids)) == length(oids), do: :ok, else: {:error, err}
  end

  @doc """
  Validates requested cost helpers when a spell's locked total mana cost is
  zero (`Preme.ManaCost.zero?/1`).

  Returns `:ok` when no helpers are requested; otherwise reports any missing
  keyword error before returning `{:error, :invalid_cost_helper_payment}`.
  """
  def validate_zero_cost(_spell_chars, []), do: :ok

  def validate_zero_cost(spell_chars, requested_helpers) do
    with :ok <-
           validate_helper_keywords(
             spell_chars,
             if(:convoke in requested_helpers, do: [:requested], else: []),
             if(:improvise in requested_helpers, do: [:requested], else: []),
             if(:delve in requested_helpers, do: [:requested], else: [])
           ) do
      {:error, :invalid_cost_helper_payment}
    end
  end

  defp validate_helper_keywords(%Characteristics{keywords: kws}, convoke, improvise, delve) do
    cond do
      convoke != [] and not MapSet.member?(kws, :convoke) ->
        {:error, :spell_lacks_convoke}

      improvise != [] and not MapSet.member?(kws, :improvise) ->
        {:error, :spell_lacks_improvise}

      delve != [] and not MapSet.member?(kws, :delve) ->
        {:error, :spell_lacks_delve}

      true ->
        :ok
    end
  end

  defp validate_helper_keywords(_, _, _, _), do: {:error, :invalid_cost_helper}

  defp validate_convoke_objects(state, chars_map, player_id, oids) do
    Enum.reduce_while(oids, {:ok, []}, fn oid, {:ok, acc} ->
      case check_convoke_object(state, chars_map, player_id, oid) do
        {:ok, colors} -> {:cont, {:ok, acc ++ [colors]}}
        :error -> {:halt, {:error, :invalid_convoke_creature}}
      end
    end)
  end

  defp check_convoke_object(state, chars_map, player_id, oid) do
    case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
      {%GameObject{zone: :battlefield, tapped?: false},
       %Characteristics{controller_id: ^player_id, types: types, colors: colors}} ->
        if :creature in types, do: {:ok, colors}, else: :error

      _ ->
        :error
    end
  end

  defp validate_improvise_objects(state, chars_map, player_id, oids) do
    if Enum.all?(oids, &valid_improvise_object?(state, chars_map, player_id, &1)) do
      :ok
    else
      {:error, :invalid_improvise_artifact}
    end
  end

  defp valid_improvise_object?(state, chars_map, player_id, oid) do
    case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
      {%GameObject{zone: :battlefield, tapped?: false},
       %Characteristics{controller_id: ^player_id, types: types}} ->
        :artifact in types

      _ ->
        false
    end
  end

  defp validate_delve_objects(state, player_id, oids) do
    gy = {:graveyard, player_id}

    if Enum.all?(oids, fn oid -> match?(%GameObject{zone: ^gy}, Map.get(state.objects, oid)) end) do
      :ok
    else
      {:error, :invalid_delve_card}
    end
  end

  # Upper-bounds snow mana available inside `alloc_totals` for `CostSolver` by
  # excluding units explicitly pinned to non-snow mana.
  defp effective_snow_in_helper_allocation(alloc_totals, usable_snow, pinned) do
    pinned_nonsnow =
      Enum.reduce(pinned, %{}, fn
        {{t, _r, false}, amt}, acc -> Map.update(acc, t, amt, &(&1 + amt))
        _, acc -> acc
      end)

    Map.new(alloc_totals, fn {t, total} ->
      max_snow = min(max(total - Map.get(pinned_nonsnow, t, 0), 0), Map.get(usable_snow, t, 0))
      {t, max_snow}
    end)
  end
end
