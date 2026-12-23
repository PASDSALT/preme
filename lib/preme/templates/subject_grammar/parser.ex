defmodule Preme.Templates.SubjectGrammar.Parser do
  @moduledoc """
  Pure structural parser, scope-rule engine, attribute deriver, and canonical
  IR projector for `Preme.Templates.SubjectGrammar`.

  Called exclusively by `Preme.Templates.SubjectGrammar.parse_for_domain/3` via
  `parse_for_contract/4`, this module turns a raw English subject phrase into a
  canonical IR expression together with provenance metadata (`subject_ids`,
  `nested_ids`, and per-part contribution breakdowns):

    1. **Bounded coordinated forms** — handles repeated-`each` object unions
       (`each ... and each ...`) and mixed player/controlled-permanent choices
       (`target player/opponent, <perm> <ctrl>, or <perm> <ctrl>`) when the
       corresponding combinator is enabled.
    2. **Linear peeling** — strips leading header, trailing graveyard zone,
       trailing qualifiers, trailing controller, and optional typed
       `card`/`spell` suffix, then splits the remaining span into an English
       list of pre-modified heads.
    3. **Consistency & scope validation** — validates suffix whitelists,
       nonpermanent types, card/zone alignment, controller bases, and
       multi-branch scoping (shared vs. branch-local pre-modifiers, shared
       controller, shared vs. creature-narrow qualifiers), gating each list
       combinator against `grammar.enabled_combinators`.
    4. **Canonical IR assembly & contract verification** — builds the canonical
       predicate with shorthand folding (`:creature_spell`,
       `:noncreature_spell`, `:nonland_permanent`), derives `damageable?`,
       `creature_only?`, `instant_or_sorcery_only?`, and target constraints,
       checks the domain acceptance contract, and projects the final IR shape.
  """

  alias Preme.Subtypes
  alias Preme.Templates.Instantiator
  alias Preme.Templates.Slots
  alias Preme.Templates.SubjectGrammar
  alias Preme.Templates.WordFilter

  use Preme.Templates.ClauseRecorder,
    prefixes: [
      "parse_",
      "peel_",
      "match_",
      "validate_",
      "check_",
      "scope_",
      "premod_",
      "derive_",
      "build_",
      "fold_",
      "head_",
      "verify_",
      "project_"
    ],
    functions: [:apply_scope_rules, :try_coordinated_forms, :apply_list_qualifier]

  @permanent_card_types_or {:or,
                            [
                              {:type, :artifact},
                              {:type, :battle},
                              {:type, :creature},
                              {:type, :enchantment},
                              {:type, :land},
                              {:type, :planeswalker}
                            ]}

  @permanent_spell_types_or {:or,
                             [
                               {:type, :artifact},
                               {:type, :battle},
                               {:type, :creature},
                               {:type, :enchantment},
                               {:type, :planeswalker}
                             ]}

  @doc """
  Parses `raw` as a compositional subject phrase against `grammar`, validates
  all scope rules, combinator enablements, and `contract` requirements for
  `domain`, and projects the canonical subject IR.

  Returns `{:ok, ir, %{subject_ids: [...], nested_ids: [...], breakdowns: [...]}}`
  on success, or `{:error, reason}` when the phrase is empty, unparseable,
  violates a scope or combinator rule, or fails `contract`.
  """
  @spec parse_for_contract(atom(), map(), String.t(), SubjectGrammar.t()) ::
          {:ok, term(),
           %{subject_ids: [String.t()], nested_ids: [String.t()], breakdowns: [map()]}}
          | {:error, term()}
  def parse_for_contract(domain, contract, raw, %SubjectGrammar{} = g) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:error, {:empty_subject, raw}}
    else
      parse_coordinated_or_linear(domain, contract, trimmed, g)
    end
  end

  defp parse_coordinated_or_linear(domain, contract, trimmed, g) do
    case try_coordinated_forms(domain, contract, trimmed, g) do
      {:ok, _, _} = ok -> ok
      :not_coordinated -> parse_linear(domain, contract, trimmed, g)
      {:error, _} = err -> err
    end
  end

  # --- Bounded Coordinated Forms ---

  defp try_coordinated_forms(domain, contract, trimmed, g) do
    cond do
      Regex.match?(~r/\A[Ee]ach .+ and each .+\z/, trimmed) ->
        parse_repeated_each(domain, contract, trimmed, g)

      coordinated_player_perm_candidate?(trimmed, g) ->
        parse_player_or_controlled_perm(domain, contract, trimmed, g)

      true ->
        :not_coordinated
    end
  end

  defp coordinated_player_perm_candidate?(trimmed, g) do
    case Regex.run(~r/\A[Tt]arget (?:player|opponent), (.+?), or (.+)\z/, trimmed) do
      [_, b1_str, b2_str] ->
        {:ok, _b1, ctrl1} = peel_controller(b1_str, g)
        {:ok, _b2, ctrl2} = peel_controller(b2_str, g)
        not is_nil(ctrl1) or not is_nil(ctrl2)

      _ ->
        false
    end
  end

  defp parse_repeated_each(domain, contract, trimmed, g) do
    with :ok <- require_combinator(g, "subj_comb_repeated_each_objects"),
         :ok <- require_mass_each_mode(domain, contract),
         [left_raw, right_raw] <- String.split(trimmed, " and ", parts: 2),
         {:ok, left} <- parse_linear_ast(contract, left_raw, g),
         {:ok, right} <- parse_linear_ast(contract, right_raw, g),
         :ok <- validate_repeated_each_pair(left, right) do
      ast = merge_repeated_each_asts(left, right)
      project_and_verify(domain, contract, trimmed, ast)
    else
      {:error, _} = err -> err
      _ -> {:error, {:unmatched_subject, trimmed}}
    end
  end

  defp require_mass_each_mode(domain, contract) do
    if :mass_each in contract.allowed_modes,
      do: :ok,
      else: {:error, {:mode_not_allowed, domain, :mass_each}}
  end

  defp validate_repeated_each_pair(left, right) do
    cond do
      left.header.mode != :mass_each or right.header.mode != :mass_each ->
        {:error, :invalid_repeated_each}

      left.entity_kind != :object or right.entity_kind != :object ->
        {:error, :repeated_each_requires_objects}

      left.eff_zone != right.eff_zone or left.zone_part != right.zone_part ->
        {:error, :repeated_each_zone_mismatch}

      left.eff_zone not in [:battlefield, :graveyard] ->
        {:error, :repeated_each_requires_objects}

      true ->
        :ok
    end
  end

  defp merge_repeated_each_asts(%{zone_part: zp} = left, %{zone_part: zp} = right) do
    %{
      left
      | pred: combine_repeated_each_preds(left.pred, right.pred),
        damageable?: left.damageable? and right.damageable?,
        creature_only?: left.creature_only? and right.creature_only?,
        part_ids:
          Enum.uniq(left.part_ids ++ right.part_ids ++ ["subj_comb_repeated_each_objects"]),
        part_contributions:
          Enum.uniq(
            left.part_contributions ++
              right.part_contributions ++
              [{"subj_comb_repeated_each_objects", {:combinator, :repeated_each_union}}]
          ),
        nested_ids: Enum.uniq(left.nested_ids ++ right.nested_ids)
    }
  end

  defp combine_repeated_each_preds({:and, [:permanent | p1]}, {:and, [:permanent | p2]}) do
    b1 = collapse_and(p1)
    b2 = collapse_and(p2)
    {:and, [:permanent, {:or, [b1, b2]}]}
  end

  defp combine_repeated_each_preds(p1, p2), do: {:or, [p1, p2]}

  defp parse_player_or_controlled_perm(domain, contract, trimmed, g) do
    with :ok <- require_combinator(g, "subj_comb_player_or_controlled_perm"),
         true <-
           :mixed_player_object in contract.allowed_entities ||
             {:error, {:entity_not_allowed, domain, :mixed_player_object}},
         {:ok, hdr, _count, rest_after_hdr} <- peel_header(trimmed, contract, g),
         true <- (hdr.mode == :target and hdr.count == 1) || {:error, :invalid_player_perm_hdr},
         [p_str, rest2] <- String.split(rest_after_hdr, ", ", parts: 2),
         {:ok, p_head} <- match_player_head(p_str, g),
         [b1_str, b2_str] <- String.split(rest2, ", or ", parts: 2),
         {:ok, b1_base, ctrl1} <- peel_controller(b1_str, g),
         {:ok, b2_base, ctrl2} <- peel_controller(b2_str, g),
         true <- not is_nil(ctrl1) and ctrl1 == ctrl2 and not ctrl1.anaphoric?,
         {:ok, h1, h1_ids} <- match_simple_perm_head(b1_base, :singular, g),
         {:ok, h2, h2_ids} <- match_simple_perm_head(b2_base, :singular, g) do
      perm_pred =
        {:and, [:permanent, {:or, [collapse_and(h1.ir), collapse_and(h2.ir)]}] ++ ctrl1.ir}

      full_pred = {:or, [p_head.ir, perm_pred]}
      dmg? = h1.damageable? and h2.damageable?

      ids =
        Enum.uniq(
          [hdr.id, p_head.id] ++
            h1_ids ++ h2_ids ++ [ctrl1.id, "subj_comb_player_or_controlled_perm"]
        )

      contributions =
        Enum.uniq([
          {hdr.id, header_contribution(hdr, 1)},
          {p_head.id, p_head.ir},
          {h1.id, head_contribution(h1, :permanent)},
          {h2.id, head_contribution(h2, :permanent)},
          {ctrl1.id, collapse_and(ctrl1.ir)},
          {"subj_comb_player_or_controlled_perm", {:combinator, :player_or_controlled_perm}}
        ])

      ast = %{
        header: hdr,
        count: 1,
        base: :mixed_player_object,
        entity_kind: :mixed_player_object,
        eff_zone: :battlefield,
        zone_part: nil,
        pred: full_pred,
        damageable?: dmg?,
        creature_only?: false,
        constraint: nil,
        instant_or_sorcery_only?: false,
        part_ids: ids,
        part_contributions: contributions,
        nested_ids: []
      }

      project_and_verify(domain, contract, trimmed, ast)
    else
      {:error, _} = err -> err
      _ -> {:error, {:unmatched_subject, trimmed}}
    end
  end

  defp match_player_head(str, g) do
    case Enum.find(g.heads, &(&1.kind == :player and &1.singular == str)) do
      nil -> {:error, {:unknown_player_head, str}}
      h -> {:ok, h}
    end
  end

  defp match_simple_perm_head(str, number, g) do
    case match_head_atom(str, number, g) do
      {:ok, %{kind: k} = parsed} when k in [:card_type, :subtype, :compound] ->
        {:ok, parsed, parsed.part_ids}

      _ ->
        {:error, {:invalid_perm_branch, str}}
    end
  end

  # --- Standard Linear Parse ---

  defp parse_linear(domain, contract, trimmed, g) do
    with {:ok, ast} <- parse_linear_ast(contract, trimmed, g) do
      project_and_verify(domain, contract, trimmed, ast)
    end
  end

  defp parse_linear_ast(contract, trimmed, g) do
    with {:ok, hdr, count, rest1} <- peel_header(trimmed, contract, g),
         :ok <- check_header_combinators(hdr, g),
         {:ok, rest2, zone_part} <- peel_zone(rest1, g),
         :ok <- validate_zone_against_header(zone_part, hdr, count, contract),
         {:ok, rest3, quals, qual_nested} <- peel_qualifiers(rest2, hdr, contract, g),
         {:ok, rest4, ctrl} <- peel_controller(rest3, g),
         :ok <- validate_controller_against_header(ctrl, hdr, contract),
         {:ok, branches, conn, suffix_kind, suffix_ids} <-
           parse_heads_with_optional_suffix(rest4, hdr, g),
         :ok <- validate_branches_and_suffix(branches, suffix_kind, zone_part, quals, ctrl),
         {:ok, scoped} <-
           apply_scope_rules(%{
             hdr: hdr,
             count: count,
             branches: branches,
             conn: conn,
             suffix_kind: suffix_kind,
             ctrl: ctrl,
             quals: quals,
             zone_part: zone_part,
             contract: contract,
             g: g
           }) do
      build_final_ast(%{
        hdr: hdr,
        count: count,
        scoped: scoped,
        ctrl: ctrl,
        quals: quals,
        zone_part: zone_part,
        suffix_ids: suffix_ids,
        qual_nested: qual_nested,
        contract: contract
      })
    end
  end

  # --- Step 1: Header Peeling ---

  defp peel_header(text, contract, g) do
    words = WordFilter.words(text)
    non_empty = Enum.reject(g.headers, &(&1.pattern == ""))
    candidates = Enum.filter(non_empty, &WordFilter.may_match?(&1.compiled, words))

    case match_first_header(candidates, text, contract, g) do
      {:ok, hdr, count, rest} ->
        {:ok, hdr, count, rest}

      {:error, _} = err ->
        err

      :none ->
        try_empty_header(text, contract, g)
    end
  end

  defp match_first_header([], _text, _contract, _g), do: :none

  defp match_first_header([hdr | rest], text, contract, g) do
    case try_match_header(hdr, text, g) do
      {:ok, count, tail} ->
        if hdr.mode in contract.allowed_modes do
          {:ok, hdr, count, tail}
        else
          # Header matched literally (e.g. "target ..." in a static slot) -> reject immediately
          # rather than falling through to an empty header!
          {:error, {:header_mode_not_allowed, hdr.id, hdr.mode}}
        end

      :nomatch ->
        match_first_header(rest, text, contract, g)
    end
  end

  defp try_match_header(%{slots: [], pattern: pat} = hdr, text, _g) do
    len = byte_size(pat)

    if byte_size(text) > len + 1 and
         binary_part(text, len, 1) == " " and
         String.downcase(binary_part(text, 0, len)) == pat do
      {:ok, hdr.count, binary_part(text, len + 1, byte_size(text) - len - 1)}
    else
      :nomatch
    end
  end

  defp try_match_header(hdr, text, g) do
    slot_ctx = %{keywords: g.keywords}
    # Build anchored prefix regex for slotted header + trailing space
    prefix_rx =
      hdr.compiled.regex
      |> Regex.source()
      |> String.replace_suffix("\\z", " (.+)\\z")
      |> Regex.compile!("u")

    case Regex.run(prefix_rx, text, capture: :all_but_first) do
      caps when is_list(caps) and length(caps) == length(hdr.slots) + 1 ->
        {slot_caps, [tail]} = Enum.split(caps, length(hdr.slots))

        with {:ok, bindings} <- parse_part_slots(hdr.slots, slot_caps, slot_ctx),
             {:ok, inst_count} <- Instantiator.instantiate(hdr.count, bindings) do
          {:ok, inst_count, tail}
        else
          _ -> :nomatch
        end

      _ ->
        :nomatch
    end
  end

  defp try_empty_header(text, contract, g) do
    empty_hdr =
      Enum.find(g.headers, fn h ->
        h.pattern == "" and h.mode in contract.allowed_modes
      end)

    case empty_hdr do
      nil -> {:error, {:missing_required_header, text}}
      hdr -> {:ok, hdr, nil, text}
    end
  end

  defp check_header_combinators(%{each_of?: true}, g) do
    require_combinator(g, "subj_comb_each_of_up_to_n")
  end

  defp check_header_combinators(_hdr, _g), do: :ok

  # --- Step 2: Zone Peeling ---

  defp peel_zone(text, g) do
    case Enum.find(g.zones, fn z ->
           suffix = " " <> z.pattern
           String.ends_with?(text, suffix)
         end) do
      nil ->
        {:ok, text, nil}

      z ->
        trim_len = byte_size(text) - byte_size(z.pattern) - 1
        {:ok, binary_part(text, 0, trim_len), z}
    end
  end

  defp validate_zone_against_header(nil, _hdr, _count, contract) do
    if :graveyard in contract.allowed_zones do
      {:error, :missing_graveyard_zone}
    else
      :ok
    end
  end

  defp validate_zone_against_header(z, hdr, count, contract) do
    with :ok <- validate_zone_domain_and_prep(z, contract) do
      validate_zone_mode_and_count(z, hdr, plural_target_count?(count), contract)
    end
  end

  defp validate_zone_domain_and_prep(z, contract) do
    cond do
      :graveyard not in contract.allowed_zones ->
        {:error, {:zone_not_allowed_in_domain, z.id}}

      not is_nil(contract.preposition) and z.preposition != contract.preposition ->
        {:error, {:wrong_zone_preposition, z.preposition, contract.preposition}}

      Map.get(contract, :require_your_gy, false) and z.target_in_zone != :your_graveyard ->
        {:error, {:requires_your_graveyard, z.id}}

      true ->
        :ok
    end
  end

  defp validate_zone_mode_and_count(z, hdr, plural_target?, _contract) do
    cond do
      hdr.mode == :target and is_nil(z.target_in_zone) ->
        {:error, {:zone_not_targetable, z.id}}

      hdr.mode != :target and not z.allow_mass? ->
        {:error, {:zone_forbids_mass_mode, z.id}}

      z.plural_only? and not plural_target? ->
        {:error, {:zone_requires_plural_target, z.id}}

      true ->
        :ok
    end
  end

  # --- Step 3: Qualifier Peeling ---

  defp peel_qualifiers(text, hdr, contract, g) do
    do_peel_qualifiers(text, hdr, contract, g, [], %{}, [])
  end

  defp do_peel_qualifiers(text, hdr, contract, g, acc, seen, nested_acc) do
    case find_matching_trailing_qualifier(text, hdr, contract, g, seen) do
      {:ok, rest, q_inst, q_nested} ->
        do_peel_qualifiers(
          rest,
          hdr,
          contract,
          g,
          [q_inst | acc],
          Map.put(seen, q_inst.part.id, true),
          q_nested ++ nested_acc
        )

      :none ->
        {:ok, text, acc, Enum.uniq(nested_acc)}

      {:error, _} = err ->
        err
    end
  end

  defp find_matching_trailing_qualifier(text, hdr, contract, g, seen) do
    words = WordFilter.words(text)

    g.qualifiers
    |> Enum.filter(&qualifier_may_match?(&1, words))
    |> Enum.reduce_while(:none, fn q, :none ->
      try_unseen_trailing_qualifier(q, text, hdr, contract, g, seen)
    end)
  end

  # Subtype-list qualifiers (e.g. "that's a Goblin or an Elf") have no compiled
  # pattern; match_trailing_qualifier/5 builds and matches them directly.
  defp qualifier_may_match?(%{scope_rule: :subtype_list}, words),
    do: MapSet.member?(words, "that")

  defp qualifier_may_match?(q, words),
    do: Enum.any?(q.compiled_list, &WordFilter.may_match?(&1, words))

  defp try_unseen_trailing_qualifier(q, text, hdr, contract, g, seen) do
    if Map.has_key?(seen, q.id) do
      {:cont, :none}
    else
      case match_trailing_qualifier(text, q, hdr, contract, g) do
        {:ok, _, _, _} = hit -> {:halt, hit}
        {:error, _} = err -> {:halt, err}
        :nomatch -> {:cont, :none}
      end
    end
  end

  defp match_trailing_qualifier(text, %{scope_rule: :subtype_list} = q, hdr, contract, _g) do
    st = "(?:Time Lord|Urza['’]s|[A-Z][A-Za-z'’-]+)"
    rx = Regex.compile!("\\A(.+) (that's an? #{st}(?:, an? #{st})*,? or an? #{st})\\z", "u")

    case Regex.run(rx, text, capture: :all_but_first) do
      [rest, tail] ->
        if contract.allow_in_static and not q.allow_in_static? do
          {:error, {:qualifier_forbidden_in_static, q.id}}
        else
          parse_thats_subtype_list(rest, tail, q, hdr)
        end

      _ ->
        :nomatch
    end
  end

  defp match_trailing_qualifier(text, q, hdr, contract, g) do
    slot_ctx = %{keywords: g.keywords}

    Enum.reduce_while(q.compiled_list, :nomatch, fn comp, :nomatch ->
      case match_compiled_suffix(text, comp, slot_ctx) do
        {:ok, rest, raw_tail, bindings, nested} ->
          validate_matched_qualifier(rest, raw_tail, q, bindings, nested, hdr, contract)
          |> then(&{:halt, &1})

        :nomatch ->
          {:cont, :nomatch}
      end
    end)
  end

  defp parse_thats_subtype_list(rest, "that's " <> body, q, hdr) do
    if hdr.number != :singular do
      {:error, {:subtype_list_requires_singular, q.id}}
    else
      items =
        body
        |> String.replace(~r/,? or /, ", ")
        |> String.split(", ")
        |> Enum.map(&String.trim/1)

      finalize_thats_subtype_list(rest, parse_subtype_list_items(items), q)
    end
  end

  defp parse_subtype_list_items(items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case parse_one_subtype_list_item(item) do
        {:ok, st} -> {:cont, {:ok, acc ++ [st]}}
        :nomatch -> {:halt, :nomatch}
      end
    end)
  end

  defp parse_one_subtype_list_item(item) do
    case Regex.run(~r/\Aan? (.+)\z/, item) do
      [_, st] -> if Subtypes.permanent_subtype?(st), do: {:ok, st}, else: :nomatch
      _ -> :nomatch
    end
  end

  defp finalize_thats_subtype_list(rest, {:ok, sts}, q) when length(sts) >= 2 do
    if length(Enum.uniq(sts)) == length(sts) do
      {:ok, rest, %{part: q, ir: {:or, Enum.map(sts, &{:subtype, &1})}, constraint: nil}, []}
    else
      {:error, {:duplicate_subtype_in_qualifier, sts}}
    end
  end

  defp finalize_thats_subtype_list(_rest, _other, _q), do: :nomatch

  defp match_compiled_suffix(text, comp, slot_ctx) do
    suffix_rx =
      comp.regex
      |> Regex.source()
      |> String.replace_prefix("\\A", "\\A(.+) (")
      |> String.replace_suffix("\\z", ")\\z")
      |> Regex.compile!("u")

    case Regex.run(suffix_rx, text, capture: :all_but_first) do
      [rest, raw_tail | caps] when length(caps) == length(comp.slots) ->
        case parse_part_slots_with_nested(comp.slots, caps, slot_ctx) do
          {:ok, bindings, nested} -> {:ok, rest, raw_tail, bindings, nested}
          {:error, _} -> :nomatch
        end

      _ ->
        :nomatch
    end
  end

  defp validate_matched_qualifier(rest, raw_tail, q, bindings, nested, hdr, contract) do
    with :ok <- check_qualifier_static_and_mode(q, hdr, contract),
         :ok <- check_qualifier_specifics(raw_tail, q, bindings, hdr) do
      inst_ir =
        if is_nil(q.ir) do
          nil
        else
          {:ok, v} = Instantiator.instantiate(q.ir, bindings)
          v
        end

      {:ok, rest, %{part: q, ir: inst_ir, constraint: q.constraint}, nested}
    end
  end

  defp check_qualifier_static_and_mode(q, hdr, contract) do
    cond do
      contract.allow_in_static and not q.allow_in_static? ->
        {:error, {:qualifier_forbidden_in_static, q.id}}

      constraint_qualifier?(q) and hdr.mode != :target ->
        {:error, {:constraint_qualifier_requires_plural_target, q.id, hdr.mode}}

      true ->
        :ok
    end
  end

  defp check_qualifier_specifics(raw_tail, %{id: "subj_qual_with_counter"}, _bindings, hdr) do
    if counter_number_agrees?(raw_tail, hdr.number),
      do: :ok,
      else: {:error, {:counter_number_mismatch, raw_tail, hdr.number}}
  end

  defp check_qualifier_specifics(raw_tail, %{id: "subj_qual_without_counter"}, _bindings, hdr) do
    if hdr.number == :singular,
      do: :ok,
      else: {:error, {:counter_number_mismatch, raw_tail, hdr.number}}
  end

  defp check_qualifier_specifics(
         raw_tail,
         %{id: "subj_qual_thats_color_or_color"},
         bindings,
         hdr
       ) do
    cond do
      hdr.number != :singular ->
        {:error, {:thats_color_requires_singular, raw_tail, hdr.number}}

      Map.get(bindings, "c1") == Map.get(bindings, "c2") ->
        {:error, {:duplicate_color_in_qualifier, bindings}}

      true ->
        :ok
    end
  end

  defp check_qualifier_specifics(_raw_tail, _q, _bindings, _hdr), do: :ok

  defp constraint_qualifier?(q),
    do: q.scope_rule == :constraint_only or not is_nil(q.constraint)

  defp counter_number_agrees?(raw_tail, :singular), do: String.ends_with?(raw_tail, " on it")
  defp counter_number_agrees?(raw_tail, :plural), do: String.ends_with?(raw_tail, " on them")

  # --- Step 4: Controller Peeling ---

  defp peel_controller(text, g) do
    case Enum.find(g.controllers, fn c ->
           String.ends_with?(text, " " <> c.pattern)
         end) do
      nil ->
        {:ok, text, nil}

      c ->
        trim_len = byte_size(text) - byte_size(c.pattern) - 1
        {:ok, binary_part(text, 0, trim_len), c}
    end
  end

  defp validate_controller_against_header(nil, _hdr, _contract), do: :ok

  defp validate_controller_against_header(ctrl, hdr, contract) do
    cond do
      ctrl.anaphoric? and contract.allow_in_static ->
        {:error, {:anaphoric_controller_forbidden_in_static, ctrl.id}}

      not ctrl.allow_mass_plural? and hdr.mode in [:mass_all, :bare_plural] ->
        {:error, {:singular_opponent_controller_in_mass_plural, ctrl.id, hdr.mode}}

      true ->
        :ok
    end
  end

  # --- Step 5: Typed Card/Spell Suffix Peeling ---

  defp parse_heads_with_optional_suffix(rest4, hdr, g) do
    case peel_typed_suffix(rest4, hdr, g) do
      {:ok, stem, nil, []} ->
        with {:ok, branches, conn} <- parse_head_list(stem, hdr, nil, g) do
          {:ok, branches, conn, nil, []}
        end

      {:ok, stem, suffix_kind, suffix_ids} ->
        parse_with_suffix_fallback(rest4, stem, suffix_kind, suffix_ids, hdr, g)

      {:error, _} = err ->
        err
    end
  end

  defp parse_with_suffix_fallback(rest4, stem, suffix_kind, suffix_ids, hdr, g) do
    case parse_head_list(stem, hdr, suffix_kind, g) do
      {:ok, branches, conn} ->
        case validate_suffix_whitelist(branches, suffix_kind) do
          :ok -> {:ok, branches, conn, suffix_kind, suffix_ids}
          {:error, _} = wl_err -> fallback_bare_head_list(rest4, hdr, g, wl_err)
        end

      {:error, _} = suffix_err ->
        fallback_bare_head_list(rest4, hdr, g, suffix_err)
    end
  end

  defp fallback_bare_head_list(rest4, hdr, g, suffix_err) do
    case parse_head_list(rest4, hdr, nil, g) do
      {:ok, branches, conn} -> {:ok, branches, conn, nil, []}
      {:error, _} -> suffix_err
    end
  end

  defp peel_typed_suffix(text, hdr, g) do
    suffix_part = Enum.find(g.heads, &(&1.kind == :typed_suffix))

    case detect_typed_suffix(text, hdr.number) do
      :none ->
        {:ok, text, nil, []}

      {:ok, stem, kind} ->
        if is_nil(suffix_part) do
          {:error, :typed_suffix_part_disabled}
        else
          {:ok, stem, kind, [suffix_part.id]}
        end

      {:error, _} = err ->
        err
    end
  end

  defp detect_typed_suffix(text, number) do
    cond do
      text in ["card", "cards", "spell", "spells"] ->
        :none

      String.ends_with?(text, " card") ->
        check_suffix_number(text, 5, :card, :singular, number)

      String.ends_with?(text, " cards") ->
        check_suffix_number(text, 6, :card, :plural, number)

      String.ends_with?(text, " spell") ->
        check_suffix_number(text, 6, :spell, :singular, number)

      String.ends_with?(text, " spells") ->
        check_suffix_number(text, 7, :spell, :plural, number)

      true ->
        :none
    end
  end

  defp check_suffix_number(text, drop_len, kind, suf_num, hdr_num) do
    if suf_num == hdr_num do
      {:ok, binary_part(text, 0, byte_size(text) - drop_len), kind}
    else
      {:error, {:suffix_number_mismatch, kind, suf_num, hdr_num}}
    end
  end

  # --- Step 6: Head List & Branch Parsing ---

  defp parse_head_list(span, hdr, suffix_kind, g) do
    branch_number = if is_nil(suffix_kind), do: hdr.number, else: :singular

    # First try matching single branch directly (handles atomic stack heads like
    # "spell, activated ability, or triggered ability" and pre-mods containing "or"
    # like "attacking or blocking creature" and "red or green creature").
    case parse_single_branch(span, branch_number, g) do
      {:ok, branch} ->
        {:ok, [branch], nil}

      {:error, _} ->
        parse_multi_branch_list(span, hdr, branch_number, g)
    end
  end

  defp parse_multi_branch_list(span, hdr, branch_number, g) do
    case split_english_list(span) do
      {:ok, parts, conn} ->
        with :ok <- validate_connector_for_header(conn, hdr),
             {:ok, branches} <- parse_list_branches(parts, branch_number, g),
             :ok <- reject_duplicate_branches(branches) do
          {:ok, branches, conn}
        end

      :not_a_list ->
        {:error, {:unparsed_head, span}}
    end
  end

  defp parse_list_branches(parts, branch_number, g) do
    case try_coordinated_subtype_creature_branches(parts, branch_number, g) do
      {:ok, branches} -> {:ok, branches}
      :not_applicable -> parse_each_branch(parts, branch_number, g)
    end
  end

  defp try_coordinated_subtype_creature_branches(parts, branch_number, g)
       when length(parts) >= 2 do
    {init_parts, [last_part]} = Enum.split(parts, -1)

    with {:ok, %{head: %{kind: :compound_subtype_creature} = last_head} = last_branch} <-
           parse_single_branch(last_part, branch_number, g),
         {:ok, init_branches} <- parse_each_branch(init_parts, :singular, g),
         true <- coordinated_subtype_branches?(init_branches, last_head) do
      promoted = Enum.map(init_branches, &promote_subtype_branch_to_creature(&1, last_head))
      {:ok, promoted ++ [last_branch]}
    else
      _ -> :not_applicable
    end
  end

  defp try_coordinated_subtype_creature_branches(_parts, _branch_number, _g), do: :not_applicable

  defp coordinated_subtype_branches?(init_branches, last_head) do
    Subtypes.set_of(last_head.subtype) == :creature and
      Enum.all?(init_branches, fn b ->
        b.head.kind == :subtype and is_binary(b.head.subtype) and
          Subtypes.set_of(b.head.subtype) == :creature
      end)
  end

  defp promote_subtype_branch_to_creature(%{head: %{subtype: st}} = branch, last_head) do
    promoted_head = %{
      last_head
      | ir: [{:type, :creature}, {:subtype, st}],
        subtype: st
    }

    %{branch | head: promoted_head}
  end

  defp split_english_list(span) do
    if Regex.match?(~r/, (?:and\/or|or|and) /, span) do
      split_oxford_list(span)
    else
      split_two_item_list(span)
    end
  end

  defp split_oxford_list(span) do
    case Regex.run(~r/\A(.+), (and\/or|or|and) (.+)\z/, span, capture: :all_but_first) do
      [prefix, conn, last] ->
        leading = String.split(prefix, ", ")
        build_oxford_list(leading, last, conn)

      _ ->
        :not_a_list
    end
  end

  defp build_oxford_list(leading, last, conn) do
    if length(leading) >= 2 and Enum.all?(leading, &(&1 != "")) and last != "" do
      {:ok, leading ++ [last], conn_atom(conn)}
    else
      :not_a_list
    end
  end

  defp split_two_item_list(span) do
    Enum.find_value(
      [{" and/or ", :and_or}, {" or ", :or}, {" and ", :and}],
      :not_a_list,
      &split_by_two_item_sep(span, &1)
    )
  end

  defp split_by_two_item_sep(span, {sep, atom}) do
    case String.split(span, sep, parts: 2) do
      [left, right] when left != "" and right != "" ->
        if String.contains?(left, ",") or String.contains?(right, ","),
          do: nil,
          else: {:ok, [left, right], atom}

      _ ->
        nil
    end
  end

  defp conn_atom("or"), do: :or
  defp conn_atom("and"), do: :and
  defp conn_atom("and/or"), do: :and_or

  defp validate_connector_for_header(conn, hdr) do
    allowed =
      case {hdr.mode, hdr.number} do
        {:target, :singular} -> [:or]
        {:bare_enchant, :singular} -> [:or]
        {:target, :plural} -> [:and_or, :or]
        {:mass_each, :singular} -> [:and, :and_or, :or]
        {mode, :plural} when mode in [:mass_all, :bare_plural] -> [:and, :and_or]
        _ -> []
      end

    if conn in allowed do
      :ok
    else
      {:error, {:disallowed_list_connector, conn, hdr.mode, hdr.number}}
    end
  end

  defp parse_each_branch(parts, branch_number, g) do
    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
      case parse_single_branch(part, branch_number, g) do
        {:ok, b} -> {:cont, {:ok, acc ++ [b]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp reject_duplicate_branches(branches) do
    keys = Enum.map(branches, &{&1.head.id, &1.head.ir, &1.premods})

    if length(Enum.uniq(keys)) == length(keys) do
      :ok
    else
      {:error, :duplicate_head_branch}
    end
  end

  defp parse_single_branch(text, number, g) do
    # Try matching the whole branch as a head atom first (zero premods)
    case match_head_atom(text, number, g) do
      {:ok, head_parsed} ->
        {:ok, %{premods: [], head: head_parsed}}

      :nomatch ->
        case peel_premods_then_head(text, number, g, [], %{}) do
          {:ok, _} = ok ->
            ok

          {:error, _} = err ->
            try_branch_spell_suffix(text, number, g, err)
        end
    end
  end

  defp try_branch_spell_suffix(text, :singular, g, orig_err) do
    if String.ends_with?(text, " spell") and text != "spell" do
      stem = binary_part(text, 0, byte_size(text) - 6)

      case parse_single_branch_core(stem, :singular, g) do
        {:ok, %{head: %{allow_before_spell?: true}} = b} ->
          {:ok, Map.put(b, :branch_spell?, true)}

        _ ->
          orig_err
      end
    else
      orig_err
    end
  end

  defp try_branch_spell_suffix(_text, _number, _g, orig_err), do: orig_err

  defp parse_single_branch_core(text, number, g) do
    case match_head_atom(text, number, g) do
      {:ok, head_parsed} -> {:ok, %{premods: [], head: head_parsed}}
      :nomatch -> peel_premods_then_head(text, number, g, [], %{})
    end
  end

  defp peel_premods_then_head(text, number, g, acc, seen) do
    case find_matching_leading_premod(text, g, seen) do
      {:ok, pm_inst, rest} ->
        next_acc = acc ++ [pm_inst]
        next_seen = Map.put(seen, {pm_inst.part.id, pm_inst.ir}, true)

        case match_head_atom(rest, number, g) do
          {:ok, head_parsed} ->
            {:ok, %{premods: next_acc, head: head_parsed}}

          :nomatch ->
            peel_premods_then_head(rest, number, g, next_acc, next_seen)
        end

      :none ->
        {:error, {:unparsed_branch, text}}
    end
  end

  defp find_matching_leading_premod(text, g, seen) do
    words = WordFilter.words(text)

    g.pre_modifiers
    |> Enum.filter(&WordFilter.may_match?(&1.compiled, words))
    |> Enum.reduce_while(:none, fn pm, :none ->
      try_unseen_leading_premod(text, pm, g, seen)
    end)
  end

  defp try_unseen_leading_premod(text, pm, g, seen) do
    case match_leading_premod(text, pm, g) do
      {:ok, ir, rest} -> accept_unseen_premod(pm, ir, rest, seen)
      :nomatch -> {:cont, :none}
    end
  end

  defp accept_unseen_premod(pm, ir, rest, seen) do
    if Map.has_key?(seen, {pm.id, ir}),
      do: {:cont, :none},
      else: {:halt, {:ok, %{part: pm, ir: ir}, rest}}
  end

  defp match_leading_premod(text, %{slots: [], pattern: pat, ir: ir}, _g) do
    len = byte_size(pat)

    cond do
      byte_size(text) > len + 2 and
        binary_part(text, len, 2) == ", " and
        String.starts_with?(pat, "non") and
          String.downcase(binary_part(text, 0, len)) == pat ->
        {:ok, ir, binary_part(text, len + 2, byte_size(text) - len - 2)}

      byte_size(text) > len + 1 and
        binary_part(text, len, 1) == " " and
          String.downcase(binary_part(text, 0, len)) == pat ->
        {:ok, ir, binary_part(text, len + 1, byte_size(text) - len - 1)}

      true ->
        :nomatch
    end
  end

  defp match_leading_premod(text, pm, g) do
    slot_ctx = %{keywords: g.keywords}
    sep = if String.starts_with?(pm.pattern, "non"), do: ",? ", else: " "

    prefix_rx =
      pm.compiled.regex
      |> Regex.source()
      |> String.replace("white|blue|black|red|green", "[Ww]hite|[Bb]lue|[Bb]lack|[Rr]ed|[Gg]reen")
      |> String.replace_suffix("\\z", sep <> "(.+)\\z")
      |> Regex.compile!("u")

    case Regex.run(prefix_rx, text, capture: :all_but_first) do
      caps when is_list(caps) and length(caps) == length(pm.slots) + 1 ->
        {slot_caps, [rest]} = Enum.split(caps, length(pm.slots))

        with {:ok, bindings} <- parse_part_slots_ci_color(pm.slots, slot_caps, slot_ctx),
             :ok <- validate_premod_bindings(pm, bindings),
             {:ok, inst_ir} <- Instantiator.instantiate(pm.ir, bindings) do
          {:ok, inst_ir, rest}
        else
          _ -> :nomatch
        end

      _ ->
        :nomatch
    end
  end

  defp validate_premod_bindings(%{id: "subj_pre_color_or_color"}, %{"c1" => c, "c2" => c}),
    do: :error

  defp validate_premod_bindings(_pm, _bindings), do: :ok

  defp parse_part_slots_ci_color(slots, caps, slot_ctx) do
    Enum.zip(slots, caps)
    |> Enum.reduce_while({:ok, %{}}, fn {{name, type}, cap}, {:ok, acc} ->
      norm_cap = if type == :color, do: String.downcase(cap), else: cap

      case parse_single_part_slot(type, norm_cap, slot_ctx) do
        {:ok, val} -> {:cont, {:ok, Map.put(acc, name, val)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # --- Head Atom Matching (Compound Heads Before Simple Heads) ---

  defp match_head_atom(text, number, g) do
    # Order: stack -> compound / compound_token / compound_subtype_* ->
    # literal types/permanent/token/card/spell/player -> bare subtypes
    ordered =
      Enum.sort_by(g.heads, fn h ->
        {head_priority(h.kind), -h.literal_len, h.id}
      end)

    Enum.find_value(ordered, :nomatch, &try_match_head_candidate(&1, text, number, g))
  end

  defp try_match_head_candidate(%{kind: :typed_suffix}, _text, _number, _g), do: nil

  defp try_match_head_candidate(h, text, number, g) do
    case match_one_head(h, text, number, g) do
      {:ok, res} -> {:ok, res}
      :nomatch -> nil
    end
  end

  defp head_priority(:stack), do: 0
  defp head_priority(:compound), do: 1
  defp head_priority(:compound_token), do: 1
  defp head_priority(:compound_subtype_creature), do: 2
  defp head_priority(:compound_subtype_token), do: 2
  defp head_priority(:card_type), do: 3
  defp head_priority(:nonpermanent_type), do: 3
  defp head_priority(:permanent), do: 3
  defp head_priority(:token), do: 3
  defp head_priority(:card), do: 3
  defp head_priority(:spell), do: 3
  defp head_priority(:player), do: 3
  defp head_priority(:spell_subtype), do: 4
  defp head_priority(:subtype), do: 5
  defp head_priority(_), do: 6

  defp match_one_head(%{slots: []} = h, text, number, _g) do
    target = if number == :singular, do: h.singular, else: h.plural

    if String.downcase(text) == String.downcase(target) do
      {:ok,
       %{
         id: h.id,
         kind: h.kind,
         card_type: h.card_type,
         ir: h.ir,
         damageable?: h.damageable?,
         allow_before_card?: h.allow_before_card?,
         allow_before_spell?: h.allow_before_spell?,
         subtype: nil,
         part_ids: [h.id]
       }}
    else
      :nomatch
    end
  end

  defp match_one_head(h, text, number, g) do
    comp = if number == :singular, do: h.sing_compiled, else: h.plur_compiled
    slot_ctx = %{keywords: g.keywords}

    with captures when is_list(captures) <-
           Regex.run(comp.regex, text, capture: :all_but_first),
         {:ok, bindings} <- parse_part_slots(comp.slots, captures, slot_ctx),
         {:ok, inst_ir} <- Instantiator.instantiate(h.ir, bindings) do
      st = Map.get(bindings, "st")

      dmg? =
        h.damageable? or
          (h.kind == :subtype and is_binary(st) and Subtypes.set_of(st) == :planeswalker)

      {:ok,
       %{
         id: h.id,
         kind: h.kind,
         card_type: h.card_type,
         ir: inst_ir,
         damageable?: dmg?,
         allow_before_card?: h.allow_before_card?,
         allow_before_spell?: h.allow_before_spell?,
         subtype: st,
         part_ids: [h.id]
       }}
    else
      _ -> :nomatch
    end
  end

  # --- Step 7: Suffix, Zone & Branch Validation ---

  defp validate_branches_and_suffix(branches, suffix_kind, zone_part, quals, ctrl) do
    with :ok <- validate_suffix_whitelist(branches, suffix_kind),
         :ok <- validate_nonpermanent_types(branches, suffix_kind) do
      validate_base_zone_consistency(branches, suffix_kind, zone_part, quals, ctrl)
    end
  end

  defp validate_suffix_whitelist(_branches, nil), do: :ok

  defp validate_suffix_whitelist(branches, :card) do
    if Enum.all?(branches, & &1.head.allow_before_card?) do
      :ok
    else
      {:error, :head_forbidden_before_card}
    end
  end

  defp validate_suffix_whitelist(branches, :spell) do
    if Enum.all?(branches, & &1.head.allow_before_spell?) do
      :ok
    else
      {:error, :head_forbidden_before_spell}
    end
  end

  defp validate_nonpermanent_types(branches, nil) do
    bad? =
      Enum.any?(branches, fn b ->
        b.head.kind in [:nonpermanent_type, :spell_subtype] and
          not Map.get(b, :branch_spell?, false)
      end)

    if bad?, do: {:error, :nonpermanent_type_without_card_or_spell}, else: :ok
  end

  defp validate_nonpermanent_types(_branches, _suffix_kind), do: :ok

  defp validate_base_zone_consistency(branches, suffix_kind, zone_part, quals, ctrl) do
    kinds = Enum.map(branches, & &1.head.kind) |> Enum.uniq()
    base = derive_base(branches, suffix_kind)

    with :ok <- check_list_head_kinds(branches, kinds, suffix_kind),
         :ok <- check_card_zone_consistency(base, zone_part, quals) do
      check_controller_base_consistency(ctrl, base)
    end
  end

  defp check_list_head_kinds(branches, _kinds, _suffix_kind) when length(branches) <= 1 do
    if Enum.any?(branches, &Map.get(&1, :branch_spell?, false)) do
      {:error, :branch_spell_suffix_requires_mixed_stack_list}
    else
      :ok
    end
  end

  defp check_list_head_kinds(branches, kinds, suffix_kind) do
    if mixed_stack_list?(branches, kinds, suffix_kind) do
      :ok
    else
      check_non_mixed_list_kinds(branches, kinds, suffix_kind)
    end
  end

  defp mixed_stack_list?(branches, kinds, nil) do
    :stack in kinds and
      Enum.all?(branches, fn b ->
        (b.head.kind == :stack and b.head.ir != :stack_object) or
          b.head.kind == :spell or
          Map.get(b, :branch_spell?, false)
      end)
  end

  defp mixed_stack_list?(_branches, _kinds, _suffix_kind), do: false

  defp check_non_mixed_list_kinds(branches, kinds, suffix_kind) do
    cond do
      Enum.any?(branches, &Map.get(&1, :branch_spell?, false)) ->
        {:error, :branch_spell_suffix_requires_mixed_stack_list}

      :stack in kinds ->
        {:error, :stack_head_in_list}

      :card in kinds ->
        {:error, :bare_card_in_list}

      :spell in kinds ->
        {:error, :bare_spell_in_list}

      Enum.count(branches, &(&1.head.kind == :player)) > 1 ->
        {:error, :multiple_player_heads_in_list}

      bare_permanent_in_list?(branches, kinds, suffix_kind) ->
        {:error, :bare_permanent_in_list}

      true ->
        :ok
    end
  end

  defp bare_permanent_in_list?(branches, kinds, nil) do
    :permanent in kinds and :player not in kinds and
      (Enum.any?(branches, &(&1.head.kind != :permanent)) or
         Enum.any?(branches, &(&1.premods == [])))
  end

  defp bare_permanent_in_list?(_branches, _kinds, _suffix_kind), do: false

  defp check_card_zone_consistency(base, zone_part, quals) do
    has_off_bf? = Enum.any?(quals, &(&1.part.id == "subj_qual_not_on_battlefield"))

    cond do
      not is_nil(zone_part) and base not in [:card, :permanent_card] ->
        {:error, {:zone_requires_card_head, base}}

      base in [:card, :permanent_card] and is_nil(zone_part) and not has_off_bf? ->
        {:error, :card_without_zone_or_off_bf_qualifier}

      true ->
        :ok
    end
  end

  defp check_controller_base_consistency(nil, _base), do: :ok

  defp check_controller_base_consistency(ctrl, base) do
    if controller_base_allowed?(ctrl, base),
      do: :ok,
      else: {:error, {:controller_not_allowed_on_base, ctrl.id, base}}
  end

  defp controller_base_allowed?(ctrl, :permanent_card), do: :card in ctrl.allowed_bases
  defp controller_base_allowed?(ctrl, :stack_object), do: :stack in ctrl.allowed_bases
  defp controller_base_allowed?(_ctrl, :mixed_player_object), do: false
  defp controller_base_allowed?(ctrl, base), do: base in ctrl.allowed_bases

  defp derive_base(branches, :card) do
    case branches do
      [%{head: %{kind: :permanent}}] -> :permanent_card
      _ -> :card
    end
  end

  defp derive_base(_branches, :spell), do: :spell

  defp derive_base(branches, nil) do
    kinds = Enum.map(branches, & &1.head.kind)

    cond do
      Enum.all?(kinds, &(&1 == :player)) -> :player
      :player in kinds -> :mixed_player_object
      :stack in kinds -> :stack_object
      kinds == [:spell] -> :spell
      kinds == [:card] -> :card
      true -> :permanent
    end
  end

  # --- Step 8: Scope Rules & Combinator Enablement ---

  defp apply_scope_rules(ctx) do
    base = derive_base(ctx.branches, ctx.suffix_kind)
    eff_zone = effective_zone(base, ctx.zone_part)

    with :ok <- check_player_other_rule(base, ctx.hdr),
         :ok <- check_mixed_player_object_rules(base, ctx.hdr, ctx.branches, ctx.ctrl, ctx.quals),
         :ok <- check_premod_zones(ctx.branches, eff_zone),
         :ok <- check_qualifier_zones(ctx.quals, eff_zone, base),
         {:ok, shared_premods, branch_list, premod_combs} <-
           scope_premods(ctx.branches, ctx.g),
         {:ok, ctrl_combs} <- scope_controller(ctx.branches, ctx.ctrl, base, ctx.g),
         {:ok, scoped_branches, shared_quals, qual_combs} <-
           scope_qualifiers(branch_list, ctx.quals, ctx.g) do
      {:ok,
       %{
         base: base,
         eff_zone: eff_zone,
         shared_premods: shared_premods,
         branches: scoped_branches,
         shared_quals: shared_quals,
         combinators: Enum.uniq(premod_combs ++ ctrl_combs ++ qual_combs)
       }}
    end
  end

  # Reject "other" on non-target player phrases (e.g. "each other player" /
  # "each other opponent") and on mixed player/object phrases.
  defp check_player_other_rule(:player, %{other?: true, mode: mode}) when mode != :target do
    {:error, :other_disallowed_on_non_target_player}
  end

  defp check_player_other_rule(:mixed_player_object, %{other?: true}) do
    {:error, :other_disallowed_on_mixed_player_object}
  end

  defp check_player_other_rule(_base, _hdr), do: :ok

  defp check_mixed_player_object_rules(:mixed_player_object, hdr, branches, ctrl, quals) do
    has_premod? = Enum.any?(branches, &(&1.premods != []))

    cond do
      hdr.mode != :target -> {:error, {:mass_mode_disallowed_on_player_object_list, hdr.mode}}
      not is_nil(ctrl) -> {:error, :controller_disallowed_on_player_object_list}
      quals != [] -> {:error, :qualifier_disallowed_on_player_object_list}
      has_premod? -> {:error, :premod_disallowed_on_player_object_list}
      true -> :ok
    end
  end

  defp check_mixed_player_object_rules(_base, _hdr, _branches, _ctrl, _quals), do: :ok

  defp effective_zone(:player, _), do: :player
  defp effective_zone(:spell, _), do: :stack
  defp effective_zone(:stack_object, _), do: :stack
  defp effective_zone(base, nil) when base in [:card, :permanent_card], do: :card
  defp effective_zone(base, _z) when base in [:card, :permanent_card], do: :graveyard
  defp effective_zone(_, _), do: :battlefield

  defp check_premod_zones(branches, eff_zone) do
    Enum.reduce_while(branches, :ok, &check_branch_premod_zones(&1, &2, eff_zone))
  end

  defp check_branch_premod_zones(branch, :ok, eff_zone) do
    case Enum.find(branch.premods, fn pm -> not premod_zone_ok?(pm.part, eff_zone) end) do
      nil -> {:cont, :ok}
      bad -> {:halt, {:error, {:premod_not_allowed_in_zone, bad.part.id, eff_zone}}}
    end
  end

  defp premod_zone_ok?(part, :card), do: :graveyard in part.allowed_zones
  defp premod_zone_ok?(part, z), do: z in part.allowed_zones

  defp check_qualifier_zones(quals, eff_zone, base) do
    Enum.reduce_while(quals, :ok, fn q, :ok ->
      cond do
        q.part.scope_rule == :stack_only and base not in [:stack_object, :spell] ->
          {:halt, {:error, {:stack_qualifier_on_non_stack, q.part.id, base}}}

        eff_zone not in q.part.allowed_zones ->
          {:halt, {:error, {:qualifier_not_allowed_in_zone, q.part.id, eff_zone}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # Pre-modifier scoping on single vs. multi-branch head lists.
  defp scope_premods([single], _g) do
    with :ok <- check_branch_premods_compatible(single) do
      {:ok, single.premods, [%{single | premods: []}], []}
    end
  end

  defp scope_premods([first | rest] = branches, g) do
    rest_has_pre? = Enum.any?(rest, &(&1.premods != []))

    any_compound? =
      Enum.any?(
        branches,
        &(&1.head.kind in [
            :compound,
            :compound_token,
            :compound_subtype_creature,
            :compound_subtype_token
          ])
      )

    cond do
      # Branch 2+ carries explicit pre-modifier(s) -> all pre-modifiers are branch-local
      rest_has_pre? ->
        with :ok <- require_combinator(g, "subj_comb_list_branch_premod"),
             :ok <- check_all_branches_compatible(branches) do
          {:ok, [], branches, ["subj_comb_list_branch_premod"]}
        end

      # Only branch 1 carries pre-modifiers -> distribute iff compatible with EVERY branch
      first.premods != [] ->
        with :ok <- require_combinator(g, "subj_comb_list_shared_premod"),
             :ok <- check_shared_premods_compatible(first.premods, branches) do
          clean = Enum.map(branches, &%{&1 | premods: []})
          {:ok, first.premods, clean, ["subj_comb_list_shared_premod"]}
        end

      # Compound head inside a multi-branch list with 0 explicit pre-mods (e.g. "artifact creatures and Vehicles")
      any_compound? ->
        with :ok <- require_combinator(g, "subj_comb_list_branch_premod") do
          {:ok, [], branches, ["subj_comb_list_branch_premod"]}
        end

      true ->
        {:ok, [], branches, []}
    end
  end

  defp check_all_branches_compatible(branches) do
    Enum.reduce_while(branches, :ok, fn b, :ok ->
      case check_branch_premods_compatible(b) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_branch_premods_compatible(%{premods: pms, head: head}) do
    Enum.reduce_while(pms, :ok, fn pm, :ok ->
      if premod_compatible_with_head?(pm.part.scope_class, pm.ir, head) do
        {:cont, :ok}
      else
        {:halt, {:error, {:incompatible_premod_for_head, pm.part.id, head.id}}}
      end
    end)
  end

  defp check_shared_premods_compatible(pms, branches) do
    Enum.reduce_while(pms, :ok, fn pm, :ok ->
      ok? =
        Enum.all?(branches, fn b ->
          shared_premod_compatible_with_head?(pm.part.scope_class, pm.ir, b.head)
        end)

      if ok?, do: {:cont, :ok}, else: {:halt, {:error, {:ambiguous_shared_premod, pm.part.id}}}
    end)
  end

  defp shared_premod_compatible_with_head?(sc, _ir, _head)
       when sc in [:land_only, :creature_combat],
       do: false

  defp shared_premod_compatible_with_head?(sc, ir, head),
    do: premod_compatible_with_head?(sc, ir, head)

  defp premod_compatible_with_head?(:universal, _ir, %{kind: k}), do: k not in [:player, :stack]

  defp premod_compatible_with_head?(:universal_permanent, _ir, %{kind: k}),
    do: k not in [:player, :stack, :card, :spell, :nonpermanent_type, :spell_subtype]

  defp premod_compatible_with_head?(:land_only, _ir, head),
    do: :land in head_card_types(head)

  defp premod_compatible_with_head?(:nonland, _ir, %{kind: k} = head),
    do: k not in [:player, :stack] and :land not in head_card_types(head)

  defp premod_compatible_with_head?(:noncreature, _ir, %{kind: k} = head),
    do: k not in [:player, :stack] and :creature not in head_card_types(head)

  defp premod_compatible_with_head?(:nonartifact, _ir, %{kind: k} = head),
    do: k not in [:player, :stack] and :artifact not in head_card_types(head)

  defp premod_compatible_with_head?(:nonenchantment, _ir, %{kind: k} = head),
    do: k not in [:player, :stack] and :enchantment not in head_card_types(head)

  defp premod_compatible_with_head?(:creature_combat, _ir, %{kind: :token}), do: true

  defp premod_compatible_with_head?(:creature_combat, _ir, %{kind: :subtype, subtype: st})
       when is_binary(st),
       do: Subtypes.set_of(st) == :creature

  defp premod_compatible_with_head?(:creature_combat, _ir, head),
    do: :creature in head_card_types(head)

  defp premod_compatible_with_head?(:non_subtype, {:not, {:subtype, st}}, head)
       when is_binary(st) do
    case head.kind do
      k when k in [:permanent, :card, :spell, :token] ->
        true

      k when k in [:card_type, :compound, :compound_token] ->
        Subtypes.correlated?(Subtypes.set_of(st), head_card_types(head))

      _ ->
        false
    end
  end

  defp premod_compatible_with_head?(:non_spell_subtype, _ir, head) do
    head.kind in [:nonpermanent_type, :spell, :card]
  end

  defp premod_compatible_with_head?(_, _, _), do: false

  defp head_card_types(%{ir: ir, card_type: ct}) do
    ir_types =
      if is_list(ir) do
        for {:type, t} <- ir, do: t
      else
        []
      end

    if is_atom(ct) and not is_nil(ct) do
      Enum.uniq([ct | ir_types])
    else
      Enum.uniq(ir_types)
    end
  end

  # Controller scoping: a shared controller across a multi-branch head list
  # requires the explicit `subj_comb_list_shared_controller` combinator.
  defp scope_controller(branches, ctrl, _base, g)
       when length(branches) >= 2 and not is_nil(ctrl) do
    with :ok <- require_combinator(g, "subj_comb_list_shared_controller") do
      {:ok, ["subj_comb_list_shared_controller"]}
    end
  end

  defp scope_controller(_branches, _ctrl, _base, _g), do: {:ok, []}

  # Qualifier scoping on single vs. multi-branch head lists.
  defp scope_qualifiers([single], quals, _g) do
    Enum.reduce_while(quals, {:ok, []}, fn q, {:ok, acc} ->
      if single_branch_qualifier_ok?(q.part, single.head) do
        {:cont, {:ok, acc ++ [q]}}
      else
        {:halt, {:error, {:incompatible_qualifier_for_head, q.part.id, single.head.id}}}
      end
    end)
    |> case do
      {:ok, qs} -> {:ok, [single], qs, []}
      err -> err
    end
  end

  defp scope_qualifiers(branches, quals, g) do
    Enum.reduce_while(quals, {:ok, branches, [], []}, fn q, {:ok, b_acc, sq_acc, c_acc} ->
      case apply_list_qualifier(q, b_acc, g) do
        {:ok, next_b, next_sq, next_c} ->
          {:cont, {:ok, next_b, sq_acc ++ next_sq, c_acc ++ next_c}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp single_branch_qualifier_ok?(%{id: id}, head)
       when id in [
              "subj_qual_power_lte",
              "subj_qual_power_gte",
              "subj_qual_toughness_lte",
              "subj_qual_toughness_gte",
              "subj_qual_of_chosen_type"
            ] do
    creature_head?(head)
  end

  defp single_branch_qualifier_ok?(%{id: "subj_qual_from_source"}, %{kind: :stack, ir: ir})
       when ir != :stack_object,
       do: true

  defp single_branch_qualifier_ok?(%{id: "subj_qual_from_source"}, _head), do: false

  defp single_branch_qualifier_ok?(%{scope_rule: :subtype_list}, head) do
    head.kind in [:card_type, :permanent, :card, :spell, :token]
  end

  defp single_branch_qualifier_ok?(_part, %{kind: :player}), do: false
  defp single_branch_qualifier_ok?(_part, _head), do: true

  defp apply_list_qualifier(%{part: %{scope_rule: :shared_mv}} = q, branches, g) do
    with :ok <- require_combinator(g, "subj_comb_list_shared_mv") do
      {:ok, branches, [q], ["subj_comb_list_shared_mv"]}
    end
  end

  defp apply_list_qualifier(%{part: %{scope_rule: :shared}} = q, branches, g) do
    if q.part.id == "subj_qual_of_chosen_type" and
         not Enum.all?(branches, &creature_head?(&1.head)) do
      {:error, {:incompatible_qualifier_for_head, q.part.id, :non_creature_list}}
    else
      with :ok <- require_combinator(g, "subj_comb_list_shared_qual") do
        {:ok, branches, [q], ["subj_comb_list_shared_qual"]}
      end
    end
  end

  defp apply_list_qualifier(%{part: %{scope_rule: :constraint_only}} = q, branches, _g) do
    {:ok, branches, [q], []}
  end

  defp apply_list_qualifier(%{part: %{scope_rule: :creature_narrow}} = q, branches, g) do
    last = List.last(branches)
    init = Enum.drop(branches, -1)

    cond do
      Enum.all?(branches, &creature_head?(&1.head)) ->
        with :ok <- require_combinator(g, "subj_comb_list_shared_qual") do
          {:ok, branches, [q], ["subj_comb_list_shared_qual"]}
        end

      last.head.id == "subj_head_creature" and Enum.all?(init, &(not creature_head?(&1.head))) ->
        with :ok <- require_combinator(g, "subj_comb_list_narrow_creature_qual") do
          updated_last = Map.update(last, :local_quals, [q], &(&1 ++ [q]))
          {:ok, init ++ [updated_last], [], ["subj_comb_list_narrow_creature_qual"]}
        end

      true ->
        {:error, {:ambiguous_list_qualifier, q.part.id}}
    end
  end

  defp apply_list_qualifier(%{part: part}, _branches, _g) do
    {:error, {:qualifier_disallowed_on_list, part.id}}
  end

  defp creature_head?(%{card_type: :creature}), do: true

  defp creature_head?(%{kind: :subtype, subtype: st}) when is_binary(st),
    do: Subtypes.set_of(st) == :creature

  defp creature_head?(_), do: false

  # --- Step 9: Canonical AST Construction & Shorthand Folding ---

  defp build_final_ast(%{
         hdr: hdr,
         count: count,
         scoped: scoped,
         ctrl: ctrl,
         quals: quals,
         zone_part: zone_part,
         suffix_ids: suffix_ids,
         qual_nested: qual_nested,
         contract: contract
       }) do
    with {:ok, constraint} <- derive_constraint(hdr, quals, zone_part, count) do
      pred = build_canonical_predicate(hdr, scoped, ctrl, zone_part, contract)
      dmg? = derive_damageable(scoped, hdr)
      crea? = derive_creature_only(scoped)
      inst_sorc? = derive_instant_or_sorcery_only(scoped)

      part_ids =
        collect_part_ids(hdr, scoped, ctrl, quals, zone_part, suffix_ids)

      part_contributions =
        collect_part_contributions(hdr, count, scoped, ctrl, quals, zone_part, suffix_ids)

      {:ok,
       %{
         header: hdr,
         count: count,
         base: scoped.base,
         entity_kind: derive_entity_kind(scoped.base),
         eff_zone: scoped.eff_zone,
         zone_part: zone_part,
         pred: pred,
         damageable?: dmg?,
         creature_only?: crea?,
         constraint: constraint,
         instant_or_sorcery_only?: inst_sorc?,
         part_ids: part_ids,
         part_contributions: part_contributions,
         nested_ids: qual_nested
       }}
    end
  end

  defp derive_constraint(hdr, quals, zone_part, count) do
    bad_q =
      Enum.find(quals, fn q ->
        (q.part.scope_rule == :constraint_only or not is_nil(q.constraint)) and
          not (hdr.mode == :target and plural_target_count?(count))
      end)

    if bad_q do
      {:error, {:constraint_qualifier_requires_plural_target, bad_q.part.id, hdr.mode, count}}
    else
      do_derive_constraint(quals, zone_part, count)
    end
  end

  defp do_derive_constraint(quals, zone_part, count) do
    q_cs = quals |> Enum.map(& &1.constraint) |> Enum.reject(&is_nil/1)

    z_cs =
      if not is_nil(zone_part) and zone_part.plural_same_zone? and plural_target_count?(count) do
        [:same_zone]
      else
        []
      end

    case Enum.uniq(q_cs ++ z_cs) do
      [] -> {:ok, nil}
      [single] -> {:ok, single}
      many -> {:error, {:conflicting_target_constraints, many}}
    end
  end

  defp derive_entity_kind(:player), do: :player
  defp derive_entity_kind(:mixed_player_object), do: :mixed_player_object
  defp derive_entity_kind(:spell), do: :spell
  defp derive_entity_kind(:stack_object), do: :stack
  defp derive_entity_kind(b) when b in [:card, :permanent_card], do: :card
  defp derive_entity_kind(:permanent), do: :object

  defp derive_damageable(%{base: :player}, _hdr), do: true

  defp derive_damageable(%{base: :mixed_player_object, branches: branches}, _hdr) do
    Enum.all?(branches, &(&1.head.kind == :player or &1.head.damageable?))
  end

  defp derive_damageable(%{base: :permanent, branches: branches, shared_premods: spms}, _hdr) do
    has_combat_pre? =
      Enum.any?(spms, &(&1.part.scope_class == :creature_combat))

    Enum.all?(branches, fn b ->
      b.head.damageable? or has_combat_pre? or
        Enum.any?(b.premods, &(&1.part.scope_class == :creature_combat))
    end)
  end

  defp derive_damageable(_, _), do: false

  defp derive_creature_only(%{base: :permanent, branches: branches}) do
    Enum.all?(branches, &(&1.head.card_type == :creature))
  end

  defp derive_creature_only(_), do: false

  defp derive_instant_or_sorcery_only(%{base: :card, branches: branches}) do
    branches != [] and Enum.all?(branches, &(&1.head.card_type in [:instant, :sorcery]))
  end

  defp derive_instant_or_sorcery_only(_), do: false

  defp build_canonical_predicate(hdr, %{base: :player, branches: [%{head: h}]}, _ctrl, _z, _c) do
    if hdr.other? do
      {:and, [:other_contextual, h.ir]}
    else
      h.ir
    end
  end

  defp build_canonical_predicate(_hdr, %{base: :mixed_player_object, branches: branches}, _, _, _) do
    disj =
      Enum.map(branches, fn
        %{head: %{kind: :player, ir: atom}} -> atom
        %{head: %{ir: ir}} -> {:and, [:permanent | ir]}
      end)

    {:or, disj}
  end

  # Assemble conjuncts in a deterministic canonical order (other, base,
  # negated subtypes, heads, shared pre-modifiers, chosen color, controller,
  # remaining qualifiers, graveyard zone/extra predicates) before shorthand folding.
  defp build_canonical_predicate(hdr, scoped, ctrl, zone_part, contract) do
    other_part =
      cond do
        not hdr.other? -> []
        contract.allow_in_static -> [:other]
        true -> [:other_contextual]
      end

    {pre_neg_subtypes, other_shared_premods} =
      Enum.split_with(scoped.shared_premods, &(&1.part.scope_class == :non_subtype))

    head_preds = build_head_predicates(scoped.branches, scoped.base)
    shared_pre_preds = Enum.map(other_shared_premods, & &1.ir)

    {chosen_color_quals, rest_quals} =
      Enum.split_with(scoped.shared_quals, &(&1.part.id == "subj_qual_of_chosen_color"))

    ctrl_preds = if is_nil(ctrl), do: [], else: ctrl.ir

    qual_preds =
      rest_quals
      |> Enum.map(& &1.ir)
      |> Enum.reject(&is_nil/1)

    chosen_color_preds = Enum.map(chosen_color_quals, & &1.ir)

    {target_zone_preds, post_zone_preds} =
      if hdr.mode == :target and not is_nil(zone_part) do
        tz =
          if is_nil(zone_part.target_in_zone),
            do: [],
            else: [{:in_zone, zone_part.target_in_zone}]

        pz = if is_nil(zone_part.extra_pred), do: [], else: [zone_part.extra_pred]
        {tz, pz}
      else
        {[], []}
      end

    neg_sub_preds = Enum.map(pre_neg_subtypes, & &1.ir)

    raw_conjuncts =
      other_part ++
        [scoped.base] ++
        neg_sub_preds ++
        head_preds ++
        shared_pre_preds ++
        chosen_color_preds ++
        ctrl_preds ++
        qual_preds ++
        target_zone_preds ++
        post_zone_preds

    fold_canonical_conjuncts(raw_conjuncts)
  end

  defp build_head_predicates([%{head: h, premods: []}], base) do
    head_ir_for_base(h, base, true)
  end

  defp build_head_predicates(branches, base) do
    # Factor identical heads with branch-local color/simple premods (e.g. "White creatures and black creatures")
    heads_same? =
      branches |> Enum.map(&{&1.head.id, &1.head.ir}) |> Enum.uniq() |> length() == 1 and
        Enum.all?(branches, &(Map.get(&1, :local_quals, []) == [] and length(&1.premods) == 1))

    if heads_same? do
      first_h = hd(branches).head
      pre_or = {:or, Enum.map(branches, &hd(&1.premods).ir)}
      head_ir_for_base(first_h, base, false) ++ [pre_or]
    else
      disj = Enum.map(branches, &build_single_branch_disjunct(&1, base))
      [{:or, disj}]
    end
  end

  defp build_single_branch_disjunct(b, :stack_object) do
    h_ir =
      cond do
        b.head.kind == :spell -> [:spell]
        Map.get(b, :branch_spell?, false) -> [:spell | head_ir_for_base(b.head, :spell, false)]
        true -> head_ir_for_base(b.head, :stack_object, false)
      end

    p_ir = Enum.map(b.premods, & &1.ir)
    lq_ir = b |> Map.get(:local_quals, []) |> Enum.map(& &1.ir)
    collapse_and(h_ir ++ p_ir ++ lq_ir)
  end

  defp build_single_branch_disjunct(b, base) do
    h_ir = head_ir_for_base(b.head, base, false)
    p_ir = Enum.map(b.premods, & &1.ir)
    lq_ir = b |> Map.get(:local_quals, []) |> Enum.map(& &1.ir)
    collapse_and(h_ir ++ p_ir ++ lq_ir)
  end

  # CR 110.4b: "permanent spell" expands to permanent spell types (excluding lands).
  # CR 110.4a: "permanent" inside a multi-branch card list expands to permanent card types.
  defp head_ir_for_base(%{kind: :permanent}, :spell, _single?), do: [@permanent_spell_types_or]
  defp head_ir_for_base(%{kind: :permanent}, :card, false), do: [@permanent_card_types_or]
  defp head_ir_for_base(%{kind: :permanent}, :permanent_card, _single?), do: []
  defp head_ir_for_base(%{kind: :permanent}, :permanent, _single?), do: []
  defp head_ir_for_base(%{kind: :card}, :card, _single?), do: []
  defp head_ir_for_base(%{kind: :spell}, :spell, _single?), do: []
  defp head_ir_for_base(%{kind: :stack, ir: :stack_object}, :stack_object, _single?), do: []
  defp head_ir_for_base(%{ir: list}, _base, _single?) when is_list(list), do: list
  defp head_ir_for_base(%{ir: atom}, _base, _single?), do: [atom]

  # Fold canonical conjunct prefixes into compact IR atoms
  # (`:creature_spell`, `:noncreature_spell`, `:nonland_permanent`).
  defp fold_canonical_conjuncts([single]), do: single
  defp fold_canonical_conjuncts([:spell, {:type, :creature}]), do: :creature_spell
  defp fold_canonical_conjuncts([:spell, {:not, {:type, :creature}}]), do: :noncreature_spell

  defp fold_canonical_conjuncts([:permanent, {:not, {:type, :land}} | rest]) do
    case [:nonland_permanent | rest] do
      [single] -> single
      list -> {:and, list}
    end
  end

  defp fold_canonical_conjuncts(list), do: {:and, list}

  defp collapse_and([single]), do: single
  defp collapse_and(list) when is_list(list), do: {:and, list}

  defp collect_part_ids(hdr, scoped, ctrl, quals, zone_part, suffix_ids) do
    hdr_ids = if hdr.pattern == "", do: [], else: [hdr.id]
    sp_ids = Enum.map(scoped.shared_premods, & &1.part.id)

    b_ids =
      Enum.flat_map(scoped.branches, fn b ->
        Enum.map(b.premods, & &1.part.id) ++
          b.head.part_ids ++
          Enum.map(Map.get(b, :local_quals, []), & &1.part.id)
      end)

    c_ids = if is_nil(ctrl), do: [], else: [ctrl.id]
    q_ids = Enum.map(quals, & &1.part.id)
    z_ids = if is_nil(zone_part), do: [], else: [zone_part.id]

    each_of_comb = if hdr.each_of?, do: ["subj_comb_each_of_up_to_n"], else: []

    Enum.uniq(
      hdr_ids ++
        sp_ids ++
        b_ids ++ suffix_ids ++ c_ids ++ q_ids ++ z_ids ++ each_of_comb ++ scoped.combinators
    )
  end

  defp collect_part_contributions(hdr, count, scoped, ctrl, quals, zone_part, suffix_ids) do
    hdr_c = if hdr.pattern == "", do: [], else: [{hdr.id, header_contribution(hdr, count)}]
    sp_c = Enum.map(scoped.shared_premods, &{&1.part.id, &1.ir})

    b_c =
      Enum.flat_map(scoped.branches, fn b ->
        Enum.map(b.premods, &{&1.part.id, &1.ir}) ++
          [{b.head.id, head_contribution(b.head, scoped.base)}] ++
          Enum.map(Map.get(b, :local_quals, []), &{&1.part.id, qualifier_contribution(&1)})
      end)

    suf_c = Enum.map(suffix_ids, &{&1, scoped.base})
    c_c = if is_nil(ctrl), do: [], else: [{ctrl.id, collapse_and(ctrl.ir)}]
    q_c = Enum.map(quals, &{&1.part.id, qualifier_contribution(&1)})
    z_c = if is_nil(zone_part), do: [], else: [{zone_part.id, zone_contribution(hdr, zone_part)}]

    each_of_c =
      if hdr.each_of?,
        do: [{"subj_comb_each_of_up_to_n", {:combinator, :targeting_each_of}}],
        else: []

    comb_c = Enum.map(scoped.combinators, &{&1, {:combinator, combinator_label(&1)}})

    Enum.uniq(hdr_c ++ sp_c ++ b_c ++ suf_c ++ c_c ++ q_c ++ z_c ++ each_of_c ++ comb_c)
  end

  defp header_contribution(%{mode: :target, other?: true}, count), do: {:target, count, :other}
  defp header_contribution(%{mode: :target}, count), do: {:target, count}
  defp header_contribution(%{mode: :bare_plural, other?: true}, _count), do: :other
  defp header_contribution(%{mode: mode, other?: true}, _count), do: {mode, :other}
  defp header_contribution(%{mode: mode}, _count), do: mode

  defp head_contribution(%{kind: :permanent}, :spell), do: @permanent_spell_types_or
  defp head_contribution(%{kind: :permanent}, :permanent_card), do: :permanent_card
  defp head_contribution(%{kind: :permanent}, :permanent), do: :permanent
  defp head_contribution(%{kind: :permanent}, :card), do: @permanent_card_types_or
  defp head_contribution(%{kind: :card}, _base), do: :card
  defp head_contribution(%{kind: :spell}, _base), do: :spell
  defp head_contribution(%{kind: :stack, ir: :stack_object}, _base), do: :stack_object
  defp head_contribution(%{ir: list}, _base) when is_list(list), do: collapse_and(list)
  defp head_contribution(%{ir: atom}, _base), do: atom

  defp qualifier_contribution(%{ir: nil, constraint: c}), do: {:constraint, c}
  defp qualifier_contribution(%{ir: ir}), do: ir

  defp zone_contribution(%{mode: :target}, z) do
    parts =
      Enum.reject(
        [
          if(z.target_in_zone, do: {:in_zone, z.target_in_zone}),
          z.extra_pred
        ],
        &is_nil/1
      )

    case parts do
      [single] -> single
      many -> {:and, many}
    end
  end

  defp zone_contribution(_hdr, z), do: {:zone, z.mass_zone}

  defp combinator_label("subj_comb_list_shared_controller"), do: :shared_controller
  defp combinator_label("subj_comb_list_shared_mv"), do: :shared_mv
  defp combinator_label("subj_comb_list_shared_qual"), do: :shared_qualifier
  defp combinator_label("subj_comb_list_narrow_creature_qual"), do: :narrow_creature_qualifier
  defp combinator_label("subj_comb_list_shared_premod"), do: :shared_premod
  defp combinator_label("subj_comb_list_branch_premod"), do: :branch_premod
  defp combinator_label(other), do: other

  # --- Step 10: Domain Contract Verification & IR Projection ---

  defp project_and_verify(domain, contract, raw, ast) do
    with :ok <- verify_contract(domain, contract, ast),
         {:ok, ir} <- project_ir(contract.ir_shape, ast) do
      breakdown = %{
        kind: :grammar,
        domain: domain,
        phrase: raw,
        part_ids: ast.part_ids,
        part_contributions: ast.part_contributions,
        ir: ir
      }

      {:ok, ir,
       %{
         subject_ids: ast.part_ids,
         nested_ids: ast.nested_ids,
         breakdowns: [breakdown]
       }}
    end
  end

  defp verify_contract(domain, contract, ast) do
    with :ok <- verify_contract_mode_and_count(domain, contract, ast),
         :ok <- verify_contract_zone_and_entity(domain, contract, ast) do
      verify_contract_predicates(domain, contract, ast)
    end
  end

  defp verify_contract_mode_and_count(domain, contract, ast) do
    cond do
      ast.header.mode not in contract.allowed_modes ->
        {:error, {:mode_not_allowed, domain, ast.header.mode}}

      ast.header.each_of? and not contract.allow_each_of ->
        {:error, {:each_of_not_allowed, domain}}

      not count_matches_class?(ast.count, contract.count_class) ->
        {:error, {:count_not_allowed, domain, ast.count}}

      true ->
        :ok
    end
  end

  defp verify_contract_zone_and_entity(domain, contract, ast) do
    cond do
      ast.eff_zone not in contract.allowed_zones ->
        {:error, {:zone_not_allowed, domain, ast.eff_zone}}

      ast.entity_kind not in contract.allowed_entities ->
        {:error, {:entity_not_allowed, domain, ast.entity_kind}}

      true ->
        :ok
    end
  end

  defp verify_contract_predicates(domain, contract, ast) do
    cond do
      contract.require_damageable and not ast.damageable? ->
        {:error, {:not_damageable, domain}}

      contract.require_creature_only and not ast.creature_only? ->
        {:error, {:requires_creature_only, domain}}

      Map.get(contract, :require_instant_or_sorcery, false) and not ast.instant_or_sorcery_only? ->
        {:error, {:requires_instant_or_sorcery, domain}}

      true ->
        :ok
    end
  end

  defp count_matches_class?(nil, cls),
    do: cls in [:mass, :singular_or_mass, :any_target_or_mass]

  defp count_matches_class?(1, cls),
    do: cls in [:singular_target, :exact_one_target, :singular_or_mass, :any_target_or_mass]

  defp count_matches_class?({:up_to, 1}, cls),
    do: cls in [:singular_target, :singular_or_mass, :any_target_or_mass]

  defp count_matches_class?(c, cls) do
    plural_target_count?(c) and cls in [:plural_target, :any_target_or_mass]
  end

  defp plural_target_count?(n) when is_integer(n) and n > 1, do: true
  defp plural_target_count?({:up_to, n}) when is_integer(n) and n > 1, do: true
  defp plural_target_count?({:range, _, :infinity}), do: true
  defp plural_target_count?({:range, _, max_n}) when is_integer(max_n) and max_n > 1, do: true
  defp plural_target_count?(_), do: false

  defp project_ir(:predicate, %{constraint: nil} = ast), do: {:ok, ast.pred}

  defp project_ir(:predicate, %{constraint: c}),
    do: {:error, {:constraint_not_supported_in_predicate, c}}

  defp project_ir(:target_spec, ast), do: {:ok, build_target_spec_ir(ast)}

  defp project_ir(:objects_in, %{constraint: nil} = ast), do: {:ok, build_objects_in_ir(ast)}

  defp project_ir(:objects_in, %{constraint: c}),
    do: {:error, {:constraint_not_supported_in_mass, c}}

  defp project_ir(:player, %{header: %{mode: :target}} = ast),
    do: {:ok, build_target_spec_ir(ast)}

  defp project_ir(:player, %{header: %{mode: :mass_each}, pred: :player}),
    do: {:ok, :each_player}

  defp project_ir(:player, %{header: %{mode: :mass_each}, pred: :opponent}),
    do: {:ok, :each_opponent}

  defp project_ir(:player, ast), do: {:error, {:unprojectable_player_subject, ast.pred}}

  defp project_ir(:damage, %{entity_kind: :player} = ast), do: project_ir(:player, ast)

  defp project_ir(:damage, %{header: %{mode: :target}} = ast),
    do: {:ok, build_target_spec_ir(ast)}

  defp project_ir(:damage, %{entity_kind: :mixed_player_object, header: %{mode: mode}}),
    do: {:error, {:mass_mode_disallowed_on_player_object_list, mode}}

  defp project_ir(:damage, ast), do: project_ir(:objects_in, ast)

  defp project_ir(:gy_target_or_mass, %{header: %{mode: :target}} = ast),
    do: {:ok, build_target_spec_ir(ast)}

  defp project_ir(:gy_target_or_mass, ast), do: project_ir(:objects_in, ast)

  defp build_target_spec_ir(%{pred: pred, count: 1, constraint: nil}), do: {:target_spec, pred}

  defp build_target_spec_ir(%{pred: pred, count: count, constraint: nil}),
    do: {:target_spec, pred, count}

  defp build_target_spec_ir(%{pred: pred, count: count, constraint: c}),
    do: {:target_spec, pred, count, c}

  defp build_objects_in_ir(%{eff_zone: :graveyard, zone_part: z, pred: pred}) do
    {:objects_in, z.mass_zone, pred}
  end

  defp build_objects_in_ir(%{pred: pred}) do
    {:objects_in, :battlefield, pred}
  end

  # --- Utility Helpers ---

  defp require_combinator(g, comb_id) do
    if SubjectGrammar.combinator_enabled?(g, comb_id) do
      :ok
    else
      {:error, {:disabled_combinator, comb_id}}
    end
  end

  defp parse_part_slots(slots, caps, slot_ctx) do
    Enum.zip(slots, caps)
    |> Enum.reduce_while({:ok, %{}}, fn {{name, type}, cap}, {:ok, acc} ->
      case parse_single_part_slot(type, cap, slot_ctx) do
        {:ok, val} -> {:cont, {:ok, Map.put(acc, name, val)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp parse_part_slots_with_nested(slots, caps, slot_ctx) do
    Enum.zip(slots, caps)
    |> Enum.reduce_while({:ok, %{}, []}, &parse_one_part_slot_with_nested(&1, &2, slot_ctx))
  end

  defp parse_one_part_slot_with_nested({{name, type}, cap}, {:ok, acc, nested}, slot_ctx) do
    case parse_single_part_slot(type, cap, slot_ctx) do
      {:ok, val} ->
        extra = if type == :keyword and is_atom(val), do: ["keyword:#{val}"], else: []
        {:cont, {:ok, Map.put(acc, name, val), nested ++ extra}}

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp parse_single_part_slot(:spell_subtype, raw, _slot_ctx) do
    trimmed = String.trim(raw)

    if Subtypes.spell_subtype?(trimmed) do
      {:ok, trimmed}
    else
      {:error, {:unknown_spell_subtype, raw}}
    end
  end

  defp parse_single_part_slot(:plural_number, raw, slot_ctx) do
    Slots.parse_value(:plural_number, String.downcase(String.trim(raw)), slot_ctx)
  end

  defp parse_single_part_slot(type, raw, slot_ctx) do
    Slots.parse_value(type, raw, slot_ctx)
  end
end
