defmodule Preme.Prompt.Choices do
  @moduledoc """
  Structured choice descriptions and forced-answer detection for pending prompts.

  Called by `Preme.Projection.describe_prompt/2` to augment a projected prompt for the
  answering seat with `:stage`, `:trivial_answer`, and `:choice_spec`, and by
  `Preme.Playtest.Auto` to fast-forward forced decisions.

  ## Choice spec shapes

  `describe/3` builds `:choice_spec` strictly from the projected prompt's `:options` map
  (never leaking unprojected hidden data), producing one of:

    * `{:boolean, %{true_value: true, false_value: false, default_decline: false}}`
    * `{:optional_amount, %{decline_values: [false, :decline], default_decline: false, min: integer(), max: integer() | nil, zero_distinct_from_decline?: boolean(), mana_cost: map(), life_cost: non_neg_integer(), non_mana_payable?: boolean(), pay_formats: [:pay_x, :auto_pay_x], auto_policies: [:auto, :lands_only], attempt_action: :auto_pay_optional_x, attempt_policies: [:auto, :lands_only, :all_sources]}}`
      — used for resolution-time `:pay_optional_cost` prompts with `has_x?: true`
      (distinct from announcement-stage `{:integer_range, ...}` prompts such as
      `:choose_x` and `:choose_squad`).
    * `{:integer_range, %{min: integer(), max: integer() | nil}}`
    * `{:one_of, [entry]}`
    * `{:subset, %{candidates: [entry], min: integer(), max: integer(), ordered?: boolean(), allow_repeat?: boolean()}}`
    * `{:partition, %{items: [term()], buckets: [atom()], key_map: map()}}`
    * `{:combat_assign, Preme.Combat.Offer.t()}`
    * `{:custom, %{kind: Preme.Prompt.kind(), options: map()}}` — used for specialized
      payloads such as `:pay_mana`, `:assign_combat_damage`, `:divide_among_targets`,
      `:remove_counters`, `:choose_card_name`, `:choose_creature_type`,
      `:choose_keep_per_type`, `:choose_new_targets`, `:choose_prevention_split`,
      `:retarget_stack_object`, and `:pay_cost_objects` in `:min_total_power` mode.
  """

  alias Preme.Prompt

  @doc """
  Returns `{:ok, answer}` when `prompt` has a single forced legal response, or `:none`
  when the answering player still has a genuine choice.

  Accepts either a `%Preme.Prompt{}` struct or a projected prompt map (such as
  `Preme.Projection.for_player(state, pid).pending_prompt` or
  `Preme.Projection.describe_prompt(state, pid)`). Recognizes empty
  combat/opening-hand candidate lists, single mandatory targets, single allowed
  mana types (including repeated `any_combination?` picks), forced mode sets
  (respecting `allow_repeat?: true`), single starting-player/trigger-order
  lists, and single replacement candidates.
  """
  @spec trivial_answer(Prompt.t() | map()) :: {:ok, term()} | :none
  def trivial_answer(%{kind: kind, options: %{candidates: []}})
      when kind in [:declare_attackers, :declare_blockers], do: {:ok, %{}}

  def trivial_answer(%{kind: :opening_hand, options: %{candidates: []}}), do: {:ok, []}

  def trivial_answer(%{
        kind: :choose_targets,
        options: %{legal_targets: [only], min_targets: 1, max_targets: 1}
      }),
      do: {:ok, [only]}

  def trivial_answer(%{
        kind: :choose_mana,
        options: %{allowed: [only], any_combination?: true, amount: n}
      })
      when is_integer(n) and n >= 0,
      do: {:ok, List.duplicate(only, n)}

  def trivial_answer(%{kind: :choose_mana, options: %{allowed: [only]}}),
    do: {:ok, only}

  def trivial_answer(%{
        kind: :choose_modes,
        options: %{allow_repeat?: true, legal_modes: [only], min: n, max: n}
      })
      when is_integer(n) and n >= 0,
      do: {:ok, List.duplicate(only, n)}

  def trivial_answer(%{kind: :choose_modes, options: %{allow_repeat?: true}}), do: :none

  def trivial_answer(%{
        kind: :choose_modes,
        options: %{legal_modes: legal, min: m, max: m}
      })
      when is_list(legal) and length(legal) == m,
      do: {:ok, legal}

  def trivial_answer(%{kind: :choose_starting_player, options: %{players: [only]}}),
    do: {:ok, only}

  def trivial_answer(%{kind: :order_triggers, options: %{trigger_ids: [only]}}),
    do: {:ok, [only]}

  def trivial_answer(%{
        kind: :choose_replacement,
        options: %{candidates: [%{id: id}]}
      }),
      do: {:ok, id}

  def trivial_answer(_), do: :none

  @doc """
  Augments a projected prompt map `p` with `:stage`, `:trivial_answer`, and `:choice_spec`.

  `p` must be the projected prompt corresponding to `state.pending_prompt`. `:choice_spec`
  is derived from `p.options` (or `Preme.Combat.Offer.new/4` with `snapshot` for attacker
  and blocker declarations), while `:stage` and `:trivial_answer` inspect
  `state.pending_prompt`.
  """
  def describe(state, p, snapshot) do
    choice =
      if p.kind in [:declare_attackers, :declare_blockers] do
        {:combat_assign, Preme.Combat.Offer.new(state, p.kind, p.player_id, snapshot)}
      else
        spec(p.kind, p.options)
      end

    Map.merge(p, %{
      stage: stage(state.pending_prompt),
      trivial_answer: trivial_answer(state.pending_prompt),
      choice_spec: choice
    })
  end

  # Classify prompt lifecycle stage; explicit payment/SBA/combat checks precede
  # the generic cancellable-announcement vs. resolution fallback.
  defp stage(%{kind: k})
       when k in [:choose_starting_player, :mulligan_decision, :mulligan_bottom, :opening_hand],
       do: :pregame

  defp stage(%{kind: k}) when k in [:pay_cost_objects, :pay_mana, :pay_optional_cost],
    do: :payment

  defp stage(%{kind: :legend_rule}), do: :sba
  defp stage(%{continuation: {Preme.Combat, _, _}}), do: :combat

  defp stage(p),
    do: if(Prompt.Announcement.announcement?(p), do: :announcement, else: :resolution)

  # Single-choice prompt kinds mapped to `{options_key, entry_role}`.
  @one %{
    choose_starting_player: {:players, :player},
    choose_player: {:players, :player},
    choose_option: {:options, :option},
    mulligan_decision: {:choices, :option},
    choose_pile: {:piles, :pile},
    choose_mana: {:allowed, :mana},
    choose_attach: {:legal_targets, :target},
    choose_hybrid: {:alternatives, :cost},
    legend_rule: {:candidates, :object},
    choose_cast_plan: {:plans, :plan},
    choose_play_permission: {:permissions, :permission},
    choose_replacement: {:candidates, :replacement},
    choose_additional_cost: {:choices, :cost}
  }

  defp spec(:pay_optional_cost, %{has_x?: true} = o) do
    {:optional_amount,
     %{
       decline_values: [false, :decline],
       default_decline: false,
       min: o[:min] || 0,
       max: o[:max],
       zero_distinct_from_decline?: true,
       mana_cost: o[:mana_cost] || %{},
       life_cost: o[:life_cost] || 0,
       non_mana_payable?: Map.get(o, :non_mana_payable?, true),
       pay_formats: [:pay_x, :auto_pay_x],
       auto_policies: [:auto, :lands_only],
       attempt_action: :auto_pay_optional_x,
       attempt_policies: [:auto, :lands_only, :all_sources]
     }}
  end

  defp spec(k, _) when k in [:confirm_may, :choose_buyback, :choose_kicker, :pay_optional_cost],
    do: {:boolean, %{true_value: true, false_value: false, default_decline: false}}

  defp spec(k, o) when k in [:choose_x, :choose_squad],
    do: {:integer_range, %{min: o[:min] || 0, max: o[:max]}}

  defp spec(:choose_color, o),
    do: one(o[:colors] || o[:allowed] || Preme.ManaTypes.colors(), :color)

  defp spec(:choose_mana, %{any_combination?: true, allowed: xs, amount: n}),
    do: subset(xs, :mana, n, n, true, true)

  defp spec(k, o) when is_map_key(@one, k) do
    {key, role} = @one[k]
    one(o[key] || [], role)
  end

  defp spec(:choose_cast_from_exile, o),
    do: one([:done | Enum.map(o.cards, &{:cast, id(&1)})], :cast)

  defp spec(:choose_modes, o),
    do: subset(o.legal_modes, :mode, o.min, o.max, true, o[:allow_repeat?] || false)

  defp spec(:choose_targets, o),
    do: subset(o.legal_targets, :target, o.min_targets, o.max_targets, true, false)

  defp spec(k, o) when k in [:order_graveyard_cards, :order_library_cards, :order_triggers] do
    xs = o[:trigger_ids] || o[:cards]

    subset(
      xs,
      if(k == :order_triggers, do: :trigger, else: :object),
      length(xs),
      length(xs),
      true,
      false
    )
  end

  defp spec(:pay_cost_objects, %{mode: :min_total_power} = o), do: custom(:pay_cost_objects, o)

  defp spec(k, o)
       when k in [
              :choose_objects,
              :search_library,
              :pay_cost_objects,
              :discard,
              :sacrifice_objects,
              :cleanup_discard,
              :mulligan_bottom,
              :opening_hand,
              :proliferate
            ] do
    xs = o[:candidates] || o[:cards] || o[:hand] || []
    min = if o[:optional?], do: 0, else: o[:min] || o[:count] || 0
    role = if k == :proliferate, do: :recipient, else: :object

    subset(
      xs,
      role,
      min,
      o[:max] || o[:count] || length(xs),
      k in [:mulligan_bottom, :opening_hand, :choose_objects, :search_library],
      false
    )
  end

  defp spec(k, o) when k in [:scry, :surveil, :separate_piles] do
    buckets =
      case k do
        :scry -> [:top, :bottom]
        :surveil -> [:top, :graveyard]
        :separate_piles -> [:face_up, :face_down]
      end

    {:partition,
     %{items: Enum.map(o.cards, &id/1), buckets: buckets, key_map: Map.new(buckets, &{&1, &1})}}
  end

  defp spec(k, o), do: custom(k, o)
  defp custom(k, o), do: {:custom, %{kind: k, options: o}}

  defp one(xs, role), do: {:one_of, Enum.map(xs, &entry(&1, role))}

  defp subset(xs, role, min, max, ordered, repeat),
    do:
      {:subset,
       %{
         candidates: Enum.map(xs, &entry(&1, role)),
         min: min,
         max: max,
         ordered?: ordered,
         allow_repeat?: repeat
       }}

  # Extract the answer token expected by the continuation from a projected option entry.
  defp id(%{object_id: oid}), do: oid
  defp id(%{index: i}) when is_integer(i), do: i
  defp id(%{id: id}), do: id
  defp id(x), do: x

  # Normalize a projected option into a uniform choice entry carrying typed references.
  defp entry(x, role) do
    value = id(x)

    {entry_role, oid, pid} =
      case value do
        {key, id} when key in [:object, :cast] ->
          {if(role == :recipient, do: :object, else: role), id, nil}

        {:player, id} ->
          {if(role == :recipient, do: :player, else: role), nil, id}

        _ when role == :player ->
          {:player, nil, value}

        _ when role == :object ->
          {:object, value, nil}

        _ ->
          {role, nil, nil}
      end

    %{
      value: value,
      role: entry_role,
      object_id: oid,
      player_id: pid,
      ability_ref: if(entry_role in [:mode, :trigger], do: value),
      cost: if(is_map(x), do: x[:cost] || x[:mana_cost] || x[:mana_value])
    }
  end
end
