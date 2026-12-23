defmodule Preme.PredicateFactsTest do
  use ExUnit.Case, async: true
  alias Preme.Predicate.Match

  test "missing facts are reported even under negation" do
    Process.put(:predicate_fact_observer, self())
    assert map_size(Match.required_facts()) == 17

    for {tag, keys} <- Match.required_facts() do
      pred =
        case tag do
          :has_counter -> {:has_counter, "charge"}
          :first_spell_cast_this_turn -> {:first_spell_cast_this_turn, :any}
          :not_in_slot -> {:not_in_slot, :t1}
          :attached_to_slot -> {:attached_to_slot, :t1}
          :source_matches -> {:source_matches, :any}
          _ -> tag
        end

      Match.matches_object?(%{controller_id: :alice}, {:not, pred}, %{})

      for key <- keys do
        assert_received {:missing_fact, ^tag, ^key},
                        "predicate/match.ex must report #{tag} without #{key}"
      end
    end

    refute Match.matches_object?(%{}, {:not, :attacking}, %{attacking?: true})
    refute_received {:missing_fact, _, _}
  end
end
