defmodule Preme.Combat.Attacks do
  @moduledoc """
  Snapshot-based CR 508.1 attacker eligibility and target resolution, called by
  `Preme.Combat`, `Preme.Combat.Offer`, and (via `Preme.Combat.valid_attack_targets/3`)
  `Preme.Replacements`.

  Evaluates battlefield creatures, summoning sickness (CR 302.6), `:defender`
  (CR 702.3b), and continuous `Preme.RuleEffects` restrictions/requirements
  against one consistent snapshot and hands the normalized facts to
  `Preme.Combat.AttackDeclaration.new/3`.
  """
  alias Preme.{Characteristics, GameState, RuleEffects, Zones}
  alias Preme.Combat.AttackDeclaration

  @doc """
  Builds a `Preme.Combat.AttackDeclaration` plan for `active_pid` from `state`,
  `chars_map`, and `rules`.

  Includes untapped creatures on `:battlefield` controlled by `active_pid` that
  are not summoning-sick, lack `:defender`, and pass `RuleEffects.can_attack?/2`,
  paired with their legal attack targets and any must-attack obligations.
  """
  @spec prepare(GameState.t(), term(), map(), RuleEffects.t()) :: AttackDeclaration.t()
  def prepare(state, active_pid, chars_map, rules) do
    targets = valid_attack_targets(state, active_pid, chars_map)

    facts =
      for id <- legal_attackers(state, active_pid, chars_map, rules) do
        legal = Enum.filter(targets, &RuleEffects.can_attack_target?(rules, id, &1, chars_map))

        {id, legal, RuleEffects.must_attack?(rules, id),
         RuleEffects.must_attack_players(rules, id)}
      end

    AttackDeclaration.new(facts, targets, rules.special_rules.cant_attack_alone)
  end

  defp legal_attackers(state, active_pid, chars_map, rules) do
    state
    |> Zones.ids(:battlefield)
    |> Enum.filter(fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      chars.controller_id == active_pid and
        :creature in chars.types and
        not obj.tapped? and
        not Characteristics.summoning_sick_for?(obj, chars) and
        not MapSet.member?(chars.keywords, :defender) and
        RuleEffects.can_attack?(rules, oid)
    end)
    |> Enum.sort()
  end

  @doc """
  Returns all legal attack destinations for `active_pid` (CR 506.3, CR 508.1b):
  `{:player, pid}` for each live opponent, followed by `{:object, oid}` (sorted
  by object ID) for each opponent-controlled planeswalker on `:battlefield`.
  """
  @spec valid_attack_targets(GameState.t(), term(), map()) :: list()
  def valid_attack_targets(state, active_pid, chars_map) do
    opponents =
      state
      |> GameState.active_players()
      |> Enum.reject(&(&1 == active_pid))

    opponent_set = MapSet.new(opponents)

    player_targets = Enum.map(opponents, &{:player, &1})

    pw_targets =
      state
      |> Zones.ids(:battlefield)
      |> Enum.filter(fn oid ->
        chars = Map.fetch!(chars_map, oid)
        :planeswalker in chars.types and MapSet.member?(opponent_set, chars.controller_id)
      end)
      |> Enum.sort()
      |> Enum.map(&{:object, &1})

    player_targets ++ pw_targets
  end
end
