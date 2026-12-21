# Load one previously detected fault into this test VM without changing the checkout.
# See docs/architecture/cycle-40.md for the invocation and interpretation.
{plan, fault} =
  case System.fetch_env!("PREME_FAULT") do
    "rollback" -> {"revolt_rollback", "erase_retained_departure"}
    "counter" -> {"counter_trigger", "first_instead_of_matching"}
    "binding" -> {"binding_scope", "leak_inner_value"}
    "phase" -> {"partial_rollback", "leave_phase_return"}
    "explore" -> {"trigger_identity", "lose_explorer"}
    "recipient" -> {"effect_history", "damage_old_id"}
  end

%{source: source, edits: edits} =
  Mix.Tasks.Preme.Mutations.read_plan("scripts/vintage_#{plan}_faults.json")

{^fault, old, new} = List.keyfind(edits, fault, 0)
[_] = :binary.matches(source, old)
Code.put_compiler_option(:ignore_module_conflict, true)
modules = Code.compile_string(String.replace(source, old, new))
IO.puts("Injected #{fault} into #{Enum.map_join(modules, ", ", fn {mod, _} -> inspect(mod) end)}")
