defmodule Preme.Templates.AmountGrammar do
  @moduledoc """
  Single shared grammar and position-contract registry for amount slots in the
  PREME template compiler (`:dynamic_value` and `:for_each_value`).

  Follows the domain-contract pattern of `Preme.Templates.SubjectGrammar` and
  `Preme.Templates.ConditionGrammar`:

    * Each amount position (`positions/0`) declares one explicit contract in
      `@position_contracts` naming its surface style, allowed semantic
      categories, allowed referents, explicit overlap exclusions protecting
      competing whole-line/clause templates, error tag, sample IR, and
      sentence forms.
    * Each semantic amount is declared once in `@rules` with its category,
      referents, explicit per-position surface specs, and shared IR
      constructor. Distinct surfaces such as `"each creature you control"` and
      `"the number of creatures you control"` share one meaning without making
      those wordings interchangeable across sentences.
    * Both slot regex fragments (`regex_fragment/1`) and anchored parsers
      (`parse/2`) derive from the same rule definitions, preventing
      regex/parser drift.
    * Parsing evaluates all enabled rules for a position without an
      order-dependent fallback chain; if more than one rule matches, `parse/2`
      fails loudly with `{:error, {:ambiguous_amount, pos, rule_ids, raw}}`,
      and any referent outside `contract.allowed_referents` is rejected.
  """

  alias Preme.Subtypes
  alias Preme.Templates.CreatureTypes

  use Preme.Templates.ClauseRecorder,
    prefixes: ["parse_", "build_", "rule_pattern", "match_"],
    functions: [
      :parse,
      :parse_with_rules,
      :regex_fragment,
      :contract_for_position,
      :sample_value,
      :extract_referents
    ]

  @positions [
    :dynamic_value,
    :for_each_value
  ]

  @permanent_noun_map %{
    "artifact" => {:type, :artifact},
    "creature" => {:type, :creature},
    "enchantment" => {:type, :enchantment},
    "land" => {:type, :land},
    "planeswalker" => {:type, :planeswalker},
    "permanent" => nil
  }

  # Kept in sync with `Preme.Templates.Slots` (`:proper_name`) while keeping
  # `Slots -> AmountGrammar` strictly acyclic.
  @proper_name_word "[\\p{Lu}][\\p{L}'’-]*"
  @proper_name_part @proper_name_word <>
                      "(?: (?:(?:of|the|and|in|on|to|for|from|a|an|at|by) )*" <>
                      @proper_name_word <> ")*"
  @proper_name_frag @proper_name_part <> "(?:, (?:the )?" <> @proper_name_part <> ")?"

  @plural_subtype_frag "Time Lords|[A-Z][A-Za-z'’-]*"
  @singular_subtype_frag "Time Lord|[A-Z][A-Za-z'’-]*"
  @permanent_noun_frag "artifact|creature|enchantment|land|planeswalker|permanent"

  @instant_or_sorcery_pred {:or, [{:type, :instant}, {:type, :sorcery}]}

  @position_contracts %{
    dynamic_value: %{
      surface_style: :noun_phrase,
      allowed_categories: [
        :player_life,
        :battlefield_count,
        :battlefield_stat,
        :hand_count,
        :graveyard_count,
        :exile_and_graveyard_count,
        :source_stat,
        :cast_mana
      ],
      allowed_referents: [:self, :other, :that_player, :snow_mana_spent],
      error_tag: :invalid_dynamic_value,
      sample: {:life_total, :controller},
      sentence_forms: [
        "{SELF} costs {X} less to cast, where X is {val:dynamic_value}.",
        "{SELF}'s power and toughness are each equal to {val:dynamic_value}.",
        "{SELF} enters with X {k:counter_kind} counters on it, where X is {val:dynamic_value}.",
        "{SELF}'s power is equal to {val:dynamic_value}.",
        "Create X {spec:creature_token_spec} creature tokens, where X is {val:dynamic_value}.",
        "{who:player_singular_subject} loses X life, where X is {val:dynamic_value}.",
        "Create a number of {spec:creature_token_spec} creature tokens equal to {val:dynamic_value}.",
        "{target:plural_object_subject} get +X/+X {dur:duration}, where X is {val:dynamic_value}.",
        "{target:object_subject} gains {kws:keyword_list} and gets +X/+X {dur:duration}, where X is {val:dynamic_value}.",
        "{source:anaphoric_subject} deals damage to {target:damage_subject} equal to {val:dynamic_value}.",
        "{SELF} deals damage to {target:damage_subject} equal to {val:dynamic_value}.",
        "{target:object_subject} gets {pt:signed_x_pt_mod} {dur:duration}, where X is {val:dynamic_value}.",
        "{who:player_plural_subject} gain life equal to {val:dynamic_value}.",
        "Create X {spec:creature_token_spec} creature tokens with {kws:keyword_list}, where X is {val:dynamic_value}.",
        "Scry X, where X is {val:dynamic_value}."
      ],
      overlap_exclusions: %{
        controlled_lands: %{
          templates: ["cda_pt_lands_you_control", "deal_damage_to_target_equal_to_lands"],
          reason:
            "Dedicated CDA and damage templates own 'the number of lands you control'; widening controlled_permanent_type in dynamic_value to lands without retiring them would double-match."
        },
        your_gy_creature_cards: %{
          templates: ["cda_pt_creature_cards_your_gy"],
          reason:
            "Dedicated CDA template owns 'the number of creature cards in your graveyard'; enabling this rule in dynamic_value without retiring it would double-match cda_pt_dynamic."
        },
        your_gy_instant_sorcery_cards: %{
          templates: ["static_power_cda_gy_instant_sorcery"],
          reason:
            "Dedicated power CDA template owns 'the number of instant and sorcery cards in your graveyard'; enabling this rule in dynamic_value without retiring it would double-match cda_power_dynamic."
        }
      }
    },
    for_each_value: %{
      surface_style: :for_each_phrase,
      allowed_categories: [
        :battlefield_count,
        :hand_count,
        :graveyard_count,
        :exile_and_graveyard_count
      ],
      allowed_referents: [],
      error_tag: :invalid_for_each_value,
      sample: {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}},
      sentence_forms: [
        "{SELF} costs {1} less to cast for {val:for_each_value}.",
        "Create a tapped {spec:creature_token_spec} creature token for {val:for_each_value}.",
        "{who:player_plural_subject} gain {n:pos_number} life for {val:for_each_value}.",
        "For {val:for_each_value}, create {count:singular_one} {token:predefined_token} token."
      ],
      overlap_exclusions: %{
        battlefield_creatures: %{
          templates: ["self_cost_reduction_for_each_creature_bf"],
          reason:
            "Dedicated cost-reduction template owns 'for each creature on the battlefield'; enabling it in for_each_value without retiring it would double-match self_cost_reduction_for_each."
        },
        controlled_plural_subtype: %{
          templates: ["gain_n_life_per_subtype"],
          reason:
            "Dedicated life-gain template owns 'for each {st:permanent_subtype} you control'; enabling subtype counting in for_each_value without retiring it would double-match gain_n_life_for_each_value."
        },
        controlled_other_creatures: %{
          templates: ["gain_n_life_per_other_creature_you_control"],
          reason:
            "Dedicated life-gain template owns 'for each other creature you control'; enabling it in for_each_value without retiring it would double-match gain_n_life_for_each_value."
        }
      }
    }
  }

  # Canonical semantic amount rules (19). Each rule declares its semantic
  # meaning once and lists explicit per-position surfaces.
  @rules [
    %{
      id: :your_life_total,
      category: :player_life,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "your life total",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :life_gained_this_turn,
      category: :player_life,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the amount of life you gained this turn",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :attacking_creatures,
      category: :battlefield_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the number of attacking creatures",
          case_insensitive?: true,
          closed_table?: true
        },
        for_each_value: %{
          kind: :literal,
          text: "each attacking creature",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :controlled_permanent_type,
      category: :battlefield_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the number of creatures you control",
          noun: "creature",
          case_insensitive?: true,
          closed_table?: true
        },
        for_each_value: %{
          kind: :parameterized,
          sample_phrase: "each creature you control"
        }
      }
    },
    %{
      id: :opponents_graveyards_cards,
      category: :graveyard_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the number of cards in your opponents' graveyards",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :total_power_controlled_creatures,
      category: :battlefield_stat,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the total power of creatures you control",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :greatest_power_other_creatures,
      category: :battlefield_stat,
      referents: [:other],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the greatest power among other creatures you control",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :your_hand_cards,
      category: :hand_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the number of cards in your hand",
          case_insensitive?: true,
          closed_table?: true
        },
        for_each_value: %{
          kind: :literal,
          text: "each card in your hand",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :twice_your_hand_cards,
      category: :hand_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "twice the number of cards in your hand",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :that_player_hand_cards,
      category: :hand_count,
      referents: [:that_player],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the number of cards in that player's hand",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :owned_instant_sorcery_exile_and_gy,
      category: :exile_and_graveyard_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text:
            "the total number of instant and sorcery cards you own in exile and in your graveyard",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :owned_creature_exile_and_gy,
      category: :exile_and_graveyard_count,
      referents: [],
      surfaces: %{
        for_each_value: %{
          kind: :literal,
          text: "each creature card you own in exile and in your graveyard",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :your_gy_creature_cards,
      category: :graveyard_count,
      referents: [],
      surfaces: %{
        for_each_value: %{
          kind: :literal,
          text: "each creature card in your graveyard",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :your_gy_instant_sorcery_cards,
      category: :graveyard_count,
      referents: [],
      surfaces: %{
        for_each_value: %{
          kind: :literal,
          text: "each instant and sorcery card in your graveyard",
          case_insensitive?: true,
          closed_table?: true
        }
      }
    },
    %{
      id: :self_power,
      category: :source_stat,
      referents: [:self],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "{SELF}'s power",
          case_insensitive?: false,
          closed_table?: false
        }
      }
    },
    %{
      id: :snow_mana_spent,
      category: :cast_mana,
      referents: [:snow_mana_spent],
      surfaces: %{
        dynamic_value: %{
          kind: :literal,
          text: "the amount of {S} spent to cast {SELF}",
          case_insensitive?: false,
          closed_table?: false
        }
      }
    },
    %{
      id: :controlled_other_named_creatures,
      category: :battlefield_count,
      referents: [:other],
      surfaces: %{
        dynamic_value: %{
          kind: :parameterized,
          sample_phrase: "the number of other creatures you control named Proper Name"
        }
      }
    },
    %{
      id: :controlled_plural_subtype,
      category: :battlefield_count,
      referents: [],
      surfaces: %{
        dynamic_value: %{
          kind: :parameterized,
          sample_phrase: "the number of Goblins you control"
        }
      }
    },
    %{
      id: :attacking_controlled_subtype,
      category: :battlefield_count,
      referents: [],
      surfaces: %{
        for_each_value: %{
          kind: :parameterized,
          sample_phrase: "each attacking Elf you control"
        }
      }
    }
  ]

  # --- Public Contract & Introspection API ---

  @doc "Returns the closed list of amount slot positions managed by `AmountGrammar`."
  @spec positions() :: [atom()]
  def positions, do: @positions

  @doc "Returns `true` iff `pos` is a registered amount position."
  @spec position?(term()) :: boolean()
  def position?(pos), do: Map.has_key?(@position_contracts, pos)

  @doc "Returns the contract map for amount position `pos`."
  @spec contract_for_position(atom()) ::
          {:ok, map()} | {:error, {:unknown_amount_position, term()}}
  def contract_for_position(pos) do
    case Map.fetch(@position_contracts, pos) do
      {:ok, contract} -> {:ok, contract}
      :error -> {:error, {:unknown_amount_position, pos}}
    end
  end

  @doc "Returns the contract map for `pos`, raising `ArgumentError` if unknown."
  @spec contract_for_position!(atom()) :: map()
  def contract_for_position!(pos) do
    case contract_for_position(pos) do
      {:ok, contract} -> contract
      {:error, _} -> raise ArgumentError, "unknown amount position: #{inspect(pos)}"
    end
  end

  @doc "Returns all canonical amount rules."
  @spec rules() :: [map()]
  def rules, do: @rules

  @doc "Returns `{rule, surface}` pairs enabled for amount position `pos`."
  @spec rules_for_position(atom()) :: [{map(), map()}]
  def rules_for_position(pos) do
    _ = contract_for_position!(pos)

    for r <- @rules, Map.has_key?(r.surfaces, pos) do
      {r, Map.fetch!(r.surfaces, pos)}
    end
  end

  @doc "Returns the static sample IR value for `pos` (used by `Slots.sample_value/2`)."
  @spec sample_value(atom()) :: term()
  def sample_value(pos), do: contract_for_position!(pos).sample

  @doc "Returns the singular permanent noun map used by `:controlled_permanent_type`."
  @spec permanent_nouns() :: %{optional(String.t()) => term()}
  def permanent_nouns, do: @permanent_noun_map

  @doc "Returns the proper-name regex fragment used by `:controlled_other_named_creatures`."
  @spec proper_name_fragment() :: String.t()
  def proper_name_fragment, do: @proper_name_frag

  @doc """
  Returns the closed-table literal lookup map for `pos` (preserving the public
  `Slots.manifest_tables/0` shape for `:dynamic_value` and `:for_each_value`).
  """
  @spec closed_literals(atom()) :: %{optional(String.t()) => term()}
  def closed_literals(pos) do
    _ = contract_for_position!(pos)

    for {rule, %{kind: :literal, closed_table?: true, text: text} = surface} <-
          rules_for_position(pos),
        into: %{} do
      {:ok, ir} = build_literal_ir(rule.id, surface)
      {text, ir}
    end
  end

  @doc "Returns closed tables and contracts for `Preme.Templates.Manifest`."
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      positions: @positions,
      position_contracts: @position_contracts,
      canonical_rule_ids: Enum.map(@rules, & &1.id),
      rules_by_position:
        Map.new(@positions, fn pos ->
          {pos, rules_for_position(pos) |> Enum.map(fn {r, _surface} -> r.id end)}
        end),
      literal_surfaces_by_position:
        Map.new(@positions, fn pos ->
          lits =
            for {r, %{kind: :literal, text: text}} <- rules_for_position(pos), into: %{} do
              {r.id, text}
            end

          {pos, lits}
        end),
      parameterized_rules_by_position:
        Map.new(@positions, fn pos ->
          params =
            for {r, %{kind: :parameterized}} <- rules_for_position(pos) do
              r.id
            end

          {pos, params}
        end),
      permanent_nouns: @permanent_noun_map,
      proper_name_fragment: @proper_name_frag,
      dynamic_value_literals: closed_literals(:dynamic_value),
      for_each_value_literals: closed_literals(:for_each_value)
    }
  end

  # --- Regex fragment generation (derived directly from rule definitions) ---

  @doc """
  Builds the regex fragment matching every rule currently registered in
  `AmountGrammar` for `pos`.
  """
  @spec regex_fragment(atom()) :: String.t()
  def regex_fragment(pos) do
    entries = rules_for_position(pos)

    param_frags =
      for {rule, %{kind: :parameterized} = surface} <- entries do
        rule_pattern(rule.id, surface, false)
      end

    lit_frags =
      entries
      |> Enum.flat_map(fn
        {_rule, %{kind: :literal, text: text}} -> [text]
        _ -> []
      end)
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map(&Regex.escape/1)

    case param_frags ++ lit_frags do
      [] -> "(?!x)x"
      [single] -> single
      many -> "(?:" <> Enum.join(many, "|") <> ")"
    end
  end

  # --- Parsing (zero order-dependent fallback, explicit ambiguity & referent enforcement) ---

  @doc """
  Parses `raw` according to `pos`'s contract and enabled rules.

  Returns `{:ok, value_ir}` on a unique, referent-legal match;
  `{:error, {:ambiguous_amount, pos, rule_ids, raw}}` if multiple rules match;
  `{:error, {:forbidden_amount_referent, pos, bad_refs, raw}}` if a rule
  produces a referent disallowed by `pos`'s contract; or the domain/position
  error tuple.
  """
  @spec parse(atom(), String.t()) :: {:ok, term()} | {:error, term()}
  def parse(pos, raw) when is_binary(raw) do
    contract = contract_for_position!(pos)
    parse_with_rules(pos, raw, rules_for_position(pos), contract)
  end

  @doc """
  Parses `raw` for `pos` against an explicit `rule_entries` list
  (`[{rule, surface}]`) and `contract`. Used directly by `parse/2` and by
  ambiguity/referent contract tests.
  """
  @spec parse_with_rules(atom(), String.t(), [{map(), map()}], map()) ::
          {:ok, term()} | {:error, term()}
  def parse_with_rules(pos, raw, rule_entries, contract) when is_binary(raw) do
    body = String.trim(raw)
    evaluate_rules(pos, body, raw, rule_entries, contract)
  end

  defp evaluate_rules(pos, body, raw, rule_entries, contract) do
    {exact_oks, ci_oks, errs} =
      Enum.reduce(rule_entries, {[], [], []}, fn {rule, surface}, {ex_acc, ci_acc, err_acc} ->
        case match_rule(rule, body, surface, raw) do
          :nomatch -> {ex_acc, ci_acc, err_acc}
          {:ok, ir} -> {[{rule.id, ir} | ex_acc], ci_acc, err_acc}
          {:ok_ci, ir} -> {ex_acc, [{rule.id, ir} | ci_acc], err_acc}
          {:error, reason} -> {ex_acc, ci_acc, [{rule.id, reason} | err_acc]}
        end
      end)

    all_oks = Enum.reverse(exact_oks) ++ Enum.reverse(ci_oks)

    case all_oks do
      [_, _ | _] ->
        {:error, {:ambiguous_amount, pos, Enum.map(all_oks, &elem(&1, 0)), raw}}

      [{_rule_id, ir}] ->
        if exact_oks == [] and errs != [] do
          [{_err_rule_id, reason} | _] = Enum.reverse(errs)
          {:error, reason}
        else
          check_allowed_referents(pos, ir, contract.allowed_referents, raw)
        end

      [] ->
        case Enum.reverse(errs) do
          [{_rule_id, reason} | _] -> {:error, reason}
          [] -> {:error, {contract.error_tag, raw}}
        end
    end
  end

  defp check_allowed_referents(pos, ir, allowed_referents, raw) do
    found = extract_referents(ir)
    disallowed = found -- allowed_referents

    if disallowed == [] do
      {:ok, ir}
    else
      {:error, {:forbidden_amount_referent, pos, disallowed, raw}}
    end
  end

  @doc "Extracts the sorted list of context-sensitive referents present in amount IR `ir`."
  @spec extract_referents(term()) :: [atom()]
  def extract_referents(ir) do
    ir
    |> collect_referents(MapSet.new())
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp collect_referents(:self, acc), do: MapSet.put(acc, :self)
  defp collect_referents(:other, acc), do: MapSet.put(acc, :other)
  defp collect_referents(:snow_mana_spent, acc), do: MapSet.put(acc, :snow_mana_spent)
  defp collect_referents({:anaphoric, :that_player}, acc), do: MapSet.put(acc, :that_player)

  defp collect_referents(tuple, acc) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.reduce(acc, &collect_referents/2)
  end

  defp collect_referents(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_referents/2)
  end

  defp collect_referents(_other, acc), do: acc

  # --- Shared pattern definitions (capture? = false for regex_fragment, true for parser) ---

  defp cap(frag, true), do: "(" <> frag <> ")"
  defp cap(frag, false), do: "(?:" <> frag <> ")"

  defp rule_pattern(:controlled_other_named_creatures, _surface, c),
    do: "the number of other creatures you control named " <> cap(@proper_name_frag, c)

  defp rule_pattern(:controlled_plural_subtype, _surface, c),
    do: "the number of " <> cap(@plural_subtype_frag, c) <> " you control"

  defp rule_pattern(:attacking_controlled_subtype, _surface, c),
    do: "each attacking " <> cap(@singular_subtype_frag, c) <> " you control"

  defp rule_pattern(:controlled_permanent_type, _surface, c),
    do: "each " <> cap(@permanent_noun_frag, c) <> " you control"

  # --- Rule matching & shared IR construction ---

  defp match_rule(rule, body, %{kind: :literal, text: text} = surface, _raw) do
    cond do
      body == text ->
        build_literal_ir(rule.id, surface)

      Map.get(surface, :case_insensitive?, false) and String.downcase(body) == text ->
        with {:ok, ir} <- build_literal_ir(rule.id, surface), do: {:ok_ci, ir}

      true ->
        :nomatch
    end
  end

  defp match_rule(rule, body, %{kind: :parameterized} = surface, raw) do
    rx = compiled_rule_regex("\\A" <> rule_pattern(rule.id, surface, true) <> "\\z")

    case Regex.run(rx, body) do
      nil -> :nomatch
      [_full | captures] -> build_rule_ir(rule.id, captures, surface, raw)
    end
  end

  defp compiled_rule_regex(source) do
    key = {__MODULE__, :rx, source}

    case :persistent_term.get(key, nil) do
      nil ->
        rx = Regex.compile!(source, "u")
        :persistent_term.put(key, rx)
        rx

      rx ->
        rx
    end
  end

  defp build_literal_ir(:controlled_permanent_type, %{noun: noun}) do
    {:ok, count_controlled_permanent(noun)}
  end

  defp build_literal_ir(rule_id, surface) do
    case Map.fetch(surface, :ir) do
      {:ok, ir} -> {:ok, ir}
      :error -> build_rule_ir(rule_id, [], surface, "")
    end
  end

  defp build_rule_ir(:your_life_total, [], _surface, _raw),
    do: {:ok, {:life_total, :controller}}

  defp build_rule_ir(:life_gained_this_turn, [], _surface, _raw),
    do: {:ok, {:life_gained_this_turn, :controller}}

  defp build_rule_ir(:attacking_creatures, [], _surface, _raw),
    do: {:ok, count_battlefield([:permanent, {:type, :creature}, :attacking])}

  defp build_rule_ir(:controlled_permanent_type, [noun], _surface, _raw),
    do: {:ok, count_controlled_permanent(noun)}

  defp build_rule_ir(:opponents_graveyards_cards, [], _surface, _raw),
    do: {:ok, {:count, {:objects_in, :opponents_graveyards, :card}}}

  defp build_rule_ir(:total_power_controlled_creatures, [], _surface, _raw),
    do: {:ok, {:sum_stat, :power, battlefield_objects(controlled_permanent_pred("creature"))}}

  defp build_rule_ir(:greatest_power_other_creatures, [], _surface, _raw) do
    {:ok,
     {:max_stat, :power,
      battlefield_objects({:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]})}}
  end

  defp build_rule_ir(:your_hand_cards, [], _surface, _raw),
    do: {:ok, your_hand_cards_ir()}

  defp build_rule_ir(:twice_your_hand_cards, [], _surface, _raw),
    do: {:ok, {:mul, 2, your_hand_cards_ir()}}

  defp build_rule_ir(:that_player_hand_cards, [], _surface, _raw),
    do: {:ok, {:count, {:objects_in, {:hand_of, {:anaphoric, :that_player}}, :card}}}

  defp build_rule_ir(:owned_instant_sorcery_exile_and_gy, [], _surface, _raw),
    do: {:ok, owned_exile_and_gy_count(@instant_or_sorcery_pred)}

  defp build_rule_ir(:owned_creature_exile_and_gy, [], _surface, _raw),
    do: {:ok, owned_exile_and_gy_count({:type, :creature})}

  defp build_rule_ir(:your_gy_creature_cards, [], _surface, _raw),
    do: {:ok, your_gy_cards_count({:type, :creature})}

  defp build_rule_ir(:your_gy_instant_sorcery_cards, [], _surface, _raw),
    do: {:ok, your_gy_cards_count(@instant_or_sorcery_pred)}

  defp build_rule_ir(:self_power, [], _surface, _raw),
    do: {:ok, {:object_stat, :power, :self}}

  defp build_rule_ir(:snow_mana_spent, [], _surface, _raw),
    do: {:ok, :snow_mana_spent}

  defp build_rule_ir(:controlled_other_named_creatures, [name], _surface, _raw) do
    {:ok,
     count_battlefield([
       :other,
       :permanent,
       {:type, :creature},
       {:controller, :you},
       {:name, name}
     ])}
  end

  defp build_rule_ir(:controlled_plural_subtype, [plural_sub], _surface, _raw) do
    case Subtypes.singularize_permanent_subtype(plural_sub) do
      {:ok, sub} -> {:ok, count_battlefield([:permanent, {:subtype, sub}, {:controller, :you}])}
      :error -> {:error, {:invalid_plural_subtype, plural_sub}}
    end
  end

  defp build_rule_ir(:attacking_controlled_subtype, [subtype], _surface, raw) do
    if CreatureTypes.member?(subtype) do
      {:ok, count_battlefield([:permanent, {:subtype, subtype}, {:controller, :you}, :attacking])}
    else
      {:error, {:invalid_for_each_value, raw}}
    end
  end

  # --- Shared IR builder helpers ---

  defp battlefield_objects(pred), do: {:objects_in, :battlefield, pred}

  defp count_battlefield(conjuncts) when is_list(conjuncts),
    do: {:count, battlefield_objects({:and, conjuncts})}

  defp controlled_permanent_pred(noun) do
    case Map.fetch!(@permanent_noun_map, noun) do
      nil -> {:and, [:permanent, {:controller, :you}]}
      type_pred -> {:and, [:permanent, type_pred, {:controller, :you}]}
    end
  end

  defp count_controlled_permanent(noun),
    do: {:count, battlefield_objects(controlled_permanent_pred(noun))}

  defp your_hand_cards_ir, do: {:count, {:objects_in, :your_hand, :card}}

  defp your_gy_cards_count(card_pred),
    do: {:count, {:objects_in, :your_graveyard, {:and, [:card, card_pred]}}}

  defp owned_exile_and_gy_count(card_pred) do
    {:add, your_gy_cards_count(card_pred),
     {:count, {:objects_in, :exile, {:and, [:card, {:owner, :you}, card_pred]}}}}
  end
end
