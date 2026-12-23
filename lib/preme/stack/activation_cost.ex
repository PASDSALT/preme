defmodule Preme.Stack.ActivationCost do
  @moduledoc """
  Validates activation costs for ordinary activated abilities (CR 602.2b) and
  mana abilities (CR 605.3a), and resolves the ability's source object across
  mana-ability windows and prompt refreshes.

  Called by `Preme.Stack` (during legal-action prefiltering, activation
  announcement, and post-mana revalidation) and `Preme.PaymentPlanner.Resources`.

  Validation runs in two stages:

    1. Each cost element is checked individually in printed ability order so the
       first failing element determines the returned error reason.
    2. Once every element passes individually, `Preme.Stack.CostFeasibility.activation/6`
       verifies that all non-mana cost elements can be paid simultaneously without
       resource conflicts.
  """

  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.TapPlan
  alias Preme.Stack.CostFeasibility
  alias Preme.Stack.PaymentSource
  alias Preme.Zones

  @doc """
  Fetches the source object and its effective characteristics for post-mana
  cost payment or when refreshing an open payment prompt.

  Uses `Preme.Stack.PaymentSource.requirement/1` to determine whether the
  ability's cost still requires control (`:controlled`), mere zone presence
  (`:present`), or only last-known information (`:last_known`) if a mana
  ability already caused the source to leave its zone.

  Returns `{:ok, object_or_lki, characteristics}`, `{:error, :not_controller}`,
  or `{:error, {:unknown_object, id}}`.
  """
  def fetch_source(state, pid, id, ability) do
    requirement = PaymentSource.requirement(Map.get(ability, :cost, []))

    case {Preme.GameState.fetch_object(state, id), Characteristics.get(state, id)} do
      {{:ok, obj}, {:ok, chars}} ->
        if requirement == :controlled and chars.controller_id != pid,
          do: {:error, :not_controller},
          else: {:ok, obj, chars}

      _ ->
        case {requirement, Preme.ObjectInfo.record(state, id)} do
          {:last_known, %Preme.LKI{characteristics: chars} = lki} -> {:ok, lki, chars}
          _ -> {:error, {:unknown_object, id}}
        end
    end
  end

  @doc """
  Validates `ability`'s cost list for `player_id` activating `obj` (with
  effective `chars`), first element-by-element in printed order and then
  jointly via `Preme.Stack.CostFeasibility.activation/6`.

  Mana affordability is not checked here because mana abilities may be
  activated during payment (CR 602.2b, CR 601.2g); however, `{:mana, :card_mana_cost}`
  verifies that the source actually has a mana cost. Accepts an optional
  precomputed `chars_map`, defaulting to `Preme.Characteristics.all/1`.

  Returns `:ok` or `{:error, reason}`.
  """
  def validate(state, player_id, obj, chars, %{cost: cost} = ability, chars_map \\ nil)
      when is_list(cost) do
    chars_map = chars_map || Characteristics.all(state)

    ctx = %{
      state: state,
      player_id: player_id,
      obj: obj,
      chars: chars,
      chars_map: chars_map,
      ability: ability,
      cost: cost
    }

    with :ok <- check_elements(cost, ctx) do
      CostFeasibility.activation(state, player_id, obj, ability, cost, chars_map)
    end
  end

  @doc """
  Fast prefilter check for the `:tap` cost symbol used during legal-action
  discovery.

  Returns `{:error, :already_tapped}` when `:tap` is in `cost` and `obj` is
  already tapped, or `:ok` otherwise. Full payment validation via `validate/6`
  checks `:tap` in printed cost order instead.
  """
  def check_tap(obj, cost) do
    if :tap in cost, do: check_element(:tap, %{obj: obj}), else: :ok
  end

  defp check_elements(cost, ctx) do
    Enum.reduce_while(cost, :ok, fn elem, :ok ->
      case check_element(elem, ctx) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp check_element(:tap, %{obj: obj}) do
    if obj.tapped?, do: {:error, :already_tapped}, else: :ok
  end

  # CR 701.26a: Tapping a granting permanent requires only that the grantor be
  # on the battlefield and untapped, regardless of who controls it.
  defp check_element({:tap_object, :grantor}, %{state: state, ability: ability}) do
    from_oid = Map.get(ability, :from_object_id)

    case from_oid && Map.get(state.objects, from_oid) do
      %GameObject{zone: :battlefield, tapped?: false} ->
        :ok

      %GameObject{zone: :battlefield, tapped?: true} ->
        {:error, :grantor_already_tapped}

      _ ->
        {:error, :grantor_unavailable}
    end
  end

  # CR 701.26a / CR 302.6 / CR 118.3: Tap `count` untapped permanents matching
  # `pred` controlled by `player_id` (summoning sickness does not apply; self
  # and grantor are excluded when already tapped by fixed cost elements).
  defp check_element(
         {:tap_objects, pred, count},
         %{state: state, player_id: player_id, obj: obj, ability: ability, chars_map: chars_map}
       )
       when is_integer(count) and count > 0 do
    excluded = CostFeasibility.excluded_taps(obj.object_id, ability)

    require_count(CostCandidates.tap(state, player_id, obj, pred, excluded, chars_map), count)
  end

  # CR 702.122a: Crew `n` requires any number of other untapped creatures
  # controlled by `player_id` with total power `n` or greater (summoning
  # sickness does not apply).
  defp check_element(
         {:tap_creatures_total_power, n},
         %{state: state, player_id: player_id, obj: obj, ability: ability, chars_map: chars_map}
       )
       when is_integer(n) and n >= 0 do
    excluded = CostFeasibility.excluded_taps(obj.object_id, ability)

    state
    |> CostCandidates.crew(player_id, obj.object_id, excluded, chars_map)
    |> TapPlan.crew(n)
    |> TapPlan.check_crew()
  end

  defp check_element({kind, :self}, %{obj: obj}) when kind in [:return_to_hand, :exile] do
    if obj.zone == :battlefield, do: :ok, else: {:error, :not_on_battlefield}
  end

  defp check_element({:sacrifice, :self}, %{obj: obj}) do
    if obj.zone == :battlefield, do: :ok, else: {:error, :cannot_sacrifice_not_on_battlefield}
  end

  defp check_element(
         {kind, pred, count},
         %{state: state, player_id: player_id, obj: obj, cost: cost, chars_map: chars_map}
       )
       when kind in [:sacrifice, :return_to_hand, :exile_permanent] and is_integer(count) and
              count >= 0 do
    excluded = CostFeasibility.excluded_leavers(obj.object_id, cost)

    cands =
      CostCandidates.controlled_permanents(
        state,
        player_id,
        obj,
        pred,
        excluded,
        chars_map
      )

    require_count(cands, count)
  end

  defp check_element(
         {:exile_from_graveyard, pred, count},
         %{state: state, player_id: player_id, obj: obj, cost: cost, chars_map: chars_map}
       )
       when is_integer(count) and count >= 0 do
    excluded = CostFeasibility.excluded_leavers(obj.object_id, cost)

    require_count(
      CostCandidates.graveyard(state, player_id, obj, pred, excluded, chars_map),
      count
    )
  end

  # Putting counters on another permanent happens in-place before zone-leaving
  # cost events execute, so self-leaving exclusions do not apply here.
  defp check_element(
         {:add_counters_other, pred, kind, count},
         %{state: state, player_id: player_id, obj: obj, chars_map: chars_map}
       )
       when is_binary(kind) and is_integer(count) and count >= 0 do
    cands =
      CostCandidates.controlled_permanents(
        state,
        player_id,
        obj,
        pred,
        MapSet.new(),
        chars_map
      )

    require_count(cands, count)
  end

  defp check_element({:exile_from_graveyard, :self}, %{obj: obj}) do
    if Zones.zone_kind(obj.zone) == :graveyard, do: :ok, else: {:error, :not_in_graveyard}
  end

  defp check_element({:discard, :self}, %{obj: obj, player_id: player_id}) do
    if obj.zone == {:hand, player_id}, do: :ok, else: {:error, :not_in_hand}
  end

  defp check_element(:discard_hand, _ctx), do: :ok

  defp check_element(
         {kind, pred, count},
         %{state: state, player_id: player_id, obj: obj, cost: cost, chars_map: chars_map}
       )
       when kind in [:discard, :discard_random, :reveal_from_hand] and is_integer(count) and
              count >= 0 do
    excluded = CostFeasibility.excluded_leavers(obj.object_id, cost)

    require_count(
      CostCandidates.activation(state, player_id, obj, kind, pred, excluded, chars_map),
      count
    )
  end

  defp check_element({:add_counters, :self, kind, n}, %{obj: obj})
       when is_binary(kind) and is_integer(n) and n > 0 do
    if obj.zone == :battlefield, do: :ok, else: {:error, :not_on_battlefield}
  end

  defp check_element({:remove_counters, :self, kind, n}, %{obj: obj})
       when is_binary(kind) and is_integer(n) and n > 0 do
    if Map.get(obj.counters, kind, 0) >= n, do: :ok, else: {:error, :insufficient_counters}
  end

  defp check_element({:loyalty, delta}, %{obj: obj}) when is_integer(delta) do
    if delta < 0 and Map.get(obj.counters, "loyalty", 0) < -delta do
      {:error, :insufficient_loyalty}
    else
      :ok
    end
  end

  defp check_element({:pay_life, n}, %{state: state, player_id: player_id})
       when is_integer(n) and n >= 0 do
    player = Map.fetch!(state.players, player_id)
    if CostFeasibility.can_pay_life?(player.life, n), do: :ok, else: {:error, :insufficient_life}
  end

  defp check_element({:pay_energy, n}, %{state: state, player_id: player_id})
       when is_integer(n) and n >= 0 do
    player = Map.fetch!(state.players, player_id)
    avail = Map.get(player.counters, "energy", 0)
    if n > 0 and avail < n, do: {:error, :insufficient_energy}, else: :ok
  end

  defp check_element(:reveal_self_from_hand, %{obj: obj, player_id: player_id}) do
    if obj.zone == {:hand, player_id}, do: :ok, else: {:error, :not_in_hand}
  end

  defp check_element(
         {:return_unblocked_attacker, count},
         %{state: state, player_id: player_id, obj: obj, cost: cost, chars_map: chars_map}
       )
       when is_integer(count) and count > 0 do
    excluded = CostFeasibility.excluded_leavers(obj.object_id, cost)

    require_count(
      CostCandidates.unblocked_attackers(state, player_id, excluded, chars_map),
      count
    )
  end

  defp check_element(:unpayable, _ctx), do: {:error, :unpayable_cost}

  defp check_element({:mana, :card_mana_cost}, %{chars: chars}) do
    if is_map(Map.get(chars, :mana_cost)), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_element({:mana, _}, _ctx), do: :ok

  defp check_element(other, _ctx) do
    {:error, {:unsupported_cost_element, other}}
  end

  defp require_count(candidates, count) do
    if length(candidates) >= count, do: :ok, else: {:error, :unpayable_cost}
  end
end
