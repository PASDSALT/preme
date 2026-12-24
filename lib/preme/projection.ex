defmodule Preme.Projection do
  @moduledoc """
  Public projection boundary for inspecting game states and transition events
  without accessing `%Preme.GameState{}` struct fields directly.

  ## Visibility and redaction

  Per-viewer projections (`for_player/2`, `for_players/2`, `describe_prompt/2`,
  and `filter_events/4`) enforce hidden-information rules (CR 400.2, CR 401.2,
  CR 401.5, CR 406.3, CR 701.20, CR 708.5):

  - Opponent hands and all libraries are redacted to card counts, except top
    library cards explicitly visible to `viewer` under top-of-library rules.
  - Face-down exiled cards are redacted to nameless shells for unauthorized
    viewers; face-down spells and permanents expose their face-up identity only
    to their controller.
  - Internal engine fields and compiled structures (`entity_id`, `lki_snapshot`,
    `stack_data`, compiled predicates, and compiled costs) are stripped or
    converted to plain data.
  - A pending prompt is projected in full only to the answering player; other
    viewers see a minimal `%{waiting_for, kind, source}` summary.

  For omniscient drivers and tests, `omniscient/1` exposes the full unredacted
  game state as plain maps while preserving the opaque `%Preme.GameState{}`
  boundary.

  ## Usage

      {:ok, after_state, events} = Preme.Engine.handle_action(before_state, :p1, action)

      view = Preme.Projection.for_player(after_state, :p1)
      views = Preme.Projection.for_players(after_state, [:p1, :p2, :spectator])
      log = Preme.Projection.filter_events(events, before_state, after_state, :p1)
      prompt = Preme.Projection.describe_prompt(after_state, :p1)
      full = Preme.Projection.omniscient(after_state)
  """

  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Projection.Details
  alias Preme.Projection.Events, as: EventFilter
  alias Preme.Projection.Facts
  alias Preme.Projection.View

  @typedoc "Viewer identifier: a player ID or `:spectator`."
  @type viewer :: EventFilter.viewer()

  @typedoc "Redacted card reference (`%{object_id, name}`) embedded in filtered events."
  @type card_ref :: EventFilter.card_ref()

  @typedoc "Redacted player or object target reference embedded in filtered events."
  @type target_ref :: EventFilter.target_ref()

  @typedoc "Allowlisted plain-map event (`%{type: atom(), ...}`) emitted by `filter_events/4`."
  @type filtered_event :: EventFilter.filtered_event()

  @typedoc "Visibility-filtered reference to a game object (`object_id`, `name`, `zone`, `zone_key`, `owner_id`, `hidden?`)."
  @type projected_object_ref :: Details.projected_object_ref()

  @typedoc "Visibility-filtered player or object target reference used in projected stack entries and divisions."
  @type projected_target_ref :: Details.projected_target_ref()

  @typedoc "Public combat projection containing `damage_step`, declaration flags, attacker entries, and blocker entries."
  @type projected_combat :: Details.projected_combat()

  @typedoc "Viewer-projected metadata attached to a spell or ability on the stack (targets, divisions, modes, cast method, source)."
  @type projected_stack_info :: Details.projected_stack_info()

  @typedoc "Plain-data projection of an object's ability (kind, line, rendered text, modes, keyword and granted flags)."
  @type projected_ability :: Details.projected_ability()

  @typedoc "Plain-data keyword or parameterized keyword tuple (`atom()` or `{kind, value}`)."
  @type projected_keyword :: Details.projected_keyword()

  @typedoc "Player-facing targeting slot specification (`id`, `description`, `min`, `max`, `constraint`, `divide`)."
  @type projected_target_spec :: Details.projected_target_spec()

  @typedoc "Projection-only summary of a player's floating mana pool and repeatable untapped source counts."
  @type mana_summary :: Facts.mana_summary()

  @doc """
  Filters raw `events` emitted by a single engine transition (`before_state` to
  `after_state`, e.g. `Preme.Engine.handle_action/3,4`, `new_game/1`, or
  `begin_game/1`) for `viewer` (a player ID or `:spectator`).

  Returns a list of allowlisted plain-map events (`%{type: atom(), ...}`),
  redacting any card identity `viewer` is not permitted to see and stripping
  internal structs and identifiers (`entity_id`, `lki_snapshot`, `stack_data`,
  etc.; CR 400.2, CR 701.20).
  """
  @spec filter_events([Events.event()], GameState.t(), GameState.t(), viewer()) ::
          [filtered_event()]
  def filter_events(events, %GameState{} = before_state, %GameState{} = after_state, viewer) do
    EventFilter.filter(events, before_state, after_state, viewer)
  end

  # Precomputes shared transition snapshots once and returns a per-viewer filter
  # closure; preparation exceptions are deferred to invocation so playtest
  # callers observe errors per viewer.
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
  Returns the list of player IDs (in `turn_order`) who can currently see
  `object_id`'s face (CR 400.2, CR 401.5, CR 406.3, CR 701.20a, CR 708.5).

  Returns `[]` when `object_id` does not exist in `state` or is hidden from all
  players (such as an unrevealed face-down exiled card).
  """
  @spec visible_to(GameState.t(), GameObject.object_id()) :: [Player.id()]
  defdelegate visible_to(state, object_id), to: View

  @doc """
  Projects `state` for `viewer_id` (a player ID or `:spectator`) as plain data.

  Redacts opponent hands and libraries (except top cards visible under
  top-of-library rules), redacts unauthorized face-down exiled cards, strips
  internal identifiers such as `entity_id`, summarizes other players' prompts
  without exposing their options, and enriches permanents and players with
  public battlefield facts (`Preme.Projection.Facts`).
  """
  @spec for_player(GameState.t(), Player.id() | :spectator) :: map()
  defdelegate for_player(state, viewer_id), to: View

  @doc """
  Projects `state` separately for each viewer in `ids` using a single shared
  `Preme.Characteristics.snapshot/1` pass, returning `%{viewer => view}`.

  In each projected view, `passed_priority` lists live player IDs who have
  passed priority, ordered by `turn_order`.
  """
  @spec for_players(GameState.t(), [viewer()]) :: %{optional(viewer()) => map()}
  def for_players(state, ids) do
    snapshot = Preme.Characteristics.snapshot(state)
    Map.new(ids, &{&1, View.for_player_with_snapshot(state, snapshot, &1)})
  end

  @doc """
  Returns a single projection-only mana summary (`t:mana_summary/0`) for
  `player_id` from a viewer projection `view`, combining floating pool mana
  (`player.mana_pool`) with repeatable battlefield mana source counts
  (`player.mana_supply`, or derived from `view.battlefield` when absent).

  Counts floating mana once and marks `:estimate_only?` as `true`. For
  engine-verified payment feasibility while preserving inconclusive results,
  use `Preme.PaymentPlanner.feasibility/3`, `Preme.PaymentPlanner.plan/3`,
  `Preme.PaymentPlanner.max_payable_x/4`, or `Preme.LegalActions.reachability/3`.
  """
  @spec mana_summary(map(), viewer()) :: mana_summary()
  defdelegate mana_summary(view, player_id), to: Facts

  @doc """
  Describes the currently pending prompt for its answering player, augmenting
  the projected prompt with `:stage`, `:trivial_answer`, and `:choice_spec` via
  `Preme.Prompt.Choices.describe/3`.

  Returns `nil` when no prompt is pending or when `viewer` is not the prompted
  player.
  """
  @spec describe_prompt(GameState.t(), viewer()) :: map() | nil
  def describe_prompt(%GameState{pending_prompt: %Preme.Prompt{player_id: pid}} = state, pid) do
    snapshot = Preme.Characteristics.snapshot(state)
    projected = View.for_player_with_snapshot(state, snapshot, pid).pending_prompt
    Preme.Prompt.Choices.describe(state, projected, snapshot)
  end

  def describe_prompt(%GameState{}, _), do: nil

  # Projects `state` for `viewer_id` reusing a precomputed characteristics snapshot.
  @doc false
  @spec for_player_with_snapshot(GameState.t(), map(), Player.id() | :spectator) :: map()
  defdelegate for_player_with_snapshot(state, snapshot, viewer_id), to: View

  @doc """
  Returns a full unredacted projection of `state` for omniscient drivers and
  tests, preserving the opaque `%Preme.GameState{}` boundary.

  Exposes all zone object ID lists (including hands and libraries), full
  per-object maps with internal rule/turn-history fields and `visible_to`,
  last-known information (`lki`), `entity_to_object` and
  `ceased_token_entities` indices, `cost_modifiers`, `frozen_library_tops`, and
  the raw `pending_prompt`.
  """
  @spec omniscient(GameState.t()) :: map()
  defdelegate omniscient(state), to: View

  @doc """
  Omniscient identity lookup for illegal action probes (CR 702.26).
  Phased-out objects retain their IDs but are absent from the live view.
  """
  def phased_out_ids(state) do
    for {oid, {_pid, %{entity_id: eid}}} <- state.phased_out,
        not is_nil(eid),
        into: %{},
        do: {eid, oid}
  end

  @doc "Whether the printed face has the indexed activation, even if its abilities were removed."
  def printed_activation?(state, oid, line, index) when is_integer(index) and index > 0 do
    case state.objects[oid] do
      nil ->
        false

      object ->
        Enum.count(object.base.abilities, &(&1.kind == :activated and Map.get(&1, :line) == line)) >=
          index
    end
  end
end
