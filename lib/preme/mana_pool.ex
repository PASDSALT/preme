defmodule Preme.ManaPool do
  @moduledoc """
  Encapsulated mana pool per player (CR 106) and pure mana-cost payment algebra
  (CR 107.4e, CR 118, CR 601.2h).

  Backed by a color/colorless count map today, wrapped behind this module so
  tagged/restricted mana units can be introduced later without changing callers.
  """

  alias Preme.ManaCost
  alias Preme.Predicate
  alias Preme.Predicate.Match

  @mana_types [:W, :U, :B, :R, :G, :C]
  @max_payment_choices 16

  @type mana_type :: ManaCost.mana_type()
  @type mana_cost :: ManaCost.t()
  @type allocation :: %{optional(mana_type()) => non_neg_integer()}

  @type mana_restriction ::
          Predicate.t()
          | {:forbid_spell, Predicate.t()}
          | %{
              optional(:spell) => Predicate.t(),
              optional(:ability_source) => Predicate.t()
            }

  @type unit_key ::
          {mana_type(), mana_restriction() | nil}
          | {mana_type(), mana_restriction() | nil, boolean()}
  @type unit_allocation :: %{optional(unit_key()) => non_neg_integer()}
  @type payment_allocation :: %{optional(mana_type() | unit_key()) => non_neg_integer()}

  @type special_unit :: %{
          required(:type) => mana_type(),
          required(:tag) => term() | nil,
          required(:restriction) => mana_restriction() | nil,
          required(:persist_until_eot?) => boolean(),
          required(:on_spend_effect) => map() | nil,
          optional(:snow_source?) => boolean()
        }

  @type t :: %__MODULE__{
          mana: %{required(mana_type()) => non_neg_integer()},
          units: [special_unit()]
        }

  # CR 106.6 / CR 106.6a / CR 106.4: `units` tracks per-unit special properties (delayed-trigger
  # `tag`, spending `restriction`, `on_spend_effect`, and/or `persist_until_eot?`). Each entry
  # corresponds to 1 distinct unit already counted in `mana[type]`; remaining units of `type`
  # are plain mana.
  defstruct mana: %{W: 0, U: 0, B: 0, R: 0, G: 0, C: 0}, units: []

  @doc "Adds `amount` units of `type` carrying a CR 106.6 conditional additional effect."
  @spec add_on_spend_effect(t(), mana_type(), map(), pos_integer(), keyword()) :: t()
  def add_on_spend_effect(%__MODULE__{} = pool, type, effect_spec, amount \\ 1, opts \\ [])
      when type in @mana_types and is_map(effect_spec) and is_integer(amount) and amount > 0 do
    tag = Keyword.get(opts, :tag)

    entries =
      List.duplicate(
        %{
          type: type,
          tag: tag,
          restriction: nil,
          persist_until_eot?: false,
          on_spend_effect: effect_spec
        },
        amount
      )

    pool |> add(type, amount) |> Map.update!(:units, &(&1 ++ entries))
  end

  @doc "Adds `amount` units of `type` restricted to matching spells and/or ability sources (CR 106.6, CR 109.2c)."
  @spec add_restricted(t(), mana_type(), mana_restriction(), pos_integer()) :: t()
  def add_restricted(%__MODULE__{} = pool, type, restriction, amount \\ 1)
      when type in @mana_types and is_integer(amount) and amount > 0 do
    entries =
      List.duplicate(
        %{
          type: type,
          tag: nil,
          restriction: restriction,
          persist_until_eot?: false,
          on_spend_effect: nil
        },
        amount
      )

    pool |> add(type, amount) |> Map.update!(:units, &(&1 ++ entries))
  end

  @doc "Adds `amount` units of `type` not lost as steps and phases end until EOT (CR 106.4, 500.5)."
  @spec add_persistent(t(), mana_type(), pos_integer()) :: t()
  def add_persistent(%__MODULE__{} = pool, type, amount \\ 1)
      when type in @mana_types and is_integer(amount) and amount > 0 do
    entries =
      List.duplicate(
        %{
          type: type,
          tag: nil,
          restriction: nil,
          persist_until_eot?: true,
          on_spend_effect: nil
        },
        amount
      )

    pool |> add(type, amount) |> Map.update!(:units, &(&1 ++ entries))
  end

  @doc """
  CR 514.2: Ends 'until end of turn' mana-retention effects without emptying the pool
  (the mana empties when the cleanup step ends under CR 500.5).
  """
  @spec expire_eot_persistence(t()) :: t()
  def expire_eot_persistence(%__MODULE__{units: []} = pool), do: pool

  def expire_eot_persistence(%__MODULE__{units: units} = pool) do
    updated =
      Enum.flat_map(units, fn unit ->
        if is_nil(Map.get(unit, :tag)) and is_nil(Map.get(unit, :restriction)) and
             is_nil(Map.get(unit, :on_spend_effect)) and
             not Map.get(unit, :snow_source?, false) and
             Map.get(unit, :persist_until_eot?, false) do
          []
        else
          [%{unit | persist_until_eot?: false}]
        end
      end)

    %{pool | units: updated}
  end

  @doc """
  CR 106.6 / CR 107.4h: Partitions `pool` into deterministic
  `{{mana_type, restriction | nil, snow_source?}, count}` entries with `count > 0`.
  """
  @spec unit_class_counts(t()) ::
          [{{mana_type(), mana_restriction() | nil, boolean()}, pos_integer()}]
  def unit_class_counts(%__MODULE__{mana: mana, units: []}) do
    for type <- @mana_types, count = Map.fetch!(mana, type), count > 0 do
      {{type, nil, false}, count}
    end
  end

  def unit_class_counts(%__MODULE__{mana: mana, units: units}) do
    special_by_class = class_counts(units)

    special_totals =
      Enum.reduce(units, %{}, fn %{type: type}, acc ->
        Map.update(acc, type, 1, &(&1 + 1))
      end)

    all_classes =
      Enum.reduce(@mana_types, special_by_class, fn type, acc ->
        plain = max(Map.fetch!(mana, type) - Map.get(special_totals, type, 0), 0)
        if plain > 0, do: Map.update(acc, {type, nil, false}, plain, &(&1 + plain)), else: acc
      end)

    Enum.sort_by(all_classes, fn {{type, pred, snow?}, _count} ->
      {is_nil(pred), mana_type_rank(type), pred, snow?}
    end)
  end

  @doc """
  CR 107.4h: Returns usable snow-source mana counts per mana type under `spend_context`.
  """
  @spec usable_snow_by_type(t(), map() | nil) :: %{required(mana_type()) => non_neg_integer()}
  def usable_snow_by_type(%__MODULE__{units: units}, spend_context \\ nil) do
    base = %{W: 0, U: 0, B: 0, R: 0, G: 0, C: 0}

    Enum.reduce(units, base, fn unit, acc ->
      if Map.get(unit, :snow_source?, false) and unit_usable_in_context?(unit, spend_context) do
        Map.update!(acc, unit.type, &(&1 + 1))
      else
        acc
      end
    end)
  end

  @doc """
  CR 107.4h: Returns total usable mana units produced by snow sources under `spend_context`.
  """
  @spec usable_snow_count(t(), map() | nil) :: non_neg_integer()
  def usable_snow_count(%__MODULE__{} = pool, spend_context \\ nil) do
    pool |> usable_snow_by_type(spend_context) |> Map.values() |> Enum.sum()
  end

  @doc """
  CR 106.6: Partitions `pool` into deterministic `{{mana_type, restriction | nil}, count}`
  entries with `count > 0`, grouping all plain and unrestricted special units under
  `restriction = nil` without exposing internal `units` representation.
  """
  @spec restriction_counts(t()) :: [{{mana_type(), mana_restriction() | nil}, pos_integer()}]
  def restriction_counts(%__MODULE__{mana: mana, units: []}) do
    for type <- @mana_types, count = Map.fetch!(mana, type), count > 0 do
      {{type, nil}, count}
    end
  end

  def restriction_counts(%__MODULE__{mana: mana, units: units}) do
    restricted_by_type =
      Enum.reduce(units, %{}, fn
        %{type: type, restriction: pred}, acc when not is_nil(pred) ->
          Map.update(acc, {type, pred}, 1, &(&1 + 1))

        _, acc ->
          acc
      end)

    restricted_totals =
      Enum.reduce(restricted_by_type, %{}, fn {{type, _pred}, count}, acc ->
        Map.update(acc, type, count, &(&1 + count))
      end)

    unrestricted_entries =
      for type <- @mana_types,
          unres = max(Map.fetch!(mana, type) - Map.get(restricted_totals, type, 0), 0),
          unres > 0 do
        {{type, nil}, unres}
      end

    restricted_entries =
      restricted_by_type
      |> Enum.sort_by(fn {{type, pred}, _count} -> {mana_type_rank(type), pred} end)

    restricted_entries ++ unrestricted_entries
  end

  defp mana_type_rank(:W), do: 0
  defp mana_type_rank(:U), do: 1
  defp mana_type_rank(:B), do: 2
  defp mana_type_rank(:R), do: 3
  defp mana_type_rank(:G), do: 4
  defp mana_type_rank(:C), do: 5

  @doc """
  CR 106.6: Returns the concrete mana counts in `pool` usable under `spend_context`
  (`%{kind: :spell | :ability | :optional_cost, chars: map() | nil}`).
  Unusable restricted units are subtracted; `any_type?` never waives restrictions.
  """
  @spec usable_mana(t(), map() | nil) :: %{required(mana_type()) => non_neg_integer()}
  def usable_mana(%__MODULE__{mana: mana, units: []}, _spend_context), do: mana

  def usable_mana(%__MODULE__{mana: mana, units: units}, spend_context) do
    Enum.reduce(units, mana, fn
      %{type: type, restriction: pred}, acc when not is_nil(pred) ->
        if restriction_allows?(pred, spend_context) do
          acc
        else
          Map.update!(acc, type, &max(&1 - 1, 0))
        end

      _unit, acc ->
        acc
    end)
  end

  @doc """
  CR 106.6 / CR 109.2c: Returns `true` if a mana unit with `restriction` may be
  spent under `spend_context` (`%{kind: :spell | :ability | :optional_cost, chars: map() | nil}`).
  """
  @spec restriction_allows?(mana_restriction() | nil, map() | nil) :: boolean()
  def restriction_allows?(nil, _spend_context), do: true

  def restriction_allows?({:forbid_spell, pred}, %{kind: :spell, chars: %{} = chars} = ctx) do
    pred_ctx =
      Map.get(ctx, :pred_ctx, %{
        zone: :stack,
        kind: :card,
        controller_id: Map.get(chars, :controller_id)
      })

    not Match.matches_object?(chars, Match.normalize(pred), pred_ctx)
  end

  def restriction_allows?({:forbid_spell, _pred}, _spend_context), do: true

  def restriction_allows?(%{spell: spell_pred}, %{kind: :spell, chars: %{} = chars} = ctx)
      when not is_nil(spell_pred) do
    pred_ctx =
      Map.get(ctx, :pred_ctx, %{
        zone: :stack,
        kind: :card,
        controller_id: Map.get(chars, :controller_id)
      })

    Match.matches_object?(chars, Match.normalize(spell_pred), pred_ctx)
  end

  def restriction_allows?(
        %{ability_source: ab_pred},
        %{kind: :ability, chars: %{} = chars} = ctx
      )
      when not is_nil(ab_pred) do
    pred_ctx =
      Map.get(ctx, :pred_ctx, %{
        controller_id: Map.get(chars, :controller_id)
      })

    Match.matches_object?(chars, Match.normalize(ab_pred), pred_ctx)
  end

  def restriction_allows?(%{} = _composite, _spend_context), do: false

  def restriction_allows?(pred, %{kind: :spell, chars: %{} = chars} = ctx) do
    pred_ctx =
      Map.get(ctx, :pred_ctx, %{
        zone: :stack,
        kind: :card,
        controller_id: Map.get(chars, :controller_id)
      })

    Match.matches_object?(chars, Match.normalize(pred), pred_ctx)
  end

  def restriction_allows?(_pred, _spend_context), do: false

  @doc "Adds `amount` units of `type` carrying any combination of special mana properties (CR 106.6, CR 107.4h)."
  @spec add_special(t(), mana_type(), pos_integer(), keyword()) :: t()
  def add_special(%__MODULE__{} = pool, type, amount \\ 1, opts \\ [])
      when type in @mana_types and is_integer(amount) and amount > 0 do
    tag = Keyword.get(opts, :tag)
    restriction = Keyword.get(opts, :restriction)
    persist? = Keyword.get(opts, :persist_until_eot?, false)
    on_spend = Keyword.get(opts, :on_spend_effect)
    snow? = Keyword.get(opts, :snow_source?, false)

    if is_nil(tag) and is_nil(restriction) and not persist? and is_nil(on_spend) and not snow? do
      add(pool, type, amount)
    else
      entries =
        List.duplicate(
          %{
            type: type,
            tag: tag,
            restriction: restriction,
            persist_until_eot?: persist?,
            on_spend_effect: on_spend,
            snow_source?: snow?
          },
          amount
        )

      pool |> add(type, amount) |> Map.update!(:units, &(&1 ++ entries))
    end
  end

  @doc "Adds one unit of `type` carrying `tag` (CR 106.6a: one tag per unit)."
  @spec add_tagged(t(), mana_type(), term()) :: t()
  def add_tagged(%__MODULE__{} = pool, type, tag) when type in @mana_types do
    entry = %{
      type: type,
      tag: tag,
      restriction: nil,
      persist_until_eot?: false,
      on_spend_effect: nil
    }

    pool |> add(type, 1) |> Map.update!(:units, &(&1 ++ [entry]))
  end

  @doc "Prefer matching effects and delayed triggers when choosing interchangeable units."
  def automatic_tags(pool, context, matching_triggers) do
    for unit <- pool.units,
        earns_bonus?(unit, context, matching_triggers),
        do: unit.tag || :on_spend_effect
  end

  def has_bonus?(pool), do: Enum.any?(pool.units, &bonus?/1)

  defp bonus?(unit), do: not is_nil(unit.tag) or not is_nil(unit.on_spend_effect)

  @doc "Counts units carrying an unused bonus within each payment class."
  def unpreferred_counts(pool, preferences) do
    pool.units
    |> Enum.filter(&(bonus?(&1) and not unit_preferred?(&1, preferences)))
    |> class_counts()
  end

  @doc "Separate bonuses this payment earns from bonuses it would waste, by payment class."
  def bonus_counts(pool, context, matching_triggers) do
    pool.units
    |> Enum.filter(&bonus?/1)
    |> Enum.split_with(&earns_bonus?(&1, context, matching_triggers))
    |> then(fn {earned, unused} -> {class_counts(earned), class_counts(unused)} end)
  end

  defp earns_bonus?(unit, context, matching_triggers) do
    unit.tag in matching_triggers or
      (not is_nil(unit.on_spend_effect) and on_spend_matches?(unit, context))
  end

  defp class_counts(units),
    do: Enum.frequencies_by(units, &{&1.type, &1.restriction, Map.get(&1, :snow_source?, false)})

  @doc "Returns the tags of the tagged units in the pool."
  @spec tags(t()) :: [term()]
  def tags(%__MODULE__{units: units}) do
    for %{tag: tag} <- units, not is_nil(tag), do: tag
  end

  @doc """
  Spends `allocation` and returns the tags of the tagged units spent. Which units pay
  is the player's choice: `prefer_tags` names the tagged units to spend (`[]` spends
  untagged units where it can); `nil` spends a type's tagged units first.
  `allocation` may use plain `mana_type()` keys, `{mana_type(), restriction | nil}` keys,
  or `{mana_type(), restriction | nil, boolean()}` unit-class keys (or `prefer_units` may
  be supplied separately) to select specific restricted/unrestricted and snow/non-snow
  units (CR 106.6, CR 107.4h, CR 118.3a, CR 601.2h).
  """
  @spec spend_tracked(
          t(),
          payment_allocation(),
          [term()] | nil,
          map() | nil,
          unit_allocation() | nil
        ) ::
          {:ok, t(), [term()]} | {:error, :insufficient_mana}
  def spend_tracked(
        %__MODULE__{} = pool,
        allocation,
        prefer_tags \\ nil,
        spend_context \\ nil,
        prefer_units \\ nil
      ) do
    case spend_tracked_with_effects(pool, allocation, prefer_tags, spend_context, prefer_units) do
      {:ok, next_pool, spent_tags, _spent_effects} -> {:ok, next_pool, spent_tags}
      {:error, _} = err -> err
    end
  end

  @doc """
  CR 106.6: Spends `allocation`, returning `{:ok, next_pool, spent_tags, spent_effects}`.
  """
  @spec spend_tracked_with_effects(
          t(),
          payment_allocation(),
          [term()] | nil,
          map() | nil,
          unit_allocation() | nil
        ) ::
          {:ok, t(), [term()], [map()]} | {:error, :insufficient_mana}
  def spend_tracked_with_effects(
        %__MODULE__{} = pool,
        allocation,
        prefer_tags \\ nil,
        spend_context \\ nil,
        prefer_units \\ nil
      ) do
    case spend_tracked_detailed(pool, allocation, prefer_tags, spend_context, prefer_units) do
      {:ok, next_pool, spent_tags, spent_effects, _snow_spent} ->
        {:ok, next_pool, spent_tags, spent_effects}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  CR 106.6 / CR 107.4h: Spends `allocation`, returning
  `{:ok, next_pool, spent_tags, spent_effects, snow_spent}` where `snow_spent`
  is the exact number of `snow_source?: true` mana units consumed.
  """
  @spec spend_tracked_detailed(
          t(),
          payment_allocation(),
          [term()] | nil,
          map() | nil,
          unit_allocation() | nil
        ) ::
          {:ok, t(), [term()], [map()], non_neg_integer()} | {:error, :insufficient_mana}
  def spend_tracked_detailed(
        %__MODULE__{units: units} = pool,
        allocation,
        prefer_tags \\ nil,
        spend_context \\ nil,
        prefer_units \\ nil
      ) do
    usable = usable_mana(pool, spend_context)

    with {:ok, normalized, inline_units} <- parse_payment_allocation(allocation),
         {:ok, pinned_units} <- merge_pinned_units(inline_units, prefer_units),
         :ok <- ensure_pinned_within_totals(pinned_units, normalized),
         :ok <- ensure_pinned_units_available(pool, pinned_units, spend_context),
         :ok <- ensure_pool_covers(usable, normalized),
         {:ok, spent_pool} <- spend_counts(pool, normalized) do
      pinned_by_type = group_pinned_by_type(pinned_units)

      {spent_tags, spent_effects, snow_spent, kept_units} =
        Enum.reduce(normalized, {[], [], 0, units}, fn {type, amt}, acc ->
          spend_units_of_type(
            pool,
            type,
            amt,
            prefer_tags,
            Map.get(pinned_by_type, type, []),
            spend_context,
            acc
          )
        end)

      {:ok, %{spent_pool | units: kept_units}, spent_tags, spent_effects, snow_spent}
    else
      _ -> {:error, :insufficient_mana}
    end
  end

  defp spend_units_of_type(
         pool,
         type,
         amt,
         prefer_tags,
         pinned_entries,
         spend_context,
         {acc_tags, acc_effs, acc_snow, acc_units}
       ) do
    {of_type, other_types} = Enum.split_with(acc_units, &(&1.type == type))
    plain_count = max(Map.fetch!(pool.mana, type) - length(of_type), 0)

    {usable_special, unusable_special} =
      Enum.split_with(of_type, &unit_usable_in_context?(&1, spend_context))

    {pinned_chosen, rem_usable, rem_plain, pinned_total} =
      take_pinned_units(usable_special, plain_count, pinned_entries, prefer_tags, spend_context)

    rem_amt = amt - pinned_total

    extra_chosen =
      if rem_amt > 0 do
        choose_special_units(rem_usable, rem_amt, rem_plain, prefer_tags, spend_context)
      else
        []
      end

    chosen_special = pinned_chosen ++ extra_chosen
    kept_of_type = (rem_usable -- extra_chosen) ++ unusable_special
    new_tags = for %{tag: tag} <- chosen_special, not is_nil(tag), do: tag

    new_effs =
      for unit <- chosen_special,
          eff = Map.get(unit, :on_spend_effect),
          not is_nil(eff),
          do: eff

    new_snow = Enum.count(chosen_special, &Map.get(&1, :snow_source?, false))

    {acc_tags ++ new_tags, acc_effs ++ new_effs, acc_snow + new_snow, other_types ++ kept_of_type}
  end

  defp take_pinned_units(usable_special, plain_count, [], _prefer_tags, _spend_context) do
    {[], usable_special, plain_count, 0}
  end

  defp take_pinned_units(usable_special, plain_count, pinned_entries, prefer_tags, spend_context) do
    Enum.reduce(pinned_entries, {[], usable_special, plain_count, 0}, fn
      {nil, false, req}, {acc_chosen, cur_usable, cur_plain, acc_total} ->
        {matching, rest_usable} =
          Enum.split_with(cur_usable, fn u ->
            is_nil(u.restriction) and not Map.get(u, :snow_source?, false)
          end)

        picked = choose_special_units(matching, req, cur_plain, prefer_tags, spend_context)
        plain_used = req - length(picked)

        {acc_chosen ++ picked, (matching -- picked) ++ rest_usable, cur_plain - plain_used,
         acc_total + req}

      {restr, snow?, req}, {acc_chosen, cur_usable, cur_plain, acc_total}
      when is_boolean(snow?) ->
        {matching, rest_usable} =
          Enum.split_with(cur_usable, fn u ->
            u.restriction == restr and Map.get(u, :snow_source?, false) == snow?
          end)

        picked = choose_special_units(matching, req, 0, prefer_tags, spend_context)

        {acc_chosen ++ picked, (matching -- picked) ++ rest_usable, cur_plain, acc_total + req}

      {nil, req}, {acc_chosen, cur_usable, cur_plain, acc_total} ->
        {unres_special, res_special} = Enum.split_with(cur_usable, &is_nil(&1.restriction))
        picked = choose_special_units(unres_special, req, cur_plain, prefer_tags, spend_context)
        plain_used = req - length(picked)

        {acc_chosen ++ picked, (unres_special -- picked) ++ res_special, cur_plain - plain_used,
         acc_total + req}

      {restr, req}, {acc_chosen, cur_usable, cur_plain, acc_total} ->
        {matching, rest_usable} = Enum.split_with(cur_usable, &(&1.restriction == restr))
        picked = choose_special_units(matching, req, 0, prefer_tags, spend_context)

        {acc_chosen ++ picked, (matching -- picked) ++ rest_usable, cur_plain, acc_total + req}
    end)
  end

  defp unit_usable_in_context?(%{restriction: nil}, _spend_context), do: true

  defp unit_usable_in_context?(%{restriction: pred}, spend_context),
    do: restriction_allows?(pred, spend_context)

  # CR 106.6: Spend non-effect tagged -> matching on_spend_effect -> matching
  # restricted -> plain -> persistent -> non-matching on_spend_effect.
  defp choose_special_units(usable_special, amt, plain_count, nil, spend_context) do
    {usable_non_eff_tagged, rest_usable} =
      Enum.split_with(usable_special, fn unit ->
        not is_nil(unit.tag) and not match?({:on_spend_effect, _}, unit.tag)
      end)

    {on_spend_units, other_untagged} =
      Enum.split_with(rest_usable, &(not is_nil(Map.get(&1, :on_spend_effect))))

    {matching_on_spend, non_matching_on_spend} =
      Enum.split_with(on_spend_units, &on_spend_matches?(&1, spend_context))

    {untagged_restricted, rest_untagged} =
      Enum.split_with(other_untagged, &(not is_nil(&1.restriction)))

    {untagged_res_nonsnow, untagged_res_snow} =
      Enum.split_with(untagged_restricted, &(not Map.get(&1, :snow_source?, false)))

    {untagged_snow, untagged_persistent} =
      Enum.split_with(rest_untagged, &(not Map.get(&1, :persist_until_eot?, false)))

    take_by_priority(amt, [
      usable_non_eff_tagged,
      matching_on_spend,
      untagged_res_nonsnow,
      untagged_res_snow,
      {:plain, plain_count},
      untagged_snow,
      untagged_persistent,
      non_matching_on_spend
    ])
  end

  # CR 106.6 / CR 601.2h: The payer chooses which tagged or on_spend_effect units
  # to spend (`[]` avoids tagged and on_spend_effect units whenever plain/restricted/
  # persistent mana can pay; `:on_spend_effect` or a unit's specific `tag` opts in).
  defp choose_special_units(usable_special, amt, plain_count, prefs, spend_context) do
    {preferred, unpreferred} = partition_preferred_units(usable_special, prefs, spend_context)

    {unpref_special_opt, unpref_plain_special} =
      Enum.split_with(unpreferred, fn unit ->
        not is_nil(unit.tag) or not is_nil(Map.get(unit, :on_spend_effect))
      end)

    {untagged_restricted, rest_unpref_plain} =
      Enum.split_with(unpref_plain_special, &(not is_nil(&1.restriction)))

    {untagged_res_nonsnow, untagged_res_snow} =
      Enum.split_with(untagged_restricted, &(not Map.get(&1, :snow_source?, false)))

    {untagged_snow, untagged_persistent} =
      Enum.split_with(rest_unpref_plain, &(not Map.get(&1, :persist_until_eot?, false)))

    {unpref_on_spend, other_tagged} =
      Enum.split_with(unpref_special_opt, &untagged_on_spend_unit?/1)

    {unpref_match_eff, unpref_non_match_eff} =
      Enum.split_with(unpref_on_spend, &on_spend_matches?(&1, spend_context))

    take_by_priority(amt, [
      preferred,
      untagged_res_nonsnow,
      untagged_res_snow,
      {:plain, plain_count},
      untagged_snow,
      untagged_persistent,
      unpref_match_eff,
      unpref_non_match_eff,
      other_tagged
    ])
  end

  defp partition_preferred_units(usable_special, prefs, spend_context) do
    {preferred_raw, unpreferred} =
      Enum.split_with(usable_special, &unit_preferred?(&1, prefs))

    {pref_non_eff_or_match, pref_non_match_eff} =
      Enum.split_with(preferred_raw, &non_effect_or_matching?(&1, spend_context))

    {pref_non_eff_or_match ++ pref_non_match_eff, unpreferred}
  end

  defp unit_preferred?(unit, prefs) do
    (not is_nil(unit.tag) and unit.tag in prefs) or
      (not is_nil(Map.get(unit, :on_spend_effect)) and :on_spend_effect in prefs)
  end

  defp non_effect_or_matching?(unit, spend_context) do
    case Map.get(unit, :on_spend_effect) do
      nil -> true
      eff -> restriction_allows?(eff.filter, spend_context)
    end
  end

  defp untagged_on_spend_unit?(unit) do
    not is_nil(Map.get(unit, :on_spend_effect)) and
      (is_nil(unit.tag) or match?({:on_spend_effect, _}, unit.tag))
  end

  defp on_spend_matches?(unit, spend_context) do
    restriction_allows?(unit.on_spend_effect.filter, spend_context)
  end

  defp take_by_priority(amt, buckets) do
    {chosen, _rem} =
      Enum.reduce(buckets, {[], amt}, fn
        _bucket, {acc, 0} ->
          {acc, 0}

        {:plain, plain_count}, {acc, remaining} ->
          {acc, remaining - min(remaining, plain_count)}

        units, {acc, remaining} ->
          taken = Enum.take(units, remaining)
          {acc ++ taken, remaining - length(taken)}
      end)

    chosen
  end

  @doc """
  CR 106.6 / CR 601.2h: the tagged units a `:pay_mana` answer names (`tags`), or `nil`
  when it names none (a type's tagged units are then spent first).
  """
  @spec answer_tags(term()) :: {:ok, [term()] | nil} | {:error, :invalid_mana_tags}
  def answer_tags(%{tags: tags}) when is_list(tags) do
    if List.improper?(tags), do: {:error, :invalid_mana_tags}, else: {:ok, tags}
  end

  def answer_tags(%{tags: nil}), do: {:ok, nil}
  def answer_tags(%{tags: _}), do: {:error, :invalid_mana_tags}
  def answer_tags(_answer), do: {:ok, nil}

  @spec mana_types() :: [mana_type()]
  def mana_types, do: @mana_types

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Constructs a `%Preme.ManaPool{}` from a partial or complete map of concrete
  mana types without exposing the struct's internal representation to callers.
  """
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) and not is_struct(map) do
    Enum.reduce(map, new(), fn
      {type, amt}, acc when type in @mana_types and is_integer(amt) and amt > 0 ->
        add(acc, type, amt)

      _, acc ->
        acc
    end)
  end

  @spec add(t(), mana_type(), pos_integer()) :: t()
  def add(%__MODULE__{mana: mana} = pool, type, amount \\ 1)
      when type in @mana_types and is_integer(amount) and amount > 0 do
    %{pool | mana: Map.update!(mana, type, &(&1 + amount))}
  end

  @spec count(t(), mana_type()) :: non_neg_integer()
  def count(%__MODULE__{mana: mana}, type) when type in @mana_types do
    Map.fetch!(mana, type)
  end

  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{mana: mana}), do: mana |> Map.values() |> Enum.sum()

  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{} = pool), do: total(pool) == 0

  @spec empty(t()) :: {t(), %{optional(mana_type()) => pos_integer()}}
  def empty(pool), do: empty(pool, :step_or_phase)

  # CR 106.4: Mana retained as steps and phases end can still be lost by effect.
  @spec empty(t(), :step_or_phase | :effect) :: {t(), %{optional(mana_type()) => pos_integer()}}
  def empty(pool, :effect), do: {new(), non_zero_map(pool)}

  def empty(%__MODULE__{mana: mana, units: units}, :step_or_phase) do
    kept_units = Enum.filter(units, &Map.get(&1, :persist_until_eot?, false))

    kept_mana =
      Enum.reduce(kept_units, %{W: 0, U: 0, B: 0, R: 0, G: 0, C: 0}, fn %{type: t}, acc ->
        Map.update!(acc, t, &(&1 + 1))
      end)

    removed =
      Enum.reduce(mana, %{}, fn {k, v}, acc ->
        diff = v - Map.fetch!(kept_mana, k)
        if diff > 0, do: Map.put(acc, k, diff), else: acc
      end)

    {%__MODULE__{mana: kept_mana, units: kept_units}, removed}
  end

  @spec to_map(t()) :: %{required(mana_type()) => non_neg_integer()}
  def to_map(%__MODULE__{mana: mana}), do: mana

  @spec non_zero_map(t()) :: %{optional(mana_type()) => pos_integer()}
  def non_zero_map(%__MODULE__{mana: mana}) do
    mana
    |> Enum.filter(fn {_k, v} -> v > 0 end)
    |> Map.new()
  end

  @spec can_pay?(t(), mana_cost(), keyword()) :: boolean()
  def can_pay?(pool, cost, opts \\ [])
  def can_pay?(%__MODULE__{}, nil, _opts), do: true

  def can_pay?(%__MODULE__{} = pool, %{} = cost, opts) do
    spend_ctx = Keyword.get(opts, :spend_context)
    usable = usable_mana(pool, spend_ctx)
    snow_usable = usable_snow_by_type(pool, spend_ctx)

    case expand_payable_costs(cost, opts) do
      {:ok, concrete_costs} ->
        Enum.any?(concrete_costs, &concrete_can_pay?(usable, snow_usable, &1))

      {:error, _} ->
        false
    end
  end

  @spec unambiguous_payment(t(), mana_cost(), keyword()) ::
          {:ok, allocation()} | :ambiguous | {:error, term()}
  def unambiguous_payment(pool, cost, opts \\ [])
  def unambiguous_payment(%__MODULE__{}, nil, _opts), do: {:ok, %{}}

  def unambiguous_payment(%__MODULE__{} = pool, %{} = cost, opts) do
    case expand_payable_costs(cost, opts) do
      {:error, reason} ->
        {:error, reason}

      {:ok, _concrete_costs} ->
        case payment_choices(pool, cost, 2, opts) do
          [] -> {:error, :insufficient_mana}
          [only] -> {:ok, only}
          [_first, _second | _] -> :ambiguous
        end
    end
  end

  @spec validate_payment(t(), mana_cost(), term(), keyword()) ::
          {:ok, allocation()} | {:error, term()}
  def validate_payment(pool, cost, allocation, opts \\ []) do
    with {:ok, normalized, _pinned_units} <-
           validate_payment_with_units(pool, cost, allocation, opts) do
      {:ok, normalized}
    end
  end

  @doc """
  CR 106.6 / CR 107.4h / CR 118.3a / CR 601.2h: Validates `allocation` against `pool`
  and `cost`, accepting plain `mana_type()` keys, `{mana_type(), restriction | nil}` keys,
  and `{mana_type(), restriction | nil, boolean()}` unit-class keys. Returns
  `{:ok, plain_allocation, pinned_units}` where `pinned_units` is `nil` when no unit keys
  were given (and no snow witness was needed) or a `unit_allocation()` map.
  """
  @spec validate_payment_with_units(t(), mana_cost(), term(), keyword()) ::
          {:ok, allocation(), unit_allocation() | nil} | {:error, term()}
  def validate_payment_with_units(pool, cost, allocation, opts \\ [])

  def validate_payment_with_units(%__MODULE__{} = pool, cost, allocation, opts)
      when is_map(allocation) and not is_struct(allocation) do
    cost = cost || %{}
    spend_ctx = Keyword.get(opts, :spend_context)
    usable = usable_mana(pool, spend_ctx)

    with {:ok, concrete_costs} <- expand_payable_costs(cost, opts),
         {:ok, normalized, pinned_units} <- parse_payment_allocation(allocation),
         :ok <- ensure_pinned_units_available(pool, pinned_units, spend_ctx),
         :ok <- ensure_pool_covers(usable, normalized),
         {:ok, witness_units} <-
           ensure_any_cost_satisfied(pool, concrete_costs, normalized, pinned_units, spend_ctx) do
      prefer_units = if map_size(witness_units) == 0, do: nil, else: witness_units
      {:ok, normalized, prefer_units}
    end
  end

  def validate_payment_with_units(_pool, _cost, _other, _opts),
    do: {:error, :invalid_mana_allocation}

  @spec spend(t(), allocation()) :: {:ok, t()} | {:error, :insufficient_mana}
  def spend(%__MODULE__{} = pool, allocation) do
    with {:ok, next_pool, _tags} <- spend_tracked(pool, allocation, nil), do: {:ok, next_pool}
  end

  @doc """
  CR 734.1: Replay a completed payment without selecting different units.
  Special units must match in full and the remaining counts must cover all
  unspent special units, so ordinary mana cannot be replaced by special mana.
  """
  def replay_spend(%__MODULE__{} = pool, allocation, spent_units) do
    remaining = pool.units -- spent_units

    with true <- length(remaining) + length(spent_units) == length(pool.units),
         {:ok, totals, _pinned} <- parse_payment_allocation(allocation),
         {:ok, next} <- spend_counts(pool, totals),
         :ok <- ensure_pool_covers(next.mana, Enum.frequencies_by(remaining, & &1.type)) do
      {:ok, %{next | units: remaining}}
    else
      _ -> {:error, :insufficient_mana}
    end
  end

  defp spend_counts(%__MODULE__{mana: mana} = pool, allocation)
       when is_map(allocation) and not is_struct(allocation) do
    with {:ok, normalized} <- normalize_allocation(allocation),
         :ok <- ensure_pool_covers(mana, normalized) do
      new_mana =
        Enum.reduce(normalized, mana, fn {type, amt}, acc ->
          Map.update!(acc, type, &(&1 - amt))
        end)

      {:ok, %{pool | mana: new_mana}}
    else
      _ -> {:error, :insufficient_mana}
    end
  end

  defp spend_counts(%__MODULE__{}, _other), do: {:error, :insufficient_mana}

  @spec payment_choices(t(), mana_cost(), pos_integer(), keyword()) :: [allocation()]
  def payment_choices(%__MODULE__{} = pool, cost, limit \\ @max_payment_choices, opts \\ [])
      when is_integer(limit) and limit > 0 do
    spend_ctx = Keyword.get(opts, :spend_context)
    usable = usable_mana(pool, spend_ctx)
    snow_usable = usable_snow_by_type(pool, spend_ctx)

    case expand_payable_costs(cost || %{}, opts) do
      {:ok, concrete_costs} ->
        collect_payment_choices(usable, snow_usable, concrete_costs, limit)

      {:error, _} ->
        []
    end
  end

  defp collect_payment_choices(usable, snow_usable, concrete_costs, limit) do
    concrete_costs
    |> Enum.filter(&concrete_can_pay?(usable, snow_usable, &1))
    |> Enum.reduce_while({[], MapSet.new()}, fn c_cost, {acc, seen} ->
      if length(acc) >= limit do
        {:halt, {acc, seen}}
      else
        # Request slightly more to account for cross-branch dedup.
        candidates = concrete_payment_choices(usable, snow_usable, c_cost, limit)
        {:cont, append_unique_allocations(candidates, acc, seen, limit)}
      end
    end)
    |> elem(0)
  end

  defp append_unique_allocations(candidates, acc, seen, limit) do
    Enum.reduce_while(candidates, {acc, seen}, fn alloc, {a, s} ->
      cond do
        length(a) >= limit -> {:halt, {a, s}}
        MapSet.member?(s, alloc) -> {:cont, {a, s}}
        true -> {:cont, {a ++ [alloc], MapSet.put(s, alloc)}}
      end
    end)
  end

  # --- Hybrid Expansion & Concrete Algebra ---

  # Fails closed on unsubstituted :X or unknown cost keys; expands CR 107.4e
  # hybrid symbols into concrete mana cost alternatives. When `any_type?: true`
  # (CR 118.14 / CR 609.4b, "mana of any type can be spent"), converts each
  # concrete cost to pure generic of equal mana value while leaving spent pool
  # units' real types and tags intact.
  defp expand_payable_costs(cost, opts) do
    with {:ok, expanded} <- do_expand_payable_costs(cost) do
      if Keyword.get(opts, :any_type?, false) do
        {:ok, to_any_type_costs(expanded)}
      else
        {:ok, expanded}
      end
    end
  end

  defp to_any_type_costs(expanded) do
    expanded
    |> Enum.map(&cost_to_generic/1)
    |> Enum.uniq()
  end

  # CR 106.1b / CR 107.4h / CR 118.14: "Spend mana as though it were mana of any type"
  # converts colored/colorless demands to generic while strictly preserving `{:S, s}`.
  defp cost_to_generic(cost) do
    s = Map.get(cost, :S, 0)
    generic = ManaCost.mana_value(cost) - s

    %{}
    |> add_if_positive(:S, s)
    |> add_if_positive(:generic, generic)
  end

  defp do_expand_payable_costs(nil), do: {:ok, [%{}]}

  defp do_expand_payable_costs(cost) when is_map(cost) do
    with {:ok, norm} <- ManaCost.normalize(cost),
         :ok <- reject_unsubstituted_x(norm) do
      {hybrids, base_pairs} =
        Enum.split_with(norm, fn
          {{:hybrid, _, _}, _} -> true
          {{:hybrid_2, _}, _} -> true
          _ -> false
        end)

      expanded = Enum.reduce(hybrids, [Map.new(base_pairs)], &expand_hybrid_symbol/2)
      {:ok, expanded}
    end
  end

  defp do_expand_payable_costs(other), do: {:error, {:invalid_mana_cost, other}}

  defp expand_hybrid_symbol({{:hybrid, a, b}, count}, acc) do
    for c <- acc, take_a <- count..0//-1 do
      c
      |> add_if_positive(a, take_a)
      |> add_if_positive(b, count - take_a)
    end
    |> Enum.uniq()
  end

  defp expand_hybrid_symbol({{:hybrid_2, color}, count}, acc) do
    for c <- acc, take_color <- count..0//-1 do
      c
      |> add_if_positive(color, take_color)
      |> add_if_positive(:generic, 2 * (count - take_color))
    end
    |> Enum.uniq()
  end

  defp reject_unsubstituted_x(norm) do
    if Map.get(norm, :X, 0) > 0 do
      {:error, :unsubstituted_x_in_cost}
    else
      :ok
    end
  end

  defp add_if_positive(map, _key, 0), do: map
  defp add_if_positive(map, key, n), do: Map.update(map, key, n, &(&1 + n))

  # CR 107.4h: Exact feasibility via Hall's condition for `{S}` + typed demands.
  defp concrete_can_pay?(usable, snow_usable, concrete_cost) do
    specific_ok? =
      Enum.all?(@mana_types, fn type ->
        Map.fetch!(usable, type) >= Map.get(concrete_cost, type, 0)
      end)

    total_ok? =
      usable |> Map.values() |> Enum.sum() >= ManaCost.mana_value(concrete_cost)

    snow_needed = Map.get(concrete_cost, :S, 0)

    snow_ok? =
      if snow_needed == 0 do
        true
      else
        free_snow =
          Enum.reduce(@mana_types, 0, fn type, acc ->
            avail_after_typed = max(Map.fetch!(usable, type) - Map.get(concrete_cost, type, 0), 0)
            acc + min(Map.fetch!(snow_usable, type), avail_after_typed)
          end)

        free_snow >= snow_needed
      end

    specific_ok? and total_ok? and snow_ok?
  end

  defp concrete_payment_choices(usable, snow_usable, concrete_cost, limit) do
    specific =
      concrete_cost
      |> Map.drop([:generic, :S])
      |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
      |> Map.new()

    snow_needed = Map.get(concrete_cost, :S, 0)
    extra_needed = Map.get(concrete_cost, :generic, 0) + snow_needed

    rem_colors =
      for color <- @mana_types,
          avail = Map.get(usable, color, 0) - Map.get(specific, color, 0),
          avail > 0 do
        {color, avail, min(avail, Map.get(snow_usable, color, 0))}
      end

    extra_needed
    |> enumerate_splits(snow_needed, rem_colors, limit)
    |> Enum.map(&merge_allocations(specific, &1))
  end

  defp enumerate_splits(0, 0, _rem_colors, _limit), do: [%{}]
  defp enumerate_splits(0, _snow_need, _rem_colors, _limit), do: []
  defp enumerate_splits(_need, _snow_need, [], _limit), do: []

  defp enumerate_splits(need, snow_need, [{color, avail, snow_avail} | rest], limit) do
    max_take = min(need, avail)
    rest_capacity = Enum.reduce(rest, 0, fn {_, a, _}, acc -> acc + a end)
    rest_snow_cap = Enum.reduce(rest, 0, fn {_, _, sa}, acc -> acc + sa end)
    min_take = max(0, need - rest_capacity)

    if min_take > max_take or min(max_take, snow_avail) + rest_snow_cap < snow_need do
      []
    else
      collect_split_branches(
        max_take..min_take//-1,
        need,
        snow_need,
        color,
        snow_avail,
        rest_snow_cap,
        rest,
        limit
      )
    end
  end

  defp collect_split_branches(
         range,
         need,
         snow_need,
         color,
         snow_avail,
         rest_snow_cap,
         rest,
         limit
       ) do
    Enum.reduce_while(range, [], fn take, acc ->
      remaining_limit = limit - length(acc)
      take_snow = min(take, snow_avail)

      cond do
        remaining_limit <= 0 ->
          {:halt, acc}

        take_snow + rest_snow_cap < snow_need ->
          {:cont, acc}

        true ->
          sub =
            (need - take)
            |> enumerate_splits(max(0, snow_need - take_snow), rest, remaining_limit)
            |> Enum.map(&put_split_take(&1, color, take))

          {:cont, acc ++ sub}
      end
    end)
  end

  defp put_split_take(map, _color, 0), do: map
  defp put_split_take(map, color, take), do: Map.put(map, color, take)

  @doc false
  @spec parse_payment_allocation(term()) ::
          {:ok, map(), map()} | {:error, :invalid_mana_allocation}
  def parse_payment_allocation(allocation)
      when is_map(allocation) and not is_struct(allocation) do
    Enum.reduce_while(allocation, {:ok, %{}, %{}}, fn {k, v}, {:ok, totals, pinned} ->
      parse_payment_entry(k, v, totals, pinned)
    end)
  end

  def parse_payment_allocation(_other), do: {:error, :invalid_mana_allocation}

  defp parse_payment_entry(k, 0, totals, pinned) when k in @mana_types do
    {:cont, {:ok, totals, pinned}}
  end

  defp parse_payment_entry(k, v, totals, pinned)
       when k in @mana_types and is_integer(v) and v > 0 do
    {:cont, {:ok, Map.update(totals, k, v, &(&1 + v)), pinned}}
  end

  defp parse_payment_entry({type, restr, snow?}, 0, totals, pinned)
       when type in @mana_types and is_boolean(snow?) and
              (is_nil(restr) or is_atom(restr) or is_tuple(restr) or is_map(restr)) do
    {:cont, {:ok, totals, pinned}}
  end

  defp parse_payment_entry({type, restr, snow?} = unit_key, v, totals, pinned)
       when type in @mana_types and is_boolean(snow?) and is_integer(v) and v > 0 and
              (is_nil(restr) or is_atom(restr) or is_tuple(restr) or is_map(restr)) do
    next_totals = Map.update(totals, type, v, &(&1 + v))
    next_pinned = Map.update(pinned, unit_key, v, &(&1 + v))
    {:cont, {:ok, next_totals, next_pinned}}
  end

  defp parse_payment_entry({type, restr}, 0, totals, pinned)
       when type in @mana_types and
              (is_nil(restr) or is_atom(restr) or is_tuple(restr) or is_map(restr)) do
    {:cont, {:ok, totals, pinned}}
  end

  defp parse_payment_entry({type, restr} = unit_key, v, totals, pinned)
       when type in @mana_types and is_integer(v) and v > 0 and
              (is_nil(restr) or is_atom(restr) or is_tuple(restr) or is_map(restr)) do
    next_totals = Map.update(totals, type, v, &(&1 + v))
    next_pinned = Map.update(pinned, unit_key, v, &(&1 + v))
    {:cont, {:ok, next_totals, next_pinned}}
  end

  defp parse_payment_entry(_k, _v, _totals, _pinned) do
    {:halt, {:error, :invalid_mana_allocation}}
  end

  defp merge_pinned_units(inline_units, nil), do: {:ok, inline_units}

  defp merge_pinned_units(inline_units, prefer_units)
       when is_map(prefer_units) and not is_struct(prefer_units) do
    Enum.reduce_while(prefer_units, {:ok, inline_units}, &merge_pinned_entry/2)
  end

  defp merge_pinned_units(_inline_units, _other), do: {:error, :invalid_mana_allocation}

  defp merge_pinned_entry({{type, restr, snow?}, 0}, {:ok, acc})
       when type in @mana_types and is_boolean(snow?) do
    if valid_restriction_term?(restr) do
      {:cont, {:ok, acc}}
    else
      {:halt, {:error, :invalid_mana_allocation}}
    end
  end

  defp merge_pinned_entry({{type, restr, snow?} = key, v}, {:ok, acc})
       when type in @mana_types and is_boolean(snow?) and is_integer(v) and v > 0 do
    if valid_restriction_term?(restr) do
      {:cont, {:ok, Map.update(acc, key, v, &(&1 + v))}}
    else
      {:halt, {:error, :invalid_mana_allocation}}
    end
  end

  defp merge_pinned_entry({{type, restr}, 0}, {:ok, acc}) when type in @mana_types do
    if valid_restriction_term?(restr) do
      {:cont, {:ok, acc}}
    else
      {:halt, {:error, :invalid_mana_allocation}}
    end
  end

  defp merge_pinned_entry({{type, restr} = key, v}, {:ok, acc})
       when type in @mana_types and is_integer(v) and v > 0 do
    if valid_restriction_term?(restr) do
      {:cont, {:ok, Map.update(acc, key, v, &(&1 + v))}}
    else
      {:halt, {:error, :invalid_mana_allocation}}
    end
  end

  defp merge_pinned_entry(_entry, _acc), do: {:halt, {:error, :invalid_mana_allocation}}

  defp valid_restriction_term?(restr) do
    is_nil(restr) or is_atom(restr) or is_tuple(restr) or is_map(restr)
  end

  defp ensure_pinned_within_totals(pinned_units, _totals) when map_size(pinned_units) == 0,
    do: :ok

  defp ensure_pinned_within_totals(pinned_units, totals) do
    pinned_by_type =
      Enum.reduce(pinned_units, %{}, fn {key, amt}, acc ->
        type = elem(key, 0)
        Map.update(acc, type, amt, &(&1 + amt))
      end)

    if Enum.all?(pinned_by_type, fn {type, req} -> Map.get(totals, type, 0) >= req end) do
      :ok
    else
      {:error, :insufficient_mana}
    end
  end

  defp ensure_pinned_units_available(_pool, pinned_units, _spend_context)
       when map_size(pinned_units) == 0,
       do: :ok

  defp ensure_pinned_units_available(pool, pinned_units, spend_context) do
    restr_counts = pool |> restriction_counts() |> Map.new()
    class_counts = pool |> unit_class_counts() |> Map.new()

    individual_ok? =
      Enum.all?(pinned_units, fn
        {{_type, restr, _snow?} = unit_key, req} ->
          (is_nil(restr) or restriction_allows?(restr, spend_context)) and
            Map.get(class_counts, unit_key, 0) >= req

        {{_type, restr} = unit_key, req} ->
          (is_nil(restr) or restriction_allows?(restr, spend_context)) and
            Map.get(restr_counts, unit_key, 0) >= req
      end)

    combined_ok? =
      if individual_ok? do
        combined_by_tr =
          Enum.reduce(pinned_units, %{}, fn
            {{type, restr, _snow?}, req}, acc -> Map.update(acc, {type, restr}, req, &(&1 + req))
            {{type, restr}, req}, acc -> Map.update(acc, {type, restr}, req, &(&1 + req))
          end)

        Enum.all?(combined_by_tr, fn {tr_key, req} ->
          Map.get(restr_counts, tr_key, 0) >= req
        end)
      else
        false
      end

    if combined_ok?, do: :ok, else: {:error, :insufficient_mana}
  end

  defp group_pinned_by_type(pinned_units) when map_size(pinned_units) == 0, do: %{}

  defp group_pinned_by_type(pinned_units) do
    pinned_units
    |> Enum.group_by(
      fn {key, _amt} -> elem(key, 0) end,
      fn
        {{_type, restr, snow?}, amt} -> {restr, snow?, amt}
        {{_type, restr}, amt} -> {restr, amt}
      end
    )
    |> Map.new(fn {type, entries} ->
      # Apply exact 3-tuple pins before 2-tuple pins so snow/nonsnow units are reserved first.
      sorted =
        Enum.sort_by(entries, fn
          {restr, snow?, _amt} -> {0, is_nil(restr), restr, not snow?}
          {restr, _amt} -> {1, is_nil(restr), restr, false}
        end)

      {type, sorted}
    end)
  end

  defp normalize_allocation(allocation) do
    Enum.reduce_while(allocation, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      cond do
        k in @mana_types and v === 0 ->
          {:cont, {:ok, acc}}

        k in @mana_types and is_integer(v) and v > 0 ->
          {:cont, {:ok, Map.put(acc, k, v)}}

        true ->
          {:halt, {:error, :invalid_mana_allocation}}
      end
    end)
  end

  defp ensure_pool_covers(mana, allocation) do
    if Enum.all?(allocation, fn {type, amt} -> Map.fetch!(mana, type) >= amt end) do
      :ok
    else
      {:error, :insufficient_mana}
    end
  end

  defp ensure_any_cost_satisfied(pool, concrete_costs, allocation, pinned_units, spend_ctx) do
    alloc_total = allocation |> Map.values() |> Enum.sum()

    case Enum.filter(concrete_costs, &(ManaCost.mana_value(&1) == alloc_total)) do
      [] ->
        {:error, :mana_allocation_wrong_total}

      matching_total ->
        find_satisfying_concrete_cost(pool, matching_total, allocation, pinned_units, spend_ctx)
    end
  end

  defp find_satisfying_concrete_cost(pool, matching_total, allocation, pinned_units, spend_ctx) do
    Enum.find_value(
      matching_total,
      {:error, :mana_allocation_does_not_satisfy_cost},
      fn c_cost ->
        case concrete_cost_satisfied_with_snow(
               pool,
               c_cost,
               allocation,
               pinned_units,
               spend_ctx
             ) do
          {:ok, witness_units} -> {:ok, witness_units}
          :error -> nil
        end
      end
    )
  end

  defp concrete_cost_satisfied_with_snow(pool, concrete_cost, allocation, pinned_units, spend_ctx) do
    if concrete_cost_satisfied?(concrete_cost, allocation) do
      snow_needed = Map.get(concrete_cost, :S, 0)

      if snow_needed == 0 do
        {:ok, pinned_units}
      else
        materialize_snow_witness(pool, concrete_cost, allocation, pinned_units, spend_ctx)
      end
    else
      :error
    end
  end

  # CR 107.4h: Verifies that `allocation` + `pinned_units` can supply `concrete_cost[:S]`
  # snow-source mana units from mana types with excess (`alloc[t] > cost[t]`) and returns
  # an augmented `witness_units` map with 3-tuple `{type, restr, true}` pins guaranteeing
  # that `spend_tracked_detailed/5` spends a legal set of snow units.
  defp materialize_snow_witness(pool, concrete_cost, allocation, pinned_units, spend_ctx) do
    snow_needed = Map.get(concrete_cost, :S, 0)

    usable_classes =
      pool
      |> unit_class_counts()
      |> Enum.filter(fn {{_t, r, _snow?}, _c} ->
        is_nil(r) or restriction_allows?(r, spend_ctx)
      end)
      |> Map.new()

    {rem_classes, p3_snow, p3_non} =
      Enum.reduce(pinned_units, {usable_classes, %{}, %{}}, fn
        {{t, _r, true} = key, req}, {cls, s_acc, n_acc} ->
          {dec_map(cls, key, req), Map.update(s_acc, t, req, &(&1 + req)), n_acc}

        {{t, _r, false} = key, req}, {cls, s_acc, n_acc} ->
          {dec_map(cls, key, req), s_acc, Map.update(n_acc, t, req, &(&1 + req))}

        _, acc ->
          acc
      end)

    already_for_s =
      Enum.reduce(@mana_types, 0, fn t, acc ->
        free_t = Map.get(allocation, t, 0) - Map.get(concrete_cost, t, 0)
        acc + min(free_t, Map.get(p3_snow, t, 0))
      end)

    if already_for_s >= snow_needed do
      {:ok, pinned_units}
    else
      fill_snow_witness_deficit(
        snow_needed - already_for_s,
        concrete_cost,
        allocation,
        pinned_units,
        {rem_classes, p3_snow, p3_non}
      )
    end
  end

  defp fill_snow_witness_deficit(deficit, concrete_cost, allocation, pinned_units, state_tuple) do
    {rem_deficit, witness} =
      Enum.reduce(@mana_types, {deficit, pinned_units}, fn t, acc ->
        fill_snow_witness_for_type(t, acc, concrete_cost, allocation, state_tuple)
      end)

    if rem_deficit == 0, do: {:ok, witness}, else: :error
  end

  defp fill_snow_witness_for_type(_t, {def_left, acc_pins}, _cost, _alloc, _st)
       when def_left <= 0,
       do: {0, acc_pins}

  defp fill_snow_witness_for_type(
         t,
         {def_left, acc_pins},
         concrete_cost,
         allocation,
         {rem_classes, p3_snow, p3_non}
       ) do
    alloc_t = Map.get(allocation, t, 0)
    free_t = alloc_t - Map.get(concrete_cost, t, 0)
    already_s_t = Map.get(p3_snow, t, 0)
    already_n_t = Map.get(p3_non, t, 0)
    room_t = max(free_t - already_s_t, 0)
    rem_t = max(alloc_t - already_s_t - already_n_t, 0)
    want_t = min(def_left, min(room_t, rem_t))

    if want_t <= 0 do
      {def_left, acc_pins}
    else
      {taken_t, next_pins} =
        assign_snow_units_for_type(t, want_t, rem_t, acc_pins, rem_classes)

      {def_left - taken_t, next_pins}
    end
  end

  defp assign_snow_units_for_type(type, want, rem_total, pins, rem_classes) do
    # 1. Convert any existing 2-tuple `{type, restr}` pins into `{type, restr, true}` first.
    {taken_from_2, pins_after_2, classes_after_2} =
      convert_two_tuple_pins_to_snow(type, want, pins, rem_classes)

    # 2. Take remaining needed snow units from unpinned capacity of `type`.
    rem_pins_2_total =
      Enum.reduce(pins_after_2, 0, fn
        {{^type, _r}, amt}, acc -> acc + amt
        _, acc -> acc
      end)

    unpinned_cap = max(rem_total - taken_from_2 - rem_pins_2_total, 0)
    still_want = min(want - taken_from_2, unpinned_cap)

    if still_want <= 0 do
      {taken_from_2, pins_after_2}
    else
      {taken_unpinned, final_pins} =
        assign_unpinned_snow_units(type, still_want, pins_after_2, classes_after_2)

      {taken_from_2 + taken_unpinned, final_pins}
    end
  end

  defp convert_two_tuple_pins_to_snow(type, want, pins, rem_classes) do
    pins
    |> Enum.filter(fn
      {{^type, _r}, amt} when amt > 0 -> true
      _ -> false
    end)
    |> Enum.sort_by(fn {{_t, r}, _} -> {is_nil(r), r} end)
    |> Enum.reduce({0, pins, rem_classes}, fn {{^type, r}, req2}, {acc_t, p_acc, c_acc} ->
      take = min(want - acc_t, min(req2, Map.get(c_acc, {type, r, true}, 0)))

      if take > 0 do
        next_p =
          p_acc
          |> dec_map({type, r}, take)
          |> Map.update({type, r, true}, take, &(&1 + take))

        {acc_t + take, next_p, dec_map(c_acc, {type, r, true}, take)}
      else
        {acc_t, p_acc, c_acc}
      end
    end)
  end

  defp assign_unpinned_snow_units(type, still_want, pins_after_2, classes_after_2) do
    classes_after_2
    |> Enum.filter(fn
      {{^type, _r, true}, count} when count > 0 -> true
      _ -> false
    end)
    |> Enum.sort_by(fn {{_t, r, true}, _c} -> {is_nil(r), r} end)
    |> Enum.reduce({0, pins_after_2}, fn {{^type, r, true}, avail_s}, {acc_u, p_acc} ->
      need = still_want - acc_u
      rem_req2 = Map.get(p_acc, {type, r}, 0)
      avail_n = Map.get(classes_after_2, {type, r, false}, 0)
      max_free_s = max(avail_s + avail_n - rem_req2, 0)
      take = min(need, min(avail_s, max_free_s))

      if take > 0 do
        {acc_u + take, Map.update(p_acc, {type, r, true}, take, &(&1 + take))}
      else
        {acc_u, p_acc}
      end
    end)
  end

  defp dec_map(map, key, amt) do
    case Map.get(map, key, 0) - amt do
      n when n > 0 -> Map.put(map, key, n)
      _ -> Map.delete(map, key)
    end
  end

  defp concrete_cost_satisfied?(concrete_cost, allocation) do
    Enum.all?(@mana_types, fn type ->
      Map.get(allocation, type, 0) >= Map.get(concrete_cost, type, 0)
    end)
  end

  defp merge_allocations(a, b) do
    Map.merge(a, b, fn _k, v1, v2 -> v1 + v2 end)
  end

  @doc "Enumerates choices with repetition in the supplied mana type order."
  @spec type_combinations([mana_type()], non_neg_integer()) :: [[mana_type()]]
  def type_combinations(_items, 0), do: [[]]
  def type_combinations([], _k), do: []

  def type_combinations([head | tail] = items, k) when is_integer(k) and k > 0 do
    with_head = Enum.map(type_combinations(items, k - 1), &[head | &1])
    with_head ++ type_combinations(tail, k)
  end
end
