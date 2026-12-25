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
  alias Preme.IR.Op
  alias Preme.Zones

  @doc """
  Returns `true` when `ability` is a self-entering battlefield replacement
  (`kind: :replacement, event: :enters_battlefield, applies_to: :self`, CR 614.12).
  """
  def self_entering_replacement?(%{
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self
      }),
      do: true

  def self_entering_replacement?(_), do: false

  @doc """
  Returns `true` when activating probed abilities in `entries` cannot expose a
  new mana ability, alter convoke/improvise/delve availability, or trigger
  payment-window inventory interference.

  This is the single owner for payment-window inventory stability across
  `Preme.PaymentPlanner`, `Preme.PaymentPlanner.Capacity`, and
  `Preme.PaymentPlanner.Resources`.

  ## Options

    * `:altering?` — whether admitted activations may alter the battlefield
      (such as sacrificing, discarding, or moving permanents; defaults to
      `true`). When `false` (all admitted sources are non-altering),
      unconditional static abilities whose filters do not depend on tap or
      damage/life state remain invariant during the payment window.

  Requires no active CR 610.3 exile links, replacement effects, delayed
  triggers, or continuous effects. A self-entering battlefield replacement on a
  permanent already on `:battlefield` is treated as inert only when no probed
  mana-ability effect can put a permanent or token onto `:battlefield`.
  """
  def stable_inventory?(state, pid, snapshot, entries, opts \\ []) do
    altering? = Keyword.get(opts, :altering?, true)
    battlefield_ids = Zones.ids(state, :battlefield)

    inspect_hand? =
      altering? and
        Enum.any?(entries, fn {_, entry} -> Enum.any?(entry.ability.cost, &discard?/1) end)

    no_entry_effects? = no_battlefield_entry_effects?(entries)
    bf_ctx = %{on_battlefield?: true, altering?: altering?, no_entry_effects?: no_entry_effects?}

    # CR 610.3 returns linked objects immediately, before the next activation.
    state.exile_links == [] and state.replacement_effects == [] and state.delayed_triggers == [] and
      state.continuous_effects == [] and
      Enum.all?(battlefield_ids, fn id ->
        Enum.all?(snapshot.chars[id].abilities, &stable_ability?(&1, bf_ctx))
      end) and
      (not inspect_hand? or
         Enum.all?(Zones.ids(state, {:hand, pid}), fn id ->
           hand_ctx = %{bf_ctx | on_battlefield?: false}
           Enum.all?(snapshot.chars[id].abilities, &stable_ability?(&1, hand_ctx))
         end))
  end

  defp discard?({:discard, _}), do: true
  defp discard?({:discard, _, _}), do: true
  defp discard?(_), do: false

  defp no_battlefield_entry_effects?(entries) do
    Enum.all?(entries, fn {_, entry} -> non_entering_effect?(entry.ability.effect) end)
  end

  defp non_entering_effect?(effect) when is_tuple(effect) do
    effect |> Op.reachable_ops() |> Enum.all?(&non_entering_op?/1)
  end

  defp non_entering_effect?(_), do: false

  defp non_entering_op?({op, _, _}) when op in [:add_mana, :add_mana_choice], do: true

  defp non_entering_op?({op, _, _, _})
       when op in [:add_mana, :add_mana_choice, :add_mana_tracked],
       do: true

  defp non_entering_op?({:deal_damage, _, _}), do: true
  defp non_entering_op?({:deal_damage_from, _, _, _}), do: true
  defp non_entering_op?({:change_life, _, _, _}), do: true
  defp non_entering_op?({:skip_next_untap, _, _}), do: true
  defp non_entering_op?({:modify_counters, _, _, _, _}), do: true
  defp non_entering_op?({:modify_player_counters, _, _, _, _}), do: true
  defp non_entering_op?({:move_counter, _, _, _}), do: true
  defp non_entering_op?({op, _}) when op in [:tap, :untap], do: true
  defp non_entering_op?(_), do: false

  defp stable_ability?(%{kind: :activated} = ability, %{altering?: true}),
    do:
      not (Characteristics.mana_ability?(ability) and
             Characteristics.functions_in_zone?(ability, :graveyard))

  defp stable_ability?(%{kind: :activated}, %{altering?: false}), do: true

  defp stable_ability?(%{kind: :static, modifications: mods}, %{altering?: true})
       when is_list(mods),
       do: Enum.all?(mods, &stable_modification?/1)

  defp stable_ability?(%{kind: :static, modifications: mods} = ab, %{altering?: false})
       when is_list(mods),
       do:
         is_nil(ab[:condition]) and not mentions_dynamic_state?(ab[:filter]) and
           not mentions_dynamic_state?(mods)

  # CR 614.12: A self-entering replacement applies only as its own object enters
  # `:battlefield`. Once already on `:battlefield`, with no active global effects
  # or mana-ability effects able to put an object or token copy onto `:battlefield`,
  # it cannot fire or alter the inventory during the payment window.
  defp stable_ability?(
         %{kind: :replacement} = ab,
         %{on_battlefield?: true, no_entry_effects?: true}
       ) do
    self_entering_replacement?(ab) or graveyard_to_library_redirect?(ab)
  end

  # A departure redirected to a library still consumes the object and
  # cannot add another source to the activation inventory.
  defp stable_ability?(%{kind: :replacement} = ab, _ctx), do: graveyard_to_library_redirect?(ab)

  defp stable_ability?(%{kind: :prevention}, _ctx), do: false

  defp stable_ability?(%{kind: :triggered, event: :enters_battlefield}, %{
         no_entry_effects?: true
       }),
       do: true

  defp stable_ability?(ab, _ctx),
    do: ab.kind not in [:static, :static_group, :replacement, :prevention, :triggered]

  defp graveyard_to_library_redirect?(%{
         kind: :replacement,
         pattern: {:zone_move, %{to: :graveyard}},
         modification: {:redirect, :owner_library, _}
       }),
       do: true

  defp graveyard_to_library_redirect?(_), do: false

  defp stable_modification?({:layer6, {:grant_keyword, kw}}),
    do: kw not in [:convoke, :improvise, :delve]

  defp stable_modification?({layer, _}), do: layer in [:layer7b, :layer7c, :layer7d]

  @dynamic_state_atoms [
    :tapped,
    :untapped,
    :dealt_damage_by_self_this_turn,
    :was_dealt_damage,
    :controller_dealt_combat_damage_by_self_this_turn,
    :life_total,
    :life_cmp,
    :more_life_than_controller,
    :life_lost_this_turn,
    :lost_life_this_turn,
    :life_gained_this_turn,
    :damage_dealt_this_turn,
    :damage_dealt_to_opponents,
    :dealt_damage_this_turn,
    :player_counter_cmp,
    :ability_resolution_count_this_turn,
    :sum_life_lost,
    :sum_excess_damage,
    :snow_mana_spent,
    :convoked_count
  ]

  defp mentions_dynamic_state?(atom) when atom in @dynamic_state_atoms, do: true

  defp mentions_dynamic_state?(tuple) when is_tuple(tuple),
    do: mentions_dynamic_state?(Tuple.to_list(tuple))

  defp mentions_dynamic_state?(list) when is_list(list),
    do: Enum.any?(list, &mentions_dynamic_state?/1)

  defp mentions_dynamic_state?(map) when is_map(map),
    do: mentions_dynamic_state?(Map.values(map))

  defp mentions_dynamic_state?(_), do: false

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

  ## Options

    * `:life_taps` — `:none` (default, keeps all life-changing `{:seq, ...}`
      abilities unstable, preserving exact `max_payable_x` bounds), `:damage`
      (treats complete, unconditional `damage_tap?` abilities as stable when no
      relevant entry alters the battlefield), or `:life` (treats complete,
      unconditional `life_tap?` abilities as stable for supply upper bounds
      when no relevant entry alters the battlefield).
  """
  def unstable(cat, policy, opts \\ []) do
    entries = Enum.filter(cat.entries, fn {_, e} -> relevant?(e, policy) end)

    if length(entries) < 2 or Enum.all?(entries, fn {_, entry} -> unavailable?(entry) end) do
      MapSet.new()
    else
      changes =
        Enum.any?(entries, fn {_, e} -> Enum.any?(e.outcomes, & &1.alters_battlefield?) end)

      life_mode = if changes, do: :none, else: Keyword.get(opts, :life_taps, :none)

      for {{id, _}, entry} <- entries,
          not stable?(entry, changes, life_mode),
          into: MapSet.new(),
          do: id
    end
  end

  defp relevant?(entry, :all_sources), do: entry.outcomes != [] or entry.incomplete?

  defp relevant?(entry, policy) do
    field = if policy == :auto, do: :auto_eligible?, else: :lands_only_eligible?
    Enum.any?(entry.outcomes, & &1[field]) or (entry.ability.cost == [:tap] and entry.incomplete?)
  end

  defp stable?(entry, changes, life_mode) do
    ab = entry.ability

    (invariant?(ab[:activation_condition], changes) and constant?(ab.effect, changes)) or
      stable_life_tap_entry?(entry, life_mode)
  end

  defp stable_life_tap_entry?(_entry, :none), do: false

  defp stable_life_tap_entry?(
         %{ability: ab, incomplete?: false, blocked?: false, outcomes: [_ | _] = outcomes},
         :damage
       ) do
    is_nil(ab[:activation_condition]) and Enum.all?(outcomes, &(&1[:damage_tap?] == true))
  end

  defp stable_life_tap_entry?(
         %{ability: ab, incomplete?: false, blocked?: false, outcomes: [_ | _] = outcomes},
         :life
       ) do
    is_nil(ab[:activation_condition]) and
      Enum.all?(outcomes, &(&1.d1_self_only? or &1[:life_tap?] == true))
  end

  defp stable_life_tap_entry?(_entry, _mode), do: false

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
