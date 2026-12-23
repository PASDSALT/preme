defmodule Preme.Triggers.Spells do
  @moduledoc """
  Spell-casting, nonmana activation, and target-acquisition trigger domain
  (CR 601.2c, CR 601.2i, CR 602.2b, CR 605.3b, CR 702.21a, CR 702.108a).

  Registered in `Preme.Triggers.Definition` and invoked by
  `Preme.Triggers.Occurrences.select/3` to extract `{subject_ref, event}` pairs
  for `Preme.Events.ActivateAbility`, `Preme.Events.CastSpell`, and
  `Preme.Events.BecomesTargeted`.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  @doc """
  Extracts spell, activation, and targeting trigger occurrences for `matcher`
  from `event`.

  Supports `:activates_nonmana_ability` (requiring an integer `stack_object_id`,
  since mana abilities do not use the stack), `:cast_spell`, and
  `:becomes_targeted` (for targeted objects).
  """
  # CR 602.2b / CR 605.3b: Only nonmana abilities put an object on the stack.
  def extract_subjects(
        :activates_nonmana_ability,
        %Events.ActivateAbility{player_id: pid, stack_object_id: oid} = event,
        _scan_state
      )
      when is_integer(oid) do
    [{{:player, pid}, event}]
  end

  # CR 601.2i / CR 702.108a: Spell cast (for example, prowess).
  def extract_subjects(
        :cast_spell,
        %Events.CastSpell{object_id: spell_oid} = event,
        _scan_state
      )
      when not is_nil(spell_oid) do
    [{{:object, spell_oid}, event}]
  end

  # CR 601.2c / CR 702.21a: Permanent becomes targeted (for example, ward).
  def extract_subjects(
        :becomes_targeted,
        %Events.BecomesTargeted{target_ref: {:object, target_oid}} = event,
        _scan_state
      )
      when not is_nil(target_oid) do
    [{{:object, target_oid}, event}]
  end

  def extract_subjects(_, _, _), do: []
end
