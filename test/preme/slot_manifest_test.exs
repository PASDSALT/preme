defmodule Preme.SlotManifestTest do
  use ExUnit.Case, async: true

  test "manifest includes discard filter vocabulary and IR helper clauses" do
    slots = Preme.Templates.Manifest.build()["slots"]
    assert map_size(Map.fetch!(slots, "discard_card_filter_types")) > 0

    assert [_ | _] =
             Preme.Templates.Slots.__manifest_clauses__()[
               "ir_references_permanent_self_or_attached?/1"
             ]
  end
end
