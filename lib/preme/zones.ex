defmodule Preme.Zones do
  @moduledoc """
  Unified zone addressing, visibility, and lookup helpers (CR 400).

  ## Zone keys

  Per-player zones are addressed as `{kind, player_id}` for `:library`, `:hand`,
  and `:graveyard`. Shared zones are addressed directly by atom: `:battlefield`,
  `:stack`, `:exile`, and `:command` (CR 400.1).

  ## Public vs. hidden zones

  `:battlefield`, `:stack`, `:exile`, `:command`, and `{:graveyard, pid}` are
  public zones; `{:library, pid}` and `{:hand, pid}` are hidden zones
  (CR 400.2). `visible_to?/2` models zone-level visibility (hands are visible
  only to their owner; libraries are hidden from all viewers). Object-level
  face-down hiding in public zones (CR 406.3, CR 708) is handled separately by
  projection.

  ## Ordering and token filtering

  Ordered zones store the top object at the head of their list (`top/2`): the
  top card of `:library`, the top object of `:stack`, and the most recently
  added card of `:graveyard` (CR 400.5). Use `card_ids/2` instead of `ids/2`
  when scanning a non-battlefield zone for actual cards so transient tokens
  waiting for state-based cleanup (CR 704.5d) are excluded.
  """

  alias Preme.GameObject
  alias Preme.Player

  @typedoc "Zone key for a zone owned by a specific player (`:library`, `:hand`, or `:graveyard`)."
  @type per_player_zone :: {:library | :hand | :graveyard, Player.id()}

  @typedoc "Zone key for a game-wide shared zone."
  @type shared_zone :: :battlefield | :stack | :exile | :command

  @typedoc "Zone kind atom stripped of any owning player ID."
  @type zone_kind :: :library | :hand | :graveyard | shared_zone()

  @typedoc "Canonical key addressing a zone in `state.zones`."
  @type zone_key :: per_player_zone() | shared_zone()

  @shared_zones [:battlefield, :stack, :exile, :command]

  @doc """
  Initializes an empty `zones` map containing all shared zones and the three
  per-player zones (`:library`, `:hand`, `:graveyard`) for every ID in
  `player_ids`.
  """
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

  @doc "Extracts the `t:zone_kind/0` atom from a per-player or shared `t:zone_key/0`."
  @spec zone_kind(zone_key()) :: zone_kind()
  def zone_kind({kind, _player_id}), do: kind
  def zone_kind(kind) when is_atom(kind), do: kind

  @doc "Returns the owning player ID for a per-player zone, or `nil` for a shared zone."
  @spec owner_of_zone(zone_key()) :: Player.id() | nil
  def owner_of_zone({_kind, player_id}), do: player_id
  def owner_of_zone(kind) when is_atom(kind), do: nil

  @doc "Returns `true` if `zone` is a public zone (CR 400.2)."
  @spec public?(zone_key()) :: boolean()
  def public?({:graveyard, _}), do: true
  def public?(:battlefield), do: true
  def public?(:stack), do: true
  def public?(:exile), do: true
  def public?(:command), do: true
  def public?({:library, _}), do: false
  def public?({:hand, _}), do: false

  @doc "Returns `true` if `zone` is a hidden zone (`not public?(zone)`, CR 400.2)."
  @spec hidden?(zone_key()) :: boolean()
  def hidden?(zone), do: not public?(zone)

  @doc """
  Returns `true` if `zone` is visible to `viewer_id` at the zone level.

  Public zones (`:battlefield`, `:stack`, `:exile`, `:command`, and any
  `:graveyard`) are visible to all viewers; `{:hand, pid}` is visible only when
  `pid == viewer_id` and neither is `nil`; libraries and `nil` zones return
  `false`.
  """
  @spec visible_to?(zone_key() | nil, Player.id() | :spectator | nil) :: boolean()
  def visible_to?({:hand, pid}, viewer_id) when not is_nil(pid) and not is_nil(viewer_id),
    do: pid == viewer_id

  def visible_to?({:graveyard, _pid}, _viewer_id), do: true
  def visible_to?(zone, _viewer_id) when zone in @shared_zones, do: true
  def visible_to?(_zone, _viewer_id), do: false

  @doc """
  Returns the ordered list of object IDs currently in `zone_key`.

  Raises `KeyError` if `zone_key` is absent from `state.zones`.
  """
  @spec ids(map(), zone_key()) :: [GameObject.object_id()]
  def ids(%{zones: zones}, zone_key), do: Map.fetch!(zones, zone_key)

  @doc """
  Returns object IDs in `zone_key` whose objects are actual cards
  (`kind == :card`), skipping tokens temporarily sitting in a non-battlefield
  zone mid-resolution before state-based actions remove them (CR 108.2b,
  CR 111.7, CR 704.5d).
  """
  @spec card_ids(map(), zone_key()) :: [GameObject.object_id()]
  def card_ids(%{zones: zones, objects: objects}, zone_key) do
    zones
    |> Map.fetch!(zone_key)
    |> Enum.filter(fn oid -> match?(%GameObject{kind: :card}, Map.get(objects, oid)) end)
  end

  @doc "Returns the number of objects currently in `zone_key`."
  @spec count(map(), zone_key()) :: non_neg_integer()
  def count(state, zone_key), do: length(ids(state, zone_key))

  @doc "Returns the head (top) object ID of `zone_key`, or `nil` if the zone is empty."
  @spec top(map(), zone_key()) :: GameObject.object_id() | nil
  def top(state, zone_key) do
    case ids(state, zone_key) do
      [head | _] -> head
      [] -> nil
    end
  end

  @doc """
  Returns the `%Preme.GameObject{}` structs currently in `zone_key`, in zone
  order.

  Raises `KeyError` if `zone_key` or any listed object ID is missing from
  `state`.
  """
  @spec objects(map(), zone_key()) :: [GameObject.t()]
  def objects(%{objects: objects} = state, zone_key) do
    state
    |> ids(zone_key)
    |> Enum.map(&Map.fetch!(objects, &1))
  end
end
