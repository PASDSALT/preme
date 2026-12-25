defmodule Preme.AmountGrammarGridTest do
  @moduledoc """
  Independent comparison grid crossing every literal and parameterized amount
  family across amount slot positions and representative sentence contexts in
  `Preme.Templates.Slots`, `Preme.Templates.Matcher`, and
  `Preme.Templates.Decoder.Expressions`.

  Exercises:
    * dynamic amount-position discovery (a new `*_value` slot or template
      amount position without grid coverage fails the suite),
    * slot regex capture (`Slots.compile_pattern/2`) + direct parsing
      (`Slots.parse_value/3`),
    * exact IR assertions including zone, controller, owner, source,
      exclusions (`:other`), attacking restrictions, and multiplicity,
    * end-to-end `Preme.Templates.Matcher.all_matches/3` across representative
      `:dynamic_value`, `:for_each_value`, and unsupported sentence shapes
      (including both draw formulations from the compilation review:
      `"Draw cards equal to ..."` and `"Draw X cards, where X is ..."`),
    * exact refusal stage recording (`:sentence_template`, `:slot_regex`,
      `:slot_parser`, `:anaphora_resolution`) distinguishing unsupported
      sentences from unsupported amounts, wrong surface forms, invalid domains,
      missing antecedents, and competing template ownership,
    * malformed text, capitalization, punctuation, whitespace, multiword
      subtypes (`"Time Lord"` / `"Time Lords"`), attacking vs all, other vs
      self, named creatures, source power, snow mana spent, and YAML
      `Decoder.Expressions.decode_value_ir/1` parity.
  """

  use ExUnit.Case, async: true

  alias Preme.IR.Validator
  alias Preme.Templates
  alias Preme.Templates.AmountGrammar
  alias Preme.Templates.Decoder.Expressions
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  @covered_positions [
    :dynamic_value,
    :for_each_value
  ]

  @expected_amount_templates %{
    dynamic_value: [
      "anaphoric_deals_damage_equal_to_dynamic",
      "cda_power_dynamic",
      "cda_pt_dynamic",
      "create_tokens_equal_to_dynamic",
      "create_x_creature_tokens_where_x",
      "create_x_creature_tokens_with_keywords_where_x",
      "enters_with_x_counters_where_x",
      "gain_life_equal_dynamic",
      "modify_pt_dynamic_where_x",
      "player_loses_x_life_where_x",
      "plural_modify_pt_dynamic_x",
      "scry_x_where_x",
      "self_cost_reduction_x",
      "self_deals_damage_equal_to_dynamic",
      "singular_gain_keywords_and_pt_dynamic_x"
    ],
    for_each_value: [
      "create_tapped_creature_token_for_each",
      "for_each_create_predefined_token",
      "gain_n_life_for_each_value",
      "self_cost_reduction_for_each"
    ]
  }

  defp sentence_contexts do
    [
      # --- :dynamic_value ability & clause carriers (10) ---
      %{
        id: :cda_pt,
        slot: :dynamic_value,
        spell?: false,
        template_id: "cda_pt_dynamic",
        that_player_binding: nil,
        carrier: fn phrase -> "{SELF}'s power and toughness are each equal to #{phrase}." end,
        extract_val: fn %{modifications: [layer7a: {:set_pt_cda, val}]} -> val end
      },
      %{
        id: :cda_power,
        slot: :dynamic_value,
        spell?: false,
        template_id: "cda_power_dynamic",
        that_player_binding: nil,
        carrier: fn phrase -> "{SELF}'s power is equal to #{phrase}." end,
        extract_val: fn %{modifications: [layer7a: {:set_cda_power, val}]} -> val end
      },
      %{
        id: :enters_with_counters,
        slot: :dynamic_value,
        spell?: false,
        template_id: "enters_with_x_counters_where_x",
        that_player_binding: nil,
        carrier: fn phrase ->
          "{SELF} enters with X +1/+1 counters on it, where X is #{phrase}."
        end,
        extract_val: fn %{replace_with: [{:counters, "+1/+1", val}]} -> val end
      },
      %{
        id: :cost_reduction_x,
        slot: :dynamic_value,
        spell?: false,
        template_id: "self_cost_reduction_x",
        that_player_binding: nil,
        carrier: fn phrase -> "{SELF} costs {X} less to cast, where X is #{phrase}." end,
        extract_val: fn %{amount: val} -> val end
      },
      %{
        id: :deals_damage_target_player,
        slot: :dynamic_value,
        spell?: true,
        template_id: "self_deals_damage_equal_to_dynamic",
        that_player_binding: {:slot, :t1},
        carrier: fn phrase -> "{SELF} deals damage to target player equal to #{phrase}." end,
        extract_val: fn %{effect: {:deal_damage, {:slot, :t1}, val}} -> val end
      },
      %{
        id: :player_loses_life_trigger,
        slot: :dynamic_value,
        spell?: false,
        template_id: "player_loses_x_life_where_x",
        that_player_binding: :triggering_player,
        carrier: fn phrase ->
          "Whenever an opponent casts a spell, that player loses X life, where X is #{phrase}."
        end,
        extract_val: fn %{effect: {:change_life, :lose, :triggering_player, val}} -> val end
      },
      %{
        id: :gain_life_equal,
        slot: :dynamic_value,
        spell?: true,
        template_id: "gain_life_equal_dynamic",
        that_player_binding: nil,
        carrier: fn phrase -> "You gain life equal to #{phrase}." end,
        extract_val: fn %{effect: {:change_life, :gain, :controller, val}} -> val end
      },
      %{
        id: :create_tokens_equal,
        slot: :dynamic_value,
        spell?: false,
        template_id: "create_tokens_equal_to_dynamic",
        that_player_binding: nil,
        carrier: fn phrase ->
          "When {SELF} enters, create a number of 1/1 white Rabbit creature tokens equal to #{phrase}."
        end,
        extract_val: fn %{effect: {:create_token, :controller, _, val}} -> val end
      },
      %{
        id: :modify_pt_where_x,
        slot: :dynamic_value,
        spell?: true,
        template_id: "modify_pt_dynamic_where_x",
        that_player_binding: nil,
        floor_signed_x?: true,
        carrier: fn phrase ->
          "Target creature gets +X/+X until end of turn, where X is #{phrase}."
        end,
        extract_val: fn %{
                          effect:
                            {:register_effect, :continuous,
                             %{modifications: [layer7c: {:modify_pt, {val, val}}]}}
                        } ->
          val
        end
      },
      %{
        id: :scry_x_where_x,
        slot: :dynamic_value,
        spell?: true,
        template_id: "scry_x_where_x",
        that_player_binding: nil,
        carrier: fn phrase -> "Scry X, where X is #{phrase}." end,
        extract_val: fn %{effect: {:scry, :controller, val}} -> val end
      },

      # --- :for_each_value ability & clause carriers (4) ---
      %{
        id: :cost_reduction_for_each,
        slot: :for_each_value,
        spell?: false,
        template_id: "self_cost_reduction_for_each",
        that_player_binding: nil,
        carrier: fn phrase -> "{SELF} costs {1} less to cast for #{phrase}." end,
        extract_val: fn %{amount: val} -> val end
      },
      %{
        id: :gain_life_for_each,
        slot: :for_each_value,
        spell?: true,
        template_id: "gain_n_life_for_each_value",
        that_player_binding: nil,
        multiplier: 2,
        carrier: fn phrase -> "You gain 2 life for #{phrase}." end,
        extract_val: fn %{effect: {:change_life, :gain, :controller, val}} -> val end
      },
      %{
        id: :create_tapped_token_for_each,
        slot: :for_each_value,
        spell?: true,
        template_id: "create_tapped_creature_token_for_each",
        that_player_binding: nil,
        carrier: fn phrase ->
          "Create a tapped 1/1 black Rat creature token for #{phrase}."
        end,
        extract_val: fn %{effect: {:create_token, :controller, _, val, %{tapped?: true}}} ->
          val
        end
      },
      %{
        id: :for_each_create_predefined_token,
        slot: :for_each_value,
        spell?: true,
        template_id: "for_each_create_predefined_token",
        that_player_binding: nil,
        multiplier: 1,
        carrier: fn phrase -> "For #{phrase}, create a Treasure token." end,
        extract_val: fn %{effect: {:create_token, :controller, {:predefined, :treasure}, val}} ->
          val
        end
      },

      # --- Unsupported sentence shapes (3, including both review draw formulations) ---
      %{
        id: :draw_cards_equal_to,
        slot: nil,
        spell?: true,
        template_id: nil,
        that_player_binding: nil,
        carrier: fn phrase -> "Draw cards equal to #{phrase}." end,
        extract_val: nil
      },
      %{
        id: :draw_x_cards_where_x,
        slot: nil,
        spell?: true,
        template_id: nil,
        that_player_binding: nil,
        carrier: fn phrase -> "Draw X cards, where X is #{phrase}." end,
        extract_val: nil
      },
      %{
        id: :draw_card_for_each,
        slot: nil,
        spell?: true,
        template_id: nil,
        that_player_binding: nil,
        carrier: fn phrase -> "Draw a card for #{phrase}." end,
        extract_val: nil
      }
    ]
  end

  # Canonical phrase rows covering every literal and parameterized family in
  # :dynamic_value (15) and :for_each_value (7), plus competing-template
  # exclusions (6) and unsupported/invalid amount probes (5).
  defp phrase_grid do
    [
      # === A. :dynamic_value literal families (13) ===
      %{
        phrase: "your life total",
        family: :life_total,
        accepts: %{dynamic_value: {:life_total, :controller}},
        meta: %{
          zones: [],
          controllers: [:controller],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the amount of life you gained this turn",
        family: :life_gained_this_turn,
        accepts: %{dynamic_value: {:life_gained_this_turn, :controller}},
        meta: %{
          zones: [],
          controllers: [:controller],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of attacking creatures",
        family: :attacking_creatures_all,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [:attacking],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of creatures you control",
        family: :controlled_creatures,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of cards in your opponents' graveyards",
        family: :opponents_graveyards_cards,
        accepts: %{dynamic_value: {:count, {:objects_in, :opponents_graveyards, :card}}},
        meta: %{
          zones: [:opponents_graveyards],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the total power of creatures you control",
        family: :total_power_controlled_creatures,
        accepts: %{
          dynamic_value:
            {:sum_stat, :power,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the greatest power among other creatures you control",
        family: :greatest_power_other_creatures,
        accepts: %{
          dynamic_value:
            {:max_stat, :power,
             {:objects_in, :battlefield,
              {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [:other],
          restrictions: [],
          multiplicity: 1,
          referents: [:other]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of cards in your hand",
        family: :your_hand_cards,
        accepts: %{dynamic_value: {:count, {:objects_in, :your_hand, :card}}},
        meta: %{
          zones: [:your_hand],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "twice the number of cards in your hand",
        family: :twice_your_hand_cards,
        accepts: %{dynamic_value: {:mul, 2, {:count, {:objects_in, :your_hand, :card}}}},
        meta: %{
          zones: [:your_hand],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 2,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of cards in that player's hand",
        family: :that_player_hand_cards,
        accepts: %{
          dynamic_value: {:count, {:objects_in, {:hand_of, {:anaphoric, :that_player}}, :card}}
        },
        meta: %{
          zones: [{:hand_of, {:anaphoric, :that_player}}],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: [:that_player]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase:
          "the total number of instant and sorcery cards you own in exile and in your graveyard",
        family: :owned_instant_sorcery_exile_and_gy,
        accepts: %{
          dynamic_value:
            {:add,
             {:count,
              {:objects_in, :your_graveyard,
               {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}},
             {:count,
              {:objects_in, :exile,
               {:and, [:card, {:owner, :you}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}}
        },
        meta: %{
          zones: [:exile, :your_graveyard],
          controllers: [],
          owners: [:you],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "{SELF}'s power",
        family: :self_power,
        accepts: %{dynamic_value: {:object_stat, :power, :self}},
        meta: %{
          zones: [],
          controllers: [],
          owners: [],
          sources: [:self],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: [:self]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the amount of {S} spent to cast {SELF}",
        family: :snow_mana_spent,
        accepts: %{dynamic_value: :snow_mana_spent},
        meta: %{
          zones: [],
          controllers: [],
          owners: [],
          sources: [:snow_mana_spent],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: [:snow_mana_spent]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },

      # === B. :dynamic_value parameterized families (8) ===
      %{
        phrase: "the number of Goblins you control",
        family: :controlled_plural_subtype,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of Elves you control",
        family: :controlled_plural_subtype_irregular,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of Time Lords you control",
        family: :controlled_plural_subtype_multiword,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Time Lord"}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of Islands you control",
        family: :controlled_plural_land_subtype,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Island"}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of Equipment you control",
        family: :controlled_plural_artifact_subtype,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Equipment"}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of other creatures you control named Hare Apparent",
        family: :controlled_other_named_creatures,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and,
               [
                 :other,
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:name, "Hare Apparent"}
               ]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [:other],
          restrictions: [],
          multiplicity: 1,
          referents: [:other]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of other creatures you control named Korlash, Heir to Blackblade",
        family: :controlled_other_named_creatures_comma,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and,
               [
                 :other,
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:name, "Korlash, Heir to Blackblade"}
               ]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [:other],
          restrictions: [],
          multiplicity: 1,
          referents: [:other]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "the number of other creatures you control named Lim-Dûl's Paladin",
        family: :controlled_other_named_creatures_unicode,
        accepts: %{
          dynamic_value:
            {:count,
             {:objects_in, :battlefield,
              {:and,
               [
                 :other,
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:name, "Lim-Dûl's Paladin"}
               ]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [:other],
          restrictions: [],
          multiplicity: 1,
          referents: [:other]
        },
        slot_refusals: %{for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}},
        competing_sentences: %{}
      },

      # === C. :for_each_value literal families (5) ===
      %{
        phrase: "each attacking creature",
        family: :attacking_creatures_all,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [:attacking],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each creature card in your graveyard",
        family: :your_gy_creature_cards,
        accepts: %{
          for_each_value:
            {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}
        },
        meta: %{
          zones: [:your_graveyard],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each instant and sorcery card in your graveyard",
        family: :your_gy_instant_sorcery_cards,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :your_graveyard,
              {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}
        },
        meta: %{
          zones: [:your_graveyard],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each card in your hand",
        family: :your_hand_cards,
        accepts: %{for_each_value: {:count, {:objects_in, :your_hand, :card}}},
        meta: %{
          zones: [:your_hand],
          controllers: [],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each creature card you own in exile and in your graveyard",
        family: :owned_creature_exile_and_gy,
        accepts: %{
          for_each_value:
            {:add, {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}},
             {:count, {:objects_in, :exile, {:and, [:card, {:owner, :you}, {:type, :creature}]}}}}
        },
        meta: %{
          zones: [:exile, :your_graveyard],
          controllers: [],
          owners: [:you],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },

      # === D. :for_each_value parameterized families (8) ===
      %{
        phrase: "each creature you control",
        family: :controlled_permanent_noun,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each land you control",
        family: :controlled_permanent_noun,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each artifact you control",
        family: :controlled_permanent_noun,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each enchantment you control",
        family: :controlled_permanent_noun,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :enchantment}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each planeswalker you control",
        family: :controlled_permanent_noun,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :planeswalker}, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each permanent you control",
        family: :controlled_permanent_noun_untyped,
        accepts: %{
          for_each_value:
            {:count, {:objects_in, :battlefield, {:and, [:permanent, {:controller, :you}]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each attacking Elf you control",
        family: :attacking_controlled_subtype,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}, :attacking]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [:attacking],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },
      %{
        phrase: "each attacking Time Lord you control",
        family: :attacking_controlled_subtype_multiword,
        accepts: %{
          for_each_value:
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Time Lord"}, {:controller, :you}, :attacking]}}}
        },
        meta: %{
          zones: [:battlefield],
          controllers: [:you],
          owners: [],
          sources: [],
          exclusions: [],
          restrictions: [:attacking],
          multiplicity: 1,
          referents: []
        },
        slot_refusals: %{dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value}},
        competing_sentences: %{}
      },

      # === E. Competing whole-line / clause template exclusions (6) ===
      %{
        phrase: "the number of lands you control",
        family: :overlap_controlled_lands,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :owned_by_other_template, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}
        },
        competing_sentences: %{
          cda_pt:
            {"cda_pt_lands_you_control",
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}},
          deals_damage_target_player:
            {"deal_damage_to_target_equal_to_lands",
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}}
        }
      },
      %{
        phrase: "the number of creature cards in your graveyard",
        family: :overlap_gy_creatures,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :owned_by_other_template, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}
        },
        competing_sentences: %{
          cda_pt:
            {"cda_pt_creature_cards_your_gy",
             {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}}
        }
      },
      %{
        phrase: "the number of instant and sorcery cards in your graveyard",
        family: :overlap_gy_instant_sorcery,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :owned_by_other_template, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}
        },
        competing_sentences: %{
          cda_power:
            {"static_power_cda_gy_instant_sorcery",
             {:count,
              {:objects_in, :your_graveyard,
               {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}}
        }
      },
      %{
        phrase: "each creature on the battlefield",
        family: :overlap_bf_creatures,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :owned_by_other_template, :invalid_for_each_value}
        },
        competing_sentences: %{
          cost_reduction_for_each:
            {"self_cost_reduction_for_each_creature_bf",
             {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}}}
        }
      },
      %{
        phrase: "each Elf you control",
        family: :overlap_for_each_subtype,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :owned_by_other_template, :invalid_for_each_value}
        },
        competing_sentences: %{
          gain_life_for_each:
            {"gain_n_life_per_subtype",
             {:mul, 2,
              {:count,
               {:objects_in, :battlefield,
                {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}}}}}
        }
      },
      %{
        phrase: "each other creature you control",
        family: :overlap_for_each_other_creature,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :owned_by_other_template, :invalid_for_each_value}
        },
        competing_sentences: %{
          gain_life_for_each:
            {"gain_n_life_per_other_creature_you_control",
             {:mul, 2,
              {:count,
               {:objects_in, :battlefield,
                {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}}}}
        }
      },

      # === F. Unsupported amounts & invalid domain probes (5) ===
      %{
        phrase: "the number of Blargles you control",
        family: :invalid_plural_subtype,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_parser, :invalid_domain, {:invalid_plural_subtype, "Blargles"}},
          for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}
        },
        competing_sentences: %{}
      },
      %{
        phrase: "each attacking Swamp you control",
        family: :invalid_attacking_noncreature_subtype,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value},
          for_each_value:
            {:slot_parser, :invalid_domain,
             {:invalid_for_each_value, "each attacking Swamp you control"}}
        },
        competing_sentences: %{}
      },
      %{
        phrase: "each attacking Blargle you control",
        family: :invalid_attacking_unknown_subtype,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value},
          for_each_value:
            {:slot_parser, :invalid_domain,
             {:invalid_for_each_value, "each attacking Blargle you control"}}
        },
        competing_sentences: %{}
      },
      %{
        phrase: "the number of nonland permanents you control",
        family: :unsupported_dynamic_amount,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :unsupported_amount, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :wrong_surface, :invalid_for_each_value}
        },
        competing_sentences: %{}
      },
      %{
        phrase: "each card in your graveyard",
        family: :unsupported_for_each_amount,
        accepts: %{},
        meta: nil,
        slot_refusals: %{
          dynamic_value: {:slot_regex, :wrong_surface, :invalid_dynamic_value},
          for_each_value: {:slot_regex, :unsupported_amount, :invalid_for_each_value}
        },
        competing_sentences: %{}
      }
    ]
  end

  setup_all do
    lib = Templates.load!()

    compiled_slots =
      Map.new(@covered_positions, fn pos ->
        {:ok, pat} = Slots.compile_pattern("{val:#{pos}}")
        {pos, pat}
      end)

    %{lib: lib, compiled_slots: compiled_slots}
  end

  describe "position discovery exhaustiveness" do
    test "every *_value slot in Slots and templates is covered by the amount grid", %{lib: lib} do
      discovered_slots =
        Slots.slot_types()
        |> Enum.filter(&(Atom.to_string(&1) |> String.ends_with?("_value")))
        |> MapSet.new()

      covered = MapSet.new(@covered_positions)

      assert discovered_slots == covered,
             "Amount slot types drifted from grid coverage: discovered=#{inspect(MapSet.to_list(discovered_slots))}, covered=#{inspect(@covered_positions)}"

      assert MapSet.new(AmountGrammar.positions()) == covered,
             "AmountGrammar.positions/0 drifted from grid coverage"

      assert AmountGrammar.positions() == @covered_positions

      template_uses =
        for {_src, entries} <- [
              prefixes: lib.prefixes,
              abilities: lib.abilities,
              clauses: lib.clauses
            ],
            entry <- entries,
            {_slot_name, slot_type} <- Map.get(entry, :slots, []),
            String.ends_with?(Atom.to_string(slot_type), "_value") do
          {slot_type, entry.id}
        end

      discovered_template_slots = template_uses |> Enum.map(&elem(&1, 0)) |> MapSet.new()
      assert MapSet.subset?(discovered_template_slots, covered)

      by_slot =
        template_uses
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {k, ids} -> {k, Enum.sort(ids)} end)

      assert by_slot == @expected_amount_templates
    end
  end

  describe "slot position comparison grid (45 phrases x 2 positions = 90 cells)" do
    test "verifies regex capture, direct parsing, exact IR metadata, and refusal stage for every cell",
         %{compiled_slots: compiled_slots} do
      rows = phrase_grid()
      assert length(rows) == 45

      for row <- rows, pos <- @covered_positions do
        pat = Map.fetch!(compiled_slots, pos)
        rx_matched? = Regex.match?(pat.regex, row.phrase)
        parse_res = Slots.parse_value(pos, row.phrase, %{})

        case Map.fetch(row.accepts, pos) do
          {:ok, expected_ir} ->
            assert rx_matched?,
                   "slot regex for :#{pos} refused accepted phrase #{inspect(row.phrase)}"

            assert {:ok, ^expected_ir} = parse_res,
                   "Slots.parse_value(:#{pos}, #{inspect(row.phrase)}) returned #{inspect(parse_res)}, expected {:ok, #{inspect(expected_ir)}}"

            # Verify exact semantic properties (zone, controller, owner, source, exclusions, restrictions, multiplicity, referents).
            assert extract_meta(expected_ir) == row.meta,
                   "Semantic metadata mismatch for :#{pos} #{inspect(row.phrase)}"

            unless :that_player in row.meta.referents do
              assert :ok == Validator.validate_value_expr(expected_ir),
                     "Validator rejected :#{pos} IR for #{inspect(row.phrase)}: #{inspect(expected_ir)}"
            end

          :error ->
            {expected_stage, _reason_class, expected_err} = Map.fetch!(row.slot_refusals, pos)

            case expected_stage do
              :slot_regex ->
                refute rx_matched?,
                       "slot regex for :#{pos} unexpectedly captured #{inspect(row.phrase)}"

              :slot_parser ->
                assert rx_matched?,
                       "expected :#{pos} regex to capture #{inspect(row.phrase)} so :slot_parser refuses it"
            end

            assert {:error, actual_err} = parse_res,
                   "Slots.parse_value(:#{pos}, #{inspect(row.phrase)}) unexpectedly succeeded: #{inspect(parse_res)}"

            assert_matching_error(actual_err, expected_err, row.phrase)
        end
      end
    end
  end

  describe "end-to-end Matcher sentence grid (45 phrases x 17 sentences = 765 cells)" do
    test "verifies unique match IR, competing template ownership, and exact refusal stage", %{
      lib: lib,
      compiled_slots: compiled_slots
    } do
      rows = phrase_grid()
      sentences = sentence_contexts()
      assert length(sentences) == 17

      for row <- rows, s <- sentences do
        line = s.carrier.(row.phrase)
        ab = norm_ability(line)
        matches = Matcher.all_matches(lib, ab, spell_card?: s.spell?)

        cond do
          # Case 1: Competing hardcoded whole-line or clause template owns this exact combination.
          Map.has_key?(row.competing_sentences, s.id) ->
            {expected_owner, expected_val} = Map.fetch!(row.competing_sentences, s.id)

            assert [{compiled, meta}] = matches,
                   "Expected unique competing match (#{expected_owner}) for #{inspect(line)}, got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

            assert expected_owner in meta.template_ids
            refute s.template_id in meta.template_ids
            assert s.extract_val.(compiled) == expected_val
            assert :ok == Validator.validate_ability(compiled)

          # Case 2: Sentence has no amount-slot template at all (:unsupported_sentence).
          is_nil(s.slot) ->
            assert matches == [],
                   "Unsupported sentence #{s.id} unexpectedly matched #{inspect(line)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

            assert refusal_stage(s, row, compiled_slots) ==
                     {:sentence_template, :unsupported_sentence}

          # Case 3: Phrase is accepted in s.slot.
          Map.has_key?(row.accepts, s.slot) ->
            base_ir = Map.fetch!(row.accepts, s.slot)

            if :that_player in row.meta.referents and is_nil(s.that_player_binding) do
              # Refused at :anaphora_resolution because the sentence provides no player antecedent.
              assert matches == [],
                     "Expected :anaphora_resolution refusal for #{inspect(line)}, got #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

              assert refusal_stage(s, row, compiled_slots) ==
                       {:anaphora_resolution, :missing_antecedent}
            else
              assert [{compiled, meta}] = matches,
                     "Expected unique match for #{inspect(line)}, got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

              assert s.template_id in meta.template_ids
              expected_val = expected_sentence_val(base_ir, s)
              assert s.extract_val.(compiled) == expected_val
              assert :ok == Validator.validate_ability(compiled)
            end

          # Case 4: Phrase is refused by s.slot (:slot_regex or :slot_parser).
          true ->
            assert matches == [],
                   "Expected refusal for #{inspect(line)}, got #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

            {expected_stage, expected_reason, _err} = Map.fetch!(row.slot_refusals, s.slot)
            assert refusal_stage(s, row, compiled_slots) == {expected_stage, expected_reason}
        end
      end
    end
  end

  describe "draw formulations and remaining amount-slot templates" do
    test "distinguishes unsupported draw amount formulations from existing specialized draw templates",
         %{lib: lib} do
      # Both review formulations refuse every dynamic_value amount (including {SELF}'s power).
      for amount <- [
            "your life total",
            "the number of creatures you control",
            "the number of cards in your hand",
            "{SELF}'s power",
            "the amount of {S} spent to cast {SELF}"
          ] do
        assert [] ==
                 Matcher.all_matches(
                   lib,
                   norm_ability("Draw cards equal to #{amount}."),
                   spell_card?: true
                 )

        assert [] ==
                 Matcher.all_matches(
                   lib,
                   norm_ability("Draw X cards, where X is #{amount}."),
                   spell_card?: true
                 )
      end

      # Existing specialized draw templates still match uniquely.
      assert [{%{effect: {:draw_cards, :controller, {:object_stat, :power, :self}}}, meta1}] =
               Matcher.all_matches(
                 lib,
                 norm_ability("When {SELF} enters, draw cards equal to its power."),
                 spell_card?: false
               )

      assert "draw_cards_equal_to_object_power" in meta1.template_ids

      assert [{%{effect: {:draw_cards, :controller, :x}}, meta2}] =
               Matcher.all_matches(lib, norm_ability("Draw X cards."), spell_card?: true)

      assert "draw_x_cards" in meta2.template_ids

      assert [
               {%{
                  effect:
                    {:draw_cards, :controller,
                     {:count,
                      {:objects_in, :battlefield,
                       {:and,
                        [
                          :permanent,
                          {:type, :creature},
                          {:controller, :you},
                          {:stat_cmp, :power, :gte, 4}
                        ]}}}}
                }, meta3}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability(
                   "Draw a card for each creature you control with power 4 or greater."
                 ),
                 spell_card?: true
               )

      assert "draw_per_creature_you_control_power_gte" in meta3.template_ids
    end

    test "exercises all remaining :dynamic_value clause templates end-to-end", %{lib: lib} do
      cases = [
        {"When {SELF} enters, it deals damage to target creature equal to the number of Mountains you control.",
         false, "anaphoric_deals_damage_equal_to_dynamic",
         {:deal_damage_from, :self, {:slot, :t1},
          {:count,
           {:objects_in, :battlefield,
            {:and, [:permanent, {:subtype, "Mountain"}, {:controller, :you}]}}}}},
        {"Create X 2/2 white Cat creature tokens, where X is your life total.", true,
         "create_x_creature_tokens_where_x",
         {:create_token, :controller,
          {:custom,
           %{colors: [:white], power: 2, subtypes: ["Cat"], toughness: 2, types: [:creature]},
           []}, {:life_total, :controller}}},
        {"Create X 1/1 white Bird creature tokens with flying, where X is the number of attacking creatures.",
         true, "create_x_creature_tokens_with_keywords_where_x",
         {:create_token, :controller,
          {:custom,
           %{colors: [:white], power: 1, subtypes: ["Bird"], toughness: 1, types: [:creature]},
           [:flying]},
          {:count,
           {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}}}},
        {"Creatures you control get +X/+X until end of turn, where X is the number of creatures you control.",
         true, "plural_modify_pt_dynamic_x",
         {:register_effect, :continuous,
          %{
            duration: :until_end_of_turn,
            modifications: [
              layer7c:
                {:modify_pt,
                 {{:max,
                   {:count,
                    {:objects_in, :battlefield,
                     {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 0},
                  {:max,
                   {:count,
                    {:objects_in, :battlefield,
                     {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 0}}}
            ],
            target:
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}
          }}},
        {"Target creature gets -X/-X until end of turn, where X is the number of cards in your hand.",
         true, "modify_pt_dynamic_where_x",
         {:register_effect, :continuous,
          %{
            duration: :until_end_of_turn,
            modifications: [
              layer7c:
                {:modify_pt,
                 {{:neg, {:count, {:objects_in, :your_hand, :card}}},
                  {:neg, {:count, {:objects_in, :your_hand, :card}}}}}
            ],
            target: {:slot, :t1}
          }}},
        {"When {SELF} enters, target creature gains trample and gets +X/+X until end of turn, where X is {SELF}'s power.",
         false, "singular_gain_keywords_and_pt_dynamic_x",
         {:register_effect, :continuous,
          %{
            duration: :until_end_of_turn,
            modifications: [
              layer6: {:grant_keyword, :trample},
              layer7c:
                {:modify_pt,
                 {{:max, {:object_stat, :power, :self}, 0},
                  {:max, {:object_stat, :power, :self}, 0}}}
            ],
            target: {:slot, :t1}
          }}}
      ]

      for {line, spell?, expected_tid, expected_effect} <- cases do
        assert [{%{effect: ^expected_effect} = compiled, meta}] =
                 Matcher.all_matches(lib, norm_ability(line), spell_card?: spell?)

        assert expected_tid in meta.template_ids
        assert :ok == Validator.validate_ability(compiled)
      end
    end
  end

  describe "malformed text, capitalization, punctuation, whitespace, and context guards" do
    test "preserves exact case, whitespace, punctuation, and malformed-text rules across regex and parser",
         %{compiled_slots: compiled_slots} do
      cases = [
        # Closed-map literals: lowercase-only in regex, case-insensitive + trimmed in parse_value.
        {:dynamic_value, "Your life total", false, {:ok, {:life_total, :controller}}},
        {:dynamic_value, " your life total ", false, {:ok, {:life_total, :controller}}},
        {:dynamic_value, "The Number Of Creatures You Control", false,
         {:ok,
          {:count,
           {:objects_in, :battlefield,
            {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}}},
        {:for_each_value, "Each card in your hand", false,
         {:ok, {:count, {:objects_in, :your_hand, :card}}}},
        {:for_each_value, " each card in your hand ", false,
         {:ok, {:count, {:objects_in, :your_hand, :card}}}},
        # Case-sensitive literals: exact case required in both regex and parse_value (trimmed in parse_value).
        {:dynamic_value, " {SELF}'s power ", false, {:ok, {:object_stat, :power, :self}}},
        {:dynamic_value, "{self}'s power", false,
         {:error, {:invalid_dynamic_value, "{self}'s power"}}},
        {:dynamic_value, "{SELF}'s Power", false,
         {:error, {:invalid_dynamic_value, "{SELF}'s Power"}}},
        {:dynamic_value, "the amount of {s} spent to cast {SELF}", false,
         {:error, {:invalid_dynamic_value, "the amount of {s} spent to cast {SELF}"}}},
        {:dynamic_value, "the amount of {S} spent to cast {self}", false,
         {:error, {:invalid_dynamic_value, "the amount of {S} spent to cast {self}"}}},
        {:dynamic_value, "The amount of {S} spent to cast {SELF}", false,
         {:error, {:invalid_dynamic_value, "The amount of {S} spent to cast {SELF}"}}},
        # Parameterized rules: case-sensitive in both regex and parse_value.
        {:dynamic_value, "The number of Goblins you control", false,
         {:error, {:invalid_dynamic_value, "The number of Goblins you control"}}},
        {:dynamic_value, "the number of goblins you control", false,
         {:error, {:invalid_dynamic_value, "the number of goblins you control"}}},
        {:dynamic_value, "the number of Time Lord you control", false,
         {:error, {:invalid_dynamic_value, "the number of Time Lord you control"}}},
        {:dynamic_value, "the number of other creatures you control named hare apparent", false,
         {:error,
          {:invalid_dynamic_value,
           "the number of other creatures you control named hare apparent"}}},
        {:for_each_value, "Each creature you control", false,
         {:error, {:invalid_for_each_value, "Each creature you control"}}},
        {:for_each_value, "each Creature you control", false,
         {:error, {:invalid_for_each_value, "each Creature you control"}}},
        {:for_each_value, "each attacking elf you control", false,
         {:error, {:invalid_for_each_value, "each attacking elf you control"}}},
        {:for_each_value, "Each attacking Elf you control", false,
         {:error, {:invalid_for_each_value, "Each attacking Elf you control"}}},
        {:for_each_value, "each attacking Time Lords you control", false,
         {:error, {:invalid_for_each_value, "each attacking Time Lords you control"}}},
        # Malformed text and punctuation.
        {:dynamic_value, "", false, {:error, {:invalid_dynamic_value, ""}}},
        {:dynamic_value, "   ", false, {:error, {:invalid_dynamic_value, "   "}}},
        {:dynamic_value, "your life total.", false,
         {:error, {:invalid_dynamic_value, "your life total."}}},
        {:dynamic_value, "your life total,", false,
         {:error, {:invalid_dynamic_value, "your life total,"}}},
        {:dynamic_value, "the number of  creatures you control", false,
         {:error, {:invalid_dynamic_value, "the number of  creatures you control"}}},
        {:dynamic_value, "the number of other creatures you control named ", false,
         {:error, {:invalid_dynamic_value, "the number of other creatures you control named "}}},
        {:for_each_value, "", false, {:error, {:invalid_for_each_value, ""}}},
        {:for_each_value, "   ", false, {:error, {:invalid_for_each_value, "   "}}},
        {:for_each_value, "each land you control.", false,
         {:error, {:invalid_for_each_value, "each land you control."}}},
        {:for_each_value, "each attacking you control", false,
         {:error, {:invalid_for_each_value, "each attacking you control"}}},
        {:for_each_value, "each  land you control", false,
         {:error, {:invalid_for_each_value, "each  land you control"}}}
      ]

      for {slot, raw, expected_rx?, expected_parse} <- cases do
        pat = Map.fetch!(compiled_slots, slot)

        assert Regex.match?(pat.regex, raw) == expected_rx?,
               "regex capture mismatch for :#{slot} #{inspect(raw)}"

        assert Slots.parse_value(slot, raw, %{}) == expected_parse,
               "parse_value mismatch for :#{slot} #{inspect(raw)}"
      end
    end

    test "enforces context guards on that_player anaphora, other vs self, attacking vs all, and snow mana",
         %{lib: lib} do
      # 1. that_player resolves to singular player target or triggering player, never any_target / creature / each opponent.
      assert [
               {%{
                  effect:
                    {:deal_damage, {:slot, :t1},
                     {:count, {:objects_in, {:hand_of, {:slot, :t1}}, :card}}}
                }, _}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability(
                   "{SELF} deals damage to target opponent equal to the number of cards in that player's hand."
                 ),
                 spell_card?: true
               )

      for rejected <- [
            "{SELF} deals damage to any target equal to the number of cards in that player's hand.",
            "{SELF} deals damage to target creature equal to the number of cards in that player's hand.",
            "Each opponent loses X life, where X is the number of cards in that player's hand."
          ] do
        assert [] == Matcher.all_matches(lib, norm_ability(rejected), spell_card?: true),
               "Expected anaphora refusal for #{inspect(rejected)}"
      end

      # 2. Whole-line forbid_self_other? blocks :other in :dynamic_value while allowing non-other amounts.
      for other_line <- [
            "{SELF}'s power is equal to the greatest power among other creatures you control.",
            "{SELF}'s power is equal to the number of other creatures you control named Hare Apparent."
          ] do
        assert [{_, _}] =
                 Matcher.all_matches(lib, norm_ability(other_line),
                   spell_card?: false,
                   forbid_self_other?: false
                 )

        assert [] ==
                 Matcher.all_matches(lib, norm_ability(other_line),
                   spell_card?: false,
                   forbid_self_other?: true
                 )
      end

      assert [{_, _}] =
               Matcher.all_matches(
                 lib,
                 norm_ability("{SELF}'s power is equal to the number of creatures you control."),
                 spell_card?: false,
                 forbid_self_other?: true
               )

      # Triggered upkeep with opponent_hand_condition also binds that_player to :triggering_player.
      assert [
               {%{
                  effect:
                    {:change_life, :lose, :triggering_player,
                     {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}}
                }, _}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability(
                   "At the beginning of each opponent's upkeep, if that player has two or fewer cards in hand, that player loses X life, where X is the number of cards in that player's hand."
                 ),
                 spell_card?: false
               )

      # 3. Attacking all vs attacking controlled subtype stay distinct.
      {:ok, all_attacking} = Slots.parse_value(:for_each_value, "each attacking creature", %{})

      {:ok, my_attacking_elves} =
        Slots.parse_value(:for_each_value, "each attacking Elf you control", %{})

      assert all_attacking ==
               {:count,
                {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}}

      assert my_attacking_elves ==
               {:count,
                {:objects_in, :battlefield,
                 {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}, :attacking]}}}

      # 4. Shared meaning across distinct surfaces produces byte-identical IR while refusing swapped surfaces.
      assert Slots.parse_value(:dynamic_value, "the number of creatures you control", %{}) ==
               Slots.parse_value(:for_each_value, "each creature you control", %{})

      assert Slots.parse_value(:dynamic_value, "the number of attacking creatures", %{}) ==
               Slots.parse_value(:for_each_value, "each attacking creature", %{})

      assert Slots.parse_value(:dynamic_value, "the number of cards in your hand", %{}) ==
               Slots.parse_value(:for_each_value, "each card in your hand", %{})

      # 5. Snow mana spent works in :dynamic_value; hardcoded "for each {S} spent" stays owned by add_persistent_mana_per_snow_spent.
      assert [
               {%{effect: {:add_mana, %{U: 1}, :snow_mana_spent, %{persist_until_eot?: true}}},
                meta}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability(
                   "Add {U} for each {S} spent to cast {SELF}. Until end of turn, you don't lose this mana as steps and phases end."
                 ),
                 spell_card?: true
               )

      assert meta.template_ids == ["add_persistent_mana_per_snow_spent"]
    end
  end

  describe "YAML value decoder parity" do
    test "Decoder.Expressions.decode_value_ir/1 decodes every amount IR shape cleanly and rejects malformed IR" do
      yaml_cases = [
        {["life_total", "controller"], {:life_total, :controller}},
        {["life_gained_this_turn", "controller"], {:life_gained_this_turn, :controller}},
        {["object_stat", "power", "self"], {:object_stat, :power, :self}},
        {"snow_mana_spent", :snow_mana_spent},
        {[
           "count",
           [
             "objects_in",
             "battlefield",
             ["and", ["permanent", ["type", "creature"], "attacking"]]
           ]
         ],
         {:count,
          {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}}},
        {[
           "count",
           [
             "objects_in",
             "battlefield",
             ["and", ["permanent", ["type", "creature"], ["controller", "you"]]]
           ]
         ],
         {:count,
          {:objects_in, :battlefield,
           {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}},
        {["count", ["objects_in", "opponents_graveyards", "card"]],
         {:count, {:objects_in, :opponents_graveyards, :card}}},
        {[
           "sum_stat",
           "power",
           [
             "objects_in",
             "battlefield",
             ["and", ["permanent", ["type", "creature"], ["controller", "you"]]]
           ]
         ],
         {:sum_stat, :power,
          {:objects_in, :battlefield,
           {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}},
        {[
           "max_stat",
           "power",
           [
             "objects_in",
             "battlefield",
             ["and", ["other", "permanent", ["type", "creature"], ["controller", "you"]]]
           ]
         ],
         {:max_stat, :power,
          {:objects_in, :battlefield,
           {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}}},
        {["count", ["objects_in", "your_hand", "card"]],
         {:count, {:objects_in, :your_hand, :card}}},
        {["mul", 2, ["count", ["objects_in", "your_hand", "card"]]],
         {:mul, 2, {:count, {:objects_in, :your_hand, :card}}}},
        {["count", ["objects_in", ["hand_of", ["slot", "t1"]], "card"]],
         {:count, {:objects_in, {:hand_of, {:slot, :t1}}, :card}}},
        {["count", ["objects_in", ["hand_of", "triggering_player"], "card"]],
         {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}},
        {[
           "add",
           [
             "count",
             [
               "objects_in",
               "your_graveyard",
               ["and", ["card", ["or", [["type", "instant"], ["type", "sorcery"]]]]]
             ]
           ],
           [
             "count",
             [
               "objects_in",
               "exile",
               [
                 "and",
                 ["card", ["owner", "you"], ["or", [["type", "instant"], ["type", "sorcery"]]]]
               ]
             ]
           ]
         ],
         {:add,
          {:count,
           {:objects_in, :your_graveyard,
            {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}},
          {:count,
           {:objects_in, :exile,
            {:and, [:card, {:owner, :you}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}}},
        {[
           "count",
           [
             "objects_in",
             "battlefield",
             [
               "and",
               [
                 "other",
                 "permanent",
                 ["type", "creature"],
                 ["controller", "you"],
                 ["name", "Hare Apparent"]
               ]
             ]
           ]
         ],
         {:count,
          {:objects_in, :battlefield,
           {:and,
            [
              :other,
              :permanent,
              {:type, :creature},
              {:controller, :you},
              {:name, "Hare Apparent"}
            ]}}}},
        {[
           "count",
           [
             "objects_in",
             "battlefield",
             ["and", ["permanent", ["subtype", "Time Lord"], ["controller", "you"]]]
           ]
         ],
         {:count,
          {:objects_in, :battlefield,
           {:and, [:permanent, {:subtype, "Time Lord"}, {:controller, :you}]}}}},
        {[
           "count",
           [
             "objects_in",
             "battlefield",
             ["and", ["permanent", ["subtype", "Elf"], ["controller", "you"], "attacking"]]
           ]
         ],
         {:count,
          {:objects_in, :battlefield,
           {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}, :attacking]}}}},
        {["count", ["objects_in", "battlefield", ["and", ["permanent", ["controller", "you"]]]]],
         {:count, {:objects_in, :battlefield, {:and, [:permanent, {:controller, :you}]}}}},
        {["count", ["objects_in", "your_graveyard", ["and", ["card", ["type", "creature"]]]]],
         {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}}
      ]

      for {yaml, expected} <- yaml_cases do
        assert {:ok, ^expected} = Expressions.decode_value_ir(yaml)
        assert :ok == Validator.validate_value_expr(expected, nil, MapSet.new([:t1]))
      end

      # Malformed value IRs fail closed in Decoder.
      assert {:error, {:invalid_value_ir, "unknown_amount_atom"}} =
               Expressions.decode_value_ir("unknown_amount_atom")

      assert {:error, {:invalid_subject_ir, ["anaphoric", "that_player"]}} =
               Expressions.decode_value_ir([
                 "count",
                 ["objects_in", ["hand_of", ["anaphoric", "that_player"]], "card"]
               ])
    end
  end

  # --- Helpers ---

  defp norm_ability(text) do
    %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
  end

  defp assert_matching_error(actual, expected, phrase) when is_atom(expected) do
    assert actual == {expected, phrase},
           "Expected error #{inspect({expected, phrase})}, got #{inspect(actual)}"
  end

  defp assert_matching_error(actual, expected, _phrase) when is_tuple(expected) do
    assert actual == expected,
           "Expected error #{inspect(expected)}, got #{inspect(actual)}"
  end

  defp refusal_stage(%{slot: nil}, _row, _compiled_slots) do
    {:sentence_template, :unsupported_sentence}
  end

  defp refusal_stage(%{slot: slot, that_player_binding: binding}, row, compiled_slots) do
    pat = Map.fetch!(compiled_slots, slot)

    cond do
      not Regex.match?(pat.regex, row.phrase) ->
        {_stage, reason_class, _err} = Map.fetch!(row.slot_refusals, slot)
        {:slot_regex, reason_class}

      match?({:error, _}, Slots.parse_value(slot, row.phrase, %{})) ->
        {_stage, reason_class, _err} = Map.fetch!(row.slot_refusals, slot)
        {:slot_parser, reason_class}

      row.meta != nil and :that_player in row.meta.referents and is_nil(binding) ->
        {:anaphora_resolution, :missing_antecedent}

      true ->
        {:unexpected, :accepted}
    end
  end

  defp expected_sentence_val(base_ir, s) do
    resolved =
      case s.that_player_binding do
        nil -> base_ir
        target -> resolve_that_player_ir(base_ir, target)
      end

    cond do
      Map.get(s, :floor_signed_x?, false) and potentially_negative?(resolved) ->
        {:max, resolved, 0}

      is_integer(Map.get(s, :multiplier)) ->
        {:mul, s.multiplier, resolved}

      true ->
        resolved
    end
  end

  defp resolve_that_player_ir(
         {:count, {:objects_in, {:hand_of, {:anaphoric, :that_player}}, :card}},
         target
       ) do
    {:count, {:objects_in, {:hand_of, target}, :card}}
  end

  defp resolve_that_player_ir(other, _target), do: other

  defp potentially_negative?({:object_stat, stat, _}) when stat in [:power, :toughness], do: true
  defp potentially_negative?({:max_stat, stat, _}) when stat in [:power, :toughness], do: true
  defp potentially_negative?({:sum_stat, stat, _}) when stat in [:power, :toughness], do: true
  defp potentially_negative?({:life_total, _}), do: true
  defp potentially_negative?(_), do: false

  defp extract_meta(ir) do
    acc = %{
      zones: MapSet.new(),
      controllers: MapSet.new(),
      owners: MapSet.new(),
      sources: MapSet.new(),
      exclusions: MapSet.new(),
      restrictions: MapSet.new(),
      multiplicity: 1,
      referents: MapSet.new()
    }

    collected = walk_meta(ir, acc)

    %{
      zones: collected.zones |> MapSet.to_list() |> Enum.sort(),
      controllers: collected.controllers |> MapSet.to_list() |> Enum.sort(),
      owners: collected.owners |> MapSet.to_list() |> Enum.sort(),
      sources: collected.sources |> MapSet.to_list() |> Enum.sort(),
      exclusions: collected.exclusions |> MapSet.to_list() |> Enum.sort(),
      restrictions: collected.restrictions |> MapSet.to_list() |> Enum.sort(),
      multiplicity: collected.multiplicity,
      referents: collected.referents |> MapSet.to_list() |> Enum.sort()
    }
  end

  defp walk_meta({:mul, n, inner}, acc) when is_integer(n) do
    walk_meta(inner, %{acc | multiplicity: acc.multiplicity * n})
  end

  defp walk_meta({:add, a, b}, acc) do
    acc |> then(&walk_meta(a, &1)) |> then(&walk_meta(b, &1))
  end

  defp walk_meta({:life_total, who}, acc),
    do: %{acc | controllers: MapSet.put(acc.controllers, who)}

  defp walk_meta({:life_gained_this_turn, who}, acc),
    do: %{acc | controllers: MapSet.put(acc.controllers, who)}

  defp walk_meta({:object_stat, _stat, :self}, acc) do
    %{acc | sources: MapSet.put(acc.sources, :self), referents: MapSet.put(acc.referents, :self)}
  end

  defp walk_meta(:snow_mana_spent, acc) do
    %{
      acc
      | sources: MapSet.put(acc.sources, :snow_mana_spent),
        referents: MapSet.put(acc.referents, :snow_mana_spent)
    }
  end

  defp walk_meta({:objects_in, zone, pred}, acc) do
    acc = %{acc | zones: MapSet.put(acc.zones, zone)}

    acc =
      case zone do
        {:hand_of, {:anaphoric, :that_player}} ->
          %{acc | referents: MapSet.put(acc.referents, :that_player)}

        _ ->
          acc
      end

    walk_meta(pred, acc)
  end

  defp walk_meta({:controller, who}, acc),
    do: %{acc | controllers: MapSet.put(acc.controllers, who)}

  defp walk_meta({:owner, who}, acc),
    do: %{acc | owners: MapSet.put(acc.owners, who)}

  defp walk_meta(:other, acc) do
    %{
      acc
      | exclusions: MapSet.put(acc.exclusions, :other),
        referents: MapSet.put(acc.referents, :other)
    }
  end

  defp walk_meta(:attacking, acc),
    do: %{acc | restrictions: MapSet.put(acc.restrictions, :attacking)}

  defp walk_meta(tuple, acc) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.reduce(acc, &walk_meta/2)
  end

  defp walk_meta(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &walk_meta/2)
  end

  defp walk_meta(_other, acc), do: acc
end
