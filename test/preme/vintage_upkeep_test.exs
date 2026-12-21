defmodule Preme.VintageUpkeepTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Characteristics, Engine, ManaPool, PaymentPlanner}

  @field [
    {"Augur il-Vec", 2},
    {"Augur of Skulls", 2},
    {"Aven Augur", 2},
    {"Balduvian Hydra", 3},
    {"Black Carriage", 3},
    {"Colossus of Sardia", 3},
    {"Dwarven Weaponsmith", 1},
    {"Emberwilde Augur", 1},
    {"Hell's Caretaker", 1},
    {"Life Chisel", 1},
    {"Llanowar Augur", 1},
    {"Mtenda Griffin", 2},
    {"Svyelunite Priest", 1}
  ]
  @grave [
    {"Hammer of Bogardan", 2},
    {"Necrosavant", 1},
    {"Nim Devourer", 2},
    {"Shard Phoenix", 3},
    {"Undead Gladiator", 1},
    {"Eternal Dragon", 2}
  ]

  defp board(name, step \\ :upkeep, active \\ :a) do
    grave = List.keymember?(@grave, name, 0)
    {_, line} = List.keyfind(@field ++ @grave, name, 0)
    source = Map.put(entry(name), :tapped?, name in ["Black Carriage", "Colossus of Sardia"])
    helpers = [entry("Bear Cub"), entry("Ornithopter")]
    yard = [entry("Mtenda Griffin")]

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: active,
               step: step,
               players: %{
                 a: %{
                   hand: [entry("Plains")],
                   battlefield: if(grave, do: helpers, else: [source | helpers]),
                   graveyard: if(grave, do: [source | yard], else: yard)
                 },
                 b: %{
                   hand: [entry("Forest"), entry("Island")],
                   battlefield: [entry("Hill Giant")]
                 }
               }
             })

    pool = Enum.reduce([:B, :U, :W, :R], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    s = put_in(s.players.a.mana_pool, pool)
    s = if active == :b, do: act(s, :pass_priority), else: s
    [id | _] = if grave, do: s.zones[{:graveyard, :a}], else: s.zones.battlefield
    {s, {:activate_ability, id, {:line, line}}}
  end

  for {name, _} <- @field ++ @grave do
    test "#{name} is available only in its controller's upkeep" do
      name = unquote(name)

      for {step, active} <- [{:precombat_main, :a}, {:draw, :a}, {:upkeep, :b}] do
        {s, action} = board(name, step, active)
        assert s.priority_player_id == :a
        refute action in Engine.legal_actions(s, :a)
        assert {:error, :activation_condition_not_met} = checked_action(s, :a, action)
      end

      {s, action} = board(name)
      assert action in Engine.legal_actions(s, :a)
      act(s, action)
    end
  end

  defp activate(name) do
    {s, action} = board(name)
    {act(s, action), s.zones.battlefield}
  end

  defp pay(s) do
    assert %{kind: :pay_mana} = s.pending_prompt

    case PaymentPlanner.auto_pay(s, :a, []) do
      {:ok, out, _} -> out
      {:awaiting_input, :a, _, out, _} -> out
    end
  end

  defp resolve(s) do
    assert [_] = s.zones.stack
    assert is_nil(s.pending_prompt)
    passes(s)
  end

  test "Augur il-Vec is gone before life is gained" do
    {stack, [id | _]} = activate("Augur il-Vec")
    refute id in stack.zones.battlefield
    assert stack.players.a.life == 20
    assert resolve(stack).players.a.life == 24
  end

  test "Emberwilde Augur damages the chosen player" do
    {s, _} = activate("Emberwilde Augur")
    done = s |> reply([{:player, :b}]) |> resolve()
    assert done.players.b.life == 17
  end

  test "Augur of Skulls makes the selected player discard two cards" do
    {s, _} = activate("Augur of Skulls")
    out = s |> reply([{:player, :b}]) |> resolve()
    assert %{kind: :discard, player_id: :b} = out.pending_prompt
    out = reply(out, out.zones[{:hand, :b}])
    assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = out.pending_prompt
    out = reply(out, cards)
    assert out.zones[{:hand, :b}] == []
    assert length(out.zones[{:graveyard, :b}]) == 2
  end

  test "Aven Augur returns two targets to different owners" do
    {s, [_, cub, _, giant]} = activate("Aven Augur")
    done = s |> reply([{:object, cub}, {:object, giant}]) |> resolve()

    for {owner, id} <- [a: cub, b: giant] do
      assert Enum.any?(
               done.zones[{:hand, owner}],
               &(done.objects[&1].entity_id == s.objects[id].entity_id)
             )
    end
  end

  test "Llanowar Augur grants power and trample" do
    {s, [_, cub | _]} = activate("Llanowar Augur")
    done = s |> reply([{:object, cub}]) |> resolve()
    assert %{power: 5, toughness: 5, keywords: kws} = Characteristics.get!(done, cub)
    assert :trample in kws
  end

  test "Svyelunite Priest taps and grants shroud" do
    {s, [source, cub | _]} = activate("Svyelunite Priest")
    done = s |> reply([{:object, cub}]) |> pay() |> resolve()
    assert done.objects[source].tapped?
    assert :shroud in Characteristics.get!(done, cub).keywords
  end

  test "Life Chisel gains the sacrificed creature's toughness" do
    {s, [_, _, thopter, _]} = activate("Life Chisel")
    done = s |> reply([thopter]) |> resolve()
    assert done.players.a.life == 22
  end

  test "Balduvian Hydra adds a power counter" do
    {s, [hydra | _]} = activate("Balduvian Hydra")
    done = s |> pay() |> resolve()
    assert done.objects[hydra].counters["+1/+0"] == 1
  end

  test "Black Carriage untaps for a creature" do
    {s, [carriage, cub | _]} = activate("Black Carriage")
    stack = reply(s, [cub])
    assert stack.objects[carriage].tapped?
    refute resolve(stack).objects[carriage].tapped?
  end

  test "Colossus of Sardia untaps for nine mana" do
    {s, [id | _]} = activate("Colossus of Sardia")
    stack = pay(s)
    assert stack.objects[id].tapped?
    refute resolve(stack).objects[id].tapped?
  end

  test "Dwarven Weaponsmith sacrifices an artifact to strengthen a target" do
    {s, [smith, cub, thopter, _]} = activate("Dwarven Weaponsmith")
    done = s |> reply([{:object, cub}]) |> reply([thopter]) |> resolve()
    assert done.objects[smith].tapped?
    refute thopter in done.zones.battlefield
    assert done.objects[cub].counters["+1/+1"] == 1
  end

  test "Hell's Caretaker chooses the target before sacrificing" do
    {s, [_, cub | _]} = activate("Hell's Caretaker")
    [target] = s.zones[{:graveyard, :a}]
    assert %{options: %{legal_targets: [{:object, ^target}]}} = s.pending_prompt
    done = s |> reply([{:object, target}]) |> reply([cub]) |> resolve()
    assert [returned] = done.zones.battlefield -- s.zones.battlefield
    assert done.objects[returned].entity_id == s.objects[target].entity_id
  end

  test "Mtenda Griffin returns itself and the targeted Griffin" do
    {s, [id | _]} = activate("Mtenda Griffin")
    [target] = s.zones[{:graveyard, :a}]
    done = s |> reply([{:object, target}]) |> pay() |> resolve()

    for old <- [id, target] do
      assert Enum.any?(
               done.zones[{:hand, :a}],
               &(done.objects[&1].entity_id == s.objects[old].entity_id)
             )
    end
  end

  for {name, line} <- @grave do
    test "#{name} can activate from the graveyard and only moves at resolution" do
      name = unquote(name)
      {s, action} = board(name)
      [id | _] = s.zones[{:graveyard, :a}]
      [cub | _] = s.zones.battlefield
      [discard] = s.zones[{:hand, :a}]
      paid = s |> act(action) |> pay()

      stack =
        case name do
          "Necrosavant" -> reply(paid, [cub])
          "Undead Gladiator" -> reply(paid, [discard])
          _ -> paid
        end

      assert id in stack.zones[{:graveyard, :a}]
      out = resolve(stack)
      zone = if name in ["Necrosavant", "Nim Devourer"], do: :battlefield, else: {:hand, :a}
      assert [returned] = out.zones[zone] -- s.zones[zone]
      assert out.objects[returned].entity_id == s.objects[id].entity_id

      done =
        case name do
          "Nim Devourer" ->
            assert %{kind: :sacrifice_objects} = out.pending_prompt
            assert returned in out.pending_prompt.options.candidates
            reply(out, [cub])

          _ ->
            out
        end

      assert done.pending_prompt == nil
      assert returned in done.zones[zone]
      if name in ["Necrosavant", "Nim Devourer"], do: refute(cub in done.zones.battlefield)
      if name == "Undead Gladiator", do: refute(discard in done.zones[{:hand, :a}])
      wrong = {:activate_ability, returned, {:line, unquote(line)}}
      refute wrong in Engine.legal_actions(done, :a)
      assert {:error, _} = checked_action(done, :a, wrong)
    end
  end

  test "Control Magic makes the new controller's upkeep the legal window" do
    for active <- [:a, :b] do
      host = Map.put(entry("Augur il-Vec"), :label, "host")
      aura = Map.put(entry("Control Magic"), :attached_to_label, "host")

      assert {:ok, s, _} =
               Engine.from_setup(%{
                 turn_order: [:a, :b],
                 active_player_id: active,
                 step: :upkeep,
                 players: %{a: %{battlefield: [host]}, b: %{battlefield: [aura]}}
               })

      [id, _] = s.zones.battlefield
      assert Characteristics.get!(s, id).controller_id == :b
      action = {:activate_ability, id, {:line, 2}}

      if active == :a do
        refute action in Engine.legal_actions(s, :a)
        other = act(s, :pass_priority)
        refute action in Engine.legal_actions(other, :b)
        assert {:error, :activation_condition_not_met} = checked_action(other, :b, action)
      else
        assert action in Engine.legal_actions(s, :b)
        done = s |> act(action) |> resolve()
        assert done.players.b.life == 24
        assert [_] = done.zones[{:graveyard, :a}]
      end
    end
  end

  test "Eternal Dragon cannot be returned a second time by a pending activation" do
    {s, action} = board("Eternal Dragon")
    stack = s |> act(action) |> pay() |> act(action) |> pay()
    assert [_, _] = stack.zones.stack
    first = passes(stack)
    assert [_, _] = first.zones[{:hand, :a}]
    done = resolve(first)
    assert done.zones[{:hand, :a}] == first.zones[{:hand, :a}]
    assert done.zones[{:graveyard, :a}] == first.zones[{:graveyard, :a}]
  end

  test "the return ability cannot follow Eternal Dragon through exile" do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :upkeep,
               players: %{
                 a: %{graveyard: [entry("Eternal Dragon")]},
                 b: %{battlefield: [entry("Tormod's Crypt")]}
               }
             })

    [dragon] = s.zones[{:graveyard, :a}]
    [crypt] = s.zones.battlefield
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :W, 5))
    stack = s |> act({:activate_ability, dragon, {:line, 2}}) |> pay() |> act(:pass_priority)

    cleared =
      stack |> act({:activate_ability, crypt, {:line, 1}}) |> reply([{:player, :a}]) |> passes()

    assert [exiled] = cleared.zones.exile
    assert cleared.objects[exiled].entity_id == s.objects[dragon].entity_id
    done = resolve(cleared)
    assert done.zones.exile == [exiled]
    assert done.zones[{:hand, :a}] == []
  end
end
