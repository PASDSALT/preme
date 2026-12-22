defmodule Preme.Triggers.Definition do
  @moduledoc """
  CR 603.2c and 700.1. Each matcher is a predicate in a domain.
  The second component identifies what counts as one occurrence within
  an observation. State triggers and paid keyword instances have their
  own collection paths.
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
    deals_damage: {Damage, :source},
    deals_combat_damage: {Damage, :source},
    deals_combat_damage_to_player: {Damage, :hit},
    deals_combat_damage_to_creature: {Damage, :hit},
    deals_noncombat_damage_to_opponent: {Damage, :opponent_hit},
    is_dealt_damage: {Damage, :recipient},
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

  def matchers, do: Map.keys(@definitions)

  def domains,
    do: @definitions |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

  def lookup({tag, _}), do: lookup(tag)
  def lookup(matcher), do: Map.get(@definitions, matcher)

  @doc "Which units must this domain observe for the ability?"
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

  # Cycling ruling, 2017-04-18. The discard is the occurrence even
  # when its cycling cost also produced a CardCycled notification.
  def predicates(arms) do
    if :discards_card in arms, do: Enum.reject(arms, &(&1 == :cycled)), else: arms
  end

  # A single alternative cannot give the same fact incompatible units
  # or payloads. Opposite directions of a combat pair are independent.
  @conflicts [
    {Damage, :source, :hit},
    {Damage, :source, :opponent_hit},
    {Departure, :object, :sacrificer},
    {Combat, :blocker, :block_pair},
    {Combat, :blocked, :blocked_pair},
    {Combat, :attacker, :declaration}
  ]

  def validate(arms) do
    units = Enum.map(arms, &lookup/1)

    case Enum.find(@conflicts, fn {domain, a, b} ->
           {domain, a} in units and {domain, b} in units
         end) do
      nil -> :ok
      _ -> {:error, {:ambiguous_trigger_grouping, arms}}
    end
  end
end
