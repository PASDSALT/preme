# Source of truth for the standalone suite and dependency checks. Load dependencies first.
~w(
  combat/company
  combat/attack_declaration
  combat/evasion
  combat/trample
  combat/damage_assignment
  combat/damage_step
  combat/block_requirements
  layers/dependency_solver
  division
  target_spec
  mode_spec
  stack/target_plan
  stack/cast_choice
  stack/payment_source
  stack/payment_recovery
  stack/rollback_plan
  stack/object_dependencies
  stack/resource_plan
  mana_units
  effects/counter_plan
  effects/zone_plan
  effects/damage_plan
  triggers/damage_batch
)
|> Enum.map(&"lib/preme/#{&1}.ex")
