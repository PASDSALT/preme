defmodule Preme.ManaAbilityLockTest do
  @moduledoc """
  CR 605.3c locks a mana ability from the start of activation through resolution.
  The lock covers every payment window that opens before then, whether the
  window belongs to the ability's own cost or to a
  payment, or a spell cast, inside its resolving effect (CR 608.2g).

  The property plays random games on random boards and keeps its own record of the
  unresolved activations. The record reads nothing but prompt ids: an activation is
  open from the moment the engine accepts it until the engine goes back to the prompt
  (or the priority) it was made from. At every window the record and the board's
  counters and tapped states say which abilities can be activated, and the engine,
  its list of legal actions and the payment planner all have to agree.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.Prober
  alias Preme.Prompt
  alias Preme.Prompt.PaymentSpec

  @one {:mana, %{generic: 1}}
  @counter {:remove_counters, :self, "+1/+1", 1}

  # --- Cards ---

  defp card(name, types, mana_cost, abilities) do
    for ab <- abilities, do: assert(:ok == Validator.validate_ability(ab))

    %CardDefinition{
      oracle_id: "lock-#{name}",
      name: name,
      mana_cost: mana_cost,
      mana_value: ManaCost.mana_value(mana_cost),
      colors: [],
      supertypes: [],
      types: types,
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: abilities
    }
  end

  defp activated(line, cost, effect) do
    %{
      id: {:line, line},
      line: line,
      kind: :activated,
      source_zones: [:battlefield],
      cost: cost,
      targets: [],
      effect: effect
    }
  end

  defp spell_line(line, effect) do
    %{id: {:line, line}, line: line, kind: :spell, targets: [], effect: effect}
  end

  # The payment window of a free spell opens because its additional cost has mana in it.
  defp taxed_spell do
    tax = %{id: {:line, 1}, line: 1, kind: :additional_cost, cost: [@one]}

    card("Taxed", [:sorcery], %{generic: 2}, [
      tax,
      spell_line(2, {:change_life, :gain, :controller, 1})
    ])
  end

  defp tithe_spell do
    card("Tithe", [:sorcery], %{generic: 1}, [spell_line(1, part(:pay_branch))])
  end

  # An ability that isn't a mana ability, with a payment window of its own.
  defp bench,
    do:
      card("Bench", [:artifact], %{}, [
        activated(1, [@one], {:change_life, :gain, :controller, 1})
      ])

  defp part(:pay_branch), do: pay_branch(:controller)
  defp part(:pay_each), do: pay_branch(:each_player)

  defp part(:pay_reflexive) do
    {:may_pay_cost, :controller, [@one],
     {:reflexive_trigger, %{targets: [], effect: {:change_life, :gain, :controller, 1}}}}
  end

  defp part(:pay_unless),
    do: {:counter_unless_pays, :controller, [@one], {:objects_in, :stack, :any}}

  defp part(:cast) do
    {:cast_from_objects, :controller, {:objects_in, :your_hand, :card},
     %{from_zone: :hand, without_paying?: true, max_casts: 1}}
  end

  defp part(:choose), do: {:add_mana_choice, [:U, :R], 1}
  defp part(:add), do: {:add_mana, :C, 1}

  defp pay_branch(payer) do
    {:may_pay_cost, payer, [@one], %{if_paid: {:add_mana, :G, 2}, if_not_paid: nil}}
  end

  # --- Boards ---

  @parts [:pay_branch, :pay_reflexive, :pay_unless, :cast, :choose]

  # Only the first player's abilities ask every player to pay. Nested inside one of those,
  # a later player's would ask the first again and let them spend mana already promised
  # to the outer payment, which the engine can't settle: not what is tested here.
  defp ability_gen(owner) do
    parts = if owner == :alice, do: [:pay_each | @parts], else: @parts

    gen all(
          cost <- member_of([[@counter], [:tap], [@one, @counter]]),
          parts <- list_of(member_of(parts), min_length: 1, max_length: 2)
        ) do
      {cost, {:seq, Enum.map(parts, &part/1) ++ [part(:add)]}}
    end
  end

  defp rig_gen do
    gen all(
          owner <- frequency([{4, constant(:alice)}, {1, constant(:bob)}]),
          counters <- integer(1..3),
          abilities <- list_of(ability_gen(owner), min_length: 1, max_length: 2)
        ) do
      %{owner: owner, counters: counters, abilities: abilities}
    end
  end

  defp board_gen do
    gen all(
          rigs <- list_of(rig_gen(), min_length: 1, max_length: 3),
          players <- member_of([[:alice, :bob], [:alice, :bob, :carol]]),
          pool <- integer(0..3)
        ) do
      %{rigs: rigs, players: players, pool: pool}
    end
  end

  defp build(%{rigs: rigs, players: players, pool: pool}) do
    entries =
      for {rig, i} <- Enum.with_index(rigs) do
        abs =
          for {{cost, eff}, l} <- Enum.with_index(rig.abilities, 1), do: activated(l, cost, eff)

        rig_card = card("Rig #{i}", [:artifact], %{}, abs)
        {rig.owner, %{card_def: rig_card, label: "rig#{i}", counters: %{"+1/+1" => rig.counters}}}
      end

    specs = Map.new(players, &{&1, player_spec(&1, for({^&1, entry} <- entries, do: entry))})

    {:ok, state, labels} = Engine.from_setup(%{turn_order: players, players: specs, seed: 7})

    players =
      Map.new(state.players, fn {pid, p} ->
        {pid, if(pool > 0, do: %{p | mana_pool: ManaPool.add(p.mana_pool, :C, pool)}, else: p)}
      end)

    {%{state | players: players}, labels}
  end

  defp player_spec(:alice, mine) do
    hand = [%{card_def: taxed_spell()}, %{card_def: tithe_spell()}]
    %{battlefield: mine ++ [%{card_def: bench()}], hand: hand}
  end

  defp player_spec(_pid, mine), do: %{battlefield: mine}

  defp oid(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Enum.find_value(state.objects, fn {oid, o} -> if o.entity_id == eid, do: oid end)
  end

  defp oid_named(state, name) do
    Enum.find_value(state.objects, fn {oid, o} -> if o.base.name == name, do: oid end)
  end

  # --- The record of unresolved activations ---

  defp context(%GameState{pending_prompt: %Prompt{id: id}}), do: id
  defp context(%GameState{}), do: :priority

  # An activation is over once play returns to (or unwinds past) the context it was made from.
  defp settle(_open, %GameState{pending_prompt: nil}), do: []

  defp settle(open, %GameState{pending_prompt: %Prompt{id: here}}) do
    Enum.drop_while(open, fn
      {_ability, :priority} -> false
      {_ability, from} -> from >= here
    end)
  end

  defp open_abilities(open), do: MapSet.new(open, &elem(&1, 0))

  # --- What the rules allow, against what the engine does ---

  defp actor(%GameState{pending_prompt: %Prompt{allow_mana_abilities?: true, player_id: pid}}),
    do: pid

  defp actor(%GameState{pending_prompt: nil, priority_player_id: pid}), do: pid
  defp actor(%GameState{}), do: nil

  defp mana_abilities(state, pid) do
    for obj <- Characteristics.battlefield_for(state, pid),
        ab <- Characteristics.get!(state, obj.object_id).abilities,
        Characteristics.mana_ability?(ab),
        do: {obj, ab}
  end

  defp physically_payable?(obj, cost) do
    Enum.all?(cost, fn
      :tap -> not obj.tapped?
      {:remove_counters, :self, kind, n} -> Map.get(obj.counters, kind, 0) >= n
    end)
  end

  defp accepted?(state, pid, action) do
    not match?({:error, _}, Engine.handle_action(state, pid, action))
  end

  defp disagreements(state, open) do
    case actor(state) do
      nil ->
        []

      pid ->
        locked = open_abilities(open)
        listed = MapSet.new(Engine.legal_actions(state, pid))

        ability_disagreements(state, pid, locked, listed) ++
          planner_disagreements(state, pid, locked)
    end
  end

  defp ability_disagreements(state, pid, locked, listed) do
    Enum.flat_map(mana_abilities(state, pid), fn {obj, ab} ->
      key = {obj.object_id, ab.id}
      action = {:activate_mana_ability, obj.object_id, ab.id}
      # With mana in the cost, the engine opens the payment first and checks the rest when
      # the costs are paid (CR 601.2h). Whether such an ability can be completed, and so is
      # listed, is the planner's business: here only the lock has to keep it off the list.
      costs_mana? = Enum.any?(ab.cost, &match?({:mana, _}, &1))
      allowed? = key not in locked and (costs_mana? or physically_payable?(obj, ab.cost))
      accepted? = accepted?(state, pid, action)
      listed? = MapSet.member?(listed, action)
      listing_wrong? = if costs_mana?, do: listed? and not allowed?, else: listed? != allowed?

      for {what, true} <- [accepted: accepted? != allowed?, listed: listing_wrong?] do
        {window(state), what, %{ability: key, allowed?: allowed?, open?: key in locked}}
      end
    end)
  end

  defp planner_disagreements(%GameState{pending_prompt: nil}, _pid, _locked), do: []

  defp planner_disagreements(state, pid, locked) do
    {:ok, spec} = PaymentSpec.from_state(state, pid, [])

    if MapSet.equal?(spec.locked_abilities, locked),
      do: [],
      else: [{window(state), :planner, %{planner: spec.locked_abilities, open: locked}}]
  end

  defp window(%GameState{pending_prompt: nil}), do: :priority
  defp window(%GameState{pending_prompt: %Prompt{continuation: {mod, fun, _}}}), do: {mod, fun}

  # --- Random play ---

  # Returns the disagreements found and the windows that were open inside an activation.
  defp play(state, picks) do
    start = {state, [], disagreements(state, []), []}

    {_state, _open, found, seen} =
      Enum.reduce_while(picks, start, fn pick, {state, open, found, seen} ->
        case move(state, pick) do
          nil ->
            {:halt, {state, open, found, seen}}

          {next, begun} ->
            open = begun |> enter(state, open) |> settle(next)
            seen = sights(state, next, open) ++ seen
            {:cont, {next, open, found ++ disagreements(next, open), seen}}
        end
      end)

    {found, seen}
  end

  defp enter(nil, _state, open), do: open
  defp enter(begun, state, open), do: [{begun, context(state)} | open]

  defp sights(_before, _now, []), do: []

  defp sights(before, now, _open) do
    if(actor(now), do: [window(now)], else: []) ++
      if departed?(before, now), do: [:departure], else: []
  end

  defp departed?(before, now) do
    Enum.any?(now.players, fn {pid, p} -> p.lost? and not before.players[pid].lost? end)
  end

  # The third player sometimes leaves, which resumes an effect by another route.
  defp move(%GameState{players: %{carol: %{lost?: false}}} = state, pick)
       when rem(pick, 13) == 5 do
    accept_first(state, :carol, [:concede])
  end

  defp move(state, pick) do
    {pid, actions} = candidates(state, pick)
    accept_first(state, pid, actions)
  end

  # The first action the engine accepts, starting from the picked one.
  defp accept_first(state, pid, actions) do
    Enum.find_value(actions, fn action ->
      case Engine.handle_action(state, pid, action) do
        {:error, _} -> nil
        {:ok, next, _} -> {next, begun(action)}
        {:awaiting_input, _, _, next, _} -> {next, begun(action)}
      end
    end)
  end

  defp begun({:activate_mana_ability, oid, ab_id}), do: {oid, ab_id}
  defp begun(_action), do: nil

  defp candidates(%GameState{pending_prompt: nil, priority_player_id: pid} = state, pick) do
    others =
      for {kind, _, _} = action <- Engine.legal_actions(state, pid),
          kind in [:activate_ability, :cast_spell],
          do: action

    {pid, rotate(activations(state, pid) ++ others, pick) ++ [:pass_priority]}
  end

  defp candidates(%GameState{pending_prompt: %Prompt{player_id: pid} = prompt} = state, pick) do
    answers = for a <- answers(prompt, pick), do: {:respond, a}
    acts = if prompt.allow_mana_abilities?, do: activations(state, pid), else: []

    if rem(pick, 2) == 0,
      do: {pid, rotate(acts, div(pick, 2)) ++ answers},
      else: {pid, answers ++ acts}
  end

  defp activations(state, pid) do
    for {obj, ab} <- mana_abilities(state, pid),
        do: {:activate_mana_ability, obj.object_id, ab.id}
  end

  defp answers(%Prompt{kind: :pay_mana}, pick) when rem(pick, 11) == 1, do: [:cancel]
  defp answers(%Prompt{kind: :pay_mana}, _pick), do: [:auto_pay, :cancel]
  defp answers(%Prompt{kind: :pay_optional_cost}, p) when rem(p, 5) == 1, do: [false]
  defp answers(%Prompt{kind: :pay_optional_cost}, _pick), do: [true, false]
  defp answers(%Prompt{kind: :choose_mana, options: o}, pick), do: rotate(o.allowed, pick)

  defp answers(%Prompt{kind: :choose_cast_from_exile, options: o}, pick) when rem(pick, 5) != 1,
    do: Enum.map(rotate(o.cards, pick), &{:cast, &1}) ++ [:done]

  defp answers(%Prompt{kind: :choose_cast_from_exile}, _pick), do: [:done]
  defp answers(%Prompt{}, _pick), do: []

  defp rotate([], _n), do: []

  defp rotate(list, n) do
    {a, b} = Enum.split(list, rem(n, length(list)))
    b ++ a
  end

  defp picks_gen, do: list_of(integer(0..997), min_length: 8, max_length: 24)

  # --- Properties ---

  property "a mana ability can be activated exactly when it isn't already being activated" do
    check all(board <- board_gen(), picks <- picks_gen(), max_runs: 80) do
      {state, _labels} = build(board)
      {found, _seen} = play(state, picks)
      assert found == []
    end
  end

  test "the random games reach every kind of window an unresolved mana ability can open" do
    check all(
            board <- board_gen(),
            picks <- picks_gen(),
            max_runs: 40,
            initial_seed: 6053
          ) do
      {state, _labels} = build(board)
      {_found, seen} = play(state, picks)
      for window <- Enum.uniq(seen), do: send(self(), {:seen, window})
    end

    for window <- [
          {Preme.Stack, :handle_mana_ability_pay_mana},
          {Preme.Stack, :handle_pay_mana},
          {Preme.Effects.VM, :handle_may_pay_branch},
          {Preme.Effects.VM, :handle_may_pay_cost},
          {Preme.Effects.VM, :handle_pay_optional_cost}
        ] do
      assert_received {:seen, ^window}
    end

    # Someone left the game while a mana ability was resolving.
    assert_received {:seen, :departure}
  end

  # --- Examples ---

  defp one_rig(abilities, pool) do
    {state, labels} =
      build(%{
        rigs: [%{owner: :alice, counters: 2, abilities: abilities}],
        players: [:alice, :bob],
        pool: pool
      })

    {state, oid(state, labels, "rig0")}
  end

  defp act!(state, pid, action) do
    assert {:awaiting_input, ^pid, %Prompt{} = prompt, next, _} =
             Engine.handle_action(state, pid, action)

    {next, prompt}
  end

  defp locked!(state, pid, oid, line) do
    action = {:activate_mana_ability, oid, {:line, line}}
    refute action in Engine.legal_actions(state, pid)

    assert {:error, :cannot_activate_mana_ability_for_own_cost} ==
             Engine.handle_action(state, pid, action)
  end

  test "the reported case: the ability is locked at its own optional payment, then free again" do
    effect =
      {:may_pay_cost, :controller, [@one], %{if_paid: {:add_mana, :G, 2}, if_not_paid: nil}}

    {state, rig} = one_rig([{[@counter], effect}], 1)
    activate = {:activate_mana_ability, rig, {:line, 1}}

    {state, %Prompt{kind: :pay_optional_cost}} = act!(state, :alice, activate)
    locked!(state, :alice, rig, 1)

    assert {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{C: 1}}})
    assert ManaPool.count(state.players[:alice].mana_pool, :G) == 2
    assert state.objects[rig].counters["+1/+1"] == 1

    # It has resolved, so it can be activated again.
    assert activate in Engine.legal_actions(state, :alice)
    assert {_, %Prompt{kind: :pay_optional_cost}} = act!(state, :alice, activate)
  end

  test "the lock outlasts an answered payment, and leaves the object's other ability alone" do
    twice = {:seq, [part(:pay_branch), part(:pay_branch), part(:add)]}
    {state, rig} = one_rig([{[@counter], twice}, {[@counter], part(:add)}], 1)

    {state, first} = act!(state, :alice, {:activate_mana_ability, rig, {:line, 1}})
    {state, second} = act!(state, :alice, {:respond, false})
    assert first.id != second.id
    locked!(state, :alice, rig, 1)

    # The other ability resolves inside the window, and the first is still locked after it.
    {state, again} = act!(state, :alice, {:activate_mana_ability, rig, {:line, 2}})
    assert again.id == second.id
    locked!(state, :alice, rig, 1)
  end

  defp probed(state, catalog \\ nil), do: PaymentPlanner.probe_missing(catalog, state, :alice)

  defp recorded(catalog, oid, line) do
    entry = Map.fetch!(catalog.entries, {oid, {:line, line}})
    {entry.pending?, entry.outcomes != []}
  end

  test "the planner's record of an ability locked by its own effect is made again later" do
    # Paying life for an ability that asks for a payment leaves the battlefield as it was.
    asking = {[{:pay_life, 1}], {:seq, [part(:pay_branch), part(:add)]}}
    filter = {[@one, :tap], part(:add)}

    {start, labels} =
      build(%{
        rigs: [%{owner: :alice, counters: 0, abilities: [filter, asking]}],
        players: [:alice, :bob],
        pool: 0
      })

    rig = oid(start, labels, "rig0")
    bench = oid_named(start, "Bench")
    {outer, _} = act!(start, :alice, {:activate_ability, bench, {:line, 1}})
    {filtering, _} = act!(outer, :alice, {:activate_mana_ability, rig, {:line, 1}})
    {asked, prompt} = act!(filtering, :alice, {:activate_mana_ability, rig, {:line, 2}})
    assert prompt.kind == :pay_optional_cost

    # Both are unresolved at the question, so neither can be measured or offered.
    catalog = probed(asked)
    assert recorded(catalog, rig, 1) == {true, false}
    assert recorded(catalog, rig, 2) == {true, false}
    assert catalog.engine_probes == 0
    assert Prober.nested_actions(asked, :alice) == []

    # Only the filter is still locked at its own payment, as it always was.
    {paying, _} = act!(asked, :alice, {:respond, false})
    assert recorded(probed(paying), rig, 1) == {true, false}
    assert [{:activate_mana_ability, ^rig, {:line, 2}}] = Prober.nested_actions(paying, :alice)

    # Nothing is being activated any more: the old record must not hide the filter.
    {cancelled, back} = act!(paying, :alice, {:respond, :cancel})
    assert back.id == outer.pending_prompt.id
    refute PaymentPlanner.probes_complete_for_state?(catalog, cancelled, :alice)
    assert recorded(probed(cancelled, catalog), rig, 1) == {false, true}
    assert probed(cancelled, catalog).entries == probed(cancelled).entries
  end

  test "the planner sees the lock at each kind of question a resolving mana ability asks" do
    for part <- [:pay_branch, :pay_reflexive, :pay_unless] do
      # The second ability puts nothing in the way: it stays free throughout.
      rigs = [{[@counter], {:seq, [part(part), part(:add)]}}, {[:tap], part(:add)}]
      {state, rig} = one_rig(rigs, 0)

      case Engine.handle_action(state, :alice, {:activate_mana_ability, rig, {:line, 1}}) do
        {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, asked, _} ->
          assert recorded(probed(asked), rig, 1) == {true, false}
          assert recorded(probed(asked), rig, 2) == {false, true}

          assert [{:activate_mana_ability, ^rig, {:line, 2}}] =
                   Prober.nested_actions(asked, :alice)

        # With no spell to counter, that effect has nothing to ask.
        {:ok, _, _} ->
          assert part == :pay_unless
      end
    end
  end

  test "a spell cast while the ability resolves doesn't unlock it" do
    {state, rig} = one_rig([{[@counter], {:seq, [part(:cast), part(:add)]}}], 0)

    {state, %Prompt{kind: :choose_cast_from_exile} = choice} =
      act!(state, :alice, {:activate_mana_ability, rig, {:line, 1}})

    taxed =
      Enum.find(choice.options.cards, &(Characteristics.get!(state, &1).name == "Taxed"))

    {state, %Prompt{kind: :pay_mana}} = act!(state, :alice, {:respond, {:cast, taxed}})
    locked!(state, :alice, rig, 1)
  end

  test "an ability locked by the enclosing payment stays locked inside a nested one" do
    nested = [
      {[@one, @counter], part(:add)},
      {[@counter], {:seq, [part(:pay_branch), part(:add)]}}
    ]

    {state, rig} = one_rig(nested, 0)

    {state, %Prompt{kind: :pay_mana} = outer} =
      act!(state, :alice, {:activate_mana_ability, rig, {:line, 1}})

    {state, %Prompt{kind: :pay_optional_cost}} =
      act!(state, :alice, {:activate_mana_ability, rig, {:line, 2}})

    locked!(state, :alice, rig, 1)
    locked!(state, :alice, rig, 2)

    # The inner ability resolves; only the outer one is still being activated.
    {state, back} = act!(state, :alice, {:respond, false})
    assert back.id == outer.id
    locked!(state, :alice, rig, 1)
    assert {:activate_mana_ability, rig, {:line, 2}} in Engine.legal_actions(state, :alice)
  end

  test "nested spell stays open after departure and auto_pay commits even if enclosing ability cancels" do
    {state, labels} =
      build(%{
        rigs: [
          %{
            owner: :alice,
            counters: 1,
            abilities: [{[@counter], {:seq, [part(:cast), part(:add)]}}]
          },
          %{
            owner: :alice,
            counters: 1,
            abilities: [
              {[@counter], {:seq, [part(:pay_each), part(:add)]}},
              {[@one, @counter], part(:add)}
            ]
          }
        ],
        players: [:alice, :bob, :carol],
        pool: 1
      })

    rig0 = oid(state, labels, "rig0")
    rig1 = oid(state, labels, "rig1")

    {state, %Prompt{kind: :pay_mana}} =
      act!(state, :alice, {:activate_mana_ability, rig1, {:line, 2}})

    {state, %Prompt{kind: :choose_cast_from_exile} = choice} =
      act!(state, :alice, {:activate_mana_ability, rig0, {:line, 1}})

    taxed =
      Enum.find(choice.options.cards, &(Characteristics.get!(state, &1).name == "Taxed"))

    {state, %Prompt{kind: :pay_mana} = taxed_prompt} =
      act!(state, :alice, {:respond, {:cast, taxed}})

    # Removes rig1's last counter so the outer rig1:2 announcement can no longer commit.
    {state, %Prompt{kind: :pay_optional_cost}} =
      act!(state, :alice, {:activate_mana_ability, rig1, {:line, 1}})

    assert {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, state, _} =
             Engine.handle_action(state, :carol, :concede)

    assert {:awaiting_input, :bob, %Prompt{kind: :pay_optional_cost}, state, _} =
             Engine.handle_action(state, :alice, {:respond, true})

    # Finishing rig1:1 resumes Taxed with {G: 2, C: 1}. Taxed itself can commit, so refresh
    # keeps Taxed open and unlocks rig1:1 even though committing Taxed will cancel outer rig1:2.
    assert {:awaiting_input, :alice, %Prompt{id: id, kind: :pay_mana}, state, _} =
             Engine.handle_action(state, :bob, {:respond, false})

    assert id == taxed_prompt.id
    {:ok, spec} = PaymentSpec.from_state(state, :alice, [])
    assert spec.locked_abilities == MapSet.new([{rig0, {:line, 1}}, {rig1, {:line, 2}}])

    # Auto-paying Taxed commits Taxed (CastSpell) before outer rig1:2 cancels on resume.
    assert {:ok, done, events} = Engine.handle_action(state, :alice, {:respond, :auto_pay})
    assert done.players.carol.lost?
    assert Enum.any?(events, &match?(%Preme.Events.CastSpell{}, &1))

    assert Enum.any?(
             events,
             &match?(
               %Preme.Events.ActionCancelled{action: {:mana_ability, ^rig1, {:line, 2}}},
               &1
             )
           )
  end
end
