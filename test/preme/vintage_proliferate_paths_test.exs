defmodule Preme.VintageProliferatePathsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Engine, ManaPool, PaymentPlanner}

  @casts [
    "Adaptive Sporesinger",
    "Atomize",
    "Bloom Hulk",
    "Contentious Plan",
    "Courage in Crisis",
    "Drown in Ichor",
    "Experimental Augury",
    "Glistening Sphere",
    "Grim Affliction",
    "Gulping Scraptrap",
    "Huatli's Raptor",
    "Kiora's Dambreaker",
    "Mesmerizing Dose",
    "Pollenbright Druid",
    "Radstorm",
    "Smell Fear",
    "Spread the Sickness",
    "Steady Progress",
    "Thirsting Roots",
    "Unnatural Restoration",
    "Vat Emergence",
    "Venomous Brutalizer",
    "Vivisurgeon's Insight",
    "Volt Charge",
    "Wanderer's Strike",
    "Whisper of the Dross"
  ]
  @activated [
    {"Contagion Clasp", 2},
    {"Copper Longlegs", 2},
    {"Karn's Bastion", 2},
    {"Merfolk Skydiver", 3},
    {"Plaguemaw Beast", 1},
    {"Staff of Compleation", 3},
    {"Throne of Geth", 1},
    {"Viral Drake", 3}
  ]
  @die ["Blightbelly Rat", "Core Prowler", "Martyr for the Cause"]
  @attacks ["Bloated Contaminator", "Cacophony Scamp", "Kilo, Apogee Mind", "Thrummingbird"]
  @other [
    "Atraxa, Praetors' Voice",
    "Evolution Sage",
    "Flux Channeler",
    "Fuel for the Cause",
    "Inexorable Tide",
    "Metastatic Evangel",
    "Surge Conductor",
    "Tainted Observer"
  ]

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  for name <- @casts ++ @die ++ @attacks ++ @other ++ Enum.map(@activated, &elem(&1, 0)) do
    test "#{name} can proliferate a counter on an unrelated land" do
      name = unquote(name)
      island = Map.put(entry("Island"), :counters, %{"charge" => 2})
      {source, hand} = pieces(name)

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{
            a: %{
              battlefield: source ++ [island, entry("Ornithopter")],
              hand: hand,
              graveyard: [entry("Bear Cub")],
              library: List.duplicate(entry("Forest"), 6)
            },
            b: %{battlefield: [entry("Hill Giant")]}
          }
        })

      pool = Enum.reduce([:G, :U, :C], ManaPool.new(), &ManaPool.add(&2, &1, 6))
      s = put_in(s.players.a.mana_pool, pool)
      land = Enum.at(s.zones.battlefield, length(source))
      choice = begin_effect(s, name) |> advance(name, 24)
      assert choice.pending_prompt.player_id == :a
      out = reply(choice, [{:object, land}])
      assert out.objects[land].counters["charge"] == 3
    end
  end

  defp pieces(name) when name in @casts, do: {[], [free(name)]}
  defp pieces(name) when name in @die, do: {[entry(name)], [free("Shock")]}
  defp pieces("Evolution Sage" = name), do: {[entry(name)], [entry("Forest")]}
  defp pieces("Fuel for the Cause" = name), do: {[], [free("Bear Cub"), free(name)]}

  defp pieces(name) when name in ["Inexorable Tide", "Flux Channeler"],
    do: {[entry(name)], [free("Opt")]}

  defp pieces(name), do: {[entry(name)], [free("Ornithopter")]}

  defp begin_effect(s, name) do
    [id | rest] = s.zones[{:hand, :a}]
    source = hd(s.zones.battlefield)

    cond do
      name in @attacks ->
        passes(s)

      name == "Atraxa, Praetors' Voice" ->
        passes(s)

      name == "Evolution Sage" ->
        act(s, {:play_land, id})

      name == "Fuel for the Cause" ->
        act(s, {:cast_spell, id}) |> act({:cast_spell, hd(rest)})

      name in @die ->
        act(s, {:cast_spell, id}) |> reply([{:object, source}])

      line = List.keyfind(@activated, name, 0) ->
        act(s, {:activate_ability, source, {:line, elem(line, 1)}})

      true ->
        act(s, {:cast_spell, id})
    end
  end

  defp advance(s, _, 0), do: flunk(inspect({s.step, s.pending_prompt && s.pending_prompt.kind}))
  defp advance(%{pending_prompt: %{kind: :proliferate}} = s, _, _), do: s

  defp advance(s, name, n) do
    out =
      case s.pending_prompt do
        nil ->
          act(s, :pass_priority)

        %{kind: :choose_targets, options: opts} ->
          reply(s, [hd(opts.legal_targets)])

        %{kind: :choose_modes} ->
          reply(s, [2])

        %{kind: :declare_attackers} ->
          reply(s, attacks(s, name))

        %{kind: :declare_blockers} ->
          reply(s, %{})

        %{kind: :confirm_may} ->
          reply(s, true)

        %{kind: kind} when kind in [:pay_mana, :pay_optional_cost] ->
          auto(s)

        prompt ->
          choose_cards(s, prompt)
      end

    advance(out, name, n - 1)
  end

  defp attacks(s, name) when name in @attacks, do: %{hd(s.zones.battlefield) => {:player, :b}}
  defp attacks(_, _), do: %{}

  defp choose_cards(s, %{kind: :order_library_cards, options: opts}), do: reply(s, opts.cards)

  defp choose_cards(s, %{kind: :pay_cost_objects, options: opts}),
    do: reply(s, [List.last(opts.candidates)])

  defp choose_cards(s, %{kind: :choose_objects, options: opts}),
    do: reply(s, [hd(opts.candidates)])

  defp choose_cards(_s, p), do: flunk(inspect({p.kind, Map.keys(p.options)}))

  defp auto(s) do
    case PaymentPlanner.auto_pay(s, :a, sources: :all_sources) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
    end
  end
end
