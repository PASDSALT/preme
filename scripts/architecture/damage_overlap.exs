# MIX_ENV=test mix run scripts/architecture/damage_overlap.exs
# Grouping is a property of the definition, independent of future hit counts.
alias Preme.IR.Validator

for total <- [{:damage, {:either, :any}}, {:damage, {:combat, :any}}],
    recipient <- [{:damage, {:combat, :player}}, {:damage, {:combat, :creature}}],
    arms <- [[total, recipient], [recipient, total]] do
  ability = %{
    kind: :triggered,
    id: :watch,
    line: 1,
    event: {:any_of, arms},
    filter: :self,
    effect: {:change_life, :gain, :controller, :triggering_damage_amount}
  }

  {:error, {:ambiguous_trigger_grouping, ^arms}} = Validator.validate_ability(ability)
  IO.inspect({arms, :ambiguous_trigger_grouping}, width: 120)
end
