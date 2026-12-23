defmodule Preme.Stack.SpellPaymentTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.Events
  alias Preme.Oracle.Setup
  alias Preme.Projection
  alias Preme.Stack
  alias Preme.Stack.CastCost
  alias Preme.Stack.SpellPayment

  test "additional mana combines selected costs while retaining the order of non-mana costs" do
    ctx = %{
      kicked?: true,
      kicker_cost: %{R: 1},
      buyback_paid?: true,
      buyback_mana: %{generic: 2},
      plan_additional_mana: %{X: 1},
      mandatory_additional_costs: [:tap, {:mana, %{R: 1}}, :discard_hand],
      chosen_additional_costs: [{:mana, %{generic: 3}}]
    }

    assert CastCost.raw_additional_mana(ctx) == %{R: 2, generic: 5, X: 1}
    assert Stack.raw_additional_mana(ctx) == CastCost.raw_additional_mana(ctx)
    assert CastCost.non_mana(ctx.mandatory_additional_costs) == [:tap, :discard_hand]

    assert CastCost.raw_additional_mana(%{ctx | kicked?: false, buyback_paid?: false}) ==
             %{R: 1, generic: 3, X: 1}
  end

  test "zero mana checks the requested keywords before refusing unnecessary helpers" do
    {_, ctx, _} = pending()
    chars = ctx.spend_context.chars
    assert :ok = SpellPayment.validate_zero_cost(chars, [])

    assert {:error, :invalid_cost_helper_payment} =
             SpellPayment.validate_zero_cost(chars, [:delve])

    assert {:error, :spell_lacks_convoke} =
             SpellPayment.validate_zero_cost(%{chars | keywords: MapSet.new()}, [:delve, :convoke])
  end

  test "payment offers live object IDs for every available helper" do
    {state, _, [c, i, d]} = pending()
    opts = state.pending_prompt.options
    assert Enum.sort(opts.convoke_candidates) == Enum.sort([c, i])
    assert Enum.sort(opts.improvise_candidates) == Enum.sort([c, i])
    assert opts.delve_candidates == [d]
  end

  test "mixed helpers select ordered events and preserve the payment continuation" do
    {state, ctx, [c, i, d]} = pending()
    answer = %{pay: %{}, convoke: [c], improvise: [i], delve: [d]}
    assert {:ok, result} = validate(state, ctx, answer)
    assert is_nil(result.allocation)
    assert result.convoked_by == [c]
    selected = result.context.cast_ctx
    assert selected.selected_cost_oids == MapSet.new([d])
    assert selected.selected_tap_oids == MapSet.new([c, i])

    assert [] ==
             Preme.Stack.CostCandidates.spell(state, :alice, :tap, {:type, :creature}, selected)

    assert [
             %Events.TapPermanent{object_id: ^c},
             %Events.TapPermanent{object_id: ^i},
             %Events.MoveZone{object_id: ^d, to: :exile, reason: :delve}
           ] = selected.selected_cost_events

    assert {Stack, :handle_pay_mana, ^ctx} = state.pending_prompt.continuation
    assert {:ok, cancelled, _} = Engine.handle_action(state, :alice, {:respond, :cancel})
    refute cancelled.objects[c].tapped?
    refute cancelled.objects[i].tapped?
    assert cancelled.objects[d].zone == {:graveyard, :alice}
  end

  test "duplicate helpers take precedence over conflicting taps" do
    {state, ctx, [c, _, _]} = pending()

    assert {:error, :duplicate_convoke_creature} =
             validate(state, ctx, %{pay: %{}, convoke: [c, c], improvise: [c]})

    assert {:error, :cost_helper_tap_conflict} =
             validate(state, ctx, %{pay: %{}, convoke: [c], improvise: [c]})
  end

  defp validate(state, ctx, answer) do
    SpellPayment.validate(state, :alice, state.players.alice.mana_pool, ctx, answer,
      any_type?: false,
      spend_context: ctx.spend_context
    )
  end

  defp pending do
    spell = %CardDefinition{
      oracle_id: "spell",
      name: "Spell",
      types: [:artifact],
      layout: "normal",
      mana_cost: %{generic: 3},
      mana_value: 3,
      supported?: true,
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke, :improvise, :delve]}
      ]
    }

    helper = %{
      spell
      | oracle_id: "unit",
        name: "Unit",
        types: [:creature, :artifact],
        power: 1,
        toughness: 1,
        abilities: []
    }

    alice = %{
      "hand" => [%{"s" => "Spell"}],
      "battlefield" => [%{"c" => "Unit"}, %{"i" => "Unit"}],
      "graveyard" => [%{"d" => "Unit"}],
      "filler" => 0
    }

    setup = %{"alice" => alice, "bob" => %{"filler" => 0}}
    {:ok, state, labels} = Setup.build(%{"setup" => setup}, CardStore.new([spell, helper]))
    lookup = Projection.omniscient(state).entity_to_object
    [s | ids] = for name <- ~w(s c i d), do: Map.fetch!(lookup, Map.fetch!(labels, name))

    {:awaiting_input, :alice, prompt, pending, _} =
      Engine.handle_action(state, :alice, {:cast_spell, s})

    {Stack, :handle_pay_mana, ctx} = prompt.continuation
    {pending, ctx, ids}
  end
end
