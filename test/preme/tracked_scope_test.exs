defmodule Preme.TrackedScopeTest do
  use ExUnit.Case, async: true
  alias Preme.IR.Validator

  for name <- [:n, :__tracked__] do
    test "ordinary variable #{inspect(name)} has no effect on delayed scope" do
      name = unquote(name)
      valid = fn op -> Validator.validate_ability(%{kind: :spell, effect: op}) end

      assert {:error, {:invalid_tracked_subject, _, _}} =
               valid.({:let_int, name, 1, {:tap, {:tracked, :all}}})

      assert :ok = valid.({:let_objects, name, :self, {:tap, {:var, name}}})
      assert {:error, _} = valid.({:let_objects, name, :self, {:tap, {:tracked, 0}}})

      delayed =
        {:create_delayed_trigger,
         %{
           event: {:step_begins, :end_step},
           tracked_subject: :self,
           tracked_zone: :battlefield,
           body: %{effect: {:let_int, name, 1, {:tap, {:tracked, :all}}}}
         }}

      assert :ok = valid.(delayed)
    end
  end
end
