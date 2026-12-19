defmodule Preme.ActionCancellationTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.ManaPool
  alias Preme.Projection
  alias Preme.TestCardStore

  defp entries(cards) do
    store = TestCardStore.default!()

    Enum.map(cards, fn {label, card} ->
      defn = if is_binary(card), do: Map.fetch!(store.by_name, card), else: card
      %{label: Atom.to_string(label), card_def: defn}
    end)
  end

  defp game(battlefield, hand, extra \\ %{}) do
    alice = Map.merge(%{battlefield: entries(battlefield), hand: entries(hand)}, extra)

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{alice: alice, bob: %{battlefield: entries(island: "Island")}, carol: %{}}
      })

    objects = Projection.omniscient(state).entity_to_object

    {state,
     Map.new(labels, fn {name, eid} ->
       {String.to_existing_atom(name), Map.fetch!(objects, eid)}
     end)}
  end

  defp act(state, action, player \\ :alice) do
    case Engine.handle_action(state, player, action) do
      {:ok, next, _} -> next
      {:awaiting_input, _, _, next, _} -> next
      {:error, reason} -> flunk("#{inspect(action)} failed: #{inspect(reason)}")
    end
  end

  defp resolve(state), do: Enum.reduce(state.turn_order, state, &act(&2, :pass_priority, &1))

  defp forest(state, oid),
    do: act(state, {:activate_mana_ability, oid, {:intrinsic_mana, "Forest"}})

  defp coast(state, oid) do
    state |> act({:activate_mana_ability, oid, {:line, 2}}) |> act({:respond, :G})
  end

  defp shuffle(state, ids) do
    state
    |> act({:activate_mana_ability, ids.familiar, {:line, 2}})
    |> act({:respond, [ids.discard]})
  end

  for {healer, amount} <- [{"Samite Healer", 1}, {"Orim, Samite Healer", 3}] do
    test "partial rollback restores a #{amount}-point shield after damage is undone" do
      {state, ids} =
        game([healer: unquote(healer), coast: "Yavimaya Coast", familiar: "Skirge Familiar"],
          spell: "Hill Giant",
          discard: "Progenitus"
        )

      ready =
        state
        |> act({:activate_ability, ids.healer, {:line, 1}})
        |> act({:respond, {:player, :alice}})
        |> resolve()

      assert [%{remaining: unquote(amount)}] = ready.replacement_effects

      restored =
        ready
        |> act({:cast_spell, ids.spell})
        |> coast(ids.coast)
        |> shuffle(ids)
        |> act({:respond, :cancel})

      refute restored.objects[ids.coast].tapped?
      assert restored.replacement_effects == ready.replacement_effects
      assert coast(restored, ids.coast).players.alice.life == 20
    end
  end

  for kind <- [:cast, :activation, :partial, :color] do
    test "concession survives cancellation during #{kind}" do
      {state, ids} =
        game(
          [
            forest: "Forest",
            tome: "Jayemdae Tome",
            familiar: "Skirge Familiar",
            coast: "Yavimaya Coast"
          ],
          spell: "Bear Cub",
          discard: "Progenitus"
        )

      paying =
        case unquote(kind) do
          :activation ->
            state |> act({:activate_ability, ids.tome, {:line, 1}}) |> forest(ids.forest)

          :color ->
            act(state, {:activate_mana_ability, ids.coast, {:line, 2}})

          :partial ->
            state |> act({:cast_spell, ids.spell}) |> forest(ids.forest) |> shuffle(ids)

          :cast ->
            state |> act({:cast_spell, ids.spell}) |> forest(ids.forest)
        end

      departed = act(paying, :concede, :bob)
      assert departed.players.bob.lost?
      restored = act(departed, {:respond, :cancel})
      assert restored.players.bob.lost?
      refute ids.island in restored.zones.battlefield
      refute restored.objects[ids.forest].tapped?
      refute restored.objects[ids.coast].tapped?
      assert act(restored, :pass_priority).priority_player_id == :carol
    end
  end

  test "a departure during a completed mana activation is independent of outer rollback" do
    {state, ids} = game([coast: "Yavimaya Coast"], spell: "Bear Cub")

    restored =
      state
      |> act({:cast_spell, ids.spell})
      |> act({:activate_mana_ability, ids.coast, {:line, 2}})
      |> act(:concede, :bob)
      |> act({:respond, :G})
      |> act({:respond, :cancel})

    assert restored.players.bob.lost?
    refute Map.has_key?(restored.objects, ids.island)
    refute restored.objects[ids.coast].tapped?
    assert restored.players.alice.life == 20
  end

  test "special actions also allow keeping mana sources" do
    {state, ids} = game([forest: "Forest"], spell: "Behold the Multiverse")

    restored =
      state
      |> act({:special_action, ids.spell, :foretell})
      |> forest(ids.forest)
      |> act({:respond, {:cancel, keep: :all}})

    assert restored.objects[ids.forest].tapped?
    assert restored.players.alice.mana_pool.mana[:G] == 1
    assert restored.zones[{:hand, :alice}] == [ids.spell]
  end

  test "default cancellation still undoes every reversible activation" do
    {state, ids} = game([forest: "Forest"], spell: "Grizzly Bears")

    assert state
           |> act({:cast_spell, ids.spell})
           |> forest(ids.forest)
           |> act({:respond, :cancel}) == state
  end

  test "keep all after an unsuccessful payment retains floating mana" do
    {state, ids} = game([forest: "Forest"], spell: "Grizzly Bears")
    paying = state |> act({:cast_spell, ids.spell}) |> forest(ids.forest)
    assert {:error, _} = Engine.handle_action(paying, :alice, {:respond, %{pay: %{G: 1}}})
    restored = act(paying, {:respond, {:cancel, keep: :all}})
    assert restored.objects[ids.forest].tapped?
    assert restored.players.alice.mana_pool.mana[:G] == 1
    assert restored.zones[{:hand, :alice}] == [ids.spell]
  end

  test "keeping a filter keeps its input but reverses unrelated activations" do
    {state, ids} =
      game(
        [
          forest: "Forest",
          filter: "Shimmering Grotto",
          coast: "Yavimaya Coast",
          tome: "Jayemdae Tome"
        ],
        []
      )

    paying =
      state
      |> act({:activate_ability, ids.tome, {:line, 1}})
      |> forest(ids.forest)
      |> act({:activate_mana_ability, ids.filter, {:line, 2}})
      |> act({:respond, %{pay: %{G: 1}}})
      |> act({:respond, :R})
      |> coast(ids.coast)

    assert {:ok, restored, [cancelled]} =
             Engine.handle_action(
               paying,
               :alice,
               {:respond, paying.pending_prompt.id, {:cancel, keep: [ids.filter]}}
             )

    assert Enum.map(cancelled.reversed_mana_abilities, & &1.object_id) == [ids.coast]
    assert restored.objects[ids.filter].tapped?
    assert restored.objects[ids.forest].tapped?
    refute restored.objects[ids.coast].tapped?
    assert restored.players.alice.life == 20
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{R: 1}
    assert restored.zones.stack == []
  end

  test "keep a reversible activation after an irreversible one" do
    {state, ids} =
      game([forest: "Forest", familiar: "Skirge Familiar"],
        spell: "Hill Giant",
        discard: "Progenitus"
      )

    paying = state |> act({:cast_spell, ids.spell}) |> shuffle(ids) |> forest(ids.forest)
    restored = act(paying, {:respond, {:cancel, keep: [ids.forest]}})
    assert restored.objects[ids.forest].tapped?
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{G: 1, B: 1}
  end

  test "cancel a mana color choice while keeping its nested payment source" do
    {state, ids} = game([forest: "Forest", filter: "Shimmering Grotto"], [])

    choosing =
      state
      |> act({:activate_mana_ability, ids.filter, {:line, 2}})
      |> forest(ids.forest)
      |> act({:respond, %{pay: %{G: 1}}})

    assert choosing.pending_prompt.kind == :choose_mana
    restored = act(choosing, {:respond, {:cancel, keep: :all}})
    refute restored.objects[ids.filter].tapped?
    assert restored.objects[ids.forest].tapped?
    assert restored.players.alice.mana_pool.mana[:G] == 1
  end

  test "a retained activation still uses its share of a shield" do
    {state, ids} =
      game([healer: "Orim, Samite Healer", first: "Yavimaya Coast", second: "Yavimaya Coast"],
        spell: "Hill Giant"
      )

    ready =
      state
      |> act({:activate_ability, ids.healer, {:line, 1}})
      |> act({:respond, {:player, :alice}})
      |> resolve()

    paying = ready |> act({:cast_spell, ids.spell}) |> coast(ids.first) |> coast(ids.second)
    restored = act(paying, {:respond, {:cancel, keep: [ids.second]}})
    assert [%{remaining: 2}] = restored.replacement_effects
    assert restored.objects[ids.second].tapped?
    refute restored.objects[ids.first].tapped?
  end

  test "a cancelled filter passes its retained source back to the outer payment" do
    {state, ids} = game([forest: "Forest", filter: "Shimmering Grotto"], spell: "Bear Cub")

    inner =
      state
      |> act({:cast_spell, ids.spell})
      |> act({:activate_mana_ability, ids.filter, {:line, 2}})
      |> forest(ids.forest)

    outer = act(inner, {:respond, {:cancel, keep: [ids.forest]}})
    assert outer.pending_prompt.kind == :pay_mana
    assert outer.pending_prompt.options.pool == %{G: 1}
    assert act(outer, {:respond, :cancel}) == state
  end

  test "an additional cost choice can retain mana selected for a cancelled spell" do
    {state, ids} = game([swamp: "Swamp", bear: "Bear Cub"], spell: "Village Rites")

    choosing =
      state
      |> act({:cast_spell, ids.spell})
      |> act({:activate_mana_ability, ids.swamp, {:intrinsic_mana, "Swamp"}})
      |> act({:respond, %{pay: %{B: 1}}})

    assert choosing.pending_prompt.kind == :pay_cost_objects
    restored = act(choosing, {:respond, {:cancel, keep: [ids.swamp]}})
    assert restored.objects[ids.swamp].tapped?
    assert restored.players.alice.mana_pool.mana[:B] == 1
    assert restored.zones[{:hand, :alice}] == [ids.spell]
    assert ids.bear in restored.zones.battlefield
  end

  test "outer cancellation cannot restore a source already reversed in an inner payment" do
    {state, ids} =
      game(
        [
          forest: "Forest",
          familiar: "Skirge Familiar",
          filter: "Shimmering Grotto",
          coast: "Yavimaya Coast"
        ],
        spell: "Hill Giant",
        discard: "Progenitus"
      )

    outer =
      state
      |> act({:cast_spell, ids.spell})
      |> act({:activate_mana_ability, ids.filter, {:line, 2}})
      |> forest(ids.forest)
      |> shuffle(ids)
      |> coast(ids.coast)
      |> act({:respond, {:cancel, keep: [ids.coast]}})

    refute outer.objects[ids.forest].tapped?
    assert outer.objects[ids.coast].tapped?
    restored = act(outer, {:respond, :cancel})
    refute restored.objects[ids.forest].tapped?
    refute restored.objects[ids.coast].tapped?
    assert ManaPool.non_zero_map(restored.players.alice.mana_pool) == %{B: 1}
  end

  test "an optional keep list is accepted before mana payment" do
    {state, ids} = game([healer: "Samite Healer"], [])
    choosing = act(state, {:activate_ability, ids.healer, {:line, 1}})
    assert act(choosing, {:respond, {:cancel, keep: []}}) == state
  end

  defp reflexive_prompt do
    {state, ids} =
      game([preserver: "Wildborn Preserver", a: "Forest", b: "Forest", c: "Forest"],
        spell: "Bear Cub"
      )

    state |> act({:cast_spell, ids.spell}) |> act({:respond, :auto_pay}) |> resolve() |> resolve()
  end

  test "leaving at a reflexive X payment skips the cost" do
    paying = reflexive_prompt()
    assert paying.pending_prompt.kind == :pay_optional_cost
    restored = act(paying, :concede)
    assert restored.players.alice.lost?
    assert restored.zones.stack == []
    assert restored.priority_player_id == :bob
  end

  test "declining a reflexive X payment skips the cost" do
    restored = act(reflexive_prompt(), {:respond, :decline})
    assert restored.zones.stack == []
    assert restored.priority_player_id == :alice
  end

  test "a departing payer preserves prior choices and the next player's full reflexive cost" do
    {state, ids} = game([bear: "Bear Cub"], [])
    body = %{targets: [], effect: {:change_life, :gain, :controller, 1}}
    costs = [{:mana, %{X: 1}}, {:pay_life, 2}]
    op = {:may_pay_cost, :each_player, costs, {:reflexive_trigger, body}}
    ctx = %{controller_id: :alice, source_object_id: ids.bear}
    {:awaiting_input, :alice, _, first, _} = VM.run(state, op, ctx)

    second = act(first, {:respond, {:pay_x, 0}})
    assert second.pending_prompt.player_id == :bob
    third = act(second, :concede, :bob)
    assert third.pending_prompt.player_id == :carol
    assert third.pending_prompt.options.cost == costs
    done = act(third, {:respond, {:pay_x, 0}}, :carol)
    assert done.players.alice.life == 18
    assert done.players.bob.life == 20
    assert done.players.carol.life == 18
    assert length(done.pending_triggers) == 2
  end

  test "convoke candidates refresh after a mana creature taps" do
    {state, ids} = game([elf: "Llanowar Elves", bear: "Bear Cub"], spell: "Siege Wurm")
    paying = act(state, {:cast_spell, ids.spell})

    assert Enum.sort(paying.pending_prompt.options.convoke_candidates) ==
             Enum.sort([ids.elf, ids.bear])

    updated = act(paying, {:activate_mana_ability, ids.elf, {:line, 1}})
    assert updated.pending_prompt.options.convoke_candidates == [ids.bear]
  end

  defp snow_payment do
    spell = %CardDefinition{
      oracle_id: "snow",
      name: "Snow Spell",
      types: [:sorcery],
      colors: [:green],
      layout: "normal",
      supported?: true,
      mana_cost: %{S: 1, generic: 1},
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke, :improvise, :delve]},
        %{id: {:line, 2}, line: 2, kind: :spell, effect: {:gain_life, :you, 1}}
      ]
    }

    rock = %{
      spell
      | oracle_id: "rock",
        name: "Prison Rock",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :C, 1}
          }
        ]
    }

    painter = %{
      rock
      | oracle_id: "paint",
        name: "Blue Painter",
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: :spell,
            modifications: [{:layer5, {:set_colors, [:blue]}}]
          }
        ]
    }

    {state, ids} =
      game([rock: rock, helper: "Bear Cub", artifact: "Jayemdae Tome"], [spell: spell], %{
        graveyard: [%{card_def: rock, label: "dead"}],
        exile: [%{card_def: painter, label: "painter"}]
      })

    pool =
      %ManaPool{}
      |> ManaPool.add_restricted(:G, %{spell: {:color, :blue}})
      |> Map.update!(:units, fn units -> Enum.map(units, &Map.put(&1, :snow_source?, true)) end)

    state = put_in(state.players.alice.mana_pool, pool)
    state = %{state | exile_links: [%{source_object_id: ids.rock, exiled_object_id: ids.painter}]}
    paying = act(state, {:cast_spell, ids.spell})
    assert Characteristics.get!(paying, hd(paying.zones.stack)).colors == [:green]
    live = act(paying, {:activate_mana_ability, ids.rock, {:line, 1}})
    assert Characteristics.get!(live, hd(live.zones.stack)).colors == [:blue]
    {live, ids}
  end

  for {keyword, label} <- [convoke: :helper, improvise: :artifact, delve: :dead] do
    test "restricted snow uses live spell colors with #{keyword}" do
      {live, ids} = snow_payment()
      answer = %{pay: %{G: 1}} |> Map.put(unquote(keyword), [Map.fetch!(ids, unquote(label))])
      paid = act(live, {:respond, answer})
      assert ManaPool.non_zero_map(paid.players.alice.mana_pool) == %{C: 1}
    end
  end

  test "sacrificing a mana source updates improvise and delve candidates in the same prompt" do
    {live, ids} = snow_payment()
    opts = live.pending_prompt.options

    assert opts.improvise_candidates ==
             Enum.filter(live.zones.battlefield, &(&1 != ids.helper and &1 != ids.island))

    assert opts.delve_candidates == live.zones[{:graveyard, :alice}]
    assert length(opts.delve_candidates) == 2
    assert opts.convoke_candidates == [ids.helper]
  end

  test "restricted snow uses live spell colors with mana alone" do
    {live, _} = snow_payment()
    paid = act(live, {:respond, %{pay: %{G: 1, C: 1}}})
    assert ManaPool.non_zero_map(paid.players.alice.mana_pool) == %{}
  end
end
