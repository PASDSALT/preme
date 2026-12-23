defmodule Preme.GameObject.Meta do
  @moduledoc """
  Zone-scoped metadata carried by `%Preme.GameObject{}` (CR 400.7).

  Holds transient facts tied to a single object instance in its current zone:
  move provenance and simultaneous-batch IDs (including face-up batch IDs for
  the world rule, CR 704.5k), face-down kind (CR 708), exile designations for
  adventure, foretell, and plot (CR 715, CR 702.143, CR 702.170), renown,
  convoke contributors, dash, Layer 1a enter-as-copy overrides (`copy_base`),
  and snow mana spent on casting (CR 107.4h).

  All fields reset on a zone change via `Preme.GameObject.reset_for_zone/3`,
  preserving only the values explicitly forwarded for the destination zone.
  """

  alias Preme.CardDefinition
  alias Preme.ManaCost
  alias Preme.Player

  @typedoc """
  Zone-scoped metadata struct embedded on `%Preme.GameObject{}` (and snapshotted
  into `%Preme.LKI{}`).
  """
  @type t :: %__MODULE__{
          move_reason: atom() | nil,
          move_batch_id: pos_integer() | nil,
          turned_face_up_batch_id: pos_integer() | nil,
          face_down_kind:
            :morph | :megamorph | :disguise | :manifest | :cloak | :foretold | :exile | nil,
          on_adventure_for: Player.id() | nil,
          convoked_by: [pos_integer()],
          renowned?: boolean(),
          dashed?: boolean(),
          foretold_turn: non_neg_integer() | nil,
          foretold_cost:
            ManaCost.normalized()
            | {:card_mana_cost_reduced, ManaCost.normalized()}
            | :unpayable
            | nil,
          plotted_turn: non_neg_integer() | nil,
          copy_base: CardDefinition.t() | nil,
          snow_mana_spent: non_neg_integer()
        }

  defstruct move_reason: nil,
            move_batch_id: nil,
            turned_face_up_batch_id: nil,
            face_down_kind: nil,
            on_adventure_for: nil,
            convoked_by: [],
            renowned?: false,
            dashed?: false,
            foretold_turn: nil,
            foretold_cost: nil,
            plotted_turn: nil,
            copy_base: nil,
            snow_mana_spent: 0
end

