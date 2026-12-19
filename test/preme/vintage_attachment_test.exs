defmodule Preme.VintageAttachmentTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner}

  # All ten previously compiling cards using create_token_then_attach_self,
  # plus one representative of each triggered keyword.
  @gear [
    "Ancestral Blade",
    "Draugr's Helm",
    "Dwarven Hammer",
    "Dwarven Shortsword",
    "Elven Bow",
    "Hook Swords",
    "Kyoshi Battle Fan",
    "Mask of Immolation",
    "Midnight Angel Armor",
    "Wooden Cane",
    "Barbed Batterfist",
    "Flayer Husk"
  ]

  for name <- @gear do
    test "Word of Seizing transfers the attachment choice for #{name}" do
      state = game(unquote(name))
      ready = cast_equipment(state)
      [gear] = ready.zones.battlefield -- state.zones.battlefield
      changed = steal(ready, gear)
      assert Characteristics.get!(changed, gear).controller_id == :b
      {ask, events} = resolve_creation(changed)

      assert [one, two] =
               for(%Events.CreateToken{controller_id: :a, object_ids: [id]} <- events, do: id)

      assert %{
               player_id: :b,
               kind: :choose_objects,
               options: %{reason: :choose_attach_host, candidates: opts}
             } = ask.pending_prompt

      assert Enum.sort(opts) == Enum.sort([one, two])

      for id <- [one, two] do
        assert ask.objects[id].owner_id == :a
        assert {:error, _} = checked_action(ask, :a, {:respond, [id]})
        assert {:ok, out, _} = checked_action(ask, :b, {:respond, [id]})
        assert out.objects[gear].attached_to == id
        assert Characteristics.get!(out, id).controller_id == :a
      end
    end
  end

  defp game(name) do
    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{hand: [entry(name)], battlefield: [entry("Doubling Season")]},
                 b: %{hand: [entry("Word of Seizing")]}
               }
             })

    pool = Enum.reduce([:W, :R, :G, :B], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    state = put_in(state.players.a.mana_pool, pool)
    put_in(state.players.b.mana_pool, pool)
  end

  defp cast_equipment(state) do
    [spell] = state.zones[{:hand, :a}]
    {casting, _} = act(state, {:cast_spell, spell})

    payment =
      case casting.pending_prompt do
        %{kind: :choose_hybrid, options: %{alternatives: [choice | _]}} ->
          elem(act(casting, {:respond, choice}), 0)

        _ ->
          casting
      end

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(payment, :a, [])
    {ready, _} = resolve(stack)
    ready
  end

  defp steal(ready, gear) do
    [spell] = ready.zones[{:hand, :b}]
    {replies, _} = act(ready, :pass_priority)
    {pick, _} = act(replies, {:cast_spell, spell})
    {cost, _} = act(pick, {:respond, [{:object, gear}]})
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(cost, :b, [])
    {changed, _} = resolve(stack)
    changed
  end

  defp resolve_creation(state) do
    case resolve(state) do
      {%{pending_prompt: %{kind: :pay_optional_cost, player_id: :a}} = pay, _} ->
        assert {:awaiting_input, :b, _, out, events} =
                 PaymentPlanner.auto_pay(pay, :a, sources: :all_sources)

        {out, events}

      result ->
        result
    end
  end

  defp resolve(state) do
    {passed, _} = act(state, :pass_priority)
    act(passed, :pass_priority)
  end

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, a) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      other -> flunk(inspect(other, limit: 6))
    end
  end
end
