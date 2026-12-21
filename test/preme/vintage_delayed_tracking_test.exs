defmodule Preme.VintageDelayedTrackingTest do
  use ExUnit.Case, async: true

  alias Preme.{Effects.VM, Engine, IR.Validator, Zones}

  @token {:create_token, :controller,
          {:custom, %{colors: [], types: [:creature], subtypes: ["Cat"], power: 1, toughness: 1},
           []}, 1, %{}}

  # Alpha-renaming a validated event variable cannot change which token
  # the delayed ability tracks. An explicitly bound nil is also an atom.
  for name <- [:tokens, :"$let_stack", :"$moved_objects", :"$illegal_vars", nil] do
    test "end step tracks the same token through #{inspect(name)}" do
      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{a: %{}, b: %{}}
        })

      name = unquote(name)

      delayed =
        {:create_delayed_trigger,
         %{
           event: {:step_begins, :end_step},
           tracked_var: name,
           tracked_zone: :battlefield,
           body: %{effect: {:tap, {:tracked, :all}}}
         }}

      effect = {:let, name, @token, delayed}
      assert :ok = Validator.validate_ability(%{kind: :spell, effect: effect})
      assert {:ok, done, _} = VM.run(state, effect, %{controller_id: :a})
      assert [id] = Zones.ids(done, :battlefield)
      assert [%{tracked_object_ids: [^id]}] = done.delayed_triggers
    end
  end
end
