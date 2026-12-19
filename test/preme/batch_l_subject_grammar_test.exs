defmodule Preme.BatchLSubjectGrammarTest do
  use ExUnit.Case, async: true

  alias Preme.CardPool
  alias Preme.Characteristics
  alias Preme.IR.Validator
  alias Preme.Predicate
  alias Preme.Subtypes
  alias Preme.TargetSpec

  alias Preme.Templates.{
    Checker,
    DryRun,
    Loader,
    Manifest,
    Matcher,
    MeaningDump,
    ScenarioGate,
    Slots,
    SubjectGrammar
  }

  alias Preme.Templates.Normalizer.NormalizedAbility

  setup_all do
    {:ok, main_lib} = Loader.load()

    # Filter out subject_parts and flat subjects already landed onto templates/
    # so the merged fixture remains valid as waves land.
    landed_ids = SubjectGrammar.checked_ids(main_lib.subject_parts) |> MapSet.new()
    landed_subject_ids = MapSet.new(main_lib.subjects, & &1.id)

    {:ok, raw_prop} =
      YamlElixir.read_from_file(Path.expand("../fixtures/subject_parts_proposed.yaml", __DIR__))

    filtered_sp =
      Map.new(raw_prop["subject_parts"] || %{}, fn {sec, entries} ->
        {sec, Enum.reject(entries, &MapSet.member?(landed_ids, &1["id"]))}
      end)

    filtered_subjects =
      Enum.reject(raw_prop["subjects"] || [], &MapSet.member?(landed_subject_ids, &1["id"]))

    filtered_doc =
      raw_prop
      |> Map.put("subject_parts", filtered_sp)
      |> Map.put("subjects", filtered_subjects)

    tmp_prop =
      Path.join(
        System.tmp_dir!(),
        "batch_l_subject_parts_#{System.unique_integer([:positive])}.json"
      )

    File.write!(tmp_prop, JSON.encode!(filtered_doc))
    on_exit(fn -> File.rm(tmp_prop) end)

    {:ok, loaded} = Loader.load_with_additions(Path.join(File.cwd!(), "templates"), tmp_prop)

    %{
      main_lib: main_lib,
      merged_lib: loaded.merged,
      main_ctx: %{
        subjects: main_lib.subjects_by_domain,
        keywords: main_lib.keywords,
        subject_parts: main_lib.subject_parts,
        library: main_lib
      },
      merged_ctx: %{
        subjects: loaded.merged.subjects_by_domain,
        keywords: loaded.merged.keywords,
        subject_parts: loaded.merged.subject_parts,
        library: loaded.merged
      }
    }
  end

  defp tmp_dir!(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp norm(text) do
    %NormalizedAbility{line: 1, raw: text, text: text, bullets: nil}
  end

  describe "6 axes, canonical IR, shorthand folding, and CR 110.4a/b (Finding #1)" do
    test "parses all six axes and preserves canonical conjunct order and shorthands", %{
      main_ctx: main_ctx,
      merged_ctx: merged_ctx
    } do
      assert {:ok, {:target_spec, :nonland_permanent}} =
               Slots.parse_value(:object_subject, "target nonland permanent", main_ctx)

      assert {:ok, {:target_spec, :creature_spell}} =
               Slots.parse_value(:spell_subject, "target creature spell", main_ctx)

      assert {:ok, {:target_spec, :noncreature_spell}} =
               Slots.parse_value(:spell_subject, "target noncreature spell", main_ctx)

      assert {:ok, {:target_spec, {:and, [:permanent, {:type, :creature}, {:color, :black}]}}} =
               Slots.parse_value(:object_subject, "target black creature", main_ctx)

      assert {:ok, {:and, [:permanent, {:type, :creature}, {:color, :black}]}} =
               Slots.parse_value(:static_plural, "Black creatures", main_ctx)

      assert {:ok,
              {:and,
               [:permanent, {:type, :creature}, {:color, {:chosen, :color}}, {:controller, :you}]}} =
               Slots.parse_value(
                 :static_plural,
                 "Creatures you control of the chosen color",
                 main_ctx
               )

      assert {:ok,
              {:and,
               [
                 :other,
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:subtype, {:chosen, :creature_type}}
               ]}} =
               Slots.parse_value(
                 :static_plural,
                 "Other creatures you control of the chosen type",
                 main_ctx
               )

      assert {:ok,
              {:target_spec, {:and, [:card, {:subtype, "Arcane"}, {:in_zone, :your_graveyard}]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target Arcane card from your graveyard",
                 merged_ctx
               )

      assert {:ok, {:target_spec, {:and, [:spell, {:subtype, "Arcane"}]}}} =
               Slots.parse_value(:spell_subject, "target Arcane spell", merged_ctx)
    end

    test "CR 110.4b: permanent spell emits permanent-type disjunction (never bare :spell)", %{
      main_ctx: main_ctx
    } do
      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :spell,
                  {:or,
                   [
                     {:type, :artifact},
                     {:type, :battle},
                     {:type, :creature},
                     {:type, :enchantment},
                     {:type, :planeswalker}
                   ]}
                ]}}} =
               Slots.parse_value(:spell_subject, "target permanent spell", main_ctx)

      assert {:ok,
              {:and,
               [
                 :spell,
                 {:or,
                  [
                    {:type, :artifact},
                    {:type, :battle},
                    {:type, :creature},
                    {:type, :enchantment},
                    {:type, :planeswalker}
                  ]},
                 {:controller, :you}
               ]}} =
               Slots.parse_value(:static_plural, "Permanent spells you control", main_ctx)
    end

    test "CR 110.4a and CR 111.6: whitelists heads before card(s)/spell(s) and emits permanent disjunction inside multi-branch card lists",
         %{main_ctx: main_ctx, merged_ctx: merged_ctx} do
      # Single "permanent card" folds to :permanent_card
      assert {:ok, {:target_spec, {:and, [:permanent_card, {:in_zone, :your_graveyard}]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target permanent card from your graveyard",
                 main_ctx
               )

      # Multi-branch card list containing "permanent" expands CR 110.4a permanent types
      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :card,
                  {:or,
                   [
                     {:type, :instant},
                     {:or,
                      [
                        {:type, :artifact},
                        {:type, :battle},
                        {:type, :creature},
                        {:type, :enchantment},
                        {:type, :land},
                        {:type, :planeswalker}
                      ]}
                   ]},
                  {:in_zone, :your_graveyard}
                ]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target instant or permanent card from your graveyard",
                 main_ctx
               )

      # Forbidden heads before card/spell
      assert {:error, _} = Slots.parse_value(:spell_subject, "target land spell", main_ctx)
      assert {:error, _} = Slots.parse_value(:spell_subject, "target token spell", merged_ctx)
      assert {:error, _} = Slots.parse_value(:spell_subject, "target player spell", main_ctx)
      assert {:error, _} = Slots.parse_value(:spell_subject, "target spell spell", main_ctx)

      assert {:error, _} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target token card from your graveyard",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target player card from your graveyard",
                 main_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target card card from your graveyard",
                 main_ctx
               )
    end
  end

  describe "Scope Rule 1 — another/other contextual resolution (Finding #2 & #4)" do
    test "first target on permanent resolves to :other with subj_comb_other_first_target; refused on spell or player head",
         %{main_lib: main_lib, merged_lib: merged_lib} do
      # Permanent first target -> :other + subj_comb_other_first_target
      assert {:ok, compiled, meta} =
               Matcher.match(
                 main_lib,
                 norm("When {SELF} enters, destroy another target creature."),
                 spell_card?: false
               )

      assert [%TargetSpec{id: :t1, filter: {:and, [:other, :permanent, {:type, :creature}]}}] =
               compiled.targets

      assert "subj_comb_other_first_target" in meta.subject_template_ids

      # Spell first target -> REFUSED
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("Destroy another target creature."),
                 spell_card?: true
               )

      # Player head with no prior player target -> REFUSED (even on permanent)
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("When {SELF} enters, another target player draws a card."),
                 spell_card?: false
               )

      # "each other player" / "each other opponent" -> REFUSED
      assert {:error, _} =
               SubjectGrammar.parse_for_domain(
                 :player,
                 "each other player",
                 merged_lib.subject_parts
               )

      assert {:error, _} =
               SubjectGrammar.parse_for_domain(
                 :player,
                 "each other opponent",
                 merged_lib.subject_parts
               )
    end

    test "post-target another/other resolves to {:not_in_slot, :t1} iff subj_comb_other_post_target enabled, refuses mixed-type overlapping permanent targets",
         %{main_lib: main_lib, merged_lib: merged_lib} do
      # Library without subj_comb_other_post_target -> REFUSED
      without_comb_sp = %{
        main_lib.subject_parts
        | combinators:
            Enum.reject(
              main_lib.subject_parts.combinators,
              &(&1.id == "subj_comb_other_post_target")
            ),
          enabled_combinators:
            MapSet.delete(
              main_lib.subject_parts.enabled_combinators,
              "subj_comb_other_post_target"
            )
      }

      without_comb_lib = %{main_lib | subject_parts: without_comb_sp}

      assert :nomatch =
               Matcher.match(
                 without_comb_lib,
                 norm("Target creature you control fights another target creature."),
                 spell_card?: true
               )

      # Merged library enables subj_comb_other_post_target -> {:not_in_slot, :t1}
      assert {:ok, compiled, meta} =
               Matcher.match(
                 merged_lib,
                 norm("Target creature you control fights another target creature."),
                 spell_card?: true
               )

      assert [
               %TargetSpec{id: :t1},
               %TargetSpec{
                 id: :t2,
                 filter: {:and, [{:not_in_slot, :t1}, :permanent, {:type, :creature}]}
               }
             ] = compiled.targets

      assert "subj_comb_other_post_target" in meta.subject_template_ids

      # Same-family permanent source (Ulvenwald Tracker pattern): {:not_in_slot, :t1}, NOT :other
      assert {:ok, perm_compiled, perm_meta} =
               Matcher.match(
                 merged_lib,
                 norm(Preme.TestText.line!(:fight_pair)),
                 spell_card?: false
               )

      assert [
               %TargetSpec{id: :t1},
               %TargetSpec{
                 id: :t2,
                 filter: {:and, [{:not_in_slot, :t1}, :permanent, {:type, :creature}]}
               }
             ] = perm_compiled.targets

      assert "subj_comb_other_post_target" in perm_meta.subject_template_ids

      # Post-target player head after prior player target -> {:not_in_slot, :t1}
      assert {:ok, pl_compiled, pl_meta} =
               Matcher.match(
                 merged_lib,
                 norm("Target player draws a card. Another target player draws a card."),
                 spell_card?: true
               )

      assert [
               %TargetSpec{id: :t1, filter: :player},
               %TargetSpec{id: :t2, filter: {:and, [{:not_in_slot, :t1}, :player]}}
             ] = pl_compiled.targets

      assert "subj_comb_other_post_target" in pl_meta.subject_template_ids

      # Domain-disjoint prior target on permanent (player -> permanent) resolves to :other
      assert {:ok, disj_compiled, disj_meta} =
               Matcher.match(
                 merged_lib,
                 norm(
                   "When {SELF} enters, target opponent draws a card. Destroy another target creature."
                 ),
                 spell_card?: false
               )

      assert [
               %TargetSpec{id: :t1, filter: :opponent},
               %TargetSpec{id: :t2, filter: {:and, [:other, :permanent, {:type, :creature}]}}
             ] = disj_compiled.targets

      assert "subj_comb_other_first_target" in disj_meta.subject_template_ids

      # Different-type overlapping permanent target on permanent source -> REFUSED (Rhino / Kinetic Ooze / Amy Rose)
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm(
                   "When {SELF} enters, destroy target artifact or enchantment. Destroy another target creature."
                 ),
                 spell_card?: false
               )
    end

    test "non-targeting other is refused on spells, after object-introducing ops, and after overlapping prior targets (Finding #2)",
         %{main_lib: main_lib, merged_lib: merged_lib} do
      # Permanent without prior target or created object -> allowed (:other)
      assert {:ok, perm_ok, _meta} =
               Matcher.match(
                 main_lib,
                 norm(
                   "When {SELF} enters, other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )

      assert {:register_effect, :continuous,
              %{
                target:
                  {:objects_in, :battlefield,
                   {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}
              }} =
               perm_ok.effect

      # Spell card ("In Oketra's Name" / "Exhilarating Elocution") -> REFUSED
      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(Preme.TestText.line!(:zombie_boost)),
                 spell_card?: true
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(Preme.TestText.line!(:counters_and_boost)),
                 spell_card?: true
               )

      # Permanent after an overlapping prior target -> REFUSED
      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "When {SELF} enters, destroy target creature. Other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )

      # Permanent after an object-introducing op (create token) -> REFUSED
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm(
                   "When {SELF} enters, create a 1/1 white Soldier creature token. Other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )
    end
  end

  describe "Scope Rules 2-6, graveyard rules, and static/attack guards" do
    test "refuses mass mode on singular graveyard zones and enforces :same_zone on plural targets",
         %{main_ctx: main_ctx, merged_ctx: merged_ctx} do
      # Mass mode refused on singular graveyard zones
      assert {:error, _} =
               Slots.parse_value(
                 :gy_mass_subject,
                 "all creature cards from a graveyard",
                 main_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :gy_mass_subject,
                 "all creature cards from an opponent's graveyard",
                 merged_ctx
               )

      # Plural targets in singular graveyard zones carry :same_zone
      assert {:ok,
              {:target_spec, {:and, [:card, {:in_zone, :graveyard}]}, {:up_to, 2}, :same_zone}} =
               Slots.parse_value(
                 :gy_exile_multi_subject,
                 "up to two target cards from a graveyard",
                 main_ctx
               )

      assert {:ok,
              {:target_spec, {:and, [:card, {:in_zone, :graveyard}, {:owner, :opponent}]}, 2,
               :same_zone}} =
               Slots.parse_value(
                 :gy_exile_multi_subject,
                 "two target cards from an opponent's graveyard",
                 merged_ctx
               )

      # CR 109.4: controller forbidden on graveyard cards
      assert {:error, _} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target creature card you control from your graveyard",
                 main_ctx
               )
    end

    test "Scope Rules 2, 3, 4, 6 and refusal cases", %{main_ctx: main_ctx, merged_ctx: merged_ctx} do
      # Scope Rule 2: shared controller on object list
      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:or, [{:type, :artifact}, {:type, :creature}]},
                  {:controller, :opponent}
                ]}}, trace} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target artifact or creature an opponent controls",
                 main_ctx
               )

      assert "subj_comb_list_shared_controller" in trace.subject_ids

      # Bare trailing controller after mixed player+permanent list refused
      assert {:error, _} =
               Slots.parse_value(
                 :damage_subject,
                 "target opponent or creature an opponent controls",
                 merged_ctx
               )

      # Scope Rule 3: shared MV vs narrow creature qualifier (subj_comb_list_shared_mv landed in Wave 2)
      without_shared_mv_sp = %{
        main_ctx.subject_parts
        | enabled_combinators:
            MapSet.delete(
              main_ctx.subject_parts.enabled_combinators,
              "subj_comb_list_shared_mv"
            )
      }

      without_shared_mv_ctx = %{main_ctx | subject_parts: without_shared_mv_sp}

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target artifact or enchantment with mana value 3 or less",
                 without_shared_mv_ctx
               )

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:or, [{:type, :artifact}, {:type, :enchantment}]},
                  {:mana_value_cmp, :lte, 3}
                ]}}, mv_trace} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target artifact or enchantment with mana value 3 or less",
                 main_ctx
               )

      assert "subj_comb_list_shared_mv" in mv_trace.subject_ids

      # Finding 5 (D18 / CR 107.3a): subj_qual_mv_eq_x has allow_in_static: false so
      # static/enchant domains never silently evaluate X as 0.
      assert {:error, _} =
               Slots.parse_value(:static_plural, "Creatures with mana value X", main_ctx)

      assert {:error, _} =
               Slots.parse_value(:static_singular, "Creature with mana value X", main_ctx)

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:or,
                   [
                     {:type, :artifact},
                     {:type, :enchantment},
                     {:and, [{:type, :creature}, {:keyword, :flying}]}
                   ]}
                ]}}, narrow_trace} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target artifact, enchantment, or creature with flying",
                 main_ctx
               )

      assert "subj_comb_list_narrow_creature_qual" in narrow_trace.subject_ids

      # Ambiguous mixed order refused
      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target creature or artifact with flying",
                 merged_ctx
               )

      # Scope Rule 4: shared compatible pre-mod vs branch-local vs ambiguous refused
      assert {:ok,
              {:target_spec,
               {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :enchantment}]}, :nontoken]}},
              sp_trace} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target nontoken artifact or enchantment",
                 merged_ctx
               )

      assert "subj_comb_list_shared_premod" in sp_trace.subject_ids

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:or,
                   [
                     {:and, [{:type, :land}, {:type, :creature}]},
                     {:and, [{:type, :land}, {:not, {:supertype, :basic}}]}
                   ]}
                ]}}, bp_trace} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target land creature or nonbasic land",
                 merged_ctx
               )

      assert "subj_comb_list_branch_premod" in bp_trace.subject_ids

      # Ambiguous pre-mod before list -> REFUSED
      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target attacking creature or planeswalker",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target nonbasic land or creature",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target non-Elf creature or artifact",
                 merged_ctx
               )

      # Scope Rule 6: connector gating
      assert {:error, _} =
               Slots.parse_value(:object_subject, "target creature and artifact", main_ctx)

      assert {:error, _} =
               Slots.parse_value(:mass_object_subject, "all creatures or artifacts", main_ctx)
    end

    test "Finding #6: defending_player, opponent controls mass, repeated-each, static guards",
         %{main_ctx: main_ctx, merged_lib: merged_lib, merged_ctx: merged_ctx} do
      # Attack trigger with "defending player controls" -> allowed
      assert {:ok, atk_compiled, _meta} =
               Matcher.match(
                 merged_lib,
                 norm("Whenever {SELF} attacks, tap target creature defending player controls."),
                 spell_card?: false
               )

      assert [
               %TargetSpec{
                 id: :t1,
                 filter:
                   {:and, [:permanent, {:type, :creature}, {:controller, :triggering_player}]}
               }
             ] = atk_compiled.targets

      # Non-attack trigger with "defending player controls" -> REFUSED
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("When {SELF} enters, tap target creature defending player controls."),
                 spell_card?: false
               )

      # Non-attack trigger with flat "defending player" -> REFUSED
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("When {SELF} enters, defending player loses 2 life."),
                 spell_card?: false
               )

      # Attack trigger with flat "defending player" -> allowed
      assert {:ok, atk_pl, _meta} =
               Matcher.match(
                 merged_lib,
                 norm("Whenever {SELF} attacks, defending player loses 2 life."),
                 spell_card?: false
               )

      assert {:change_life, :lose, :triggering_player, 2} = atk_pl.effect

      # Typed player anaphors reject mismatched antecedent
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("Destroy target creature. That spell's controller loses 2 life."),
                 spell_card?: true
               )

      assert {:ok,
              %{
                effect:
                  {:seq,
                   [
                     {:destroy, {:slot, :t1}},
                     {:change_life, :lose, {:controller_of, {:slot, :t1}}, 2}
                   ]}
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm("Destroy target creature. That creature's controller loses 2 life."),
                 spell_card?: true
               )

      # "an opponent controls" refused in mass_all and bare_plural
      assert {:error, _} =
               Slots.parse_value(
                 :mass_object_subject,
                 "all creatures an opponent controls",
                 main_ctx
               )

      assert {:error, _} =
               Slots.parse_value(:static_plural, "Creatures an opponent controls", main_ctx)

      # Repeated-each refused on players, allowed on objects
      assert {:error, _} =
               Slots.parse_value(:player_subject, "each player and each opponent", merged_ctx)

      assert {:ok,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:or, [{:type, :creature}, {:type, :planeswalker}]}]}},
              rep_trace} =
               Slots.parse_value_with_trace(
                 :mass_object_subject,
                 "each creature and each planeswalker",
                 merged_ctx
               )

      assert "subj_comb_repeated_each_objects" in rep_trace.subject_ids

      # Target-only & anaphoric qualifiers/controllers refused in static/enchant domains
      assert {:error, _} =
               Slots.parse_value(
                 :static_plural,
                 "Creatures that player controls",
                 main_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :static_plural,
                 "Creatures defending player controls",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :static_singular,
                 "Each Equipment attached to that creature",
                 main_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :enchant_filter,
                 "creature with mana value less than or equal to {SELF}'s power",
                 main_ctx
               )
    end

    test "domain acceptance contracts reject wrong mode, count, damageability, or creature-only",
         %{main_ctx: main_ctx} do
      assert {:error, _} = Slots.parse_value(:static_plural, "target creatures", main_ctx)
      assert {:error, _} = Slots.parse_value(:mass_object_subject, "target creature", main_ctx)
      assert {:error, _} = Slots.parse_value(:enchant_filter, "target creature", main_ctx)
      assert {:error, _} = Slots.parse_value(:object_subject, "each creature", main_ctx)
      assert {:error, _} = Slots.parse_value(:object_subject, "all creatures", main_ctx)
      assert {:error, _} = Slots.parse_value(:object_subject, "two target creatures", main_ctx)
      assert {:error, _} = Slots.parse_value(:damage_subject, "target artifact", main_ctx)

      assert {:error, _} =
               Slots.parse_value(:damageable_creature_subject, "target planeswalker", main_ctx)
    end
  end

  describe "Load-time overlap, DryRun subject_parts, ScenarioGate, and MeaningDump" do
    test "Loader.load_with_additions rejects flat-vs-grammar overlap and accepts valid subject_parts additions" do
      dir = tmp_dir!("preme_batch_l_dryrun")

      # Flat entry overlapping the grammar -> rejected
      overlap_path = Path.join(dir, "overlap.yaml")

      File.write!(overlap_path, """
      subjects:
        - id: dup_target_artifact
          domain: object
          pattern: "target artifact"
          ir: ["target_spec", ["and", ["permanent", ["type", "artifact"]]]]
      """)

      assert {:error, {:proposed_entry_errors, errs}} =
               Loader.load_with_additions("templates", overlap_path)

      assert Enum.any?(errs, fn
               {:subjects, :overlap,
                {:subject_flat_grammar_overlap, "dup_target_artifact", _, _, _}} ->
                 true

               _ ->
                 false
             end)

      # Valid proposed subject_part runs cleanly through DryRun and flags unused proposed part IDs
      prop_path = Path.join(dir, "part.yaml")

      File.write!(prop_path, """
      subject_parts:
        pre_modifiers:
          - id: "subj_pre_frosted"
            pattern: "frosted"
            ir: ["supertype", "snow"]
            scope_class: "universal"
            allowed_zones: ["battlefield", "stack", "graveyard"]
          - id: "subj_pre_gilded"
            pattern: "gilded"
            ir: ["supertype", "basic"]
            scope_class: "land_only"
            allowed_zones: ["battlefield", "graveyard"]
      """)

      pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "bl-frosted-1",
            "name" => "Frost Shatter",
            "layout" => "normal",
            "mana_cost" => "{1}{R}",
            "type_line" => "Instant",
            "oracle_text" => "Destroy target frosted permanent."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 1,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 1
        }
      }

      empty_fdn = %{"cards" => [], "tokens" => []}
      assert {:ok, res} = DryRun.run(prop_path, pool, fdn: empty_fdn)
      assert res.ok?
      assert length(res.newly_matched) == 1
      assert "subj_pre_frosted" in hd(res.newly_matched).subject_template_ids
      assert res.unused_proposed_ids == ["subj_pre_gilded"]
    end

    test "ScenarioGate derives checked subject part & combinator IDs directly from library.subject_parts" do
      dir = tmp_dir!("preme_batch_l_gate")
      lib_dir = Path.join(dir, "templates")
      scen_dir = Path.join(dir, "scenarios")
      File.mkdir_p!(lib_dir)
      File.mkdir_p!(scen_dir)

      File.write!(
        Path.join(lib_dir, "manifest.yaml"),
        "schema_version: 2\nlibrary_version: \"0.1.0\"\n"
      )

      File.write!(Path.join(lib_dir, "keywords.yaml"), "keywords: []\n")
      File.write!(Path.join(lib_dir, "subjects.yaml"), "subjects: []\n")
      File.write!(Path.join(lib_dir, "prefixes.yaml"), "prefixes: []\n")
      File.write!(Path.join(lib_dir, "abilities.yaml"), "abilities: []\n")

      File.write!(Path.join(lib_dir, "clauses.yaml"), """
      clauses:
        - id: cl_destroy
          pattern: "Destroy {target:object_subject}."
          ir: ["destroy", "$target"]
      """)

      File.write!(Path.join(lib_dir, "subject_parts.yaml"), """
      headers:
        - id: "subj_hdr_target"
          pattern: "target"
          mode: "target"
          number: "singular"
          count: 1
          other: false
          each_of: false
      pre_modifiers:
        - id: "subj_pre_snow"
          pattern: "snow"
          ir: ["supertype", "snow"]
          scope_class: "universal"
          allowed_zones: ["battlefield"]
      heads:
        - id: "subj_head_creature"
          singular: "creature"
          plural: "creatures"
          ir: [["type", "creature"]]
          kind: "card_type"
          card_type: "creature"
          damageable: true
          allow_before_card: true
          allow_before_spell: true
      controllers: []
      qualifiers: []
      zones: []
      combinators:
        - id: "subj_comb_other_post_target"
          pattern: "another target <head>"
          description: "Post-target exclusion."
      """)

      {:ok, lib} = Loader.load(lib_dir)

      # Foundations uses cl_destroy + subj_hdr_target + subj_head_creature,
      # NOT subj_pre_snow or subj_comb_other_post_target
      fdn = %{
        "cards" => [
          %{
            "name" => "Simple Kill",
            "type_line" => "Sorcery",
            "lines" => ["Destroy target creature."]
          }
        ],
        "tokens" => []
      }

      assert {:error, errs} = ScenarioGate.check(lib, fdn, scen_dir, [])
      assert {:missing_template_scenario, "subj_pre_snow"} in errs
      assert {:missing_template_scenario, "subj_comb_other_post_target"} in errs
      refute {:missing_template_scenario, "subj_hdr_target"} in errs
      refute {:missing_template_scenario, "subj_head_creature"} in errs

      # Covering both in a scenario file passes cleanly
      File.write!(Path.join(scen_dir, "subjects-test.yaml"), """
      family: subjects-test
      templates:
        subj_pre_snow:
          pattern: "snow"
        subj_comb_other_post_target:
          pattern: "another target <head>"
      scenarios:
        - id: s1
          template: subj_pre_snow
        - id: s2
          template: subj_comb_other_post_target
      """)

      param_kw_ids = Matcher.parameterized_keyword_ids()
      assert :ok = ScenarioGate.check(lib, fdn, scen_dir, param_kw_ids)

      # Unknown part ID in scenario header fails
      File.write!(Path.join(scen_dir, "bad.yaml"), """
      family: bad
      templates:
        subj_nonexistent:
          pattern: "bogus"
      scenarios:
        - id: s3
          template: subj_nonexistent
      """)

      assert {:error, bad_errs} = ScenarioGate.check(lib, fdn, scen_dir, param_kw_ids)

      assert Enum.any?(
               bad_errs,
               &match?({:unknown_scenario_template, {"bad.yaml", _, "subj_nonexistent"}}, &1)
             )
    end

    test "MeaningDump catalogs subject_parts & combinators, renders Distinct Phrases tables and Parsed subject(s) blocks deterministically",
         %{main_lib: main_lib} do
      pool = %CardPool{
        name: :vintage,
        source_files: [],
        cards: [
          %{
            "oracle_id" => "md-1",
            "name" => "Alpha Bolt",
            "layout" => "normal",
            "mana_cost" => "{R}",
            "type_line" => "Instant",
            "oracle_text" =>
              "Alpha Bolt deals 3 damage to target creature or planeswalker an opponent controls."
          },
          %{
            "oracle_id" => "md-2",
            "name" => "Beta Smash",
            "layout" => "normal",
            "mana_cost" => "{1}{G}",
            "type_line" => "Instant",
            "oracle_text" => "Destroy target artifact or enchantment an opponent controls."
          }
        ],
        stats: %{
          vintage_legal_or_restricted: 2,
          excluded_un_cards: 0,
          missing_from_default_cards: 0,
          total: 2
        }
      }

      dump1 = MeaningDump.build(["Alpha Bolt", "Beta Smash"], pool, main_lib)
      dump2 = MeaningDump.build(["Beta Smash", "Alpha Bolt"], pool, main_lib)

      by_tid = Map.new(dump1.templates, &{&1.id, &1})
      assert Map.has_key?(by_tid, "subj_ctrl_opponent_controls")
      assert Map.has_key?(by_tid, "subj_comb_list_shared_controller")
      assert by_tid["subj_ctrl_opponent_controls"].meta.section == :subject_parts
      assert by_tid["subj_comb_list_shared_controller"].meta.section == :subject_combinators

      comb_md1 =
        MeaningDump.render_template_file(by_tid["subj_comb_list_shared_controller"], dump1)

      comb_md2 =
        MeaningDump.render_template_file(
          Map.new(dump2.templates, &{&1.id, &1})["subj_comb_list_shared_controller"],
          dump2
        )

      assert comb_md1 == comb_md2

      assert String.contains?(
               comb_md1,
               "## Distinct Phrases Using `subj_comb_list_shared_controller`"
             )

      assert String.contains?(comb_md1, "`target artifact or enchantment an opponent controls`")
      assert String.contains?(comb_md1, "`target creature or planeswalker an opponent controls`")
      assert String.contains?(comb_md1, "- **Parsed subject(s):**")
      assert String.contains?(comb_md1, "`subj_comb_list_shared_controller`")

      out1 = tmp_dir!("preme_md_det1")
      out2 = tmp_dir!("preme_md_det2")
      assert :ok = MeaningDump.write(dump1, out1)
      assert :ok = MeaningDump.write(dump2, out2)

      assert File.read!(Path.join(out1, "index.md")) == File.read!(Path.join(out2, "index.md"))

      assert File.read!(Path.join([out1, "templates", "subj_comb_list_shared_controller.md"])) ==
               File.read!(Path.join([out2, "templates", "subj_comb_list_shared_controller.md"]))
    end
  end

  describe "Batch L review regressions" do
    test "F1: multi-branch slotted heads with distinct subtypes are not factored together", %{
      merged_ctx: merged_ctx
    } do
      assert {:ok,
              {:and,
               [
                 :permanent,
                 {:or,
                  [
                    {:and, [{:type, :creature}, {:subtype, "Elf"}, {:color, :red}]},
                    {:and, [{:type, :creature}, {:subtype, "Goblin"}, {:color, :green}]}
                  ]}
               ]}} =
               Slots.parse_value(
                 :static_plural,
                 "Red Elf creatures and green Goblin creatures",
                 merged_ctx
               )

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:or,
                   [
                     {:and, [{:subtype, "Goblin"}, {:color, :red}]},
                     {:and, [{:subtype, "Elf"}, {:color, :black}]}
                   ]}
                ]}}} =
               Slots.parse_value(:object_subject, "target red Goblin or black Elf", merged_ctx)

      # Identical heads with distinct colors still factor cleanly
      assert {:ok,
              {:and,
               [:permanent, {:type, :creature}, {:or, [{:color, :white}, {:color, :black}]}]}} =
               Slots.parse_value(
                 :static_plural,
                 "White creatures and black creatures",
                 merged_ctx
               )
    end

    test "F2: constraint_only qualifier requires plural target mode and never drops constraint",
         %{
           merged_lib: merged_lib,
           merged_ctx: merged_ctx
         } do
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("Destroy all creatures controlled by different players."),
                 spell_card?: true
               )

      assert {:error, _} =
               Slots.parse_value(
                 :mass_object_subject,
                 "all creatures controlled by different players",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target creature controlled by different players",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "up to one target creature controlled by different players",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :static_plural,
                 "Creatures controlled by different players",
                 merged_ctx
               )

      assert {:ok,
              {:target_spec, {:and, [:permanent, {:type, :creature}]}, 2, :different_controllers}} =
               Slots.parse_value(
                 :multi_target_object_subject,
                 "two target creatures controlled by different players",
                 merged_ctx
               )
    end

    test "F3: delayed and reflexive trigger bodies refuse contextual other -> :other", %{
      main_lib: main_lib,
      merged_lib: merged_lib
    } do
      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "When you next cast an instant or sorcery spell this turn, destroy another target creature."
                 ),
                 spell_card?: true
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm("You may pay {X}. When you do, destroy another target creature."),
                 spell_card?: true
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "Create two 1/1 white Soldier creature tokens with flying. When you do, other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )

      assert {:error, _} =
               Matcher.match_delayed_body(main_lib, "destroy another target creature.")

      assert {:error, _} =
               Matcher.match_reflexive_body(
                 main_lib,
                 "other creatures you control get +1/+1 until end of turn."
               )

      # Post-target exclusion within a reflexive body still resolves to {:not_in_slot, :t1}
      assert {:ok, %{targets: [%TargetSpec{id: :t1}, %TargetSpec{id: :t2, filter: t2_filter}]}} =
               Matcher.match_reflexive_body(
                 merged_lib,
                 "target creature fights another target creature."
               )

      assert {:and, [{:not_in_slot, :t1}, :permanent, {:type, :creature}]} = t2_filter
    end

    test "F4: Subtypes pluralization fixes Food, Treefolk, and Pegasi", %{
      main_ctx: main_ctx,
      merged_ctx: merged_ctx
    } do
      assert {:ok, "Food"} = Subtypes.singularize_permanent_subtype("Foods")
      assert :error = Subtypes.singularize_permanent_subtype("Food")
      assert {:ok, "Treefolk"} = Subtypes.singularize_permanent_subtype("Treefolk")
      assert {:ok, "Pegasus"} = Subtypes.singularize_permanent_subtype("Pegasi")

      assert {:error, _} = Slots.parse_value(:mass_object_subject, "all Food", merged_ctx)

      assert {:ok, {:objects_in, :battlefield, {:and, [:permanent, {:subtype, "Food"}]}}} =
               Slots.parse_value(:mass_object_subject, "all Foods", merged_ctx)

      assert {:ok, {:and, [:permanent, {:subtype, "Treefolk"}, {:controller, :you}]}} =
               Slots.parse_value(:static_plural, "Treefolk you control", main_ctx)

      assert {:ok, {:and, [:permanent, {:subtype, "Pegasus"}, {:controller, :you}]}} =
               Slots.parse_value(:static_plural, "Pegasi you control", main_ctx)
    end

    test "F5: diagnose_modal_bullets threads spell_card? and subject_parts", %{
      main_lib: main_lib
    } do
      dup_clause =
        Enum.find(main_lib.clauses, &(&1.id == "destroy_permanent"))
        |> Map.put(:id, "destroy_permanent_dup_diag")

      dup_lib = %{main_lib | clauses: main_lib.clauses ++ [dup_clause]}

      # Permanent triggered modal with one ambiguous "another target creature" bullet
      # and one unmatched sibling bullet must report :ambiguous_modal_bullet
      perm_modal = %NormalizedAbility{
        line: 1,
        raw:
          "When {SELF} enters, choose one —\n• Destroy another target creature.\n• Unmatched modal bullet text.",
        text: "When {SELF} enters, choose one —",
        bullets: ["Destroy another target creature.", "Unmatched modal bullet text."]
      }

      perm_diags = Matcher.diagnose_ambiguities(dup_lib, perm_modal, spell_card?: false)

      assert Enum.any?(perm_diags, fn
               {:ambiguous_modal_bullet, 1, "Destroy another target creature.", _} -> true
               _ -> false
             end)

      # Spell modal with "another target creature" has spell_card?: true so it must NOT
      # resolve to :other and therefore must NOT report ambiguity on that bullet
      spell_modal = %NormalizedAbility{
        line: 1,
        raw: "Choose one —\n• Destroy another target creature.\n• Unmatched modal bullet text.",
        text: "Choose one —",
        bullets: ["Destroy another target creature.", "Unmatched modal bullet text."]
      }

      spell_diags = Matcher.diagnose_ambiguities(dup_lib, spell_modal, spell_card?: true)

      refute Enum.any?(spell_diags, fn
               {:ambiguous_modal_bullet, 1, _, _} -> true
               _ -> false
             end)
    end

    test "F6: Manifest includes SubjectGrammar.Parser clauses in subject_grammar section" do
      manifest = Manifest.build()
      parser_clauses = manifest["subject_grammar"]["parser_clauses"]

      assert is_map(parser_clauses)
      assert Map.has_key?(parser_clauses, "project_ir/2")
      assert Map.has_key?(parser_clauses, "apply_list_qualifier/3")
      assert Map.has_key?(parser_clauses, "premod_compatible_with_head?/3")
    end

    test "F7: duplicate color pre-modifier is rejected", %{merged_ctx: merged_ctx} do
      assert {:error, _} =
               Slots.parse_value(:object_subject, "target red or red creature", merged_ctx)

      assert {:ok,
              {:target_spec,
               {:and, [:permanent, {:type, :creature}, {:or, [{:color, :red}, {:color, :green}]}]}}} =
               Slots.parse_value(:object_subject, "target red or green creature", merged_ctx)
    end

    test "F8: Checker validates slot parity on head plurals and qualifier alt_patterns" do
      dir = tmp_dir!("preme_batch_l_f8_checker")

      File.write!(
        Path.join(dir, "manifest.yaml"),
        "schema_version: 2\nlibrary_version: \"0.1.0\"\n"
      )

      File.write!(Path.join(dir, "keywords.yaml"), "keywords: []\n")
      File.write!(Path.join(dir, "subjects.yaml"), "subjects: []\n")
      File.write!(Path.join(dir, "prefixes.yaml"), "prefixes: []\n")
      File.write!(Path.join(dir, "clauses.yaml"), "clauses: []\n")
      File.write!(Path.join(dir, "abilities.yaml"), "abilities: []\n")

      File.write!(Path.join(dir, "subject_parts.yaml"), """
      headers: []
      pre_modifiers: []
      heads:
        - id: "subj_head_bad_plur"
          singular: "{st:permanent_subtype}"
          plural: "{wrong:plural_subtype}"
          ir: [["subtype", "$st"]]
          kind: "subtype"
          damageable: false
          allow_before_card: true
          allow_before_spell: true
      controllers: []
      qualifiers:
        - id: "subj_qual_bad_alt"
          pattern: "with a {k:counter_kind} counter on it"
          alt_patterns:
            - "with {n:pos_number} {k:counter_kind} counters on them"
          ir: ["has_counter", "$k"]
          scope_rule: "single_only"
          allowed_zones: ["battlefield"]
          allow_in_static: true
      zones: []
      combinators: []
      """)

      {:ok, lib} = Loader.load(dir)
      assert {:error, errs} = Checker.check_all(lib, %{"cards" => [], "tokens" => []})
      assert {:unused_slots, {:subject_parts, "subj_head_bad_plur", ["wrong"]}} in errs
      assert {:unbound_slot_refs, {:subject_parts, "subj_head_bad_plur", ["st"]}} in errs
      assert {:unused_slots, {:subject_parts, "subj_qual_bad_alt", ["n"]}} in errs
    end

    test "F9: plain 3-branch player+permanent lists parse without player_or_controlled_perm", %{
      main_lib: main_lib,
      main_ctx: main_ctx,
      merged_ctx: merged_ctx
    } do
      assert {:ok,
              {:target_spec,
               {:or,
                [
                  :player,
                  {:and, [:permanent, {:type, :creature}]},
                  {:and, [:permanent, {:type, :planeswalker}]}
                ]}}} =
               Slots.parse_value(
                 :damage_subject,
                 "target player, creature, or planeswalker",
                 main_ctx
               )

      assert {:ok,
              {:target_spec,
               {:or,
                [
                  :opponent,
                  {:and, [:permanent, {:type, :creature}]},
                  {:and, [:permanent, {:type, :planeswalker}]}
                ]}}} =
               Slots.parse_value(
                 :damage_subject,
                 "target opponent, creature, or planeswalker",
                 main_ctx
               )

      # Controlled form still requires subj_comb_player_or_controlled_perm
      assert {:error, {:disabled_combinator, "subj_comb_player_or_controlled_perm"}} =
               SubjectGrammar.parse_for_domain(
                 :damage,
                 "target opponent, creature you control, or planeswalker you control",
                 main_lib.subject_parts
               )

      assert {:ok,
              {:target_spec,
               {:or,
                [
                  :opponent,
                  {:and,
                   [
                     :permanent,
                     {:or, [{:type, :creature}, {:type, :planeswalker}]},
                     {:controller, :you}
                   ]}
                ]}}} =
               Slots.parse_value(
                 :damage_subject,
                 "target opponent, creature you control, or planeswalker you control",
                 merged_ctx
               )
    end

    test "F10: premod compatibility checks all card types on compound heads", %{
      merged_ctx: merged_ctx
    } do
      assert {:error, _} =
               Slots.parse_value(:object_subject, "target nonland land creature", merged_ctx)

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target nonartifact artifact creature",
                 merged_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target nonenchantment enchantment creature",
                 merged_ctx
               )

      assert {:ok,
              {:target_spec,
               {:and,
                [:permanent, {:type, :land}, {:type, :creature}, {:not, {:supertype, :basic}}]}}} =
               Slots.parse_value(:object_subject, "target nonbasic land creature", merged_ctx)

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:not, {:subtype, "Equipment"}},
                  {:type, :artifact},
                  {:type, :creature}
                ]}}} =
               Slots.parse_value(
                 :object_subject,
                 "target non-Equipment artifact creature",
                 merged_ctx
               )

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:not, {:subtype, "Aura"}},
                  {:type, :enchantment},
                  {:type, :creature}
                ]}}} =
               Slots.parse_value(
                 :object_subject,
                 "target non-Aura enchantment creature",
                 merged_ctx
               )
    end

    test "F11: sentence-initial plural headers and controlled repeated-each match via Matcher", %{
      main_lib: main_lib,
      main_ctx: main_ctx,
      merged_lib: merged_lib
    } do
      frag = SubjectGrammar.domain_regex_fragment(:multi_target_object, main_lib.subject_parts)
      rx = Regex.compile!("\\A" <> frag <> "\\z", "u")
      assert Regex.match?(rx, "Two target creatures")
      assert Regex.match?(rx, "Three target artifacts")

      {:ok, compiled} =
        Slots.compile_pattern(
          "{target:multi_target_object_subject} get +1/+1 until end of turn.",
          main_ctx,
          true
        )

      assert ["Two target creatures"] =
               Regex.run(
                 compiled.regex,
                 "Two target creatures get +1/+1 until end of turn.",
                 capture: :all_but_first
               )

      assert {:ok,
              %{
                effect:
                  {:destroy,
                   {:objects_in, :battlefield,
                    {:and,
                     [
                       :permanent,
                       {:or,
                        [
                          {:and, [{:type, :creature}, {:controller, :you}]},
                          {:and, [{:type, :planeswalker}, {:controller, :you}]}
                        ]}
                     ]}}}
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm("Destroy each creature you control and each planeswalker you control."),
                 spell_card?: true
               )
    end
  end

  describe "Batch L audit findings (Findings 1–7)" do
    test "Finding 1: mass mode refused on mixed player+object lists and validator rejects player in battlefield_objects",
         %{main_lib: main_lib, main_ctx: main_ctx, merged_lib: merged_lib} do
      for phrase <- [
            "each creature and player",
            "all creatures and players",
            "each creature and opponent",
            "each player and planeswalker",
            "each creature, planeswalker, and player"
          ] do
        assert {:error, _} = Slots.parse_value(:damage_subject, phrase, main_ctx)

        assert :nomatch =
                 Matcher.match(
                   main_lib,
                   norm("{SELF} deals 2 damage to #{phrase}."),
                   spell_card?: true
                 )

        assert :nomatch =
                 Matcher.match(
                   merged_lib,
                   norm("{SELF} deals 2 damage to #{phrase}."),
                   spell_card?: true
                 )
      end

      # Target forms remain accepted
      assert {:ok, {:target_spec, {:or, [:player, {:and, [:permanent, {:type, :planeswalker}]}]}}} =
               Slots.parse_value(:damage_subject, "target player or planeswalker", main_ctx)

      # Validator rejects :player / :opponent / :any_target inside battlefield_objects predicates
      for bad_atom <- [:player, :opponent, :any_target] do
        bad_ab = %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          text: "bad",
          targets: [],
          effect:
            {:deal_damage,
             {:objects_in, :battlefield,
              {:or, [{:and, [:permanent, {:type, :creature}]}, bad_atom]}}, 2}
        }

        assert {:error,
                {:non_object_predicate_in_zone_objects, ^bad_atom, :battlefield_objects, _}} =
                 Validator.validate_ability(bad_ab)
      end
    end

    test "Finding 2: coordinated <Subtype> or/and <Subtype> creature(s) distributes {:type, :creature} and excludes Kindred noncreatures",
         %{merged_lib: merged_lib, merged_ctx: merged_ctx} do
      # Bloodline Necromancer (singular + card + graveyard)
      assert {:ok,
              %{
                targets: [
                  %TargetSpec{
                    id: :t1,
                    filter:
                      {:and,
                       [
                         :card,
                         {:or,
                          [
                            {:and, [{:type, :creature}, {:subtype, "Vampire"}]},
                            {:and, [{:type, :creature}, {:subtype, "Wizard"}]}
                          ]},
                         {:in_zone, :your_graveyard}
                       ]} = necro_filter
                  }
                ]
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm(
                   "When {SELF} enters, you may return target Vampire or Wizard creature card from your graveyard to the battlefield."
                 ),
                 spell_card?: false
               )

      # Grassland Crusader (singular battlefield)
      assert {:ok,
              %{
                targets: [
                  %TargetSpec{
                    id: :t1,
                    filter:
                      {:and,
                       [
                         :permanent,
                         {:or,
                          [
                            {:and, [{:type, :creature}, {:subtype, "Elf"}]},
                            {:and, [{:type, :creature}, {:subtype, "Soldier"}]}
                          ]}
                       ]} = crusader_filter
                  }
                ]
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm(Preme.TestText.line!(:elf_soldier)),
                 spell_card?: false
               )

      # Wellgabber Apothecary (singular + shared premod)
      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :permanent,
                  {:or,
                   [
                     {:and, [{:type, :creature}, {:subtype, "Merfolk"}]},
                     {:and, [{:type, :creature}, {:subtype, "Kithkin"}]}
                   ]},
                  :tapped
                ]}}} =
               Slots.parse_value(
                 :object_subject,
                 "target tapped Merfolk or Kithkin creature",
                 merged_ctx
               )

      # Silver-Fur Master (plural + Other + controller)
      assert {:ok,
              %{
                filter:
                  {:and,
                   [
                     :other,
                     :permanent,
                     {:or,
                      [
                        {:and, [{:type, :creature}, {:subtype, "Ninja"}]},
                        {:and, [{:type, :creature}, {:subtype, "Rogue"}]}
                      ]},
                     {:controller, :you}
                   ]}
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm(Preme.TestText.line!(:ninja_rogue)),
                 spell_card?: false
               )

      # With "spell" (singular and plural) and plural "cards", and 3-item Oxford list
      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :spell,
                  {:or,
                   [
                     {:and, [{:type, :creature}, {:subtype, "Pegasus"}]},
                     {:and, [{:type, :creature}, {:subtype, "Unicorn"}]},
                     {:and, [{:type, :creature}, {:subtype, "Horse"}]}
                   ]}
                ]}}} =
               Slots.parse_value(
                 :spell_subject,
                 "target Pegasus, Unicorn, or Horse creature spell",
                 merged_ctx
               )

      assert {:ok,
              {:and,
               [
                 :spell,
                 {:or,
                  [
                    {:and, [{:type, :creature}, {:subtype, "Beast"}]},
                    {:and, [{:type, :creature}, {:subtype, "Bird"}]}
                  ]}
               ]}} =
               Slots.parse_value(:static_plural, "Beast and Bird creature spells", merged_ctx)

      assert {:ok,
              {:objects_in, :your_graveyard,
               {:and,
                [
                  :card,
                  {:or,
                   [
                     {:and, [{:type, :creature}, {:subtype, "Klingon"}]},
                     {:and, [{:type, :creature}, {:subtype, "Warrior"}]}
                   ]}
                ]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "all Klingon and Warrior creature cards from your graveyard",
                 merged_ctx
               )

      # Kindred noncreature permanent (e.g. Kindred Enchantment — Elf) and Kindred noncreature
      # card in graveyard (e.g. Kindred Instant with Vampire/Wizard subtypes) must NOT match.
      kindred_perm_chars = %Characteristics{
        name: "Kindred Elf Enchantment",
        controller_id: :alice,
        types: [:kindred, :enchantment],
        subtypes: ["Elf"],
        colors: [:black]
      }

      elf_creature_chars = %Characteristics{
        name: "Elf Creature",
        controller_id: :alice,
        types: [:creature],
        subtypes: ["Elf"],
        colors: [:green],
        power: 1,
        toughness: 1
      }

      kindred_gy_chars = %Characteristics{
        name: "Kindred Changeling Instant",
        controller_id: :alice,
        types: [:kindred, :instant],
        subtypes: ["Shapeshifter", "Vampire", "Wizard"],
        colors: [:white]
      }

      vampire_gy_chars = %Characteristics{
        name: "Vampire Creature Card",
        controller_id: :alice,
        types: [:creature],
        subtypes: ["Vampire"],
        colors: [:black],
        power: 2,
        toughness: 2
      }

      bf_ctx = %{controller_id: :alice, owner_id: :alice, zone: :battlefield, kind: :card}
      gy_ctx = %{controller_id: :alice, owner_id: :alice, zone: {:graveyard, :alice}, kind: :card}

      refute Predicate.matches_object?(kindred_perm_chars, crusader_filter, bf_ctx)
      assert Predicate.matches_object?(elf_creature_chars, crusader_filter, bf_ctx)
      refute Predicate.matches_object?(kindred_gy_chars, necro_filter, gy_ctx)
      assert Predicate.matches_object?(vampire_gy_chars, necro_filter, gy_ctx)

      # Contrast Kirk, Man of Action: plural earlier branches stay bare subtypes, final is Spacecraft creature
      assert {:ok,
              {:and,
               [
                 :other,
                 :permanent,
                 {:or,
                  [
                    {:subtype, "Officer"},
                    {:subtype, "Artificer"},
                    {:subtype, "Doctor"},
                    {:subtype, "Pilot"},
                    {:subtype, "Scientist"},
                    {:and, [{:type, :creature}, {:subtype, "Spacecraft"}]}
                  ]},
                 {:controller, :you}
               ]}} =
               Slots.parse_value(
                 :static_plural,
                 Preme.TestText.line!(:crew_subject) |> String.slice(0, 93),
                 merged_ctx
               )
    end

    test "Finding 3: subj_qual_of_chosen_type allowed only on creature heads", %{
      main_ctx: main_ctx,
      merged_ctx: merged_ctx
    } do
      # Allowed on creature heads
      assert {:ok,
              {:and,
               [
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:subtype, {:chosen, :creature_type}}
               ]}} =
               Slots.parse_value(
                 :static_plural,
                 "Creatures you control of the chosen type",
                 main_ctx
               )

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :card,
                  {:type, :creature},
                  {:subtype, {:chosen, :creature_type}},
                  {:in_zone, :your_graveyard}
                ]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target creature card of the chosen type from your graveyard",
                 main_ctx
               )

      # Refused on non-creature heads (Deification, Dawn-Blessed Pennant, permanent, mixed list)
      assert {:error, {:incompatible_qualifier_for_head, "subj_qual_of_chosen_type", _}} =
               SubjectGrammar.parse_for_domain(
                 :static_plural,
                 "Planeswalkers you control of the chosen type",
                 main_ctx.subject_parts
               )

      assert {:error, _} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target card of the chosen type from your graveyard",
                 main_ctx
               )

      assert {:error, _} =
               Slots.parse_value(:object_subject, "target permanent of the chosen type", main_ctx)

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target artifact or creature of the chosen type",
                 merged_ctx
               )
    end

    test "Finding 4: match-context gaps fixed for emblems, spell composed abilities, battlefield-keeping costs, and :any_target",
         %{main_lib: main_lib, merged_lib: merged_lib} do
      # 1. Emblems forbid :other in static, triggered target, and triggered mass abilities
      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(~s(You get an emblem with "Other creatures you control get +1/+1.")),
                 spell_card?: false
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   ~s(You get an emblem with "At the beginning of your upkeep, another target creature gets +1/+1 until end of turn.")
                 ),
                 spell_card?: false
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   ~s(You get an emblem with "At the beginning of your upkeep, other creatures you control get +1/+1 until end of turn.")
                 ),
                 spell_card?: false
               )

      # 2. Instant/Sorcery composed abilities propagate spell_card?: true and refuse :other
      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm("At the beginning of your upkeep, destroy another target creature."),
                 spell_card?: true
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "At the beginning of your upkeep, other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: true
               )

      # 3. Battlefield-object-introducing activation costs refuse ambiguous "other" / "another"
      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "Tap an untapped creature you control: Other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "Tap an untapped creature you control: Another target creature gets +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )

      # Sacrifice costs remove the object from the battlefield, so "Other ..." still excludes {SELF}
      assert {:ok,
              %{
                effect:
                  {:register_effect, :continuous,
                   %{
                     target:
                       {:objects_in, :battlefield,
                        {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}
                   }}
              }, _} =
               Matcher.match(
                 main_lib,
                 norm(
                   "Sacrifice another creature: Other creatures you control get +1/+1 until end of turn."
                 ),
                 spell_card?: false
               )

      # 4. :any_target + "another target permanent" refused on permanents, allowed on spells
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm(
                   "{T}: {SELF} deals 1 damage to any target. Destroy another target permanent."
                 ),
                 spell_card?: false
               )

      assert {:ok,
              %{
                targets: [
                  %TargetSpec{id: :t1, filter: :any_target},
                  %TargetSpec{id: :t2, filter: {:and, [{:not_in_slot, :t1}, :permanent]}}
                ]
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm("{SELF} deals 1 damage to any target. Destroy another target permanent."),
                 spell_card?: true
               )
    end

    test "Finding 5: CR 205.3g-205.3q subtypes, Ninja/Spacecraft/Jellyfish/Starfish/Cybermen/Siege, and pool.json plural audit" do
      # Specific fixes from Finding 5
      assert {:ok, "Ninja"} = Subtypes.singularize_permanent_subtype("Ninjas")
      assert :error = Subtypes.singularize_permanent_subtype("Ninja")
      assert {:ok, "Spacecraft"} = Subtypes.singularize_permanent_subtype("Spacecraft")
      assert :error = Subtypes.singularize_permanent_subtype("Spacecrafts")
      assert {:ok, "Jellyfish"} = Subtypes.singularize_permanent_subtype("Jellyfish")
      assert {:ok, "Starfish"} = Subtypes.singularize_permanent_subtype("Starfish")
      assert {:ok, "Cyberman"} = Subtypes.singularize_permanent_subtype("Cybermen")
      assert :error = Subtypes.singularize_permanent_subtype("Cyberman")
      assert Subtypes.battle_subtype?("Siege")
      assert Subtypes.permanent_subtype?("Siege")
      assert Subtypes.set_of("Siege") == :battle
      assert Subtypes.correlated?(:battle, [:battle])
      refute Subtypes.correlated?(:battle, [:creature])
      assert {:ok, "Siege"} = Subtypes.singularize_permanent_subtype("Sieges")
      assert :error = Subtypes.singularize_permanent_subtype("Siege")

      # Check every subtype in CR 205.3g through 205.3q against Preme.Subtypes
      cr = File.read!("data/rules/MagicCompRules.txt")

      extract_cr_list = fn rule, prefix ->
        [_, line] = Regex.run(~r/^#{Regex.escape(rule)} (.+)$/m, cr)
        [_, rest] = String.split(line, prefix, parts: 2)

        rest
        |> String.replace(~r/\s*\([^)]+\)/, "")
        |> String.split(".", parts: 2)
        |> hd()
        |> String.replace(~r/, and /, ", ")
        |> String.replace(~r/ and /, ", ")
        |> String.split(", ")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
      end

      cr_perm =
        Enum.uniq(
          extract_cr_list.("205.3g", "The artifact types are ") ++
            extract_cr_list.("205.3h", "The enchantment types are ") ++
            extract_cr_list.("205.3i", "The land types are ") ++
            extract_cr_list.("205.3j", "The planeswalker types are ") ++
            [
              "Time Lord"
              | extract_cr_list.("205.3m", "All other creature types are one word long: ")
            ] ++
            ["Siege"]
        )

      cr_spell = extract_cr_list.("205.3k", "The spell types are ")

      assert Enum.reject(cr_perm, &Subtypes.permanent_subtype?/1) == []
      assert Enum.reject(cr_spell, &Subtypes.spell_subtype?/1) == []

      # Check every CR permanent subtype's plural usage in data/derived/pool.json
      pool_data = "data/derived/pool.json" |> File.read!() |> JSON.decode!()
      cards = Map.get(pool_data, "cards", [])

      cands_for = fn st ->
        [
          st <> "s",
          st <> "es",
          if(String.ends_with?(st, "y"), do: String.slice(st, 0..-2//1) <> "ies"),
          if(String.ends_with?(st, "f"), do: String.slice(st, 0..-2//1) <> "ves"),
          if(String.ends_with?(st, "fe"), do: String.slice(st, 0..-3//1) <> "ves"),
          if(String.ends_with?(st, "us"), do: String.slice(st, 0..-3//1) <> "i"),
          if(String.ends_with?(st, "man"), do: String.slice(st, 0..-4//1) <> "men"),
          if(String.ends_with?(st, "on"), do: String.slice(st, 0..-3//1) <> "a"),
          if(String.ends_with?(st, "is"), do: String.slice(st, 0..-3//1) <> "es"),
          if(String.ends_with?(st, "ix") or String.ends_with?(st, "ex"),
            do: String.slice(st, 0..-3//1) <> "ices"
          ),
          if(String.ends_with?(st, "ouse"), do: String.slice(st, 0..-5//1) <> "ice"),
          if(String.ends_with?(st, "ild"), do: st <> "ren"),
          if(String.ends_with?(st, "x"), do: st <> "en")
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
      end

      cand_to_st = for st <- cr_perm, pl <- cands_for.(st), into: %{}, do: {pl, st}
      cr_perm_set = MapSet.new(cr_perm)

      inv_rx_1 =
        ~r/(?:\b(?:[Aa]ll|[Aa]ll other|number of|many|two|three|four|five|six|seven|eight|nine|ten|two or more|three or more|four or more|five or more)|(?:^|[.;] )Other) (Time Lord|[A-Z][A-Za-z'’\-]+)(?=\s+(?:you control|your opponents control|you own|you don't control|on the battlefield|in |from |get [+-]|have |gain |lose |cost \{|enter |are |don't |can't |with |without |that |\.|,))/u

      inv_rx_2 =
        ~r/(?:^|[.;:] |, )(?:[Oo]ther |[Aa]ll |[Aa]ll other )?(Time Lord|[A-Z][A-Za-z'’\-]+)\s+(?:you control\s+|your opponents control\s+)?(?:get [+-]|have |don't |are |enter the battlefield|enter tapped|cost \{)/u

      {pool_plurals, pool_inv_singulars} =
        Enum.reduce(cards, {MapSet.new(), MapSet.new()}, fn c, {pl_acc, inv_acc} ->
          name = Map.get(c, "name", "")

          lines =
            case Map.get(c, "faces") do
              faces when is_list(faces) and faces != [] ->
                Enum.flat_map(faces, &(Map.get(&1, "lines") || []))

              _ ->
                Map.get(c, "lines") || []
            end

          Enum.reduce(lines, {pl_acc, inv_acc}, fn l, {p_a, i_a} ->
            clean = l |> String.replace(name, "{SELF}") |> String.replace(~r/\([^)]*\)/, "")

            p_a2 =
              Regex.scan(~r/\b(?:Time Lords|[A-Z][A-Za-z'’\-]{2,})\b/u, clean)
              |> Enum.reduce(p_a, fn [w], acc ->
                case Map.fetch(cand_to_st, w) do
                  {:ok, st} -> MapSet.put(acc, {w, st})
                  :error -> acc
                end
              end)

            i_a2 =
              (Regex.scan(inv_rx_1, clean) ++ Regex.scan(inv_rx_2, clean))
              |> Enum.reduce(i_a, fn [_full, w], acc ->
                if MapSet.member?(cr_perm_set, w), do: MapSet.put(acc, w), else: acc
              end)

            {p_a2, i_a2}
          end)
        end)

      # Every plural form observed in pool.json must singularize to its CR subtype,
      # and its singular must NOT be accepted as a plural!
      failed_plurals =
        for {pl, st} <- MapSet.to_list(pool_plurals),
            Subtypes.singularize_permanent_subtype(pl) != {:ok, st} do
          {pl, st}
        end

      wrongly_invariant =
        for {pl, st} <- MapSet.to_list(pool_plurals),
            Subtypes.singularize_permanent_subtype(st) == {:ok, st} do
          {st, pl}
        end

      missing_invariants =
        for st <- MapSet.to_list(pool_inv_singulars),
            Subtypes.singularize_permanent_subtype(st) != {:ok, st} do
          st
        end

      assert failed_plurals == []
      assert wrongly_invariant == []
      assert missing_invariants == []
    end

    test "Finding 6: multi-branch player lists and bare permanent mixed with narrower permanent heads are refused",
         %{main_lib: main_lib, main_ctx: main_ctx, merged_ctx: merged_ctx} do
      # Multi-branch player lists refused
      assert {:error, _} =
               Slots.parse_value(:damage_subject, "target player or opponent", main_ctx)

      assert {:error, _} =
               Slots.parse_value(
                 :damage_subject,
                 "target player, opponent, or creature",
                 main_ctx
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm("{SELF} deals 2 damage to target player or opponent."),
                 spell_card?: true
               )

      # Bare permanent mixed with narrower permanent heads refused
      assert {:error, _} =
               Slots.parse_value(:object_subject, "target creature or permanent", main_ctx)

      assert {:error, _} =
               Slots.parse_value(:object_subject, "target permanent or artifact", main_ctx)

      assert {:error, _} =
               Slots.parse_value(
                 :object_subject,
                 "target nonland permanent or creature",
                 merged_ctx
               )

      # Permanent card/spell lists remain valid (CR 110.4a / CR 110.4b)
      assert {:ok, {:target_spec, {:and, [:card, {:or, _}, {:in_zone, :your_graveyard}]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target permanent or instant card from your graveyard",
                 main_ctx
               )

      assert {:ok, {:target_spec, {:and, [:spell, {:or, _}]}}} =
               Slots.parse_value(:spell_subject, "target permanent or instant spell", main_ctx)
    end

    test "Finding 7: shared list qualifiers gated by combinator, without-counter requires singular, repeated-each requires matching zones",
         %{main_lib: main_lib, main_ctx: main_ctx, merged_lib: merged_lib, merged_ctx: merged_ctx} do
      # Shared qualifier on list emits subj_comb_list_shared_qual (enabled on main line for Devout Decree)
      assert {:ok, _, trace} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target creature or planeswalker that's black or red",
                 main_ctx
               )

      assert "subj_comb_list_shared_qual" in trace.subject_ids

      # When subj_comb_list_shared_qual is disabled, shared list qualifier is refused
      %SubjectGrammar{} = sp = main_lib.subject_parts

      no_shared_qual_sp = %SubjectGrammar{
        sp
        | combinators: Enum.reject(sp.combinators, &(&1.id == "subj_comb_list_shared_qual")),
          enabled_combinators: MapSet.delete(sp.enabled_combinators, "subj_comb_list_shared_qual")
      }

      assert {:error, {:disabled_combinator, "subj_comb_list_shared_qual"}} =
               SubjectGrammar.parse_for_domain(
                 :object,
                 "target artifact or enchantment that's red or blue",
                 no_shared_qual_sp
               )

      assert {:error, {:disabled_combinator, "subj_comb_list_shared_qual"}} =
               SubjectGrammar.parse_for_domain(
                 :object,
                 "target artifact or enchantment of the chosen color",
                 no_shared_qual_sp
               )

      # subj_qual_without_counter enforces singular number
      assert :nomatch =
               Matcher.match(
                 merged_lib,
                 norm("Destroy all creatures that doesn't have a +1/+1 counter on it."),
                 spell_card?: true
               )

      assert {:ok,
              %{
                targets: [
                  %TargetSpec{
                    id: :t1,
                    filter:
                      {:and, [:permanent, {:type, :creature}, {:not, {:has_counter, "+1/+1"}}]}
                  }
                ]
              }, _} =
               Matcher.match(
                 merged_lib,
                 norm("Destroy target creature that doesn't have a +1/+1 counter on it."),
                 spell_card?: true
               )

      # Repeated-each requires matching zone_part
      assert {:error, _} =
               Slots.parse_value(
                 :gy_mass_subject,
                 "each creature card from your graveyard and each artifact card from all graveyards",
                 merged_ctx
               )
    end

    test "Finding 8 & Item 11: Parsed subject(s) shows per-part contributions and flat subjects; --by-ability dump deduplicates, splits under max_file_bytes, and stays deterministic",
         %{main_lib: main_lib} do
      cards = [
        %{
          "oracle_id" => "by-ab-1",
          "name" => "Alpha Bolt",
          "layout" => "normal",
          "type_line" => "Instant",
          "mana_cost" => "{R}",
          "oracle_text" => "Alpha Bolt deals 3 damage to any target."
        },
        %{
          "oracle_id" => "by-ab-2",
          "name" => "Beta Bolt",
          "layout" => "normal",
          "type_line" => "Instant",
          "mana_cost" => "{R}",
          "oracle_text" => "Beta Bolt deals 3 damage to any target."
        },
        %{
          "oracle_id" => "by-ab-3",
          "name" => "Gamma Exile",
          "layout" => "normal",
          "type_line" => "Sorcery",
          "mana_cost" => "{2}{W}",
          "oracle_text" =>
            "Destroy target artifact or creature an opponent controls. Its controller loses 2 life."
        }
      ]

      pool = %CardPool{name: :test, source_files: [], stats: %{}, cards: cards}

      # 1. Per-template dump shows per-part contributions AND flat subjects
      tmpl_dump = MeaningDump.build(["Alpha Bolt", "Beta Bolt", "Gamma Exile"], pool, main_lib)
      by_tid = Map.new(tmpl_dump.templates, &{&1.id, &1})

      comb_md =
        MeaningDump.render_template_file(by_tid["subj_comb_list_shared_controller"], tmpl_dump)

      assert String.contains?(comb_md, "`subj_hdr_target` (`{:target, 1}`)")
      assert String.contains?(comb_md, "`subj_head_artifact` (`{:type, :artifact}`)")

      assert String.contains?(
               comb_md,
               "`subj_ctrl_opponent_controls` (`{:controller, :opponent}`)"
             )

      assert String.contains?(comb_md, "`player_singular_subject`, flat")

      assert String.contains?(
               comb_md,
               "`anaphoric_its_controller` (`{:anaphoric, :its_controller}`)"
             )

      assert String.contains?(comb_md, "-> `{:controller_of, {:slot, :t1}}`")

      # 2. --by-ability dump deduplicates Alpha Bolt and Beta Bolt into ONE entry with 2 raw variants
      dump1 =
        MeaningDump.build_by_ability(
          ["Alpha Bolt", "Beta Bolt", "Gamma Exile"],
          pool,
          main_lib,
          max_file_bytes: 120_000,
          context_card_cutoff: 5
        )

      dump2 =
        MeaningDump.build_by_ability(
          ["Gamma Exile", "Beta Bolt", "Alpha Bolt"],
          pool,
          main_lib,
          max_file_bytes: 120_000,
          context_card_cutoff: 5
        )

      assert length(dump1.entries) == 2
      assert dump1.index_content == dump2.index_content

      assert Enum.map(dump1.ability_files, &{&1.rel_path, &1.content}) ==
               Enum.map(dump2.ability_files, &{&1.rel_path, &1.content})

      bolt_entry =
        Enum.find(dump1.entries, &(&1.normalized == "{SELF} deals 3 damage to any target."))

      assert bolt_entry.card_count == 2
      assert bolt_entry.ability_count == 2
      assert String.starts_with?(bolt_entry.id, "ab_")

      assert Enum.map(bolt_entry.raw_variants, & &1.raw) |> Enum.sort() == [
               "Alpha Bolt deals 3 damage to any target.",
               "Beta Bolt deals 3 damage to any target."
             ]

      # Stable ID is identical across subsets
      subset_dump = MeaningDump.build_by_ability(["Alpha Bolt"], pool, main_lib)
      assert hd(subset_dump.entries).id == bolt_entry.id

      # Templates appear once per file, parsed subjects and inline context (<= 5 cards) included
      spell_file = Enum.find(dump1.ability_files, &(&1.group == "spell"))
      assert String.contains?(spell_file.content, "## Templates Used in This File")
      assert String.contains?(spell_file.content, "Alpha Bolt deals 3 damage to any target.")
      assert String.contains?(spell_file.content, "Beta Bolt deals 3 damage to any target.")
      assert String.contains?(spell_file.content, "full context included")
      assert String.contains?(spell_file.content, "`anaphoric_its_controller`")

      # Index lists every card with its entry IDs, Oracle text, rulings, and in_fdn flag
      assert dump1.inline_cards?
      assert String.contains?(dump1.index_content, "### Alpha Bolt")
      assert String.contains?(dump1.index_content, bolt_entry.id)

      # Tight max_file_bytes triggers deterministic splitting of both ability files and card index
      split_dump =
        MeaningDump.build_by_ability(
          ["Alpha Bolt", "Beta Bolt", "Gamma Exile"],
          pool,
          main_lib,
          max_file_bytes: 1_500,
          context_card_cutoff: 1
        )

      assert length(split_dump.ability_files) == 2
      assert split_dump.inline_cards? == false
      assert split_dump.card_index_files != []

      # Write to disk and verify byte-for-byte determinism
      out_dir =
        Path.join(
          System.tmp_dir!(),
          "preme_by_ability_test_#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf!(out_dir) end)
      assert :ok = MeaningDump.write_by_ability(split_dump, out_dir)
      assert File.exists?(Path.join(out_dir, "index.md"))
      assert File.exists?(Path.join(out_dir, hd(split_dump.ability_files).rel_path))
      assert File.exists?(Path.join(out_dir, hd(split_dump.card_index_files).rel_path))
    end

    test "Review Findings 1–6: parser, emblem, and dump regressions",
         %{main_lib: main_lib, merged_lib: merged_lib, merged_ctx: merged_ctx} do
      # Review Finding 1: non-creature artifact subtype + Spacecraft/Vehicle creatures
      # must NOT coerce Equipment to creature
      assert {:ok,
              {:and,
               [
                 :other,
                 :permanent,
                 {:or,
                  [
                    {:subtype, "Equipment"},
                    {:and, [{:type, :creature}, {:subtype, "Spacecraft"}]}
                  ]},
                 {:controller, :you}
               ]} = eq_sc_pred, _trace} =
               Slots.parse_value_with_trace(
                 :static_plural,
                 "Other Equipment and Spacecraft creatures you control",
                 merged_ctx
               )

      assert {:ok,
              {:and,
               [
                 :other,
                 :permanent,
                 {:or,
                  [
                    {:subtype, "Equipment"},
                    {:and, [{:type, :creature}, {:subtype, "Vehicle"}]}
                  ]},
                 {:controller, :you}
               ]}} =
               Slots.parse_value(
                 :static_plural,
                 "Other Equipment and Vehicle creatures you control",
                 merged_ctx
               )

      assert {:ok,
              {:and,
               [
                 :other,
                 :permanent,
                 {:or,
                  [
                    {:subtype, "Merfolk"},
                    {:and, [{:type, :creature}, {:subtype, "Spacecraft"}]}
                  ]},
                 {:controller, :you}
               ]}} =
               Slots.parse_value(
                 :static_plural,
                 "Other Merfolk and Spacecraft creatures you control",
                 merged_ctx
               )

      noncreature_eq = %Characteristics{
        name: "Test Sword",
        controller_id: :alice,
        types: [:artifact],
        subtypes: ["Equipment"],
        colors: []
      }

      bf_ctx = %{
        controller_id: :alice,
        owner_id: :alice,
        zone: :battlefield,
        kind: :card,
        object_id: 2,
        source_object_id: 1
      }

      assert Predicate.matches_object?(noncreature_eq, eq_sc_pred, bf_ctx)

      # Review Finding 2: emblems reject :other / :self in prevention, replacement, and static modifications
      for bad_emblem_text <- [
            "Prevent all combat damage that would be dealt to other creatures you control.",
            "Prevent all combat damage that would be dealt to {SELF}.",
            "Each other Elf you control enters with an additional +1/+1 counter on it for each Elf you already control.",
            "Creatures you control get +1/+1 for each +1/+1 counter on {SELF}."
          ] do
        assert {:error, _} =
                 Slots.parse_value(:quoted_ability, bad_emblem_text, %{library: main_lib})

        assert :nomatch =
                 Matcher.match(
                   main_lib,
                   norm(~s(−7: You get an emblem with "#{bad_emblem_text}")),
                   spell_card?: false
                 )
      end

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm(
                   "Prevent all combat damage that would be dealt to other creatures you control."
                 ),
                 spell_card?: false,
                 forbid_self_other?: true
               )

      # Valid emblem static ability remains accepted
      assert {:ok, %{kind: :static}, _} =
               Matcher.match(
                 main_lib,
                 norm("Creatures you control get +2/+2."),
                 spell_card?: false,
                 forbid_self_other?: true
               )

      # Review Finding 3: all-creature list + creature_narrow qualifier emits and requires subj_comb_list_shared_qual
      assert {:ok, _, trace_elf_gob} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target Elf or Goblin with flying",
                 merged_ctx
               )

      assert "subj_comb_list_shared_qual" in trace_elf_gob.subject_ids

      assert {:ok, _, trace_comp} =
               Slots.parse_value_with_trace(
                 :object_subject,
                 "target artifact creature or enchantment creature with flying",
                 merged_ctx
               )

      assert "subj_comb_list_shared_qual" in trace_comp.subject_ids

      %SubjectGrammar{} = merged_sp = merged_lib.subject_parts

      no_shared_qual_merged = %SubjectGrammar{
        merged_sp
        | combinators:
            Enum.reject(merged_sp.combinators, &(&1.id == "subj_comb_list_shared_qual")),
          enabled_combinators:
            MapSet.delete(merged_sp.enabled_combinators, "subj_comb_list_shared_qual")
      }

      assert {:error, {:disabled_combinator, "subj_comb_list_shared_qual"}} =
               SubjectGrammar.parse_for_domain(
                 :object,
                 "target Elf or Goblin with flying",
                 no_shared_qual_merged
               )

      # Review Finding 4: :static_group abilities on different Oracle lines deduplicate cleanly
      sg_cards = [
        %{
          "oracle_id" => "sg-1",
          "name" => "Line Two Angel",
          "layout" => "normal",
          "type_line" => "Artifact Creature — Angel",
          "mana_cost" => "{7}",
          "power" => "4",
          "toughness" => "4",
          "oracle_text" => "Flying\n#{Preme.TestText.line!(:cannot_lose)}"
        },
        %{
          "oracle_id" => "sg-2",
          "name" => "Line Three Herald",
          "layout" => "normal",
          "type_line" => "Creature — Angel",
          "mana_cost" => "{4}{W}{W}{W}",
          "power" => "6",
          "toughness" => "6",
          "oracle_text" => "Flash\nFlying\n#{Preme.TestText.line!(:cannot_lose)}"
        }
      ]

      sg_pool = %CardPool{name: :test, source_files: [], stats: %{}, cards: sg_cards}

      sg_by_ab =
        MeaningDump.build_by_ability(["Line Two Angel", "Line Three Herald"], sg_pool, main_lib)

      sg_entries =
        Enum.filter(
          sg_by_ab.entries,
          &(&1.normalized == Preme.TestText.line!(:cannot_lose))
        )

      assert [sg_entry] = sg_entries
      assert sg_entry.card_count == 2
      assert sg_entry.ability_count == 2

      assert Enum.all?(
               sg_entry.compiled.statics,
               &(not Map.has_key?(&1, :line) and not Map.has_key?(&1, :id))
             )

      sg_tmpl = MeaningDump.build(["Line Two Angel", "Line Three Herald"], sg_pool, main_lib)
      [cant_lose_tid | _] = sg_entry.own_ids
      cant_lose_group = Enum.find(sg_tmpl.templates, &(&1.id == cant_lose_tid))

      assert cant_lose_group.abilities |> Enum.map(& &1.semantic_fp) |> Enum.uniq() |> length() ==
               1

      # Review Finding 5: non-compiling cards with unmatched abilities are not labeled "zero template abilities"
      nc_cards = [
        %{
          "oracle_id" => "nc-1",
          "name" => "Unmatched Relic",
          "layout" => "normal",
          "type_line" => "Artifact",
          "mana_cost" => "{3}",
          "oracle_text" => "Flip three coins and sing a sea shanty."
        },
        %{
          "oracle_id" => "van-1",
          "name" => "Plain Bear",
          "layout" => "normal",
          "type_line" => "Creature — Bear",
          "mana_cost" => "{1}{G}",
          "power" => "2",
          "toughness" => "2",
          "oracle_text" => ""
        }
      ]

      nc_pool = %CardPool{name: :test, source_files: [], stats: %{}, cards: nc_cards}
      nc_dump = MeaningDump.build_by_ability(["Unmatched Relic", "Plain Bear"], nc_pool, main_lib)

      assert String.contains?(nc_dump.index_content, "(none — 1 unmatched ability(ies))")
      assert String.contains?(nc_dump.index_content, "(none — zero template abilities)")

      # Review Finding 6: subj_qual_thats_color_or_color requires singular number
      assert {:error, {:thats_color_requires_singular, "that's red or blue", :plural}} =
               SubjectGrammar.parse_for_domain(
                 :static_plural,
                 "Creatures that's red or blue",
                 main_lib.subject_parts
               )

      assert :nomatch =
               Matcher.match(
                 main_lib,
                 norm("Destroy all creatures that's red or blue."),
                 spell_card?: true
               )

      assert {:ok,
              %{
                targets: [
                  %TargetSpec{
                    id: :t1,
                    filter:
                      {:and,
                       [
                         :permanent,
                         {:type, :creature},
                         {:or, [{:color, :red}, {:color, :blue}]}
                       ]}
                  }
                ]
              }, _} =
               Matcher.match(
                 main_lib,
                 norm("Destroy target creature that's red or blue."),
                 spell_card?: true
               )
    end
  end
end
