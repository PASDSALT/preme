defmodule Preme.Effects.ZonePlan do
  @moduledoc """
  Pure pre-event zone-move planning rules for `Preme.Effects.ZoneMove` (CR 110.2a, CR 111.8,
  CR 608.2d).

  Replacement effects and object identity changes are handled downstream by
  `Preme.EventPipeline`.
  """

  @typedoc "Shared zone atom (`:battlefield`, `:stack`, `:exile`) or `{zone_kind, player_id}`."
  @type zone :: atom() | {atom(), term()}

  @doc """
  Resolves the entering permanent's controller (CR 110.2a).

  Uses `owner` when `mode` is `:owner`, falls back to an explicit `chooser` when `mode` is
  `nil`, and otherwise uses the effect controller `effect`. Direct moves pass `chooser = nil`.
  """
  @spec controller(term(), term(), term(), atom() | nil) :: term()
  def controller(owner, _chooser, _effect, :owner), do: owner
  def controller(_owner, chooser, _effect, nil) when not is_nil(chooser), do: chooser
  def controller(_owner, _chooser, effect, _mode), do: effect

  @doc """
  Returns `true` when moving an object of `kind` from `from` to `to` may be offered as an
  optional choice (CR 111.8, CR 608.2d).

  Departed tokens cannot change zones again (CR 111.8). Library placement is always offerable
  because card order can change even when the card is already in the library; all other moves
  require `from != to`.
  """
  @spec offer?(atom(), zone(), zone()) :: boolean()
  def offer?(:token, from, _) when from != :battlefield, do: false
  def offer?(_, _, {:library, _}), do: true
  def offer?(_, from, to), do: from != to

  @doc """
  Groups `{owner_id, object_id}` items in `order` (typically APNAP order), preserving input
  order within each owner's group.
  """
  @spec owner_order([{term(), integer()}], [term()]) :: [{term(), integer()}]
  def owner_order(items, order) do
    rank = order |> Enum.with_index() |> Map.new()
    Enum.sort_by(items, fn {owner, _} -> Map.get(rank, owner, map_size(rank)) end)
  end
end
