defmodule Preme.SlotManifestTest do
  use ExUnit.Case, async: true

  test "manifest includes discard filter vocabulary and IR helper clauses" do
    slots = Preme.Templates.Manifest.build()["slots"]
    assert map_size(Map.fetch!(slots, "card_predicates")) == 19

    assert slots["permanent_card_types"] ==
             ~w(artifact battle creature enchantment land planeswalker)

    assert slots["choose_hand_card_nouns"] ==
             ~w(land creature artifact enchantment planeswalker permanent)

    assert map_size(Map.fetch!(slots, "discard_card_filter_types")) == 9
    assert map_size(Map.fetch!(slots, "discard_uncolored_only_phrases")) == 2
    assert map_size(Map.fetch!(slots, "discard_noncolor_phrases")) == 15

    assert map_size(slots["by_type"]["card_filter"]["closed_values"]) == 12
    assert map_size(slots["by_type"]["hand_cycling_card_filter"]["closed_values"]) == 10
    assert map_size(slots["by_type"]["hand_card_filter"]["closed_values"]) == 2
    assert map_size(slots["by_type"]["look_reveal_card_filter"]["closed_values"]) == 6
    assert map_size(slots["by_type"]["gy_unearth_filter"]["closed_values"]) == 4
    assert map_size(slots["by_type"]["gy_encore_filter"]["closed_values"]) == 2
    assert [_ | _] = slots["by_type"]["search_card_filter"]["clauses"]

    assert map_size(slots["permanent_nouns"]) == 6
    assert slots["permanent_nouns"]["permanent"] == "[]"
    assert map_size(slots["permanent_noun_compounds"]) == 3
    assert slots["choose_own_permanent_nouns"] == ~w(land creature permanent artifact enchantment)
    assert map_size(slots["by_type"]["permanent_trigger_filter"]["closed_values"]) == 3
    assert map_size(slots["by_type"]["sac_permanent_filter"]["closed_values"]) == 2
    assert map_size(slots["by_type"]["copy_permanent_filter"]["closed_values"]) == 11

    assert [_ | _] =
             Preme.Templates.Slots.__manifest_clauses__()[
               "ir_references_permanent_self_or_attached?/1"
             ]
  end
end
