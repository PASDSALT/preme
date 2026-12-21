# Run with plain Elixir. Loading only the rule modules keeps accidental
# dependencies on game setup, card data and engine services visible.
root = Path.expand("../..", __DIR__)

rules = ~w(
  combat/company
  combat/attack_declaration
  combat/evasion
  combat/trample
  combat/damage_assignment
  combat/damage_step
  combat/block_requirements
  layers/dependency_solver
  division
  stack/target_plan
  stack/payment_source
  stack/payment_recovery
  stack/rollback_plan
  stack/resource_plan
  mana_units
  effects/counter_plan
  effects/zone_plan
  effects/damage_plan
)

for rule <- rules do
  Code.require_file("lib/preme/#{rule}.ex", root)
end

ExUnit.start(seed: 1701)

for group <- ~w(combat layers effects stack),
    path <- Path.wildcard("#{root}/test/preme/#{group}/*_test.exs") do
  Code.require_file(path)
end
