defmodule Preme.IR.DamageTrigger do
  @moduledoc """
  Canonical representation and validation rules for damage trigger events
  (CR 120.9, CR 603.2c).

  A damage trigger event has the shape `{:damage, {status, recipient}}`:

    * Naming a specific recipient (`:player`, `:opponent`, or `:creature`)
      evaluates each hit separately (`:hit`).
    * Leaving the recipient open (`:any`) aggregates dealt damage by source and
      combat status (`:source`).
    * Passive damage received by the source itself (`:self`) aggregates across
      all damage sources without a combat-status split (`:recipient`), and
      therefore only accepts `:either` as its status qualifier.

  Used by `Preme.Templates.Decoder.Triggers` when decoding templates,
  `Preme.IR.Validator`, `Preme.IR.TriggerReferences`, and
  `Preme.IR.TriggerAmounts` during validation, and `Preme.Triggers.Definition`,
  `Preme.Triggers.Damage`, and `Preme.Triggers.EventObject` at run time.
  """

  @statuses [:either, :combat, :noncombat]
  @recipients [:any, :player, :opponent, :creature, :self]

  @typedoc """
  Damage trigger event tuple `{:damage, {status, recipient}}`, qualifying
  whether the damage is combat, noncombat, or either, and which recipient role
  the trigger watches.
  """
  @type event ::
          {:damage,
           {:either | :combat | :noncombat, :any | :player | :opponent | :creature | :self}}

  @doc """
  Decodes string `status` and `recipient` names from template definitions into
  a validated `t:event/0` tuple.

  Returns `{:ok, event}` on success or
  `{:error, {:invalid_damage_trigger, status, recipient}}` if either token is
  unknown or the combination is invalid (such as a combat-restricted `:self`
  received-damage trigger).
  """
  def decode(status, recipient) do
    with s when not is_nil(s) <- Enum.find(@statuses, &(Atom.to_string(&1) == status)),
         r when not is_nil(r) <- Enum.find(@recipients, &(Atom.to_string(&1) == recipient)),
         event = {:damage, {s, r}},
         :ok <- validate(event) do
      {:ok, event}
    else
      _ -> {:error, {:invalid_damage_trigger, status, recipient}}
    end
  end

  @doc """
  Validates a `{:damage, {status, recipient}}` event tuple.

  Received-damage totals (`:self`) carry no combat flag, so only `:either` is
  permitted for `:self` to avoid silently ignoring a combat or noncombat
  restriction.
  """
  # Received totals have no combat flag; never silently ignore a combat restriction.
  def validate({:damage, {:either, :self}}), do: :ok
  def validate({:damage, {s, r}}) when s in @statuses and r in @recipients and r != :self, do: :ok
  def validate(event), do: {:error, {:invalid_damage_trigger, event}}

  @doc """
  Validates that a trigger ability's `filter` is compatible with damage `event`
  (CR 603.2c).

    * `:self` recipient requires filter `:self`.
    * `:opponent` recipient accepts `:controller`, `:self`, or `{:predicate, _}`.
    * Other non-`:self` recipients accept `:self` or `{:predicate, _}`.

  Returns `:ok` or `{:error, {:incompatible_trigger_filter, event, filter}}`.
  """
  def validate_filter({:damage, {_, :self}}, :self), do: :ok
  def validate_filter({:damage, {_, :opponent}}, :controller), do: :ok

  def validate_filter({:damage, {_, r}}, filter)
      when r != :self and
             (filter == :self or (is_tuple(filter) and elem(filter, 0) == :predicate)),
      do: :ok

  def validate_filter(event, filter), do: {:error, {:incompatible_trigger_filter, event, filter}}

  @doc """
  Returns the damage aggregation unit for `event`, used by
  `Preme.Triggers.Definition` to group simultaneous damage into trigger
  occurrences:

    * `:recipient` — total damage received by the source (`:self`).
    * `:source` — total combat or noncombat damage dealt by a source (`:any`).
    * `:hit` — per-hit occurrences for named recipients (`:player`,
      `:opponent`, `:creature`).
  """
  def unit({:damage, {_, :self}}), do: :recipient
  def unit({:damage, {_, :any}}), do: :source
  def unit({:damage, {_, _}}), do: :hit

  @doc """
  Returns `true` if `event` (or any arm of `{:any_of, arms}`) names a damaged
  creature as its recipient (`{:damage, {_, :creature}}`).
  """
  def names_creature?({:any_of, arms}), do: Enum.any?(arms, &names_creature?/1)
  def names_creature?({:damage, {_, :creature}}), do: true
  def names_creature?(_), do: false

  @doc """
  Returns `true` when all `{:damage, _}` arms in `arms` assign the same role
  (`:recipient` vs `:source`) to `:triggering_object`.

  Prevents an `{:any_of, arms}` trigger from alternating `:triggering_object`
  between a damaged recipient (`:creature` or `:self`) and a damage source.
  """
  # A single object reference cannot alternate between damage source and recipient.
  def consistent_object?(arms) do
    roles =
      for {:damage, {_, recipient}} <- arms,
          uniq: true,
          do: if(recipient in [:creature, :self], do: :recipient, else: :source)

    length(roles) <= 1
  end

  @doc """
  Returns whether a `{:damage, _}` trigger event supplies the requested trigger
  referent `ref`:

    * `:object` — supported for every recipient except `:opponent`.
    * `:player` — supported only for `:player`.
    * `:triggering_damage_amount` and `:triggering_event_amount` — supported by
      all damage triggers.
  """
  def supports?({:damage, {_, r}}, :object), do: r != :opponent
  def supports?({:damage, {_, r}}, :player), do: r == :player
  def supports?(_, ref), do: ref in [:triggering_damage_amount, :triggering_event_amount]

  @doc """
  Returns whether damage status qualifier `status` (`:either`, `:combat`, or
  `:noncombat`) matches a damage occurrence's `combat?` flag.
  """
  def matches?(:either, _), do: true
  def matches?(:combat, combat?), do: combat?
  def matches?(:noncombat, combat?), do: not combat?
end
