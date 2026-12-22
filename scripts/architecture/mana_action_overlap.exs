# These simple battlefield costs bypass constructive search in LegalActions.
alias Preme.{CardDefinition, Engine, IR.Validator, LegalActions}

outcomes =
  for cost <- [[:tap], [{:sacrifice, :self}], [:tap, {:sacrifice, :self}]],
      type <- [:creature, :artifact],
      tapped <- [true, false],
      since <- [nil, :a],
      controller <- [:a, :b] do
    ability = %{kind: :activated, id: {:line, 1}, line: 1, cost: cost, effect: {:add_mana, :G, 1}}
    :ok = Validator.validate_ability(ability)

    card = %CardDefinition{
      oracle_id: "source",
      name: "Source",
      layout: "normal",
      mana_cost: %{generic: 1},
      mana_value: 1,
      types: [type],
      power: 2,
      toughness: 2,
      abilities: [ability],
      supported?: true
    }

    players = Map.put(%{a: %{}, b: %{}}, controller, %{battlefield: [%{card_def: card}]})

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: players
      })

    [id] = state.zones.battlefield

    state =
      update_in(state.objects[id], &%{&1 | tapped?: tapped, controlled_since_turn_start: since})

    action = {:activate_mana_ability, id, ability.id}
    offered = action in LegalActions.for_player(state, :a)
    result = Engine.handle_action(state, :a, action)

    committed =
      case result do
        {:ok, paid, _} -> paid.players.a.mana_pool.mana[:G] == 1
        {:error, _} -> false
      end

    if offered != committed,
      do:
        raise(
          "Mana action mismatch for #{inspect({cost, type, tapped, since, controller, offered, committed})}"
        )

    committed
  end

IO.inspect(Enum.frequencies(outcomes), label: "Mana action listing and commitment agree")
