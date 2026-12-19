defmodule Preme.Test.Vintage do
  @moduledoc false
  import ExUnit.Assertions
  alias Preme.{Engine, TestCardStore}
  alias Preme.Playtest.Invariants

  def checked_action(state, player, action, index \\ 0) do
    result = Engine.handle_action(state, player, action)

    case result do
      {:ok, next, events} ->
        assert [] == Invariants.check_transition(state, next, events, index)

      {:awaiting_input, _, _, next, events} ->
        assert [] == Invariants.check_transition(state, next, events, index)

      {:error, _} ->
        :ok
    end

    result
  end

  def single_event!(events, type) do
    assert [event] = Enum.filter(events, &is_struct(&1, type))
    event
  end

  # Minimal spell definitions for action-ordering tests, independent of card text.
  def creature_test_spell(effect) do
    target = %Preme.TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}}

    ability = %{
      kind: :spell,
      id: {:line, 1},
      line: 1,
      text: "Test effect",
      targets: [target],
      effect: effect
    }

    %{
      card_def: %Preme.CardDefinition{
        name: "Test instant",
        oracle_id: "fixture-" <> inspect(effect),
        layout: "normal",
        types: [:instant],
        mana_cost: %{},
        mana_value: 0,
        supported?: true,
        abilities: [ability]
      }
    }
  end

  def stat_test_spell(n) do
    creature_test_spell(
      {:register_effect, :continuous,
       %{
         target: {:slot, :t1},
         modifications: [layer7c: {:modify_pt, {n, n}}],
         duration: :until_end_of_turn
       }}
    )
  end

  def card(name) do
    card = Map.fetch!(TestCardStore.default!().by_name, name)
    assert card.supported?
    card
  end

  def entry(name), do: %{card_def: card(name)}

  def combat(attackers, blockers, count \\ 1, hand \\ []) do
    lib = List.duplicate(entry("Island"), 6)

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :beginning_of_combat,
        players: %{
          a: %{battlefield: attackers, library: lib, hand: hand},
          b: %{battlefield: blockers, library: lib}
        }
      })

    {as, bs} = Enum.split_with(s.zones.battlefield, &(s.objects[&1].controller_id == :a))
    {:ok, s, _} = checked_action(s, :a, :pass_priority)

    {:awaiting_input, :a, %{kind: :declare_attackers}, s, _} =
      checked_action(s, :b, :pass_priority)

    attack = Map.new(Enum.take(as, count), &{&1, {:player, :b}})
    {:ok, s, _} = checked_action(s, :a, {:respond, attack})
    {:ok, s, _} = checked_action(s, :a, :pass_priority)

    {:awaiting_input, :b, %{kind: :declare_blockers}, s, _} =
      checked_action(s, :b, :pass_priority)

    {s, as, bs}
  end
end

defmodule Preme.Test.CopyCost do
  @moduledoc false
  import ExUnit.Assertions
  import Preme.Test.Vintage
  alias Preme.{Engine, Events, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck

  def board(name, helpers, opponents, extra \\ []) do
    lands = List.duplicate(entry("Island"), 10)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{
                   hand: Enum.map([name | extra], &entry/1),
                   battlefield: Enum.map(helpers, &entry/1),
                   library: lands
                 },
                 b: %{battlefield: Enum.map(opponents, &entry/1), library: lands}
               }
             })

    {s, s.zones.battlefield}
  end

  def copied(s, cost, ids, target \\ nil, alt \\ :keep) do
    pool = Enum.reduce([:W, :U, :B, :R, :G], ManaPool.new(), &ManaPool.add(&2, &1, 6))
    s = put_in(s.players.a.mana_pool, pool)
    [spell | _] = s.zones[{:hand, :a}]
    action = {:cast_spell, spell, %{using: :normal}}
    assert action in Engine.legal_actions(s, :a)
    offer = act(s, action)
    assert %{kind: :choose_additional_cost} = offer.pending_prompt
    assert reply(offer, :cancel) == s
    view = Projection.for_player(offer, :a)

    assert [%{id: ^cost, label: label}, %{id: :decline, label: "Decline"}] =
             view.pending_prompt.options.choices

    assert is_binary(label) and label != ""
    pay = offer |> reply(cost) |> hybrid() |> target(target)
    assert %{kind: :pay_mana} = pay.pending_prompt

    assert {:awaiting_input, :a, %{kind: :pay_cost_objects}, choose, _} =
             PaymentPlanner.auto_pay(pay, :a, [])

    assert reply(choose, :cancel) == s
    assert {:ok, stack, events} = checked_action(choose, :a, {:respond, ids})
    assert %{object_id: original} = single_event!(events, Events.CastSpell)
    assert [_, ^original | _] = stack.zones.stack
    assert stack.objects[original].stack_data.additional_cost_choices == [cost]
    assert :ok == PlainDataCheck.check_projection(Projection.for_player(stack, :b), :b)
    check_cost(stack, cost, ids)
    copying = passes(stack)
    copies = if target, do: reply(copying, alt), else: copying
    assert [copy, ^original | _] = copies.zones.stack
    assert %{kind: :copy} = copies.objects[copy]
    assert copies.objects[copy].base.name == s.objects[spell].base.name
    copies
  end

  defp check_cost(stack, :conspire, ids) do
    for id <- ids, do: assert(stack.objects[id].tapped?)
  end

  defp check_cost(stack, :casualty, [id]) do
    refute id in stack.zones.battlefield
    assert [_] = stack.zones[{:graveyard, :a}]
  end

  defp hybrid(
         %{pending_prompt: %{kind: :choose_hybrid, options: %{alternatives: [first | _]}}} = s
       ),
       do: reply(s, first)

  defp hybrid(s), do: s
  defp target(s, nil), do: s
  defp target(s, t), do: reply(s, [t])
  def passes(s), do: s |> act(:pass_priority) |> act(:pass_priority)
  def reply(s, answer), do: act(s, {:respond, answer})

  def act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, out, _} ->
        out

      {:awaiting_input, _, _, out, _} ->
        out

      err ->
        flunk(inspect({s.step, s.pending_prompt && s.pending_prompt.kind, action, err}, limit: 9))
    end
  end
