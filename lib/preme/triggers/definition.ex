defmodule Preme.Triggers.Definition do
  @moduledoc """
  Registry mapping each trigger event matcher to its `{domain, unit}` pair
  (CR 603.2c, CR 700.1).

  Each matcher is handled by a trigger domain module (`extract_subjects/3`),
  paired with an occurrence unit atom that defines what counts as a single
  occurrence within one observation. Used by `Preme.Triggers.Collection` to
  query damage and departure batches, by `Preme.Triggers.Occurrences` to
  deduplicate `{:any_of, arms}` matches, and by `Preme.IR.Validator` via
  `validate/1` to reject ambiguous disjunctions.

  State-triggered abilities (`Preme.Triggers.StateTriggers`) and paid keyword
  instances (`entry_copy_cost`, `copy_cost`, `:enlist` in
  `Preme.Triggers.Subjects`) use dedicated collection paths outside this table.
  """
  alias Preme.Triggers.{
    Damage,
    Discard,
    Departure,
    Combat,
    Counters,
    PlayerActions,
    Permanents,
    Spells
  }

  @definitions %{
    damage: {Damage, :dynamic},
    discards_card: {Discard, :card},
    cycled: {Discard, :card},
    dies: {Departure, :object},
    leaves_battlefield: {Departure, :object},
    sacrificed: {Departure, :object},
    sacrificed_batch: {Departure, :sacrificer},
    attacks: {Combat, :attacker},
    attacks_alone: {Combat, :attacker},
    attacks_with_count: {Combat, :declaration},
    blocks: {Combat, :blocker},
    becomes_blocked: {Combat, :blocked},
    blocks_creature: {Combat, :block_pair},
    becomes_blocked_by: {Combat, :blocked_pair},
    counters_put: {Counters, :permanent},
    player_counters_added: {Counters, :player_kind},
    time_counter_removed: {Counters, :removal},
    last_time_counter_removed: {Counters, :removal},
    draws_card: {PlayerActions, :draw},
    nth_card_drawn: {PlayerActions, :draw},
    life_gained: {PlayerActions, :gain},
    life_lost: {PlayerActions, :loss},
    investigate: {PlayerActions, :investigation},
    foretold: {PlayerActions, :foretell},
    step_begins: {PlayerActions, :step},
    enters_battlefield: {Permanents, :entry},
    becomes_tapped: {Permanents, :tap},
    becomes_untapped: {Permanents, :untap},
    explores: {Permanents, :explore},
    turned_face_up: {Permanents, :turn_up},
    became_plotted: {Permanents, :plot},
    cast_spell: {Spells, :cast},
    activates_nonmana_ability: {Spells, :activation},
    becomes_targeted: {Spells, :target}
  }

  @doc "Returns all registered trigger matcher tags."
  def matchers, do: Map.keys(@definitions)

  @doc "Returns the sorted list of unique trigger domain modules."
  def domains,
    do: @definitions |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

  @doc """
  Resolves a trigger matcher (atom or tagged tuple) to `{domain_module, unit}`,
  or `nil` if unregistered.

  Damage matchers (`{:damage, spec}`) compute their unit dynamically via
  `Preme.IR.DamageTrigger.unit/1` (`:hit`, `:recipient`, or `:source`).
  """
  def lookup({:damage, _} = event), do: {Damage, Preme.IR.DamageTrigger.unit(event)}
  def lookup({tag, _}), do: lookup(tag)
  def lookup(matcher), do: Map.get(@definitions, matcher)

  @doc """
  Returns the unique occurrence units that `domain` must observe for the given
  single matcher or `{:any_of, arms}` disjunction.
  """
  @spec units(term(), module()) :: [atom()]
  def units({:any_of, arms}, domain) when is_list(arms) do
    for arm <- arms, {^domain, unit} <- [lookup(arm)], uniq: true, do: unit
  end

  def units(matcher, domain) do
    case lookup(matcher) do
      {^domain, unit} -> [unit]
      _ -> []
    end
  end

  @doc """
  Normalizes `{:any_of, arms}` matchers before subject extraction.

  CR 702.29a (cycling ruling): cycling a card emits both `DiscardCard` and
  `CardCycled`, which are separate stream events. When `:discards_card` is
  present, `:cycled` is dropped so the single discard acts as the sole
  triggering occurrence.
  """
  def predicates(arms) do
    if :discards_card in arms, do: Enum.reject(arms, &(&1 == :cycled)), else: arms
  end

  # A single `{:any_of, arms}` disjunction cannot assign incompatible occurrence
  # units or payload shapes to the same event. Opposite directions of a combat
  # pair (`:block_pair` vs `:blocked_pair`) are independent and do not conflict.
  @conflicts [
    {Departure, :object, :sacrificer},
    {Combat, :blocker, :block_pair},
    {Combat, :blocked, :blocked_pair},
    {Combat, :attacker, :declaration}
  ]

  @doc """
  Validates an `{:any_of, arms}` matcher list, returning `:ok` or
  `{:error, {:ambiguous_trigger_grouping, arms}}` when arms combine multiple
  distinct damage units or any conflicting domain unit pair.
  """
  def validate(arms) do
    units = Enum.map(arms, &lookup/1)

    damage_units = for {Damage, unit} <- units, uniq: true, do: unit

    conflict? =
      Enum.any?(@conflicts, fn {domain, a, b} ->
        {domain, a} in units and {domain, b} in units
      end)

    if length(damage_units) > 1 or conflict?,
      do: {:error, {:ambiguous_trigger_grouping, arms}},
      else: :ok
  end
end
