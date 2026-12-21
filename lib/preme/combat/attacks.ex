defmodule Preme.Combat.Attacks do
  @moduledoc "Resolve the active player's attack restrictions against one live snapshot."
  alias Preme.{Characteristics, GameState, RuleEffects, Zones}
  alias Preme.Combat.AttackDeclaration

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

  # CR 506.3 / CR 508.1b: Opponents and planeswalkers controlled by opponents.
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
