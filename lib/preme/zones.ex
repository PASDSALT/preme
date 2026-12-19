defmodule Preme.Zones do
  @moduledoc """
  Unified zone addressing and lookup helpers (CR 400).

  `:library`, `:hand`, and `:graveyard` are per-player zones (`{kind, player_id}`),
  while `:battlefield`, `:stack`, `:exile`, and `:command` are shared zones.
  """

  alias Preme.GameObject
  alias Preme.Player

  @type per_player_zone :: {:library | :hand | :graveyard, Player.id()}
  @type shared_zone :: :battlefield | :stack | :exile | :command
  @type zone_kind :: :library | :hand | :graveyard | shared_zone()
  @type zone_key :: per_player_zone() | shared_zone()

  @shared_zones [:battlefield, :stack, :exile, :command]

  @spec init([Player.id()]) :: %{required(zone_key()) => [GameObject.object_id()]}
  def init(player_ids) do
    shared = Map.new(@shared_zones, &{&1, []})

    per_player =
      for pid <- player_ids,
          kind <- [:library, :hand, :graveyard],
          into: %{} do
        {{kind, pid}, []}
      end

    Map.merge(shared, per_player)
  end

  @spec zone_kind(zone_key()) :: zone_kind()
  def zone_kind({kind, _player_id}), do: kind
  def zone_kind(kind) when is_atom(kind), do: kind

  @spec owner_of_zone(zone_key()) :: Player.id() | nil
  def owner_of_zone({_kind, player_id}), do: player_id
  def owner_of_zone(kind) when is_atom(kind), do: nil

  @spec public?(zone_key()) :: boolean()
  def public?({:graveyard, _}), do: true
  def public?(:battlefield), do: true
  def public?(:stack), do: true
  def public?(:exile), do: true
  def public?(:command), do: true
  def public?({:library, _}), do: false
  def public?({:hand, _}), do: false

  @spec hidden?(zone_key()) :: boolean()
  def hidden?(zone), do: not public?(zone)

  @spec visible_to?(zone_key() | nil, Player.id() | :spectator | nil) :: boolean()
  def visible_to?({:hand, pid}, viewer_id) when not is_nil(pid) and not is_nil(viewer_id),
    do: pid == viewer_id

  def visible_to?({:graveyard, _pid}, _viewer_id), do: true
  def visible_to?(zone, _viewer_id) when zone in @shared_zones, do: true
  def visible_to?(_zone, _viewer_id), do: false

  @spec ids(map(), zone_key()) :: [GameObject.object_id()]
  def ids(%{zones: zones}, zone_key), do: Map.fetch!(zones, zone_key)

  @doc """
  CR 108.2b / CR 111.7: Returns object IDs in `zone_key` that are actual cards
  (`kind == :card`), skipping tokens that may temporarily sit in a non-battlefield
  zone mid-resolution before SBAs remove them (CR 704.5d).
  """
  @spec card_ids(map(), zone_key()) :: [GameObject.object_id()]
  def card_ids(%{zones: zones, objects: objects}, zone_key) do
    zones
    |> Map.fetch!(zone_key)
    |> Enum.filter(fn oid -> match?(%GameObject{kind: :card}, Map.get(objects, oid)) end)
  end

  @spec count(map(), zone_key()) :: non_neg_integer()
  def count(state, zone_key), do: length(ids(state, zone_key))

  @spec top(map(), zone_key()) :: GameObject.object_id() | nil
  def top(state, zone_key) do
    case ids(state, zone_key) do
      [head | _] -> head
      [] -> nil
    end
  end

  @spec objects(map(), zone_key()) :: [GameObject.t()]
  def objects(%{objects: objects} = state, zone_key) do
    state
    |> ids(zone_key)
    |> Enum.map(&Map.fetch!(objects, &1))
  end
end
