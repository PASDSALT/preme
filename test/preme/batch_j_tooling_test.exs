defmodule Preme.BatchJToolingTest do
  use ExUnit.Case, async: true

  alias Preme.CardPool
  alias Preme.Templates.DryRun

  defp tmp_yaml(content) do
    path =
      Path.join(
        System.tmp_dir!(),
        "preme_batch_j_dry_run_#{System.unique_integer([:positive])}.yaml"
      )

    File.write!(path, content)
    path
  end

  defp fake_fdn do
    %{"cards" => [], "tokens" => []}
  end

  defp build_pool(cards) do
    %CardPool{
      name: :vintage,
      source_files: [],
      cards: cards,
      stats: %{
        total_cards: length(cards),
        un_cards_excluded: 0,
        vintage_legal_or_restricted: length(cards),
        missing_from_default_cards: 0
      }
    }
  end

  describe "DryRun subject_template_ids, nested_template_ids, and unused_proposed_ids" do
    test "attributes newly matched abilities to proposed subject & nested templates and flags unused proposed IDs" do
      yaml = """
      subjects:
        - id: test_subj_frosted_artifact
          domain: object
          pattern: "target frosted artifact"
          ir: ["target_spec", ["and", ["permanent", ["supertype", "snow"], ["type", "artifact"]]]]
      clauses:
        - id: test_clause_unused_entry
          pattern: "Completely unmatched synthetic test clause xyzzy."
          ir: ["draw_cards", "controller", 1]
      """

      prop = tmp_yaml(yaml)
      jsonl = tmp_yaml("")

      on_exit(fn ->
        File.rm(prop)
        File.rm(jsonl)
      end)

      cards = [
        %{
          "oracle_id" => "bj-subj-1",
          "name" => "Frosted Smash",
          "layout" => "normal",
          "mana_cost" => "{R}",
          "type_line" => "Sorcery",
          "oracle_text" => "Destroy target frosted artifact."
        },
        %{
          "oracle_id" => "bj-nested-1",
          "name" => "Emblem Melter",
          "layout" => "normal",
          "mana_cost" => "{2}{R}",
          "type_line" => "Sorcery",
          "oracle_text" =>
            "You get an emblem with \"At the beginning of your upkeep, destroy target frosted artifact.\""
        }
      ]

      {:ok, res} = DryRun.run(prop, build_pool(cards), fdn: fake_fdn())
      assert res.ok?
      assert length(res.newly_matched) == 2

      smash = Enum.find(res.newly_matched, &(&1.card_name == "Frosted Smash"))
      assert "test_subj_frosted_artifact" in smash.subject_template_ids

      emblem = Enum.find(res.newly_matched, &(&1.card_name == "Emblem Melter"))
      assert "test_subj_frosted_artifact" in emblem.subject_template_ids
      assert emblem.nested_template_ids != []

      # Unused proposed entry reported cleanly:
      assert res.unused_proposed_ids == ["test_clause_unused_entry"]

      formatted = DryRun.format(res)
      assert String.contains?(formatted, "subjects:")
      assert String.contains?(formatted, "nested:")
      assert String.contains?(formatted, "test_subj_frosted_artifact")

      assert String.contains?(
               formatted,
               "Unused proposed entries (0 newly matched abilities): test_clause_unused_entry"
             )

      assert :ok = DryRun.write_jsonl(res, jsonl)
      lines = jsonl |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

      emblem_rec =
        Enum.find(
          lines,
          &(&1["card_name"] == "Emblem Melter" and &1["record"] == "newly_matched_ability")
        )

      assert "test_subj_frosted_artifact" in emblem_rec["subject_template_ids"]
      assert emblem_rec["nested_template_ids"] != []
    end
  end

  describe "DryRun advisory CR 607.2a exile_link_warnings" do
    test "warns on unlinked exile + other-paragraph exile reference without failing ok?, and ignores exile_until" do
      yaml = """
      clauses:
        - id: test_unlinked_exile_clause
          pattern: "Exile {target:object_subject} with a test counter."
          ir: ["move_zone", "$target", "exile", {}]
        - id: test_linked_exile_until_clause
          pattern: "Exile {target:object_subject} with a test link until {SELF} leaves the battlefield."
          ir: ["exile_until", "$target", ["leaves_battlefield", "self"]]
      """

      prop = tmp_yaml(yaml)
      jsonl = tmp_yaml("")

      on_exit(fn ->
        File.rm(prop)
        File.rm(jsonl)
      end)

      cards = [
        %{
          "oracle_id" => "bj-exile-warn-1",
          "name" => "Linked Vault",
          "layout" => "normal",
          "mana_cost" => "{2}",
          "type_line" => "Artifact",
          "oracle_text" =>
            "{T}: Exile target artifact with a test counter.\n{2}: Put a card exiled with Linked Vault into your hand."
        },
        %{
          "oracle_id" => "bj-exile-ok-1",
          "name" => "Safe Ring",
          "layout" => "normal",
          "mana_cost" => "{3}",
          "type_line" => "Enchantment",
          "oracle_text" =>
            "When Safe Ring enters, exile target artifact with a test link until Safe Ring leaves the battlefield.\nYou may look at the exiled card."
        }
      ]

      {:ok, res} = DryRun.run(prop, build_pool(cards), fdn: fake_fdn())
      # Advisory only: NEVER flips ok? to false!
      assert res.ok?

      assert [warning] = res.exile_link_warnings
      assert warning.card_name == "Linked Vault"
      assert warning.line == 1
      assert [%{line: 2}] = warning.referencing_lines

      formatted = DryRun.format(res)
      assert String.contains?(formatted, "Exile-link warnings (advisory): 1")
      assert String.contains?(formatted, "Linked Vault")

      assert :ok = DryRun.write_jsonl(res, jsonl)
      lines = jsonl |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

      assert Enum.any?(
               lines,
               &(&1["record"] == "exile_link_warning" and &1["card_name"] == "Linked Vault")
             )
    end
  end
end
