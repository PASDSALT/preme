defmodule Preme.PredicateFactsTest do
  use ExUnit.Case, async: true
  alias Preme.Predicate.Match

  test "missing facts are reported even under negation" do
    Process.put(:predicate_fact_observer, self())
    assert map_size(Match.required_facts()) == 22

    for {tag, keys} <- Match.required_facts() do
      pred =
        case tag do
          :mana_value_eq_x -> {:mana_value_eq, :x}
          :mana_value_cmp_x -> {:mana_value_cmp, :lte, :x}
          :mana_value_cmp_power -> {:mana_value_cmp, :lte, {:source_stat, :power}}
          :chosen_subtype -> {:subtype, {:chosen, :creature_type}}
          :chosen_color -> {:color, {:chosen, :color}}
          :has_counter -> {:has_counter, "charge"}
          :first_spell_cast_this_turn -> {:first_spell_cast_this_turn, :any}
          :not_in_slot -> {:not_in_slot, :t1}
          :attached_to_slot -> {:attached_to_slot, :t1}
          :source_matches -> {:source_matches, :any}
          _ -> tag
        end

      Match.matches_object?(
        %{controller_id: :alice, mana_value: 1, colors: [], subtypes: []},
        {:not, pred},
        %{}
      )

      for key <- keys do
        assert_received {:missing_fact, ^tag, ^key},
                        "predicate/match.ex must report #{tag} without #{key}"
      end
    end

    refute Match.matches_object?(%{}, {:not, :attacking}, %{attacking?: true})
    refute_received {:missing_fact, _, _}
  end
end
