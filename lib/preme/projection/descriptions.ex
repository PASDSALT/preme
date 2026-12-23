defmodule Preme.Projection.Descriptions do
  @moduledoc """
  Pure, card-name-free plain-data formatters for `Preme.Projection.View`,
  `Preme.Projection.Details`, and interactive effect prompts.

  Owns keyword projection and redundancy checks (`project_keyword/1`,
  `redundant_keyword?/1`), card-count range phrases (`format_card_range/2`),
  optional "may" action descriptions (`describe_may_action/1`), and event-kind
  normalization (`normalize_event_kind/1`). Delegates rules-text formatting of
  keyword lists, quality predicates, `%Preme.TargetSpec{}` entries, normalized
  predicates, and compiled costs to `Preme.RulesText`.
  """

  alias Preme.RulesText

  @typedoc """
  Plain-data keyword representation emitted in viewer projections: either a
  keyword atom or a `{kind, value}` tuple carrying a numeric parameter,
  `:typecycling` subtype, `:everything`, or formatted quality/cost text.
  """
  @type projected_keyword ::
          atom()
          | {:crew, pos_integer()}
          | {:bushido, pos_integer()}
          | {:soulshift, non_neg_integer()}
          | {:bloodthirst, pos_integer()}
          | {:toxic, pos_integer()}
          | {:afterlife, pos_integer()}
          | {:dredge, pos_integer()}
          | {:mobilize, pos_integer()}
          | {:fabricate, pos_integer()}
          | {:renown, pos_integer()}
          | {:modular, pos_integer()}
          | {:graft, pos_integer()}
          | {:devour, pos_integer()}
          | {:rampage, pos_integer()}
          | {:casualty, pos_integer()}
          | {:fading, pos_integer()}
          | {:vanishing, pos_integer()}
          | {:backup, pos_integer()}
          | {:typecycling, String.t()}
          | {:protection, :everything | String.t()}
          | {:hexproof_from, String.t()}
          | {:ward, String.t()}
          | {:squad, String.t()}
          | {:offspring, String.t()}

  @typedoc "Player-facing projection of a `%Preme.TargetSpec{}` slot; see `Preme.RulesText.projected_target_spec/0`."
  @type projected_target_spec :: RulesText.projected_target_spec()

  # Keyword atoms whose separate instances trigger or function independently
  # rather than being redundant (CR 113.2c).
  @non_redundant_keyword_atoms MapSet.new([
                                 :prowess,
                                 :evolve,
                                 :mentor,
                                 :battle_cry,
                                 :enlist,
                                 :sunburst,
                                 :ravenous,
                                 :myriad,
                                 :living_weapon,
                                 :for_mirrodin,
                                 :exalted,
                                 :cascade,
                                 :storm,
                                 :conspire,
                                 :flanking,
                                 :persist,
                                 :undying,
                                 :unleash,
                                 :riot,
                                 :cumulative_upkeep,
                                 :encore,
                                 :ninjutsu,
                                 :station,
                                 :bloodthirst_x,
                                 :decayed,
                                 :equip,
                                 :enchant,
                                 :kicker,
                                 :flashback,
                                 :affinity,
                                 :cycling,
                                 :echo,
                                 :unearth,
                                 :bestow,
                                 :buyback,
                                 :dash,
                                 :morph,
                                 :megamorph,
                                 :disguise,
                                 :madness,
                                 :suspend,
                                 :foretell,
                                 :plot
                               ])

  # Plain-English phrases for IR effect tags shown in `:confirm_may` prompts.
  @may_action_descriptions %{
    myriad: "create an attacking token copy",
    add_mana: "add mana",
    add_mana_choice: "add mana",
    attach: "attach permanent",
    change_life: "change life",
    choose_and_move: "choose cards to move",
    choose_and_untap: "untap permanents",
    choose_color_and_grant_protection: "choose a color and grant protection",
    choose_exile_from_hand_and_plot: "exile a card from your hand and plot it",
    copy_spell: "copy spell",
    counter_stack_object: "counter spell or ability",
    counter_unless_pays: "counter target spell unless its controller pays",
    reveal_hand: "reveal your hand",
    create_emblem: "create emblem",
    create_token: "create token",
    deal_damage: "deal damage",
    deal_damage_from: "deal damage",
    destroy: "destroy permanent",
    discard: "discard cards",
    discard_cards: "discard cards",
    discard_hand: "discard your hand",
    choose_and_sacrifice: "choose permanents to sacrifice",
    double_power: "double creature's power",
    draw_cards: "draw cards",
    exile_top: "exile top card of library",
    exile_until: "exile until this leaves",
    fight: "fight",
    gain_life: "gain life",
    investigate: "investigate",
    look_top_and_pick: "look at top cards of library",
    look_top_and_pile_split: "separate cards into piles",
    lose_life: "lose life",
    mill: "mill cards",
    modify_counters: "modify counters",
    move_counter: "move a counter",
    move_zone: "move object",
    put_on_library: "put card into library",
    regenerate: "regenerate permanent",
    register_effect: "apply effect",
    register_replacement: "apply replacement effect",
    retarget: "change targets",
    return_from_graveyard: "return card from graveyard",
    reveal_until_and_move: "reveal cards from library",
    sacrifice: "sacrifice permanent",
    sacrifice_by: "sacrifice permanent",
    scry: "scry",
    search_library: "search your library",
    shuffle_library: "shuffle your library",
    surveil: "surveil",
    tap: "tap permanent",
    untap: "untap permanent"
  }

  # --- Keywords and card ranges ---

  @doc """
  Returns `true` when multiple instances of `keyword` on the same object are
  redundant (CR 113.2c), or `false` when separate instances stack or act
  independently.

  Used by `Preme.Projection.Details` to deduplicate projected keyword ability
  entries.
  """
  @spec redundant_keyword?(term()) :: boolean()
  def redundant_keyword?({:ward, _}), do: false
  def redundant_keyword?({:squad, _}), do: false
  def redundant_keyword?({:offspring, _}), do: false
  def redundant_keyword?({:crew, _}), do: false
  def redundant_keyword?({:hexproof_from, _}), do: true
  def redundant_keyword?({:protection, _}), do: true
  def redundant_keyword?({:protection, _, _}), do: true

  def redundant_keyword?(kw) when is_atom(kw),
    do: not MapSet.member?(@non_redundant_keyword_atoms, kw)

  def redundant_keyword?(_), do: false

  @doc """
  Formats an inclusive `(min_n, max_n)` card selection count as an English
  phrase (e.g. `"1 card"`, `"2 cards"`, `"up to 1 card"`, `"up to 3 cards"`, or
  `"1 to 3 cards"`).
  """
  @spec format_card_range(non_neg_integer(), non_neg_integer()) :: String.t()
  def format_card_range(1, 1), do: "1 card"
  def format_card_range(n, n) when is_integer(n) and n >= 0, do: "#{n} cards"
  def format_card_range(0, 1), do: "up to 1 card"
  def format_card_range(0, max_n) when is_integer(max_n) and max_n > 1, do: "up to #{max_n} cards"

  def format_card_range(min_n, max_n) when is_integer(min_n) and is_integer(max_n),
    do: "#{min_n} to #{max_n} cards"

  @doc """
  Converts an internal keyword atom or parameterized keyword tuple into a
  plain-data `t:projected_keyword/0`, rendering compiled quality predicates and
  cost structures into text strings.
  """
  @spec project_keyword(term()) :: projected_keyword()
  def project_keyword(kw) when is_atom(kw), do: kw
  def project_keyword({:crew, n}) when is_integer(n) and n > 0, do: {:crew, n}
  def project_keyword({:bushido, n}) when is_integer(n) and n > 0, do: {:bushido, n}
  def project_keyword({:soulshift, n}) when is_integer(n) and n >= 0, do: {:soulshift, n}
  def project_keyword({:bloodthirst, n}) when is_integer(n) and n > 0, do: {:bloodthirst, n}
  def project_keyword({:toxic, n}) when is_integer(n) and n > 0, do: {:toxic, n}
  def project_keyword({:afterlife, n}) when is_integer(n) and n > 0, do: {:afterlife, n}
  def project_keyword({:dredge, n}) when is_integer(n) and n > 0, do: {:dredge, n}
  def project_keyword({:mobilize, n}) when is_integer(n) and n > 0, do: {:mobilize, n}
  def project_keyword({:fabricate, n}) when is_integer(n) and n > 0, do: {:fabricate, n}
  def project_keyword({:renown, n}) when is_integer(n) and n > 0, do: {:renown, n}
  def project_keyword({:modular, n}) when is_integer(n) and n > 0, do: {:modular, n}
  def project_keyword({:graft, n}) when is_integer(n) and n > 0, do: {:graft, n}
  def project_keyword({:devour, n}) when is_integer(n) and n > 0, do: {:devour, n}
  def project_keyword({:rampage, n}) when is_integer(n) and n > 0, do: {:rampage, n}
  def project_keyword({:casualty, n}) when is_integer(n) and n > 0, do: {:casualty, n}
  def project_keyword({:fading, n}) when is_integer(n) and n > 0, do: {:fading, n}
  def project_keyword({:vanishing, n}) when is_integer(n) and n > 0, do: {:vanishing, n}
  def project_keyword({:backup, n}) when is_integer(n) and n > 0, do: {:backup, n}
  def project_keyword({:typecycling, v}) when is_binary(v) and v != "", do: {:typecycling, v}
  def project_keyword({:protection, :everything}), do: {:protection, :everything}

  def project_keyword({:protection, pred}) do
    {:protection, describe_hexproof_quality(pred)}
  end

  def project_keyword({:protection, pred, {:exempt, _}}) do
    {:protection, describe_hexproof_quality(pred)}
  end

  def project_keyword({:hexproof_from, pred}) do
    {:hexproof_from, describe_hexproof_quality(pred)}
  end

  def project_keyword({kind, cost}) when kind in [:squad, :offspring] and is_map(cost),
    do: {kind, Preme.ManaCost.format(cost)}

  def project_keyword({kind, text}) when kind in [:squad, :offspring] and is_binary(text),
    do: {kind, text}

  def project_keyword({:ward, costs}) when is_list(costs) do
    {:ward, describe_cost_list(costs)}
  end

  def project_keyword({:ward, text}) when is_binary(text), do: {:ward, text}

  # --- Delegated rules-text formatters ---

  @doc "Delegates to `Preme.RulesText.format_keywords/1`."
  defdelegate format_keywords(kws), to: RulesText

  @doc "Delegates to `Preme.RulesText.describe_hexproof_quality/1`."
  defdelegate describe_hexproof_quality(quality), to: RulesText

  @doc "Delegates to `Preme.RulesText.format_target_spec/3`."
  defdelegate format_target_spec(spec, bounds, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.describe_target_spec/3`."
  defdelegate describe_target_spec(spec, bounds, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.format_predicate/3`."
  defdelegate format_predicate(pred, ctx \\ %{}, opts \\ []), to: RulesText

  @doc "Delegates to `Preme.RulesText.describe_predicate/2`."
  defdelegate describe_predicate(pred, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.describe_predicate_plural/2`."
  defdelegate describe_predicate_plural(pred, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.format_cost_list/2`."
  defdelegate format_cost_list(costs, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.describe_cost_list/2`."
  defdelegate describe_cost_list(costs, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.format_cost_element/2`."
  defdelegate format_cost_element(elem, ctx \\ %{}), to: RulesText

  @doc "Delegates to `Preme.RulesText.describe_cost_element/2`."
  defdelegate describe_cost_element(elem, ctx \\ %{}), to: RulesText

  # --- Optional may-actions and event kinds ---

  @doc """
  Describes an optional `:confirm_may` action descriptor as a plain-English
  phrase.

  Accepts a non-empty list of step descriptors (joined with `", then "`), a
  `{:move_all, from, pred, to}` tuple, an IR action tag atom, or a non-empty
  string. Unknown forms fall back to `"perform optional action"`.
  """
  @spec describe_may_action(term()) :: String.t()
  def describe_may_action([_ | _] = steps),
    do: Enum.map_join(steps, ", then ", &describe_may_action/1)

  def describe_may_action({:move_all, from, pred, to}) do
    origins = %{
      your_hand: "your hand",
      your_graveyard: "your graveyard",
      battlefield: "the battlefield",
      exile: "exile"
    }

    destinations = %{
      battlefield: "onto the battlefield",
      hand: "into hand",
      graveyard: "into the graveyard",
      exile: "into exile"
    }

    with {:ok, source} <- Map.fetch(origins, from),
         {:ok, destination} <- Map.fetch(destinations, to),
         {:ok, objects} <- RulesText.format_predicate(pred, %{}, plural?: true) do
      "put all #{objects} from #{source} #{destination}"
    else
      _ -> describe_may_action(:move_zone)
    end
  end

  def describe_may_action(tag) when is_atom(tag) do
    Map.get(@may_action_descriptions, tag, "perform optional action")
  end

  def describe_may_action(text) when is_binary(text) and text != "", do: text
  def describe_may_action(_other), do: "perform optional action"

  # Maps `%Preme.Events.*{}` struct modules to plain snake_case event-kind atoms
  # for projected replacement-event summaries.
  @event_kind_names %{
    Preme.Events.StartingPlayerChosen => :starting_player_chosen,
    Preme.Events.MulliganDecision => :mulligan_decision,
    Preme.Events.TurnStarted => :turn_started,
    Preme.Events.PhaseChanged => :phase_changed,
    Preme.Events.StepChanged => :step_changed,
    Preme.Events.MoveZone => :move_zone,
    Preme.Events.DrawCard => :draw_card,
    Preme.Events.DiscardCard => :discard_card,
    Preme.Events.CardCycled => :card_cycled,
    Preme.Events.PhaseOut => :phase_out,
    Preme.Events.PhaseIn => :phase_in,
    Preme.Events.TapPermanent => :tap_permanent,
    Preme.Events.UntapPermanent => :untap_permanent,
    Preme.Events.PlayLand => :play_land,
    Preme.Events.CastSpell => :cast_spell,
    Preme.Events.PutAbilityOnStack => :put_ability_on_stack,
    Preme.Events.ActivateAbility => :activate_ability,
    Preme.Events.ControlChanged => :control_changed,
    Preme.Events.ActionCancelled => :action_cancelled,
    Preme.Events.ResolveSpell => :resolve_spell,
    Preme.Events.ResolveAbility => :resolve_ability,
    Preme.Events.AddMana => :add_mana,
    Preme.Events.SpendMana => :spend_mana,
    Preme.Events.CreateDelayedTrigger => :create_delayed_trigger,
    Preme.Events.CreateSpellCopy => :create_spell_copy,
    Preme.Events.EmptyManaPool => :empty_mana_pool,
    Preme.Events.DealDamage => :deal_damage,
    Preme.Events.LifeChange => :life_change,
    Preme.Events.DestroyPermanent => :destroy_permanent,
    Preme.Events.RegeneratePermanent => :regenerate_permanent,
    Preme.Events.CeaseToExist => :cease_to_exist,
    Preme.Events.ClearDamage => :clear_damage,
    Preme.Events.BecomeRenowned => :become_renowned,
    Preme.Events.AddCounter => :add_counter,
    Preme.Events.AddPlayerCounter => :add_player_counter,
    Preme.Events.RemovePlayerCounter => :remove_player_counter,
    Preme.Events.RemoveCounter => :remove_counter,
    Preme.Events.AttachPermanent => :attach_permanent,
    Preme.Events.UnattachPermanent => :unattach_permanent,
    Preme.Events.CreateEmblem => :create_emblem,
    Preme.Events.BecomesTargeted => :becomes_targeted,
    Preme.Events.CreateToken => :create_token,
    Preme.Events.Investigate => :investigate,
    Preme.Events.Explore => :explore,
    Preme.Events.ExploreCompleted => :explore_completed,
    Preme.Events.RegisterReplacementEffect => :register_replacement_effect,
    Preme.Events.UpdatePreventionShield => :update_prevention_shield,
    Preme.Events.ScryCompleted => :scry_completed,
    Preme.Events.SurveilCompleted => :surveil_completed,
    Preme.Events.ReplacementsOrdered => :replacements_ordered,
    Preme.Events.OptionalActionDeclined => :optional_action_declined,
    Preme.Events.LibraryBottomPut => :library_bottom_put,
    Preme.Events.LibraryTopPut => :library_top_put,
    Preme.Events.DeclareAttackers => :declare_attackers,
    Preme.Events.DeclareBlockers => :declare_blockers,
    Preme.Events.TriggerQueued => :trigger_queued,
    Preme.Events.TriggerStacked => :trigger_stacked,
    Preme.Events.TriggerRemoved => :trigger_removed,
    Preme.Events.CounterStackObject => :counter_stack_object,
    Preme.Events.RegisterContinuousEffect => :register_continuous_effect,
    Preme.Events.ExpireContinuousEffects => :expire_continuous_effects,
    Preme.Events.ShuffleLibrary => :shuffle_library,
    Preme.Events.PlayerLost => :player_lost,
    Preme.Events.PlayerWon => :player_won,
    Preme.Events.PlayerConceded => :player_conceded,
    Preme.Events.GameEnded => :game_ended,
    Preme.Events.CardsShown => :cards_shown,
    Preme.Events.RetargetStackObject => :retarget_stack_object,
    Preme.Events.ScheduleExtraPhase => :schedule_extra_phase,
    Preme.Events.RecordAbilityResolution => :record_ability_resolution,
    Preme.Events.TurnedFaceUp => :turned_face_up,
    Preme.Events.BecamePlotted => :became_plotted,
    Preme.Events.CardForetold => :card_foretold
  }

  @doc """
  Normalizes an event kind or `%Preme.Events.*{}` module atom into a plain
  snake_case atom for projected event summaries.

  Known event struct modules map to their canonical kind atom (e.g.
  `Preme.Events.DealDamage` -> `:deal_damage`), plain non-module atoms pass
  through unchanged, and unknown module atoms or non-atoms fall back to
  `:event`.
  """
  @spec normalize_event_kind(term()) :: atom()
  def normalize_event_kind(kind) when is_atom(kind) do
    case Map.fetch(@event_kind_names, kind) do
      {:ok, normalized} ->
        normalized

      :error ->
        case Atom.to_string(kind) do
          "Elixir." <> _rest -> :event
          _ -> kind
        end
    end
  end

  def normalize_event_kind(_other), do: :event
end