end

defmodule Preme.Test.EntryCopy do
  @moduledoc false
  import ExUnit.Assertions
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Characteristics, Engine, ManaPool, PaymentPlanner, Projection}

  def exercise(name, kind, total, expected_pt) do
    lib = List.duplicate(entry("Forest"), 10)
    allies = List.duplicate(entry("Bear Cub"), 3)
    others = List.duplicate(entry("Memnite"), 3)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{hand: [entry(name)], battlefield: allies, library: lib},
                 b: %{battlefield: others, library: lib}
               }
             })

    pool = Enum.reduce([:W, :U, :B, :R, :G], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    s = put_in(s.players.a.mana_pool, pool)
    [spell] = s.zones[{:hand, :a}]
    assert {:cast_spell, spell, %{using: :normal}} in Engine.legal_actions(s, :a)
    pick = act(s, {:cast_spell, spell})
    assert reply(pick, :cancel) == s
    {pay, n} = announce(kind, pick)
    assert %{kind: :pay_mana, options: %{cost: ^total}} = pay.pending_prompt
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    assert [spell_view] = Projection.for_player(stack, :b).stack
    assert [%{count: ^n}] = spell_view.stack_info.entry_copy_payments
    entered = passes(stack)
    assert [source] = entered.zones.battlefield -- s.zones.battlefield
    assert entered.objects[source].kind == :card
    done = settle(entered, s.zones.battlefield, 24)
    copies = done.zones.battlefield -- [source | s.zones.battlefield]
    assert length(copies) == n

    for id <- copies do
      assert %{kind: :token, controller_id: :a, tapped?: false} = done.objects[id]
      chars = Characteristics.get!(done, id)
      assert chars.name == name
      assert {chars.power, chars.toughness} == expected_pt
      assert chars.mana_cost == done.objects[source].base.mana_cost
    end

    {done, source, copies}
  end

  defp announce(:squad, pick) do
    assert %{kind: :choose_squad} = pick.pending_prompt
    {reply(pick, 2), 2}
  end

  defp announce(:offspring, pick) do
    assert %{kind: :choose_additional_cost} = pick.pending_prompt
    {reply(pick, :offspring), 1}
  end

  # Put the paid copy trigger above the original's other entry trigger.
  # Give each artifact-destruction trigger a distinct Memnite. Keep the
  # Bear Cubs as targets for friendly bonuses and as sacrifice fodder.
  defp settle(_, _, 0), do: flunk("entry triggers did not finish")
  defp settle(%{pending_prompt: nil, zones: %{stack: []}} = s, _, _), do: s

  defp settle(s, board, remaining) do
    next =
      case s.pending_prompt do
        nil ->
          passes(s)

        %{kind: :order_triggers, options: %{triggers: ts}} ->
          sorted = Enum.sort_by(ts, &match?({:keyword_trigger, _, _}, &1.ability_id))
          reply(s, Enum.map(sorted, & &1.id))

        %{kind: :choose_targets, options: opts} ->
          candidates = Enum.filter(board, &({:object, &1} in opts.legal_targets))
          assert candidates != []
          target = Enum.at(candidates, rem(length(s.zones.stack), length(candidates)))
          reply(s, [{:object, target}])

        %{kind: :sacrifice_objects, options: opts} ->
          reply(s, [Enum.find(board, &(&1 in opts.candidates))])

        pr ->
          flunk("unexpected prompt #{inspect(pr.kind)}")
      end

    settle(next, board, remaining - 1)
  end
end

defmodule Preme.Test.ColorEntry do
  @moduledoc false
  import ExUnit.Assertions
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Characteristics, Engine, ManaPool}

  def cast(name, payment, counters, size, x \\ nil) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{a: %{hand: [entry(name)]}, b: %{}}
             })

    pool =
      Enum.reduce(payment, ManaPool.new(), fn {type, n}, acc -> ManaPool.add(acc, type, n) end)

    s = put_in(s.players.a.mana_pool, pool)
    [spell] = s.zones[{:hand, :a}]
    action = {:cast_spell, spell, %{using: :normal}}
    assert action in Engine.legal_actions(s, :a)
    casting = act(s, action)
    pay = if x, do: reply(casting, x), else: casting
    assert %{kind: :pay_mana} = pay.pending_prompt
    stack = reply(pay, %{pay: payment})
    assert ManaPool.empty?(stack.players.a.mana_pool)
    assert [_] = stack.zones.stack
    done = passes(stack)
    assert done.pending_prompt == nil
    assert done.zones.stack == []
    assert [id] = done.zones.battlefield
    assert done.objects[id].counters == counters
    chars = Characteristics.get!(done, id)
    assert chars.name == name
    assert {chars.power, chars.toughness} == size
    {done, id}
  end
end
