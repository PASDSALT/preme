defmodule Preme.IR.DamageTrigger do
  @moduledoc """
  CR 120.9, 603.2c. A named recipient separates hits. Without one, count
  by source. Passive damage names only the recipient and sums all sources.
  The ability's ordinary filter selects the named object or source.
  """
  @statuses [:either, :combat, :noncombat]
  @recipients [:any, :player, :opponent, :creature, :self]
  @type event ::
          {:damage,
           {:either | :combat | :noncombat, :any | :player | :opponent | :creature | :self}}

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

  # Received totals have no combat flag. Never silently ignore a restriction.
  def validate({:damage, {:either, :self}}), do: :ok
  def validate({:damage, {s, r}}) when s in @statuses and r in @recipients and r != :self, do: :ok
  def validate(event), do: {:error, {:invalid_damage_trigger, event}}

  def validate_filter({:damage, {_, :self}}, :self), do: :ok
  def validate_filter({:damage, {_, :opponent}}, :controller), do: :ok

  def validate_filter({:damage, {_, r}}, filter)
      when r != :self and
             (filter == :self or (is_tuple(filter) and elem(filter, 0) == :predicate)),
      do: :ok

  def validate_filter(event, filter), do: {:error, {:incompatible_trigger_filter, event, filter}}

  def unit({:damage, {_, :self}}), do: :recipient
  def unit({:damage, {_, :any}}), do: :source
  def unit({:damage, {_, _}}), do: :hit

  def names_creature?({:any_of, arms}), do: Enum.any?(arms, &names_creature?/1)
  def names_creature?({:damage, {_, :creature}}), do: true
  def names_creature?(_), do: false

  # A single reference cannot alternate between damage source and recipient.
  def consistent_object?(arms) do
    roles =
      for {:damage, {_, recipient}} <- arms,
          uniq: true,
          do: if(recipient in [:creature, :self], do: :recipient, else: :source)

    length(roles) <= 1
  end

  def supports?({:damage, {_, r}}, :object), do: r != :opponent
  def supports?({:damage, {_, r}}, :player), do: r == :player
  def supports?(_, ref), do: ref in [:triggering_damage_amount, :triggering_event_amount]

  def matches?(:either, _), do: true
  def matches?(:combat, combat?), do: combat?
  def matches?(:noncombat, combat?), do: not combat?
end
