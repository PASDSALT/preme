# Run with plain Elixir. Loading only the rule modules keeps accidental
# dependencies on game setup, card data and engine services visible.
root = Path.expand("../..", __DIR__)

{rules, _} = Code.eval_file("rule_files.exs", __DIR__)

for rule <- rules do
  Code.require_file(rule, root)
end

ExUnit.start(seed: 1701)

for group <- ~w(combat layers effects stack triggers replacements event_pipeline),
    path <- Path.wildcard("#{root}/test/preme/#{group}/*_test.exs") do
  Code.require_file(path)
end
