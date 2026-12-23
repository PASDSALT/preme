defmodule Preme.Events do
  @moduledoc """
  Structured domain events routed through `Preme.EventPipeline`.

  Every state mutation in the rules engine is represented as one or more structs
  from this module. Submitted events pass through Stage 1 replacement and
  prevention planning (`Preme.Replacements`), Stage 2 atomic execution
  (`Preme.EventPipeline`), trigger collection (`Preme.Triggers`), and
  viewer-scoped projection (`Preme.Projection.Events`).

  ## Event catalog

    * **Game setup and turn structure:** `StartingPlayerChosen`,
      `MulliganDecision`, `TurnStarted`, `PhaseChanged`, `StepChanged`,
      `ScheduleExtraPhase`
    * **Zones, cards, and library actions:** `MoveZone`, `DrawCard`,
      `DiscardCard`, `CardCycled`, `PlayLand`, `ScryCompleted`,
      `SurveilCompleted`, `LibraryBottomPut`, `LibraryTopPut`,
      `ShuffleLibrary`, `Explore`, `ExploreCompleted`, `CardForetold`,
      `BecamePlotted`
    * **Permanents, status, counters, tokens, and attachments:** `PhaseOut`,
      `PhaseIn`, `TapPermanent`, `UntapPermanent`, `ControlChanged`,
      `DestroyPermanent`, `RegeneratePermanent`, `CeaseToExist`,
      `ClearDamage`, `BecomeRenowned`, `MoveCounter`, `AddCounter`,
      `RemoveCounter`, `AddPlayerCounter`, `RemovePlayerCounter`,
      `AttachPermanent`, `UnattachPermanent`, `CreateToken`, `Investigate`,
      `CreateEmblem`, `TurnedFaceUp`
    * **Spells, abilities, stack, and mana:** `CastSpell`,
      `PutAbilityOnStack`, `ActivateAbility`, `ActionCancelled`,
      `ResolveSpell`, `ResolveAbility`, `CreateSpellCopy`,
      `CounterStackObject`, `RetargetStackObject`, `BecomesTargeted`,
      `RecordAbilityResolution`, `AddMana`, `SpendMana`, `EmptyManaPool`
    * **Combat, damage, and life:** `DeclareAttackers`, `DeclareBlockers`,
      `DealDamage`, `LifeChange`
    * **Continuous, replacement, and delayed effects:**
      `RegisterContinuousEffect`, `ExpireContinuousEffects`,
      `RegisterReplacementEffect`, `UpdatePreventionShield`,
      `CreateDelayedTrigger`
    * **Triggers:** `TriggerQueued`, `TriggerStacked`, `TriggerRemoved`
    * **Outcomes, visibility, and engine notes:** `PlayerLost`, `PlayerWon`,
      `PlayerConceded`, `GameEnded`, `CardsShown`, `ReplacementsOrdered`,
      `OptionalActionDeclined`

  ## Rollback helpers

  `cancelled?/1`, `cancelled?/2`, and `non_reversible?/1` inspect emitted event
  lists for CR 734.1 illegal-action rollbacks and non-reversible library
  actions.
  """

  defmodule StartingPlayerChosen do
    @moduledoc "CR 103.1: Emitted when the chooser picks the starting player and establishes turn order."
    @enforce_keys [:chooser_id, :starting_player_id, :turn_order]
    defstruct [:chooser_id, :starting_player_id, :turn_order]
  end

  defmodule MulliganDecision do
    @moduledoc "CR 103.5: Emitted when a player declares whether to keep or take a mulligan."
    @enforce_keys [:player_id, :decision, :mulligans_taken]
    defstruct [:player_id, :decision, :mulligans_taken]
  end

  defmodule TurnStarted do
    @moduledoc "CR 500.1: Emitted when a new turn begins for `active_player_id`."
    @enforce_keys [:turn_number, :active_player_id]
    defstruct [:turn_number, :active_player_id]
  end

  defmodule PhaseChanged do
    @moduledoc "CR 500.1: Emitted when the turn transitions into `phase`."
    @enforce_keys [:phase]
    defstruct [:phase]
  end

  defmodule StepChanged do
    @moduledoc "CR 500.1: Emitted when the turn transitions into `{phase, step}`."
    @enforce_keys [:phase, :step]
    defstruct [:phase, :step]
  end

  defmodule MoveZone do
    @moduledoc "CR 400.7: Moves an object from its current zone to `to`, applying entry replacements."
    @typedoc "Zone-transition event struct with optional entry modifiers and zone-scoped `meta`."
    @type t :: %__MODULE__{}
    @enforce_keys [:object_id, :to]
    defstruct [
      :object_id,
      :from,
      :to,
      :controller_id,
      :reason,
      :stack_data,
      :new_object_id,
      :entity_id,
      :owner_id,
      :lki_snapshot,
      :attached_to,
      :batch_id,
      position: :top,
      enters_tapped?: false,
      enters_with_counters: %{},
      # CR 614.12a: "as enters" choices made before entering (e.g. a creature type).
      choices: %{},
      # CR 611.2e: characteristic-defining continuous effects applied as the object enters
      # (for example granting a keyword or an additional subtype).
      entering_effects: [],
      # CR 702.33d: whether the spell resolving onto `:battlefield` was kicked.
      kicked?: false,
      # CR 702.103a–b: whether the spell/permanent is bestowed as an Aura.
      bestowed?: false,
      # CR 107.3m / CR 614.1c: announced X for spells entering the battlefield (0 if not cast).
      x_value: nil,
      # CR 614.1a / CR 701.20a / CR 701.24a: reveal and shuffle flags for owner-library redirects.
      reveal?: false,
      shuffle_after?: false,
      # CR 614.1c / CR 707.10: true only when a card spell resolves from `:stack` onto `:battlefield`.
      cast?: false,
      # CR 614.1c / CR 109.5: true only when cast from the caster's own hand (`origin_zone == {:hand, caster_id}`).
      cast_from_own_hand?: false,
      # CR 406.6 / CR 607.2a: source object to record the new exiled object_id on when final zone is `:exile`.
      link_to_source_id: nil,
      # CR 614.1a / CR 701.9a: true when lowered from `DiscardCard`, carrying the causing
      # controller (`nil` for the cleanup turn-based action).
      discard?: false,
      caused_by_controller_id: nil,
      # CR 702.84a: true when returned to `:battlefield` by an unearth ability.
      unearthed?: false,
      # CR 702.88a: when rebound replaces `:resolve_spell`, exiles and creates the upkeep delayed trigger.
      rebound_controller_id: nil,
      # CR 702.49c / CR 508.4: `{attack_target, defender_pid}` when entering tapped and attacking (e.g. ninjutsu).
      enters_attacking: nil,
      # CR 406.3 / CR 708 / CR 709 / CR 712 / CR 716 / CR 702.35 / 702.51 / 702.109 / 702.143 / 702.170:
      # optional zone-move metadata (`face_down?`, `face_down_kind`, `active_face`,
      # `on_adventure_for`, `convoked_by`, `dashed?`, `foretold_turn`, `foretold_cost`,
      # `plotted_turn`, `madness_cost`, `madness_source`, `entry_copy_payments`,
      # `copy_base`, `copy_generation`, `snow_mana_spent`).
      meta: %{}
    ]

    @doc "Reads an optional key from `ev.meta`, returning `default` if absent."
    @spec meta(t(), atom(), term()) :: term()
    def meta(%__MODULE__{meta: m}, key, default \\ nil) when is_map(m),
      do: Map.get(m, key, default)

    @doc "Merges `updates` into `ev.meta`."
    @spec put_meta(t(), map()) :: t()
    def put_meta(%__MODULE__{meta: m} = ev, updates) when is_map(m) and is_map(updates),
      do: %{ev | meta: Map.merge(m, updates)}
  end

  defmodule DrawCard do
    @moduledoc "CR 121.1: Player draws the top card of their library into their hand."
    @enforce_keys [:player_id]
    # `draw_number`: which card this is that the player drew this turn (1, 2, ...).
    defstruct [:player_id, :object_id, :new_object_id, :entity_id, :draw_number, failed?: false]
  end

  defmodule DiscardCard do
    @moduledoc "CR 701.9a: Player discards a card from their hand (subject to replacement effects)."
    @enforce_keys [:player_id, :object_id]
    # `move`: the zone move Stage 1 decided after replacement effects (CR 614, 616).
    # `caused_by_controller_id`: controller of the spell/ability causing the discard (`nil` for CR 514.1 cleanup).
    defstruct [
      :player_id,
      :object_id,
      :new_object_id,
      :entity_id,
      :reason,
      :move,
      :caused_by_controller_id,
      filtered_cost?: false
    ]
  end

  defmodule CardCycled do
    @moduledoc "CR 702.29a/c: Records that `player_id` cycled a card (including typecycling)."
    @enforce_keys [:player_id, :object_id]
    defstruct [:player_id, :object_id, :new_object_id, :entity_id, :cycle_number]
  end

  defmodule PhaseOut do
    @moduledoc "CR 702.26b/g: A permanent and its attachments phase out."
    @enforce_keys [:object_id]
    defstruct [:object_id]
  end

  defmodule PhaseIn do
    @moduledoc "CR 502.1: Restores phased-out permanents before untapping."
    @enforce_keys [:object_id]
    defstruct [:object_id]
  end

  defmodule TapPermanent do
    @moduledoc "CR 701.26a: Taps a permanent on `:battlefield`."
    @enforce_keys [:object_id, :player_id]
    # CR 603.2e / CR 701.26a: `changed?` records whether the permanent actually transitioned
    # from untapped to tapped (so "becomes tapped" does not fire if already tapped).
    defstruct [:object_id, :player_id, changed?: true]
  end

  defmodule UntapPermanent do
    @moduledoc "CR 701.26b: Untaps a permanent on `:battlefield`."
    @enforce_keys [:object_id, :player_id]
    # CR 603.2e / CR 701.26b: `changed?` records whether the permanent actually transitioned
    # from tapped to untapped (false if already untapped or prevented by a stun counter).
    defstruct [:object_id, :player_id, changed?: true]
  end

  defmodule PlayLand do
    @moduledoc "CR 305.1 / CR 712.9: Special action putting a land card (or land face) onto `:battlefield`."
    @enforce_keys [:player_id, :object_id]
    defstruct [
      :player_id,
      :object_id,
      :new_object_id,
      :entity_id,
      :move,
      :permission_use,
      active_face: 1
    ]
  end

  defmodule CastSpell do
    @moduledoc "CR 601.2i: Emitted when a spell becomes cast after costs are paid."
    @enforce_keys [:player_id, :object_id]
    # `cast_seq`: monotonic per-turn sequence number stamped when executed (CR 601.2i).
    # `permission_use`: `{source_object_id, permanent_type}` consumed by a per-type permission.
    defstruct [:player_id, :object_id, :entity_id, :cast_seq, :permission_use]
  end

  defmodule PutAbilityOnStack do
    @moduledoc "CR 602.2a: Places an activated ability onto `:stack`."
    @enforce_keys [:player_id, :source_object_id, :ability_id, :stack_data]
    defstruct [
      :player_id,
      :source_object_id,
      :source_entity_id,
      :definition_id,
      :ability_id,
      :line,
      :stack_data,
      :stack_object_id
    ]
  end

  defmodule ActivateAbility do
    @moduledoc """
    CR 602.2b / CR 605.3: Emitted when an activated ability becomes activated after costs
    are paid (`stack_object_id` is `nil` for mana abilities). `limits` names the activation
    counts it records as it executes: `:loyalty` (CR 606.3), `:per_turn` and `:per_object`
    ("Activate only once", CR 602.5b).
    """
    @enforce_keys [:player_id, :source_object_id, :ability_id, :stack_object_id]
    defstruct [
      :player_id,
      :source_object_id,
      :source_entity_id,
      :ability_id,
      :line,
      :stack_object_id,
      source_revealed?: false,
      limits: []
    ]
  end

  defmodule ControlChanged do
    @moduledoc "CR 613.1b / CR 302.6 / CR 506.4: Emitted when a permanent's layer-2 controller changes."
    @enforce_keys [:object_id, :to]
    defstruct [:object_id, :from, :to]
  end

  defmodule ActionCancelled do
    @moduledoc """
    CR 734.1: Emitted when a pending cast or activation rolls back.

    `reversed_mana_abilities` lists reversed mana abilities in chronological
    order. Private activation IDs identify completed payments within the
    enclosing announcement, including interrupted payments.
    """
    @enforce_keys [:player_id, :reason]
    defstruct [:player_id, :reason, :entity_id, :action, reversed_mana_abilities: []]
  end

  defmodule ResolveSpell do
    @moduledoc "CR 608.2: Emitted when a spell finishes resolving from `:stack`."
    @enforce_keys [:player_id, :object_id]
    defstruct [:player_id, :object_id, :new_object_id, :entity_id]
  end

  defmodule ResolveAbility do
    @moduledoc "CR 608.2: Emitted when an activated or triggered ability finishes resolving or fizzles from `:stack`."
    @enforce_keys [:player_id, :object_id]
    defstruct [:player_id, :object_id, :ability_id, :line, :lki_snapshot, fizzled?: false]
  end

  defmodule AddMana do
    @moduledoc "CR 106.4: Adds mana (optionally tagged, restricted, persistent, or snow-sourced) to a player's mana pool."
    @enforce_keys [:player_id, :mana_type]
    # `tag`: CR 106.6a — the unit carries a delayed trigger on being spent.
    # `restriction`: CR 106.6 — predicate restricting which spells this mana may pay for.
    # `on_spend_effect`: CR 106.6 — additional continuous effect applied when spent on a matching spell.
    # `persist_until_eot?`: CR 106.4 / CR 500.5 — mana not lost as steps and phases end until end of turn.
    # `snow_source?`: CR 107.4h — whether the producing source has the `:snow` supertype.
    defstruct [
      :player_id,
      :mana_type,
      :source_id,
      :tag,
      :restriction,
      :on_spend_effect,
      amount: 1,
      persist_until_eot?: false,
      snow_source?: false
    ]
  end

  defmodule SpendMana do
    @moduledoc "CR 118.3: Spends mana from a player's mana pool to pay a cost."
    @enforce_keys [:player_id, :allocation]
    # `spent_on`: the spell or ability the mana pays for; `prefer_tags`: the tagged units
    # the player chose to spend (CR 106.6); `prefer_units`: optional `%{{type, restriction | nil} => count}`
    # or `%{{type, restriction | nil, snow_source?} => count}` selecting specific units
    # (CR 106.6 / CR 107.4h / CR 118.3a / CR 601.2h);
    # `tags`: the tagged units actually spent; `spent_effects`: CR 106.6 additional
    # continuous effects from mana units spent; `snow_spent`: CR 107.4h count of mana units
    # produced by snow sources that were spent;
    # `spend_context`: `%{kind: :spell | :ability | :optional_cost, chars: map() | nil}`.
    defstruct [
      :player_id,
      :allocation,
      :spent_on,
      :prefer_tags,
      :prefer_units,
      :spend_context,
      tags: [],
      # Exact special units consumed, including restrictions and persistence.
      spent_units: [],
      spent_effects: [],
      snow_spent: 0
    ]
  end

  defmodule CreateDelayedTrigger do
    @moduledoc "CR 603.7a: A delayed triggered ability is created as a spell or ability resolves."
    @enforce_keys [:delayed_trigger]
    defstruct [:delayed_trigger]
  end

  defmodule CreateSpellCopy do
    @moduledoc "CR 707.10: A copy of a spell is put onto the stack (it is not cast)."
    @enforce_keys [:object]
    defstruct [:object, :copy_of]
  end

  defmodule EmptyManaPool do
    @moduledoc "CR 106.4: Empties unspent mana from `player_id`'s mana pool at a step or phase boundary or by effect."
    @enforce_keys [:player_id]
    defstruct [:player_id, reason: :step_or_phase, removed: %{}]
  end

  defmodule DealDamage do
    @moduledoc "CR 120.3: Deals `amount` combat or noncombat damage from `source_id` to `target`."
    @enforce_keys [:source_id, :target, :amount]
    defstruct [
      :source_id,
      :target,
      :amount,
      combat?: false,
      excess: 0,
      unpreventable?: false,
      deathtouch?: false
    ]
  end

  defmodule LifeChange do
    @moduledoc "CR 119.3 / CR 119.4: Adjusts `player_id`'s life total by `delta`."
    @enforce_keys [:player_id, :delta, :new_life]
    # `gain_number`: ordinal count of positive life-gain events for `player_id` this turn (1, 2, ...).
    defstruct [:player_id, :delta, :new_life, :reason, :source_id, :gain_number]
  end

  defmodule DestroyPermanent do
    @moduledoc "CR 701.8a: Destroys a permanent on `:battlefield`, moving it to owner's graveyard."
    @enforce_keys [:object_id]
    defstruct [
      :object_id,
      :new_object_id,
      :reason,
      :lki_snapshot,
      :move,
      cant_be_regenerated?: false
    ]
  end

  defmodule RegeneratePermanent do
    @moduledoc "CR 701.19a / CR 614.8: Consumes a regeneration shield, clears damage, taps, and removes from combat."
    @enforce_keys [:object_id, :shield_effect_id]
    defstruct [:object_id, :shield_effect_id, :controller_id]
  end

  defmodule CeaseToExist do
    @moduledoc "CR 704.5d / CR 704.5e: Removes a token or copy outside `:battlefield`/`:stack` from the game."
    @enforce_keys [:object_id]
    defstruct [:object_id, :lki_snapshot]
  end

  defmodule ClearDamage do
    @moduledoc "CR 514.2 / CR 702.89a: Clears marked damage from one permanent (`object_id`) or from all permanents at cleanup (`object_id: nil`)."
    defstruct object_id: nil, cleared_ids: []
  end

  defmodule BecomeRenowned do
    @moduledoc "CR 702.112b: Marks `object_id` as renowned."
    @enforce_keys [:object_id]
    defstruct [:object_id]
  end

  defmodule MoveCounter do
    @moduledoc "CR 122.5: Moves a counter of `kind` from `from` to `to` (planned as a unit, lowered to `RemoveCounter` and `AddCounter`)."
    @enforce_keys [:from, :to, :kind, :by_player_id]
    defstruct [:from, :to, :kind, :by_player_id]
  end

  defmodule AddCounter do
    @moduledoc "CR 122.1: Places one or more counters of `kind` onto `object_id`."
    @enforce_keys [:object_id, :kind]
    defstruct [:object_id, :kind, :by_player_id, amount: 1, from_effect?: true]
  end

  defmodule AddPlayerCounter do
    @moduledoc "CR 122.1f: Gives a player one or more counters (e.g. poison counters)."
    @enforce_keys [:player_id, :kind]
    defstruct [:player_id, :kind, :by_player_id, amount: 1]
  end

  defmodule RemovePlayerCounter do
    @moduledoc "CR 122.1f: Removes one or more counters from a player."
    @enforce_keys [:player_id, :kind]
    defstruct [:player_id, :kind, amount: 1]
  end

  defmodule RemoveCounter do
    @moduledoc "CR 122.1: Removes one or more counters of `kind` from `object_id`."
    @enforce_keys [:object_id, :kind]
    defstruct [:object_id, :kind, amount: 1]
  end

  defmodule AttachPermanent do
    @moduledoc "CR 701.3a–c / CR 613.7e: Attaches an Equipment or Aura to another permanent on `:battlefield`."
    @enforce_keys [:object_id, :target_id]
    defstruct [:object_id, :target_id, :previous_target_id]
  end

  defmodule UnattachPermanent do
    @moduledoc "CR 701.3d / CR 704.5n / CR 704.5p / CR 702.103f: Unattaches (and optionally unbestows) a permanent while keeping it on `:battlefield`."
    @enforce_keys [:object_id]
    defstruct [:object_id, :previous_target_id, :reason, unbestow?: false]
  end

  defmodule CreateEmblem do
    @moduledoc "CR 114.1–114.4: Puts an emblem with the given compiled ability into `:command`."
    @enforce_keys [:controller_id, :emblem_name, :ability]
    defstruct [:controller_id, :emblem_name, :ability, :object_id, :entity_id]
  end

  defmodule BecomesTargeted do
    @moduledoc "CR 601.2c / CR 603.2c: Emitted when an object/player becomes targeted by a spell or ability."
    @enforce_keys [:target_ref, :stack_object_id, :controller_id]
    defstruct [:target_ref, :stack_object_id, :controller_id]
  end

  defmodule CreateToken do
    @moduledoc "CR 111.1: Creates one or more tokens on `:battlefield` under `controller_id`."
    @enforce_keys [:controller_id, :token_def]
    defstruct [
      :controller_id,
      :token_def,
      :attached_to,
      :enters_attacking,
      :encore_opponent_id,
      amount: 1,
      enters_tapped?: false,
      enters_with_counters: %{},
      choices: %{},
      entering_effects: [],
      copy_generation: 0,
      object_ids: [],
      entity_ids: []
    ]
  end

  defmodule Investigate do
    @moduledoc "CR 701.16a: Records that `player_id` investigated (creating Clue token(s))."
    @enforce_keys [:player_id]
    defstruct [:player_id, :investigate_number, object_ids: []]
  end

  defmodule Explore do
    @moduledoc "CR 701.44a / CR 614.5: Internal replacement-carrying event for an explore action."
    @enforce_keys [:object_id, :controller_id]
    defstruct [:object_id, :controller_id, count: 1]
  end

  defmodule ExploreCompleted do
    @moduledoc "CR 701.44b: Records that `object_id` completed exploring (triggers `:explores`)."
    @enforce_keys [:object_id, :controller_id]
    defstruct [:object_id, :controller_id, :revealed_card_id, was_land?: false]
  end

  defmodule RegisterReplacementEffect do
    @moduledoc "CR 614.1 / CR 615.1: Registers a floating replacement or prevention effect."
    @enforce_keys [:effect]
    defstruct [:effect]
  end

  defmodule UpdatePreventionShield do
    @moduledoc "CR 615.7: Decrements a finite prevention shield's remaining capacity (removing it at 0)."
    @enforce_keys [:effect_id, :remaining]
    defstruct [:effect_id, :remaining]
  end

  defmodule ScryCompleted do
    @moduledoc "CR 701.22a/d: Reorders looked-at library cards and records scry completion."
    @enforce_keys [:player_id]
    defstruct [:player_id, top: [], bottom: [], looked_count: 0]
  end

  defmodule SurveilCompleted do
    @moduledoc """
    CR 701.25a: Moves chosen surveiled cards to graveyard and reorders top cards.
    `moves` holds the graveyard moves Stage 1 decided (after replacement, CR 614.6).
    """
    @enforce_keys [:player_id]
    defstruct [:player_id, top: [], graveyard: [], looked_count: 0, moves: nil]
  end

  defmodule ReplacementsOrdered do
    @moduledoc """
    CR 616.1: Records that the engine applied one of several interchangeable
    replacement or prevention effects (identical text and modification) without
    prompting `player_id`, since any order produces the same result. Lists
    every competing candidate.
    """
    @enforce_keys [:player_id, :candidates]
    defstruct [:player_id, :event, :candidates, :applied]
  end

  defmodule OptionalActionDeclined do
    @moduledoc """
    CR 608.2d / CR 701.17b: Records that the engine declined an optional
    ("you may") action for `player_id` without prompting because taking the
    action was illegal or impossible, leaving declining as the only legal
    answer.
    """
    @enforce_keys [:player_id, :action]
    defstruct [:player_id, :action]
  end

  defmodule LibraryBottomPut do
    @moduledoc "CR 701.20: Places looked-at library cards on the bottom of `player_id`'s library (optionally in random order)."
    @enforce_keys [:player_id, :object_ids]
    defstruct [:player_id, :object_ids, random?: false]
  end

  defmodule LibraryTopPut do
    @moduledoc "CR 701.20: Places looked-at library cards on top of `player_id`'s library in order without revealing them."
    @enforce_keys [:player_id, :object_ids]
    defstruct [:player_id, :object_ids]
  end

  defmodule DeclareAttackers do
    @moduledoc "CR 508.1 / CR 508.3a: Emitted when a player declares one or more attackers."
    @enforce_keys [:player_id, :attackers]
    # Each optional enlist payment links one attacker and ability ID to one helper.
    defstruct [:player_id, attackers: %{}, enlisted: %{}]
  end

  defmodule DeclareBlockers do
    @moduledoc "CR 509.1: Emitted when a defending player declares blockers."
    @enforce_keys [:player_id, :blockers]
    defstruct [:player_id, blockers: %{}]
  end

  defmodule TriggerQueued do
    @moduledoc "CR 603.2: Emitted when a triggered ability triggers and waits to be stacked."
    @enforce_keys [:trigger_id, :controller_id, :ability_id, :line]
    defstruct [
      :trigger_id,
      :controller_id,
      :source_object_id,
      :source_entity_id,
      :source_zone,
      :source_name,
      :ability_id,
      :line
    ]
  end

  defmodule TriggerStacked do
    @moduledoc "CR 603.3: Emitted when a waiting triggered ability is placed onto `:stack`."
    @enforce_keys [:trigger_id, :controller_id, :ability_id, :line]
    defstruct [
      :trigger_id,
      :stack_object_id,
      :controller_id,
      :source_object_id,
      :source_entity_id,
      :source_zone,
      :source_name,
      :ability_id,
      :line,
      :stack_data
    ]
  end

  defmodule TriggerRemoved do
    @moduledoc "CR 603.3d / CR 603.4: Emitted when a triggered ability cannot be placed on `:stack`."
    @enforce_keys [:trigger_id, :controller_id, :ability_id, :line, :reason]
    defstruct [
      :trigger_id,
      :controller_id,
      :source_object_id,
      :source_entity_id,
      :source_name,
      :ability_id,
      :line,
      :reason
    ]
  end

  defmodule CounterStackObject do
    @moduledoc "CR 701.6a: Counters a spell (moving it to owner's graveyard) or ability on `:stack`."
    @enforce_keys [:object_id]
    defstruct [:object_id, :new_object_id, :lki_snapshot, :move]
  end

  defmodule RegisterContinuousEffect do
    @moduledoc "CR 611.2: Registers a floating `%Preme.ContinuousEffect{}` onto `state.continuous_effects`."
    @enforce_keys [:effect]
    defstruct [:effect]
  end

  defmodule ExpireContinuousEffects do
    @moduledoc "CR 514.2 / CR 611.2a: Expires floating continuous effects matching `duration`."
    @enforce_keys [:duration]
    defstruct [:duration, :controlled_oids, expired_ids: []]
  end

  defmodule ShuffleLibrary do
    @moduledoc "CR 701.24a: Shuffles `player_id`'s library using the state's PRNG."
    @enforce_keys [:player_id]
    defstruct [:player_id]
  end

  defmodule PlayerLost do
    @moduledoc "CR 104.3: Marks `player_id` as having lost the game for `reason`."
    @enforce_keys [:player_id, :reason]
    defstruct [:player_id, :reason]
  end

  defmodule PlayerWon do
    @moduledoc "CR 104.2b: An effect states that `player_id` wins the game."
    @enforce_keys [:player_id, :reason]
    defstruct [:player_id, :reason]
  end

  defmodule PlayerConceded do
    @moduledoc "CR 104.3a: `player_id` concedes and leaves the game immediately."
    @enforce_keys [:player_id]
    defstruct [:player_id]
  end

  defmodule GameEnded do
    @moduledoc "CR 104.1: Emitted when the game reaches a terminal `outcome`."
    @enforce_keys [:outcome]
    defstruct [:outcome]
  end

  defmodule CardsShown do
    @moduledoc """
    Hidden-information visibility event emitted whenever cards are revealed,
    looked at, searched, or placed into face-up piles, recording which
    `viewers` may observe `entity_ids`.
    """
    @enforce_keys [:entity_ids, :viewers, :reason]
    defstruct [:entity_ids, :viewers, :reason, from_library?: false]
  end

  defmodule RetargetStackObject do
    @moduledoc "CR 115.7a: Changes the target(s) of a spell or ability on `:stack`."
    @enforce_keys [:object_id, :new_targets]
    defstruct [:object_id, :old_targets, :new_targets]
  end

  defmodule ScheduleExtraPhase do
    @moduledoc "CR 500.8: Schedules an additional phase directly after `anchor_phase`."
    @enforce_keys [:anchor_phase, :phase]
    defstruct [:anchor_phase, :phase]
  end

  defmodule RecordAbilityResolution do
    @moduledoc "CR 400.7: Records that an ability of `source_object_id` resolved this turn."
    @enforce_keys [:source_object_id, :ability_id]
    defstruct [:source_object_id, :ability_id]
  end

  defmodule TurnedFaceUp do
    @moduledoc "CR 708.8 / CR 702.37e / CR 702.168d: Emitted when a face-down permanent is turned face up."
    @enforce_keys [:object_id, :player_id]
    defstruct [:object_id, :player_id, :x_value, method: :effect, counters: %{}]
  end

  defmodule BecamePlotted do
    @moduledoc "CR 702.170a: Emitted when a card in exile becomes plotted."
    @enforce_keys [:object_id, :player_id]
    defstruct [:object_id, :player_id]
  end

  defmodule CardForetold do
    @moduledoc "CR 702.143a / CR 702.143c: Emitted when a player foretells a card via the special action."
    @enforce_keys [:player_id, :object_id]
    defstruct [:player_id, :object_id, :entity_id]
  end

  @typedoc "Union of all domain event structs processed by `Preme.EventPipeline`."
  @type event ::
          %StartingPlayerChosen{}
          | %MulliganDecision{}
          | %TurnStarted{}
          | %ControlChanged{}
          | %PhaseChanged{}
          | %StepChanged{}
          | %MoveZone{}
          | %DrawCard{}
          | %DiscardCard{}
          | %CardCycled{}
          | %PhaseOut{}
          | %PhaseIn{}
          | %TapPermanent{}
          | %UntapPermanent{}
          | %PlayLand{}
          | %CastSpell{}
          | %PutAbilityOnStack{}
          | %ActivateAbility{}
          | %ActionCancelled{}
          | %ResolveSpell{}
          | %ResolveAbility{}
          | %AddMana{}
          | %SpendMana{}
          | %CreateDelayedTrigger{}
          | %CreateSpellCopy{}
          | %EmptyManaPool{}
          | %DealDamage{}
          | %LifeChange{}
          | %DestroyPermanent{}
          | %RegeneratePermanent{}
          | %CeaseToExist{}
          | %ClearDamage{}
          | %BecomeRenowned{}
          | %MoveCounter{}
          | %AddCounter{}
          | %AddPlayerCounter{}
          | %RemovePlayerCounter{}
          | %RemoveCounter{}
          | %AttachPermanent{}
          | %UnattachPermanent{}
          | %CreateEmblem{}
          | %BecomesTargeted{}
          | %CreateToken{}
          | %Investigate{}
          | %Explore{}
          | %ExploreCompleted{}
          | %RegisterReplacementEffect{}
          | %UpdatePreventionShield{}
          | %ScryCompleted{}
          | %SurveilCompleted{}
          | %ReplacementsOrdered{}
          | %OptionalActionDeclined{}
          | %LibraryBottomPut{}
          | %LibraryTopPut{}
          | %DeclareAttackers{}
          | %DeclareBlockers{}
          | %TriggerQueued{}
          | %TriggerStacked{}
          | %TriggerRemoved{}
          | %CounterStackObject{}
          | %RegisterContinuousEffect{}
          | %ExpireContinuousEffects{}
          | %ShuffleLibrary{}
          | %PlayerLost{}
          | %PlayerWon{}
          | %PlayerConceded{}
          | %GameEnded{}
          | %CardsShown{}
          | %RetargetStackObject{}
          | %ScheduleExtraPhase{}
          | %RecordAbilityResolution{}
          | %TurnedFaceUp{}
          | %BecamePlotted{}
          | %CardForetold{}

  @doc """
  Returns `true` if any event in `events` is an `%Preme.Events.ActionCancelled{}`
  rollback (CR 734.1).

  A transition that returns `:ok` can still have rolled back an illegal cast or
  activation, so callers checking whether an announcement completed should
  inspect the emitted events with `cancelled?/1` or `cancelled?/2`.
  """
  def cancelled?(events), do: Enum.any?(events, &match?(%ActionCancelled{}, &1))

  @doc """
  Returns `true` if `events` contains a CR 734.1 rollback matching `action`.

  Passing `nil` delegates to `cancelled?/1`; passing `:none` always returns
  `false`.
  """
  def cancelled?(events, nil), do: cancelled?(events)
  def cancelled?(_events, :none), do: false

  def cancelled?(events, action) do
    Enum.any?(events, &match?(%ActionCancelled{action: ^action}, &1))
  end

  @doc """
  Returns `true` if any event in `events` is non-reversible under CR 734.1:
  moving cards to a library, moving cards from a library to any zone other than
  `:stack`, shuffling or reordering a library (`ShuffleLibrary`, `DrawCard`,
  `ScryCompleted`, `SurveilCompleted`, `LibraryBottomPut`, `LibraryTopPut`),
  revealing library cards (`CardsShown` with `from_library?: true` and reason
  `:reveal` or `:explore`), or completing an explore (`ExploreCompleted`).

  Non-list inputs return `false`.
  """
  @spec non_reversible?([event()] | term()) :: boolean()
  def non_reversible?(events) when is_list(events) do
    Enum.any?(events, fn
      %ShuffleLibrary{} ->
        true

      %DrawCard{} ->
        true

      %ScryCompleted{} ->
        true

      %SurveilCompleted{} ->
        true

      %LibraryBottomPut{} ->
        true

      %LibraryTopPut{} ->
        true

      %MoveZone{to: {:library, _}} ->
        true

      %MoveZone{from: {:library, _}, to: to} when to != :stack ->
        true

      %CardsShown{reason: reason, entity_ids: [_ | _], from_library?: true}
      when reason in [:reveal, :explore] ->
        true

      %ExploreCompleted{} ->
        true

      _ ->
        false
    end)
  end

  def non_reversible?(_), do: false
end
