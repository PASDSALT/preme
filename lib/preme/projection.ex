defmodule Preme.Projection do
  @moduledoc """
  Per-viewer hidden-information projection (CR 400.2, D13, D16) and omniscient
  driver/test inspection surface so callers never inspect `%Preme.GameState{}`
  struct fields directly.
  """

  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Projection.Details
  alias Preme.Projection.Events, as: EventFilter
  alias Preme.Projection.View

  @type viewer :: EventFilter.viewer()
  @type card_ref :: EventFilter.card_ref()
  @type target_ref :: EventFilter.target_ref()
  @type filtered_event :: EventFilter.filtered_event()
  @type projected_object_ref :: Details.projected_object_ref()
  @type projected_target_ref :: Details.projected_target_ref()
  @type projected_combat :: Details.projected_combat()
  @type projected_stack_info :: Details.projected_stack_info()
  @type projected_ability :: Details.projected_ability()
  @type projected_keyword :: Details.projected_keyword()
  @type projected_target_spec :: Details.projected_target_spec()

  @doc """
  Filters raw events emitted by a single `Engine.handle_action/3,4` (or
  `Engine.new_game/1` / `Engine.begin_game/1`) call for `viewer` (a player ID
  or `:spectator`), redacting any card the viewer may not see and stripping all
  internal IDs (`entity_id`, `lki_snapshot`, `stack_data`, etc.) (CR 400.2,
  CR 701.20, D13, D16).
  """
  @spec filter_events([Events.event()], GameState.t(), GameState.t(), viewer()) ::
          [filtered_event()]
  def filter_events(events, %GameState{} = before_state, %GameState{} = after_state, viewer) do
    EventFilter.filter(events, before_state, after_state, viewer)
  end

  @doc false
  @spec event_filter([Events.event()], GameState.t(), GameState.t()) :: (viewer() ->
                                                                           [filtered_event()])
  def event_filter(events, before_state, after_state) do
    EventFilter.prepare(events, before_state, after_state)
  rescue
    # Preserve the per-viewer error reporting used by playtest callers.
    exception ->
      trace = __STACKTRACE__
      fn _viewer -> reraise exception, trace end
  end

  @doc """
  CR 400.2 / CR 401.5 / D13: Returns the list of player IDs (in `turn_order`) who can
  currently see `object_id`'s face.
  """
  @spec visible_to(GameState.t(), GameObject.object_id()) :: [Player.id()]
  defdelegate visible_to(state, object_id), to: View

  @doc """
  Projects `state` for `viewer_id`, redacting hidden zones (opponent hands,
  all libraries), hiding internal `entity_id`, and redacting other players' prompts.
  """
  @spec for_player(GameState.t(), Player.id() | :spectator) :: map()
  defdelegate for_player(state, viewer_id), to: View

  @doc "Project each viewer separately with one live characteristics snapshot. passed_priority contains player IDs in turn order."
  @spec for_players(GameState.t(), [viewer()]) :: %{optional(viewer()) => map()}
  def for_players(state, ids) do
    snapshot = Preme.Characteristics.snapshot(state)
    Map.new(ids, &{&1, View.for_player_with_snapshot(state, snapshot, &1)})
  end

  @doc "Describe the current question to its owner. Other viewers and absent questions return nil."
  @spec describe_prompt(GameState.t(), viewer()) :: map() | nil
  def describe_prompt(%GameState{pending_prompt: %Preme.Prompt{player_id: pid}} = state, pid) do
    snapshot = Preme.Characteristics.snapshot(state)
    projected = View.for_player_with_snapshot(state, snapshot, pid).pending_prompt
    Preme.Prompt.Choices.describe(state, projected, snapshot)
  end

  def describe_prompt(%GameState{}, _), do: nil

  @doc false
  @spec for_player_with_snapshot(GameState.t(), map(), Player.id() | :spectator) :: map()
  defdelegate for_player_with_snapshot(state, snapshot, viewer_id), to: View

  @doc """
  Full unredacted projection for omniscient drivers and tests, preserving
  the opaque `%Preme.GameState{}` boundary while exposing hidden zones,
  `entity_id -> object_id` mappings, and `visible_to` per object.
  """
  @spec omniscient(GameState.t()) :: map()
  defdelegate omniscient(state), to: View
end
