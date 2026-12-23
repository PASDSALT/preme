defmodule Preme.PaymentPlanner.Independence do
  @moduledoc """
  Static dependency analysis over probed mana abilities and board state for
  `Preme.PaymentPlanner`, `Preme.PaymentPlanner.Capacity`,
  `Preme.PaymentPlanner.Prober`, and `Preme.PaymentPlanner.Resources`.

  The flow solver can still propose and engine-verify a payment plan when
  mana abilities interact, but proving impossibility (`:cannot_pay`,
  shortage pruning) or exact `max_payable_x` bounds requires verifying that
  activations cannot reveal new abilities or alter other abilities' conditions
  and yields.
  """

  alias Preme.Characteristics
  alias Preme.Zones

  @doc """
  Returns `true` when activating probed abilities in `entries` cannot expose a
  new mana ability or alter convoke/improvise/delve availability.

  Complements per-source checks: requires no active CR 610.3 exile links,
  replacement effects, delayed triggers, or continuous effects, and checks that
  every battlefield permanent (plus cards in `pid`'s hand if any entry discards)
  carries only abilities that cannot create new mana sources or helper keywords
  on departure.
  """
  def stable_inventory?(state, pid, snapshot, entries) do
    ids = Zones.ids(state, :battlefield)

    inspect_hand? =
      Enum.any?(entries, fn {_, entry} -> Enum.any?(entry.ability.cost, &discard?/1) end)

    candidates = if inspect_hand?, do: ids ++ Zones.ids(state, {:hand, pid}), else: ids

    # CR 610.3 returns linked objects immediately, before the next activation.
    state.exile_links == [] and state.replacement_effects == [] and state.delayed_triggers == [] and
      state.continuous_effects == [] and
      Enum.all?(candidates, fn id ->
        Enum.all?(snapshot.chars[id].abilities, &stable_ability?/1)
      end)
  end

  defp discard?({:discard, _}), do: true
  defp discard?({:discard, _, _}), do: true
  defp discard?(_), do: false

  defp stable_ability?(%{kind: :activated} = ability),
    do:
      not (Characteristics.mana_ability?(ability) and
             Characteristics.functions_in_zone?(ability, :graveyard))

  defp stable_ability?(%{kind: :static, modifications: mods}),
    do: Enum.all?(mods, &stable_modification?/1)

  # A departure redirected to a library still consumes the object and
  # cannot add another source to the activation inventory.
  defp stable_ability?(%{
         kind: :replacement,
         pattern: {:zone_move, %{to: :graveyard}},
         modification: {:redirect, :owner_library, _}
       }),
       do: true

  defp stable_ability?(%{kind: :triggered, event: :enters_battlefield}), do: true
  defp stable_ability?(ab), do: ab.kind not in [:static, :static_group, :replacement, :triggered]

  defp stable_modification?({:layer6, {:grant_keyword, kw}}),
    do: kw not in [:convoke, :improvise, :delve]

  defp stable_modification?({layer, _}), do: layer in [:layer7b, :layer7c, :layer7d]

  @doc """
  Refines `cat.set_aside_abilities` after probing completes.

  Clears all set-aside entries when every probed ability is unavailable, and
  drops abilities blocked only by an invariant battlefield condition when every
  available ability is a safe tap that cannot alter battlefield state.
  """
  def unresolved(cat) do
    entries = Map.values(cat.entries)

    cond do
      Enum.all?(entries, &unavailable?/1) ->
        MapSet.new()

      Enum.all?(entries, &tap_only?/1) ->
        MapSet.reject(cat.set_aside_abilities, &fixed_block?(cat.entries[&1]))

      true ->
        cat.set_aside_abilities
    end
  end

  defp unavailable?(entry), do: entry.blocked? or (entry.outcomes == [] and not entry.incomplete?)

  defp tap_only?(entry), do: unavailable?(entry) or safe_tap?(entry)

  defp safe_tap?(entry) do
    entry.ability.cost == [:tap] and not entry.incomplete? and
      Enum.all?(entry.outcomes, & &1.auto_eligible?)
  end

  @doc """
  Returns `true` if `entry` is a complete, non-empty, auto-eligible `[:tap]`
  ability whose effect is a direct constant-amount `:add_mana` or
  `:add_mana_choice`.

  A single safe observation does not rule out a conditional side effect after
  another activation, so direct constant production is required before treating
  the ability as a pure mana tap.
  """
  def pure_mana_tap?(entry) do
    entry.outcomes != [] and safe_tap?(entry) and constant?(entry.ability.effect, false)
  end

  defp fixed_block?(entry) do
    condition = entry.ability[:activation_condition]
    entry.blocked? and not is_nil(condition) and invariant?(condition, false)
  end

  @doc """
  Returns the `MapSet` of object IDs whose relevant mana abilities under
  `policy` have activation conditions or production amounts that could change
  when another relevant ability is activated.

  Returns an empty set when fewer than two relevant entries exist or all
  relevant entries are currently unavailable.
  """
  def unstable(cat, policy) do
    entries = Enum.filter(cat.entries, fn {_, e} -> relevant?(e, policy) end)

    if length(entries) < 2 or Enum.all?(entries, fn {_, entry} -> unavailable?(entry) end) do
      MapSet.new()
    else
      changes =
        Enum.any?(entries, fn {_, e} -> Enum.any?(e.outcomes, & &1.alters_battlefield?) end)

      for {{id, _}, entry} <- entries,
          not stable?(entry.ability, changes),
          into: MapSet.new(),
          do: id
    end
  end

  defp relevant?(entry, :all_sources), do: entry.outcomes != [] or entry.incomplete?

  defp relevant?(entry, policy) do
    field = if policy == :auto, do: :auto_eligible?, else: :lands_only_eligible?
    Enum.any?(entry.outcomes, & &1[field]) or (entry.ability.cost == [:tap] and entry.incomplete?)
  end

  defp stable?(ab, changes) do
    invariant?(ab[:activation_condition], changes) and constant?(ab.effect, changes)
  end

  defp constant?({op, _, amount}, changes) when op in [:add_mana, :add_mana_choice],
    do: invariant?(amount, changes)

  defp constant?({op, _, amount, _}, changes) when op in [:add_mana, :add_mana_choice],
    do: invariant?(amount, changes)

  defp constant?(_, _), do: false

  defp invariant?(nil, _), do: true
  defp invariant?(n, _) when is_integer(n), do: true
  defp invariant?({:cmp, _, a, b}, changes), do: invariant?(a, changes) and invariant?(b, changes)

  defp invariant?({op, parts}, changes) when op in [:and, :or],
    do: Enum.all?(parts, &invariant?(&1, changes))

  defp invariant?({op, {:objects_in, :battlefield, pred}}, false) when op in [:exists, :count],
    do: fixed_predicate?(pred)

  defp invariant?(_, _), do: false

  @doc """
  Returns `true` if `pred` inspects only immutable/static object classifications
  (`:type`, `:subtype`, `:controller`, `:any`, `:card`, `:permanent`,
  `:creature`, `:other`, and `:and`/`:or` combinations) and therefore remains
  invariant under pure taps.
  """
  def fixed_predicate?({op, parts}) when op in [:and, :or],
    do: Enum.all?(parts, &fixed_predicate?/1)

  def fixed_predicate?({key, _}) when key in [:type, :subtype, :controller], do: true
  def fixed_predicate?(pred), do: pred in [:any, :card, :permanent, :creature, :other]
end
