defmodule Preme.PermanentNounsTest do
  @moduledoc """
  Direct unit tests for `Preme.Templates.PermanentNouns`, verifying the
  unrestricted-permanent vs missing/invalid-noun distinction, per-position
  allowlist enforcement, deterministic regex alternation, and cross-module
  parity with `Slots` and `AmountGrammar`.
  """

  use ExUnit.Case, async: true

  alias Preme.Templates.AmountGrammar
  alias Preme.Templates.PermanentNouns
  alias Preme.Templates.Slots

  test "unrestricted permanent returns {:ok, []} while missing or invalid nouns return :error" do
    assert {:ok, []} = PermanentNouns.fetch("permanent")
    assert {:ok, []} = PermanentNouns.fetch_core("permanent")
    assert [] = PermanentNouns.fetch!("permanent")
    assert [] = PermanentNouns.fetch_core!("permanent")

    assert {:ok, [{:type, :creature}]} = PermanentNouns.fetch("creature")
    assert {:ok, [{:type, :land}]} = PermanentNouns.fetch("land")
    assert {:ok, [{:type, :artifact}]} = PermanentNouns.fetch("artifact")
    assert {:ok, [{:type, :enchantment}]} = PermanentNouns.fetch("enchantment")
    assert {:ok, [{:type, :planeswalker}]} = PermanentNouns.fetch("planeswalker")

    assert {:ok, [{:not, {:type, :land}}]} = PermanentNouns.fetch("nonland permanent")

    assert {:ok, [{:or, [{:type, :artifact}, {:type, :creature}]}]} =
             PermanentNouns.fetch("artifact or creature")

    assert {:ok, [{:or, [{:type, :artifact}, {:type, :enchantment}]}]} =
             PermanentNouns.fetch("artifact or enchantment")

    for bad <- ["", "spell", "instant", "card", "foo", "Permanent", "Creature", nil, :permanent] do
      assert :error == PermanentNouns.fetch(bad)
      assert :error == PermanentNouns.fetch_core(bad)
    end

    assert :error == PermanentNouns.fetch_core("nonland permanent")
    assert :error == PermanentNouns.fetch_core("artifact or creature")

    assert_raise KeyError, fn -> PermanentNouns.fetch!("spell") end
    assert_raise KeyError, fn -> PermanentNouns.fetch_core!("nonland permanent") end
  end

  test "fetch_allowed restricts accepted nouns per position without losing unrestricted permanent" do
    allowed = ~w(land creature permanent artifact enchantment)

    assert {:ok, []} = PermanentNouns.fetch_allowed("permanent", allowed)
    assert {:ok, [{:type, :creature}]} = PermanentNouns.fetch_allowed("creature", allowed)
    assert :error == PermanentNouns.fetch_allowed("planeswalker", allowed)
    assert :error == PermanentNouns.fetch_allowed("nonland permanent", allowed)
    assert :error == PermanentNouns.fetch_allowed("spell", allowed)
    assert :error == PermanentNouns.fetch_allowed(nil, allowed)
  end

  test "regex_alternation orders longest first and rejects unknown nouns" do
    assert PermanentNouns.regex_alternation(~w(land permanent creature artifact enchantment)) ==
             "enchantment|permanent|artifact|creature|land"

    assert PermanentNouns.core_regex_alternation() ==
             "planeswalker|enchantment|permanent|artifact|creature|land"

    assert_raise KeyError, fn ->
      PermanentNouns.regex_alternation(["creature", "spell"])
    end
  end

  test "Slots and AmountGrammar share the exact same canonical core permanent nouns" do
    assert Slots.manifest_tables().permanent_noun == PermanentNouns.core_nouns()
    assert AmountGrammar.permanent_nouns() == PermanentNouns.core_nouns()
    assert Slots.manifest_tables().permanent_noun_compounds == PermanentNouns.compound_nouns()
    refute Enum.any?(Map.values(PermanentNouns.all_nouns()), &is_nil/1)
  end
end
