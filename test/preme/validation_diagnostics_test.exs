defmodule Preme.ValidationDiagnosticsTest do
  use ExUnit.Case, async: true
  alias Preme.Templates

  test "a rejected template preserves the validator error only for that line" do
    template = %{
      id: "bad",
      kind: :spell,
      slots: [],
      compiled: %{regex: ~r/^Diagnostic probe\.$/, slots: []},
      ir: %{kind: :spell, effect: {:unimplemented_probe, 1}}
    }

    library = %{Templates.load!() | abilities: [template]}
    card = %{name: "Probe", types: [:sorcery]}

    assert {:unsupported, {:invalid_ability, 1, "Diagnostic probe.", reason}} =
             Templates.compile("Diagnostic probe.", card, library)

    assert inspect(reason) =~ "unimplemented_probe"

    assert {:unsupported, {:unmatched_ability, 1, _}} =
             Templates.compile("Unknown probe.", card, library)
  end
end
