defmodule Preme.Effects.ZonePlan do
  @moduledoc """
  Decisions made before a zone-change event is proposed. Replacement
  effects and object identity changes belong to the event pipeline.
  """

  @type zone :: atom() | {atom(), term()}

  @doc """
  CR 110.2a. If control is unspecified, the player instructed to choose
  and put the permanent controls it. Direct moves have no separate chooser.
  """
  @spec controller(term(), term(), term(), atom() | nil) :: term()
  def controller(owner, _chooser, _effect, :owner), do: owner
  def controller(_owner, chooser, _effect, nil) when not is_nil(chooser), do: chooser
  def controller(_owner, _chooser, effect, _mode), do: effect

  @doc """
  CR 111.8 and 608.2d. A departed token cannot move again. Library
  placement can change the order even when the card is already there.
  This tests the proposed choice, not mandatory same-zone repositioning.
  """
  @spec offer?(atom(), zone(), zone()) :: boolean()
  def offer?(:token, from, _) when from != :battlefield, do: false
  def offer?(_, _, {:library, _}), do: true
  def offer?(_, from, to), do: from != to

  @doc "Group choices in active-player order, preserving the input order within each owner's group."
  @spec owner_order([{term(), integer()}], [term()]) :: [{term(), integer()}]
  def owner_order(items, order) do
    rank = order |> Enum.with_index() |> Map.new()
    Enum.sort_by(items, fn {owner, _} -> Map.get(rank, owner, map_size(rank)) end)
  end
end