defmodule Preme.GameObject do
  @moduledoc """
  A live object occupying a specific game zone (CR 109, CR 400.7).

  ## Identity and zone changes

  Every zone transition mints a fresh `object_id` via `reset_for_zone/3` while
  preserving `entity_id` (the underlying card, token, or emblem identity) and
  `owner_id`, and recording the prior ID in `previous_object_id` (CR 400.7e–f).
  `kind` distinguishes physical cards from tokens, emblems, stack abilities,
  and spell copies (CR 108.2b, CR 111.6, CR 114).

  ## Characteristics invariant

  Rules logic must query effective characteristics and control through
  `Preme.Characteristics` (and `Preme.Layers`) rather than reading `base` or
  `controller_id` directly. Raw fields on this struct represent printed/base
  data, physical status (tapped, damage, counters, attachment, face-down
  state), and zone-scoped tracking state.
  """

  alias Preme.CardDefinition
  alias Preme.GameObject.Meta
  alias Preme.Player
  alias Preme.Zones

  @typedoc "Unique identifier for one object instance in a single zone (CR 400.7)."
  @type object_id :: pos_integer()

  @typedoc "Persistent identity of a physical card, token, or emblem across zone changes."
  @type entity_id :: pos_integer()

  @typedoc "Object category distinguishing cards, tokens, emblems, abilities, and spell copies."
  @type kind :: :card | :token | :emblem | :ability | :copy

  @typedoc "Mechanism that placed an object face down on the stack, battlefield, or in exile (CR 708)."
  @type face_down_kind ::
          :morph | :megamorph | :disguise | :manifest | :cloak | :foretold | :exile | nil

  @typedoc """
  Live object struct stored in `state.objects`, keyed by `object_id`.

  Zone-scoped flags (`tapped?`, `damage_marked`, `choices`, `activations`,
  `chosen_modes`, `kicked?`, `linked_exiled_ids`, `control_acquired_at_upkeep`,
  `unearthed?`, `bestowed?`, `face_down?`, `active_face`, and `meta`) reset on
  zone transitions according to `reset_for_zone/3`.
  """
  @type t :: %__MODULE__{
          object_id: object_id(),
          entity_id: entity_id() | nil,
          kind: kind(),
          definition_id: String.t() | nil,
          owner_id: Player.id(),
          controller_id: Player.id(),
          zone: Zones.zone_key(),
          base: CardDefinition.t() | nil,
          stack_data: map() | nil,
          attached_to: object_id() | {:player, Player.id()} | nil,
          tapped?: boolean(),
          controlled_since_turn_start: Player.id() | nil,
          damage_marked: non_neg_integer(),
          damaged_by_deathtouch?: boolean(),
          counters: %{optional(String.t()) => pos_integer()},
          counter_timestamps: %{optional(String.t()) => pos_integer()},
          timestamp: pos_integer(),
          entered_turn: non_neg_integer(),
          observed_controller_id: Player.id() | nil,
          choices: %{optional(:creature_type | :card_name | :color) => String.t() | atom()},
          activations: %{optional(term()) => pos_integer()},
          chosen_modes: %{optional(term()) => MapSet.t(pos_integer())},
          previous_object_id: object_id() | nil,
          kicked?: boolean(),
          linked_exiled_ids: [object_id()],
          control_acquired_at_upkeep: %{optional(Player.id()) => non_neg_integer()},
          unearthed?: boolean(),
          bestowed?: boolean(),
          face_down?: boolean(),
          active_face: 1 | 2 | :both,
          meta: Meta.t()
        }

  @enforce_keys [
    :object_id,
    :owner_id,
    :controller_id,
    :zone,
    :timestamp
  ]
  defstruct [
    :object_id,
    :entity_id,
    :definition_id,
    :owner_id,
    :controller_id,
    :zone,
    :base,
    :stack_data,
    :attached_to,
    :timestamp,
    kind: :card,
    tapped?: false,
    controlled_since_turn_start: nil,
    damage_marked: 0,
    damaged_by_deathtouch?: false,
    counters: %{},
    counter_timestamps: %{},
    entered_turn: 0,
    # CR 613.1b / CR 302.6 / CR 506.4: the controller the last control reconciliation
    # saw (`nil` means `controller_id`); `Preme.Layers.ControlReconciler` compares it
    # with the layer-2 controller to detect control changes.
    observed_controller_id: nil,
    # CR 614.1c / CR 614.12a: "as this enters" choices; reset on a zone change
    # (CR 400.7) and never copied (CR 707.6).
    choices: %{},
    # CR 602.5b: lifetime activation counts for "Activate only once"; follow the
    # object across control changes and reset on a zone change.
    activations: %{},
    # CR 700.2: per-object chosen modes for "choose one that hasn't been chosen";
    # follow the object across control changes and reset on a zone change (CR 400.7).
    chosen_modes: %{},
    # CR 400.7e–f: the object this one was before its last zone change.
    previous_object_id: nil,
    # CR 702.33d / CR 707.2: whether the spell that became this permanent was kicked;
    # reset on a zone change (CR 400.7) and never copied onto token copies.
    kicked?: false,
    # CR 406.6 / CR 607.2a: object IDs exiled by a linked ability of this object;
    # reset on a zone change (CR 400.7) and never copied onto token copies.
    linked_exiled_ids: [],
    # CR 702.30a: per-player upkeep counter at which this permanent last came under
    # that player's control; reset on a zone change (CR 400.7).
    control_acquired_at_upkeep: %{},
    # CR 702.84a: whether this permanent was returned to the battlefield via unearth;
    # reset on a zone change (CR 400.7) and never copied (CR 707.2).
    unearthed?: false,
    # CR 702.103a–f: whether this spell or permanent is currently bestowed as an Aura;
    # preserved from `:stack` to `:battlefield` on resolution and copied onto spell copies,
    # reset on all other zone changes (CR 400.7).
    bestowed?: false,
    # CR 406.3 / CR 708: whether an object on stack, battlefield, or in exile is face down;
    # preserved from `:stack` to `:battlefield` for face-down spells, reset otherwise (CR 400.7).
    face_down?: false,
    # CR 709.3 / CR 712.6e / CR 716.3: active face (1, 2, or :both for fused split
    # cards) on `:stack` and `:battlefield`; reset to 1 on all other zone changes (CR 400.7).
    active_face: 1,
    # CR 400.7: zone-scoped metadata (move tracking, face-down kind, exile designations,
    # convoke, renown, dash, copy overrides, snow mana spent).
    meta: %Meta{}
  ]

  @doc """
  Constructs the fresh CR 400.7 `%Preme.GameObject{}` produced when `old_obj`
  moves into `to_zone`.

  Preserves `entity_id`, `definition_id`, `owner_id`, and `base`, links
  `previous_object_id` to `old_obj.object_id`, clears damage, activations,
  chosen modes, and linked exiled IDs, and forwards only the options valid for
  `to_zone` (battlefield-only status/choices/copy metadata, stack-only
  `stack_data`, stack/battlefield `bestowed?` and `active_face`,
  stack/battlefield/exile `face_down?`, and exile-only adventure/foretell/plot
  metadata).

  ## Required options

    * `:object_id` - freshly minted `t:object_id/0` for the new instance
    * `:timestamp` - monotonic entry timestamp (CR 613.7)

  ## Optional options

    * `:controller_id` - defaults to `old_obj.owner_id`
    * `:kind` - defaults to `old_obj.kind`
    * `:entered_turn` - turn number of entry (defaults to `0`)
    * `:counters` / `:counter_timestamps` - initial counters and per-kind
      timestamps (defaulting each counter kind's timestamp to `:timestamp`)
    * zone-scoped flags and `Preme.GameObject.Meta` fields (ignored when not
      applicable to `to_zone`)
  """
  @spec reset_for_zone(t(), Zones.zone_key(), keyword()) :: t()
  def reset_for_zone(%__MODULE__{} = old_obj, to_zone, opts) do
    new_oid = Keyword.fetch!(opts, :object_id)
    timestamp = Keyword.fetch!(opts, :timestamp)
    controller_id = Keyword.get(opts, :controller_id, old_obj.owner_id)
    entered_turn = Keyword.get(opts, :entered_turn, 0)
    bf? = to_zone == :battlefield
    counters = Keyword.get(opts, :counters, %{})
    face_down? = zone_opt(to_zone in [:stack, :battlefield, :exile], opts, :face_down?, false)

    %__MODULE__{
      object_id: new_oid,
      entity_id: old_obj.entity_id,
      kind: Keyword.get(opts, :kind, old_obj.kind),
      definition_id: old_obj.definition_id,
      owner_id: old_obj.owner_id,
      controller_id: controller_id,
      zone: to_zone,
      base: old_obj.base,
      stack_data: zone_opt(to_zone == :stack, opts, :stack_data, nil),
      attached_to: zone_opt(bf?, opts, :attached_to, nil),
      tapped?: zone_opt(bf?, opts, :tapped?, false),
      controlled_since_turn_start: zone_opt(bf?, opts, :controlled_since_turn_start, nil),
      damage_marked: 0,
      damaged_by_deathtouch?: false,
      counters: counters,
      counter_timestamps: resolve_counter_timestamps(opts, counters, timestamp),
      timestamp: timestamp,
      entered_turn: entered_turn,
      observed_controller_id: if(bf?, do: controller_id, else: nil),
      choices: zone_opt(bf?, opts, :choices, %{}) || %{},
      activations: %{},
      chosen_modes: %{},
      previous_object_id: old_obj.object_id,
      kicked?: zone_opt(bf?, opts, :kicked?, false),
      control_acquired_at_upkeep: zone_opt(bf?, opts, :control_acquired_at_upkeep, %{}),
      unearthed?: zone_opt(bf?, opts, :unearthed?, false),
      bestowed?: zone_opt(to_zone in [:stack, :battlefield], opts, :bestowed?, false),
      face_down?: face_down?,
      active_face: zone_opt(to_zone in [:stack, :battlefield], opts, :active_face, 1),
      meta: build_meta(to_zone, face_down?, opts)
    }
  end

  defp build_meta(to_zone, face_down?, opts) do
    bf? = to_zone == :battlefield
    exile? = to_zone == :exile

    %Meta{
      move_reason: Keyword.get(opts, :move_reason),
      move_batch_id: Keyword.get(opts, :move_batch_id),
      face_down_kind: if(face_down?, do: Keyword.get(opts, :face_down_kind), else: nil),
      on_adventure_for: zone_opt(exile?, opts, :on_adventure_for, nil),
      convoked_by: zone_opt(bf?, opts, :convoked_by, []) || [],
      dashed?: zone_opt(bf?, opts, :dashed?, false),
      foretold_turn: zone_opt(exile?, opts, :foretold_turn, nil),
      foretold_cost: zone_opt(exile?, opts, :foretold_cost, nil),
      plotted_turn: zone_opt(exile?, opts, :plotted_turn, nil),
      copy_base: zone_opt(bf?, opts, :copy_base, nil),
      snow_mana_spent: zone_opt(bf?, opts, :snow_mana_spent, 0) || 0
    }
  end

  @doc """
  Returns the effective base `%Preme.CardDefinition{}` for `obj`, honoring
  Layer 1a `:enter_as_copy` overrides (`meta.copy_base`) on face-up battlefield
  permanents (CR 613.2a, CR 707.2–707.3).
  """
  @spec effective_copy_base(t()) :: CardDefinition.t() | nil
  def effective_copy_base(%__MODULE__{meta: %Meta{copy_base: copy}} = obj),
    do: effective_copy_base(obj, copy)

  def effective_copy_base(%__MODULE__{base: base}), do: base

  @doc """
  Applies the Layer 1a copy-base selection rule to a live `%Preme.GameObject{}`
  or `%Preme.LKI{}` snapshot given an explicit `copy_base` override.

  Returns `copy_base` when the object is a face-up battlefield permanent and
  `copy_base` is a `%Preme.CardDefinition{}`; otherwise falls back to `base`.
  """
  @spec effective_copy_base(t() | Preme.LKI.t(), CardDefinition.t() | nil) ::
          CardDefinition.t() | nil
  def effective_copy_base(%{zone: :battlefield, face_down?: false}, %CardDefinition{} = copy),
    do: copy

  def effective_copy_base(%{base: base}, _), do: base

  defp resolve_counter_timestamps(opts, counters, timestamp) do
    Keyword.get_lazy(opts, :counter_timestamps, fn ->
      Map.new(counters, fn {k, _v} -> {k, timestamp} end)
    end)
  end

  defp zone_opt(true, opts, key, default), do: Keyword.get(opts, key, default)
  defp zone_opt(false, _opts, _key, default), do: default
end
