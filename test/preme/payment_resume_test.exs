defmodule Preme.Prompt.PaymentResumeTest do
  use ExUnit.Case, async: true
  alias Preme.{Events, GameState, ManaPool, Player, Prompt, Stack}

  setup do
    pool =
      %ManaPool{}
      |> ManaPool.add_restricted(:W, %{spell: :any})
      |> ManaPool.add_restricted(:G, %{ability_source: :any})
      |> Map.update!(:units, fn units -> Enum.map(units, &Map.put(&1, :snow_source?, true)) end)

    player = %Player{id: :alice, name: "Alice", mana_pool: pool}

    outer = %Prompt{
      id: 1,
      player_id: :alice,
      kind: :pay_mana,
      message: "Pay",
      options: %{pool: %{}, usable_pool: %{}},
      continuation:
        {Stack, :handle_activate_pay_mana, %{spend_context: %{kind: :ability, chars: %{}}}}
    }

    state =
      struct(GameState, players: %{alice: player}, pending_prompt: outer, priority_player_id: nil)

    %{state: state, outer: outer}
  end

  defp cancel(state, outer, metadata) do
    before = %{state | pending_prompt: outer}
    inner = %{outer | id: 2}

    ctx =
      Map.merge(
        %{pre_action_state: before, source_entity_id: 7, mode: {:prompt, outer}},
        metadata
      )

    Stack.handle_mana_ability_pay_mana(%{state | pending_prompt: inner}, inner, :cancel, ctx)
  end

  test "full cancellation returns the saved outer state verbatim", %{state: state, outer: outer} do
    assert {:awaiting_input, :alice, ^outer, ^state, [%Events.ActionCancelled{entity_id: 7}]} =
             cancel(state, outer, %{})
  end

  test "partial cancellation refreshes restricted mana and usable snow together", %{
    state: state,
    outer: outer
  } do
    assert {:awaiting_input, :alice, prompt, resumed, [_]} =
             cancel(state, outer, %{non_reversible?: true})

    assert prompt == resumed.pending_prompt
    assert prompt.id == outer.id
    assert prompt.options.pool == %{W: 1, G: 1}
    assert prompt.options.usable_pool[:G] == 1
    assert prompt.options.usable_pool[:W] == 0
    assert prompt.options.usable_snow_pool == prompt.options.usable_pool

    assert {Stack, :handle_activate_pay_mana,
            %{non_reversible?: true, mana_abilities_activated: []}} = prompt.continuation
  end

  test "partial cancellation prepends retained entries inside pay_ctx only", %{
    state: state,
    outer: outer
  } do
    existing = %{object_id: 5}
    pay_ctx = %{mana_abilities_activated: [existing]}

    outer = %{
      outer
      | continuation: {Stack, :handle_activate_pay_cost_objects, %{pay_ctx: pay_ctx}},
        options: %{candidates: [3]}
    }

    entries = for id <- [8, 7], do: %{object_id: id, ability_id: {:line, 1}, reversible?: false}

    {:awaiting_input, :alice, prompt, _, [_]} =
      cancel(state, outer, %{mana_abilities_activated: entries})

    assert prompt.options == outer.options
    {Stack, :handle_activate_pay_cost_objects, ctx} = prompt.continuation
    assert Map.keys(ctx) == [:pay_ctx]
    assert ctx.pay_ctx.non_reversible?
    assert Enum.map(ctx.pay_ctx.mana_abilities_activated, & &1.object_id) == [8, 7, 5]
  end

  test "pool-only prompts keep their original option keys", %{state: state, outer: outer} do
    outer = %{outer | options: %{pool: %{}}}
    {:awaiting_input, :alice, prompt, _, [_]} = cancel(state, outer, %{non_reversible?: true})
    assert prompt.options == %{pool: %{W: 1, G: 1}}
  end
end
