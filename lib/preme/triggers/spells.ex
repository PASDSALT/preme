defmodule Preme.Triggers.Spells do
  @moduledoc "Observe casts, nonmana activations and target acquisition."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  # CR 602.2b / 605.3b: Only nonmana abilities have an object on the stack.
  def extract_subjects(
        :activates_nonmana_ability,
        %Events.ActivateAbility{player_id: pid, stack_object_id: oid} = event,
        _scan_state
      )
      when is_integer(oid) do
    [{{:player, pid}, event}]
  end

  # CR 601.2i / CR 702.108a: Spell cast (e.g. Prowess).
  def extract_subjects(
        :cast_spell,
        %Events.CastSpell{object_id: spell_oid} = event,
        _scan_state
      )
      when not is_nil(spell_oid) do
    [{{:object, spell_oid}, event}]
  end

  # CR 601.2c / CR 702.21a: Permanent becomes targeted (e.g. Ward).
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
