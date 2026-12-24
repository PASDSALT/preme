defmodule Preme.Oracle.Checks do
  @moduledoc """
  Oracle-wide verification checks executed on every scenario by
  `Preme.Oracle.StepExecutor`:

    1. Legal-step inclusion (`assert_legal_listed/4`, `assert_legal_listed_in/5`):
       every normal `play_land`, `cast`, `activate`, and `special` step must be
       listed by `Preme.Engine.legal_actions/2` for the acting player immediately
       before execution (with exact `play_land` / `cast` / `special` opts and
       exact `:activate_ability` vs `:activate_mana_ability` tags).
    2. Bare-illegal-step exclusion (`assert_bare_illegal_unlisted/6`,
       `bare_illegal_step?/3`): every `illegal` `play_land`, `cast`, `activate`,
       or `special` step with no `choices` and no extra keys beyond the action
       itself must NOT be listed by `Preme.Engine.legal_actions/2`.
    3. Lands-only auto-payment verification (`verify_lands_only_payment_events/3`):
       for omitted-`pay` steps answered via `{:auto_pay, :lands_only}` or
       `{:auto_pay_x, _, :lands_only}`, only `:land` permanents may be tapped for
       mana before spending, with no non-land taps, zone moves, destruction,
       discards, counter removals, life changes, or damage.
    4. State and transition invariants (`check_transition/4`,
       `check_state_invariants/2`): per-viewer projection visibility and redaction
       (CR 400.6 `entering_battlefield`, CR 401.2 `library.top`, stack abilities,
       combat, and non-acting prompts), prompt `cancellable?` behavioral soundness,
       `:choose_targets` behavioral bounds soundness, retarget `kept_division`
       cross-checks (CR 115.7f, CR 601.2d), and plain-data validation via
       `Preme.Oracle.PlainDataCheck`.
    5. Mechanical per-viewer event leak checks (`check_events_no_leak/4`,
       `check_filtered_events_no_leak/5`): for every player in `turn_order` plus
       `:spectator`, `Preme.Projection.filter_events/4` must satisfy L1 (no
       structs or forbidden internal keys), L2/L2b (only authorized `object_id`s,
       with role-specific before/after visibility for `previous_object_id` and
       `new_object_id`), L3 (exact event count/type alignment, hidden-identity
       redaction, and exact `stack_object_id` on `:activate_ability`,
       `:trigger_stacked`, `:resolve_ability`, and `:counter_stack_object`),
       L4 (chronological per-event card/object name authorization), L5 (complete
       `:move_zone` links), and plain-data validation.

  Visibility rules are implemented directly from CR 400.2, 400.6, 401.2, 402.3,
  406.3, 602.2a, 603.3, and 701.20 without reusing `Preme.Projection.Events`.
  """

  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.Events
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Projection
  alias Preme.RuleEffects

  @viewers [:alice, :bob, :spectator]

  @forbidden_keys MapSet.new([
                    :entity_id,
                    :source_entity_id,
                    :from_entity_id,
                    :aura_entity_id,
                    :entity_ids,
                    :lki_snapshot,
                    :stack_data,
                    :definition_id,
                    :continuation
                  ])

  @object_id_keys MapSet.new([
                    :object_id,
                    :previous_object_id,
                    :new_object_id,
                    :source_object_id,
                    :stack_object_id,
                    :from_object_id,
                    :source_id,
                    :target_id,
                    :previous_target_id,
                    :attached_to,
                    :attacker_id,
                    :blocker_id,
                    "object_id",
                    "previous_object_id",
                    "new_object_id",
                    "source_object_id",
                    "stack_object_id",
                    "from_object_id",
                    "source_id",
                    "target_id"
                  ])

  @prev_object_id_keys MapSet.new([:previous_object_id, "previous_object_id"])
  @new_object_id_keys MapSet.new([:new_object_id, "new_object_id"])

  @object_id_list_keys MapSet.new([
                         :object_ids,
                         :card_ids,
                         :top,
                         :bottom,
                         :graveyard,
                         :face_down,
                         :face_up,
                         :blocked_by,
                         :blocking,
                         "object_ids",
                         "card_ids"
                       ])

  @name_keys MapSet.new([
               :name,
               :source_name,
               :card_name,
               :emblem_name,
               :token_name,
               "name",
               "source_name",
               "card_name",
               "emblem_name",
               "token_name"
             ])

  @non_name_string_keys MapSet.new([:kind, :reason, :ability_id, :message])

  @cast_extra_keys ~w(targets divide x mode kicked squad pay extra convoke improvise delve)
  @activate_extra_keys ~w(targets divide x mana pay sacrifice tap discard)
  @special_extra_keys ~w(pay x)
  @valid_cast_opt_keys MapSet.new([:using, :with, :as, :face])
  @valid_cast_as_types [:artifact, :battle, :creature, :enchantment, :planeswalker]
  @deferred_spend_prompt_kinds [
    :pay_optional_cost,
    :pay_cost_objects,
    :remove_counters,
    :choose_mana
  ]
  @hidden_library_event_types [
    :scry_completed,
    :surveil_completed,
    :library_bottom_put,
    :library_top_put
  ]
  @hidden_library_leak_keys [:card, :cards, :object_id, :object_ids]

  # --- Legal Actions Agreement ---

  @doc """
  Asserts that a normal `play_land`, `cast`, `activate`, or `special` step is
  listed by `Preme.Engine.legal_actions/2` for `pid` on `state` and that the
  returned action list passes `Preme.Oracle.PlainDataCheck.check_legal_actions/2`.
  """
  @spec assert_legal_listed(term(), atom(), String.t(), map()) :: :ok | {:fail, String.t()}
  def assert_legal_listed(state, pid, kind, match_info) do
    actions = Engine.legal_actions(state, pid)

    with :ok <- PlainDataCheck.check_legal_actions(actions, pid) do
      assert_legal_listed_in(actions, state, pid, kind, match_info)
    end
  end

  @doc """
  Asserts that `kind`/`match_info` is strictly listed inside `actions` for `pid`
  on `state`.

  Exposed so callers and unit tests can validate strict legal-action matching
  against a precomputed action list.
  """
  @spec assert_legal_listed_in([term()], term(), atom(), String.t(), map()) ::
          :ok | {:fail, String.t()}
  def assert_legal_listed_in(actions, state, pid, kind, match_info) do
    omni = Projection.omniscient(state)

    if action_listed_strict?(actions, state, omni, pid, kind, match_info) do
      :ok
    else
      {:fail,
       "oracle check failed: legal #{kind} for #{pid} (#{inspect(match_info)}) was not listed by Engine.legal_actions/2; got #{inspect(actions)}"}
    end
  end

  @doc """
  Asserts that a bare `illegal` `play_land`, `cast`, `activate`, or `special`
  step (no `choices` and no extra keys beyond the action itself) is NOT listed
  by `Preme.Engine.legal_actions/2` for `pid` on `state`.

  Non-bare illegal steps (which may fail only because of choices, targets, or
  payment options) return `:ok` without failing on legal-action listing.
  """
  @spec assert_bare_illegal_unlisted(term(), atom(), String.t(), map(), term(), map() | nil) ::
          :ok | {:fail, String.t()}
  def assert_bare_illegal_unlisted(state, pid, kind, match_info, raw_spec, step_choices) do
    if bare_illegal_step?(kind, raw_spec, step_choices) do
      check_bare_illegal_actions(state, pid, kind, match_info)
    else
      :ok
    end
  end

  defp check_bare_illegal_actions(state, pid, kind, match_info) do
    actions = Engine.legal_actions(state, pid)

    with :ok <- PlainDataCheck.check_legal_actions(actions, pid) do
      if action_listed_any?(actions, kind, match_info) do
        {:fail,
         "oracle check failed: bare illegal #{kind} for #{pid} (#{inspect(match_info)}) was listed by Engine.legal_actions/2"}
      else
        :ok
      end
    end
  end

  @doc """
  Returns `true` if the given `illegal` step (`"play_land"`, `"cast"`,
  `"activate"`, or `"special"`) names nothing beyond the action itself (no
  `choices` and no extra option/cost keys).
  """
  @spec bare_illegal_step?(String.t(), term(), map() | nil) :: boolean()
  def bare_illegal_step?(kind, raw_spec, step_choices) do
    no_choices? = is_nil(step_choices) or step_choices == %{}

    no_choices? and
      case kind do
        "play_land" ->
          true

        "cast" when is_map(raw_spec) ->
          not Enum.any?(@cast_extra_keys, &Map.has_key?(raw_spec, &1))

        "activate" when is_map(raw_spec) ->
          not Enum.any?(@activate_extra_keys, &Map.has_key?(raw_spec, &1))

        "special" when is_map(raw_spec) ->
          not Enum.any?(@special_extra_keys, &Map.has_key?(raw_spec, &1))

        _ ->
          false
      end
  end

  defp action_listed_strict?(actions, state, omni, pid, "play_land", %{oid: oid} = info) do
    with_oid = Map.get(info, :with)
    face = Map.get(info, :face, 1)
    obj = Map.get(omni.objects, oid)

    if face == 2 do
      play_land_face2_listed?(actions, state, omni, pid, oid, with_oid, obj)
    else
      play_land_face1_listed?(actions, state, omni, pid, oid, with_oid, obj)
    end
  end

  defp action_listed_strict?(
         actions,
         state,
         omni,
         pid,
         "cast",
         %{oid: oid} = info
       ) do
    Enum.any?(actions, fn
      {:cast_spell, ^oid, opts} when is_map(opts) ->
        cast_opts_match_strict?(state, omni, pid, oid, opts, info)

      _ ->
        false
    end)
  end

  # When a special-action step omits `:using`, require a single unambiguous match so
  # multi-method special actions on the same object must specify `:using` explicitly.
  defp action_listed_strict?(
         actions,
         _state,
         _omni,
         _pid,
         "special",
         %{oid: oid, action: action} = info
       ) do
    req_using = Map.get(info, :using)
    matching = Enum.filter(actions, &match?({:special_action, ^oid, ^action, _}, &1))

    case {req_using, matching} do
      {nil, [{:special_action, ^oid, ^action, _opts}]} ->
        true

      {nil, _} ->
        false

      {u, list} ->
        Enum.any?(list, &match?({:special_action, ^oid, ^action, %{using: ^u}}, &1))
    end
  end

  defp action_listed_strict?(
         actions,
         _state,
         omni,
         _pid,
         "activate",
         %{oid: oid, ab_id: ab_id} = info
       ) do
    case resolve_is_mana_ability(omni, oid, ab_id, info) do
      true -> Enum.any?(actions, &(&1 == {:activate_mana_ability, oid, ab_id}))
      false -> Enum.any?(actions, &(&1 == {:activate_ability, oid, ab_id}))
      nil -> false
    end
  end

  defp play_land_face2_listed?(actions, _state, _omni, _pid, oid, with_oid, _obj)
       when is_integer(with_oid) do
    Enum.any?(actions, &(&1 == {:play_land, oid, %{with: with_oid, face: 2}}))
  end

  defp play_land_face2_listed?(actions, _state, _omni, pid, oid, _with_oid, %{
         zone_key: {:hand, pid}
       }) do
    Enum.any?(actions, &(&1 == {:play_land, oid, %{face: 2}}))
  end

  defp play_land_face2_listed?(actions, state, omni, pid, oid, _with_oid, _obj) do
    Enum.any?(actions, fn
      {:play_land, ^oid, %{face: 2} = opts} ->
        play_land_with_opt_valid?(state, omni, pid, oid, opts)

      _ ->
        false
    end)
  end

  defp play_land_face1_listed?(actions, _state, _omni, _pid, oid, with_oid, _obj)
       when is_integer(with_oid) do
    Enum.any?(actions, &(&1 == {:play_land, oid, %{with: with_oid}}))
  end

  defp play_land_face1_listed?(actions, _state, _omni, pid, oid, _with_oid, %{
         zone_key: {:hand, pid}
       }) do
    Enum.any?(actions, &(&1 == {:play_land, oid}))
  end

  defp play_land_face1_listed?(actions, state, omni, pid, oid, _with_oid, _obj) do
    Enum.any?(actions, fn
      {:play_land, ^oid} ->
        true

      {:play_land, ^oid, %{with: src_oid} = opts}
      when map_size(opts) == 1 and is_integer(src_oid) ->
        play_land_with_opt_valid?(state, omni, pid, oid, opts)

      _ ->
        false
    end)
  end

  defp play_land_with_opt_valid?(state, omni, pid, oid, opts) do
    case Map.get(opts, :with) do
      nil ->
        true

      src_oid when is_integer(src_oid) ->
        known_source_oid?(omni, src_oid) and
          not match?({:error, _}, Engine.handle_action(state, pid, {:play_land, oid, opts}))

      _ ->
        false
    end
  end

  defp cast_opts_match_strict?(
         state,
         omni,
         pid,
         oid,
         opts,
         %{
           using: using,
           with: with_oid,
           as: as_type
         } = info
       ) do
    face = Map.get(info, :face, 1)

    cast_opts_shape_matches?(opts, omni, using, with_oid, as_type, face) and
      cast_opts_engine_ok?(state, pid, oid, opts, with_oid, as_type)
  end

  defp cast_opts_shape_matches?(opts, omni, using, with_oid, as_type, face) do
    Enum.all?(Map.keys(opts), &MapSet.member?(@valid_cast_opt_keys, &1)) and
      opts[:using] == using and
      Map.get(opts, :face, 1) == face and
      cast_with_matches?(opts, with_oid, omni) and
      cast_as_matches?(opts, as_type)
  end

  defp cast_opts_engine_ok?(state, pid, oid, opts, with_oid, as_type) do
    needs_check? =
      (is_nil(with_oid) and Map.has_key?(opts, :with)) or
        (is_nil(as_type) and Map.has_key?(opts, :as))

    not needs_check? or
      not match?({:error, _}, Engine.handle_action(state, pid, {:cast_spell, oid, opts}))
  end

  defp cast_with_matches?(opts, nil, omni) do
    case Map.fetch(opts, :with) do
      :error -> true
      {:ok, src_oid} -> is_integer(src_oid) and known_source_oid?(omni, src_oid)
    end
  end

  defp cast_with_matches?(opts, req_oid, _omni), do: Map.get(opts, :with) == req_oid

  defp cast_as_matches?(opts, nil) do
    case Map.fetch(opts, :as) do
      :error -> true
      {:ok, ptype} -> ptype in @valid_cast_as_types
    end
  end

  defp cast_as_matches?(opts, req_as), do: Map.get(opts, :as) == req_as

  defp known_source_oid?(omni, src_oid) do
    Map.has_key?(omni.objects, src_oid) or Map.has_key?(Map.get(omni, :lki, %{}), src_oid)
  end

  defp resolve_is_mana_ability(_omni, _oid, _ab_id, %{mana_ability?: flag})
       when is_boolean(flag),
       do: flag

  defp resolve_is_mana_ability(omni, oid, ab_id, _info) do
    case Map.get(omni.objects, oid) do
      %{abilities: abilities} when is_list(abilities) ->
        case Enum.find(abilities, &(Map.get(&1, :id) == ab_id)) do
          nil -> nil
          ab -> Characteristics.mana_ability?(ab)
        end

      _ ->
        nil
    end
  end

  defp action_listed_any?(actions, "play_land", %{oid: oid} = info) do
    with_oid = Map.get(info, :with)
    face = Map.get(info, :face, 1)

    Enum.any?(actions, fn
      {:play_land, ^oid} ->
        face == 1 and is_nil(with_oid)

      {:play_land, ^oid, opts} when is_map(opts) ->
        Map.get(opts, :face, 1) == face and (is_nil(with_oid) or opts[:with] == with_oid)

      _ ->
        false
    end)
  end

  defp action_listed_any?(
         actions,
         "cast",
         %{oid: oid, using: using, with: with_oid, as: as_type} = info
       ) do
    face = Map.get(info, :face, 1)

    Enum.any?(actions, fn
      {:cast_spell, ^oid, opts} when is_map(opts) ->
        opts[:using] == using and
          Map.get(opts, :face, 1) == face and
          (is_nil(with_oid) or Map.get(opts, :with) == with_oid) and
          (is_nil(as_type) or Map.get(opts, :as) == as_type)

      _ ->
        false
    end)
  end

  # A step that names no cost claims that the action can't be taken at all, so any way
  # to take it counts as listed.
  defp action_listed_any?(actions, "special", %{oid: oid, action: action} = info) do
    req_using = Map.get(info, :using)

    Enum.any?(actions, fn
      {:special_action, ^oid, ^action, _opts} when is_nil(req_using) -> true
      {:special_action, ^oid, ^action, %{using: ^req_using}} -> true
      {:special_action, ^oid, :turn_face_up, opts} when action == :turn_face_up -> opts == %{}
      _ -> false
    end)
  end

  defp action_listed_any?(actions, "activate", %{oid: oid, ab_id: ab_id}) do
    Enum.any?(actions, fn
      {:activate_ability, ^oid, ^ab_id} -> true
      {:activate_mana_ability, ^oid, ^ab_id} -> true
      _ -> false
    end)
  end

  # --- Lands-Only Auto-Payment Event Verification ---

  @doc """
  Verifies that an engine response to `{:auto_pay, :lands_only}` or
  `{:auto_pay_x, _, :lands_only}` tapped only `:land` permanents for mana and
  did not activate non-mana abilities, tap non-lands, move/sacrifice/destroy
  objects, discard cards, remove counters, change life, or deal damage before
  spending mana.
  """
  @spec verify_lands_only_payment_events(term(), atom(), term()) :: :ok | {:fail, String.t()}
  def verify_lands_only_payment_events(before_state, pid, {:ok, _next_state, evs})
      when is_list(evs) do
    check_lands_only_events(before_state, pid, evs, false)
  end

  def verify_lands_only_payment_events(
        before_state,
        pid,
        {:awaiting_input, _next_pid, next_prompt, _next_state, evs}
      )
      when is_list(evs) do
    deferred_spend? =
      match?(%{kind: kind} when kind in @deferred_spend_prompt_kinds, next_prompt)

    check_lands_only_events(before_state, pid, evs, deferred_spend?)
  end

  def verify_lands_only_payment_events(_before_state, _pid, _other), do: :ok

  defp check_lands_only_events(before_state, pid, evs, deferred_spend?) do
    before_view = Projection.omniscient(before_state)
    payment_evs = payment_events(evs, pid, deferred_spend?, before_state.pending_prompt)
    validate_payment_prefix_events(before_view, payment_evs)
  end

  # Mana-filtering abilities can spend mana before producing it (CR 602.2b). If the
  # next prompt defers payment and mana events followed that spend, inspect the full
  # event window.
  defp payment_events(events, pid, deferred?, prompt) do
    {after_spend, through_spend} =
      events
      |> Enum.reverse()
      |> Enum.split_while(&(not match?(%Events.SpendMana{player_id: ^pid}, &1)))

    cond do
      deferred? and (through_spend == [] or Enum.any?(after_spend, &mana_event?(&1, pid))) ->
        events

      through_spend == [] ->
        after_spend |> Enum.drop_while(&(not mana_event?(&1, pid))) |> Enum.reverse()

      true ->
        [_spend | before_spend] = through_spend
        before_spend |> drop_action_taps(prompt) |> Enum.reverse()
    end
  end

  defp mana_event?(%Events.ActivateAbility{player_id: pid, stack_object_id: nil}, pid), do: true
  defp mana_event?(%Events.AddMana{player_id: pid}, pid), do: true
  defp mana_event?(_, _), do: false

  # Stack commits an activated ability's own tap costs immediately before
  # spending. Preserve effects between the last AddMana and those costs.
  defp drop_action_taps(reversed, prompt) do
    if is_nil(prompt) or match?(%{options: %{source_object_id: _}}, prompt) do
      Enum.drop_while(reversed, fn
        %Events.TapPermanent{} -> true
        %Events.TriggerQueued{} -> true
        _ -> false
      end)
    else
      reversed
    end
  end

  defp validate_payment_prefix_events(before_view, payment_evs) do
    Enum.reduce_while(payment_evs, :ok, fn ev, :ok ->
      case check_single_payment_event(before_view, ev) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp check_single_payment_event(
         before_view,
         %Events.ActivateAbility{source_object_id: src_oid, stack_object_id: nil}
       ) do
    if land_object?(before_view, src_oid) do
      :ok
    else
      {:fail, "lands_only payment violation: activated non-land mana source #{inspect(src_oid)}"}
    end
  end

  defp check_single_payment_event(_before_view, %Events.ActivateAbility{stack_object_id: s_oid})
       when not is_nil(s_oid) do
    {:fail, "lands_only payment violation: activated non-mana ability on stack #{inspect(s_oid)}"}
  end

  defp check_single_payment_event(before_view, %Events.TapPermanent{object_id: oid}) do
    if land_object?(before_view, oid) do
      :ok
    else
      {:fail, "lands_only payment violation: tapped non-land permanent #{inspect(oid)}"}
    end
  end

  defp check_single_payment_event(_before_view, %Events.MoveZone{object_id: oid, to: to}) do
    {:fail,
     "lands_only payment violation: moved/sacrificed object #{inspect(oid)} to #{inspect(to)}"}
  end

  defp check_single_payment_event(_before_view, %Events.DestroyPermanent{object_id: oid}) do
    {:fail, "lands_only payment violation: destroyed object #{inspect(oid)}"}
  end

  defp check_single_payment_event(_before_view, %Events.DiscardCard{object_id: oid}) do
    {:fail, "lands_only payment violation: discarded card #{inspect(oid)}"}
  end

  defp check_single_payment_event(_before_view, %Events.RemoveCounter{object_id: oid, kind: kind}) do
    {:fail, "lands_only payment violation: removed #{inspect(kind)} counter from #{inspect(oid)}"}
  end

  defp check_single_payment_event(_before_view, %Events.LifeChange{delta: delta}) do
    {:fail, "lands_only payment violation: changed life by #{inspect(delta)}"}
  end

  defp check_single_payment_event(_before_view, %Events.DealDamage{amount: amt}) do
    {:fail, "lands_only payment violation: dealt #{inspect(amt)} damage"}
  end

  defp check_single_payment_event(_before_view, _ev), do: :ok

  defp land_object?(view, oid) when is_integer(oid) do
    case Map.get(view.objects, oid) do
      %{types: types} when is_list(types) -> :land in types
      _ -> false
    end
  end

  defp land_object?(_view, _oid), do: false

  # --- State and Transition Invariants ---

  @non_acting_prompt_keys [:kind, :source, :waiting_for]

  @doc """
  Runs all transition-level oracle checks on `before_state -> after_state`:

  - State invariants on `after_state` (per-viewer projection visibility and
    redaction, prompt `cancellable?` soundness, `:choose_targets` behavioral
    bounds, retarget `kept_division` cross-checks, and plain-data validation of
    projections and legal actions).
  - Mechanical per-viewer event leak checks (L1, L2/L2b, L3, L4, L5, exact
    `stack_object_id` on stack events, and plain-data validation) whenever
    `raw_events` is non-empty.

  Accepts an optional precomputed omniscient projection `after_omni` to avoid
  recomputing it. Returns `:ok` or `{:fail, reason}`.
  """
  @spec check_transition(term(), term(), [Events.event()], map() | nil) ::
          :ok | {:fail, String.t()}
  def check_transition(before_state, after_state, raw_events, after_omni \\ nil)
      when is_list(raw_events) do
    omni = after_omni || Projection.omniscient(after_state)
    after_rules = Characteristics.rule_effects(after_state)

    with :ok <- check_state_invariants_with_rules(after_state, omni, after_rules) do
      if raw_events == [] do
        :ok
      else
        check_events_no_leak_with_rules(before_state, after_state, raw_events, omni, after_rules)
      end
    end
  end

  @doc """
  Runs all single-state oracle invariants on `state`:

  - Per-viewer projection visibility and redaction (including CR 400.6
    `entering_battlefield`, CR 401.2 `library.top`, stack abilities, combat, and
    non-acting prompt redaction).
  - Prompt `cancellable?` behavioral soundness via `Preme.Engine.handle_action/3`.
  - `:choose_targets` raw/projected bounds agreement and behavioral acceptance
    and rejection probes via `Preme.Engine.handle_action/3`.
  - Plain-data validation of every viewer's projection and every player's
    `Preme.Engine.legal_actions/2` via `Preme.Oracle.PlainDataCheck`.
  - Retarget prompt `kept_division` cross-check against `stack_data`
    (CR 115.7f, CR 601.2d).

  Accepts an optional precomputed omniscient projection `omni`. Returns `:ok` or
  `{:fail, reason}`.
  """
  @spec check_state_invariants(term(), map() | nil) :: :ok | {:fail, String.t()}
  def check_state_invariants(state, omni \\ nil) do
    omni = omni || Projection.omniscient(state)
    rules = Characteristics.rule_effects(state)
    check_state_invariants_with_rules(state, omni, rules)
  end

  defp check_state_invariants_with_rules(state, omni, rules) do
    viewers = viewers_for(omni)
    projs = Map.new(viewers, &{&1, Projection.for_player(state, &1)})

    with :ok <- check_projection_invariants(omni, projs, rules, viewers),
         :ok <- check_prompt_cancellable(state, omni, projs),
         :ok <- check_choose_targets_bounds(state, omni, projs),
         :ok <- check_projections_plain_data(projs, viewers),
         :ok <- check_retarget_kept_divisions(state, omni, projs) do
      check_legal_actions_plain_data(state, omni)
    end
  end

  defp viewers_for(%{turn_order: [_ | _] = players}), do: players ++ [:spectator]
  defp viewers_for(_omni), do: @viewers

  # --- Projection Visibility, Redaction & Retarget Cross-Checks ---

  defp check_projection_invariants(omni, projs, rules, viewers) do
    Enum.reduce_while(viewers, :ok, fn viewer, :ok ->
      proj = Map.fetch!(projs, viewer)

      case check_viewer_projection_visibility(omni, proj, viewer, rules) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp check_projections_plain_data(projs, viewers) do
    Enum.reduce_while(viewers, :ok, fn viewer, :ok ->
      proj = Map.fetch!(projs, viewer)

      case PlainDataCheck.check_projection(proj, viewer) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  # Independently cross-check projected retarget slots and `kept_division` against
  # the copy's or target stack object's `stack_data.target_specs`, `targets`,
  # `divisions`, and resolved `divide` totals (CR 601.2d / CR 115.7f).
  defp check_retarget_kept_divisions(
         state,
         %{pending_prompt: %{kind: kind, player_id: pid} = raw_pr} = omni,
         projs
       )
       when kind in [:choose_new_targets, :retarget_stack_object] do
    sd = raw_retarget_stack_data(raw_pr, omni)
    divisions = Map.get(sd, :divisions) || %{}
    expected_slots = expected_retarget_slots_from_stack_data(sd)
    proj_acting = Map.get(projs, pid) || Projection.for_player(state, pid)
    slots = get_in(proj_acting, [:pending_prompt, :options, :slots]) || []

    with :ok <- check_retarget_slots_match_stack_data(kind, slots, expected_slots) do
      check_all_retarget_kept_divisions(kind, slots, expected_slots, divisions, sd)
    end
  end

  defp check_retarget_kept_divisions(_state, _omni, _projs), do: :ok

  defp check_all_retarget_kept_divisions(kind, slots, expected_slots, divisions, sd) do
    slots
    |> Enum.zip(expected_slots)
    |> Enum.reduce_while(:ok, fn {slot, {_sid, _refs, raw_spec}}, :ok ->
      case check_one_retarget_kept_division(kind, slot, divisions, raw_spec, sd) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp expected_retarget_slots_from_stack_data(sd) do
    sd_targets = Map.get(sd, :targets) || %{}
    sd_specs = sd |> Map.get(:target_specs, []) |> List.wrap()

    Enum.flat_map(sd_specs, fn spec ->
      case Map.get(sd_targets, spec.id, []) do
        refs when is_list(refs) and refs != [] -> [{spec.id, refs, spec}]
        _ -> []
      end
    end)
  end

  defp check_retarget_slots_match_stack_data(kind, _slots, []) do
    {:fail,
     "retarget kept_division check (5) failed on #{kind}: stack object has no active target slots"}
  end

  defp check_retarget_slots_match_stack_data(kind, slots, expected_slots) do
    actual_pairs = Enum.map(slots, &{Map.get(&1, :slot_id), Map.get(&1, :current)})
    expected_pairs = Enum.map(expected_slots, fn {sid, refs, _spec} -> {sid, refs} end)

    if actual_pairs == expected_pairs do
      :ok
    else
      {:fail,
       "retarget kept_division check (5) failed on #{kind}: projected slots #{inspect(actual_pairs)} do not match stack_data targets #{inspect(expected_pairs)}"}
    end
  end

  defp check_one_retarget_kept_division(kind, slot, divisions, raw_spec, sd) do
    slot_div = Map.get(divisions, slot.slot_id)
    div_mode = resolve_retarget_divide_mode(raw_spec, sd)

    case expected_retarget_kept_division(slot_div, slot.current, div_mode) do
      {:ok, expected} ->
        if Map.get(slot, :kept_division) == expected do
          :ok
        else
          {:fail,
           "retarget kept_division check (5) failed on #{kind} slot #{inspect(slot.slot_id)}: expected #{inspect(expected)}, got #{inspect(Map.get(slot, :kept_division))}"}
        end

      {:error, reason} ->
        {:fail,
         "retarget kept_division check (5) failed on #{kind} slot #{inspect(slot.slot_id)}: #{reason}"}
    end
  end

  defp resolve_retarget_divide_mode(%{divide: nil}, _sd), do: :undivided

  defp resolve_retarget_divide_mode(%{divide: n}, _sd) when is_integer(n) and n > 0,
    do: {:divided, n}

  defp resolve_retarget_divide_mode(%{divide: :x}, sd) do
    case Map.get(sd, :x_value) do
      n when is_integer(n) and n > 0 ->
        {:divided, n}

      other ->
        {:error, "divided :x target spec has non-positive stack_data.x_value #{inspect(other)}"}
    end
  end

  defp resolve_retarget_divide_mode(%{divide: other}, _sd),
    do: {:error, "unsupported target spec divide #{inspect(other)}"}

  defp expected_retarget_kept_division(_slot_div, _current, {:error, reason}),
    do: {:error, reason}

  defp expected_retarget_kept_division(slot_div, _current, :undivided)
       when is_map(slot_div) and map_size(slot_div) > 0 do
    {:error,
     "undivided target spec has unexpected stack_data.divisions entry #{inspect(slot_div)}"}
  end

  defp expected_retarget_kept_division(_slot_div, _current, :undivided), do: {:ok, nil}

  defp expected_retarget_kept_division(slot_div, current, {:divided, expected_total})
       when is_map(slot_div) and map_size(slot_div) > 0 and is_list(current) and current != [] do
    shares = Enum.map(current, &Map.get(slot_div, &1))

    cond do
      not Enum.all?(shares, &(is_integer(&1) and &1 > 0)) ->
        {:error,
         "stack_data.divisions entry is incomplete or non-positive for current #{inspect(current)} (got #{inspect(shares)})"}

      Enum.sum(shares) != expected_total ->
        {:error,
         "stack_data.divisions shares #{inspect(shares)} sum to #{Enum.sum(shares)}, expected divide total #{expected_total}"}

      true ->
        {:ok, shares}
    end
  end

  defp expected_retarget_kept_division(_slot_div, _current, {:divided, _total}) do
    {:error, "divided target spec is missing stack_data.divisions entry"}
  end

  defp raw_retarget_stack_data(
         %{continuation: {_, :handle_new_targets, %{copy: %{stack_data: %{} = sd}}}},
         _omni
       ),
       do: sd

  defp raw_retarget_stack_data(
         %{continuation: {_, :handle_retarget_stack_object, %{target_stack_oid: stack_oid}}},
         %{objects: objects}
       )
       when is_integer(stack_oid) do
    case Map.get(objects, stack_oid) do
      %{stack_data: %{} = sd} -> sd
      _ -> %{}
    end
  end

  defp raw_retarget_stack_data(_raw_pr, _omni), do: %{}

  defp check_legal_actions_plain_data(state, omni) do
    Enum.reduce_while(omni.turn_order, :ok, fn pid, :ok ->
      actions = Engine.legal_actions(state, pid)

      case PlainDataCheck.check_legal_actions(actions, pid) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  # Runs projection visibility checks and plain-data validation for a single viewer;
  # exposed for direct unit testing.
  @doc false
  @spec check_viewer_projection(map(), map(), atom(), RuleEffects.t() | nil) ::
          :ok | {:fail, String.t()}
  def check_viewer_projection(omni, proj, viewer, rules \\ nil) do
    with :ok <- check_viewer_projection_visibility(omni, proj, viewer, rules) do
      PlainDataCheck.check_projection(proj, viewer)
    end
  end

  defp check_viewer_projection_visibility(omni, proj, viewer, rules) do
    entering_bf = entering_battlefield_oids_from_prompt(omni.pending_prompt, omni.objects)
    live_visible = collect_live_visible_oids(omni, viewer, entering_bf, rules)

    with :ok <- check_entering_battlefield_visible_to(omni, entering_bf),
         :ok <- check_entering_battlefield_projection(proj, entering_bf, live_visible, viewer),
         :ok <- check_library_top_projection(omni, proj, entering_bf, viewer, rules),
         :ok <- check_stack_projections(omni, proj.stack, live_visible, viewer),
         :ok <- check_combat_projection(proj.combat, live_visible, viewer) do
      check_prompt_projection(omni, proj.pending_prompt, live_visible, viewer)
    end
  end

  # CR 401.2: `players[pid].library.top` may only be populated when top-of-library
  # rules authorize `viewer`, never solely because the top card is entering the
  # battlefield under CR 400.6.
  defp check_library_top_projection(omni, proj, entering_bf, viewer, rules) do
    proj
    |> Map.get(:players, %{})
    |> Enum.reduce_while(:ok, fn {pid, p_proj}, :ok ->
      case check_one_library_top(omni, pid, p_proj, entering_bf, viewer, rules) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp check_one_library_top(omni, pid, %{library: %{top: top_obj}}, entering_bf, viewer, rules)
       when not is_nil(top_obj) do
    top_oid = if is_map(top_obj), do: Map.get(top_obj, :object_id), else: nil
    actual_top = omni.players |> Map.get(pid, %{}) |> Map.get(:library, []) |> List.first()

    cond do
      not is_integer(top_oid) or top_oid != actual_top ->
        {:fail,
         "CR 401.2 library.top check for #{viewer}: players.#{pid}.library.top OID #{inspect(top_oid)} != actual top #{inspect(actual_top)}"}

      not top_of_library_authorized?(omni, pid, top_oid, entering_bf, viewer, rules) ->
        {:fail,
         "CR 401.2 library.top leak for #{viewer}: players.#{pid}.library.top exposed #{top_oid} without top-of-library visibility"}

      true ->
        :ok
    end
  end

  defp check_one_library_top(_omni, _pid, _p_proj, _entering_bf, _viewer, _rules), do: :ok

  defp library_top_frozen?(omni, owner_id, top_oid) do
    case Map.get(omni, :frozen_library_tops) do
      frozen when is_map(frozen) and map_size(frozen) > 0 ->
        Map.has_key?(frozen, owner_id) and top_oid != Map.get(frozen, owner_id)

      _ ->
        false
    end
  end

  defp library_card_visible?(omni, owner_id, oid, entering_bf, viewer, rules) do
    actual_top = omni.players |> Map.get(owner_id, %{}) |> Map.get(:library, []) |> List.first()

    oid == actual_top and
      top_of_library_authorized?(omni, owner_id, oid, entering_bf, viewer, rules)
  end

  defp top_of_library_authorized?(
         omni,
         pid,
         top_oid,
         _entering_bf,
         viewer,
         %RuleEffects{} = rules
       ) do
    if library_top_frozen?(omni, pid, top_oid) do
      false
    else
      viewers = RuleEffects.top_of_library_viewers(rules, pid)

      if viewer == :spectator do
        omni.turn_order != [] and Enum.all?(omni.turn_order, &MapSet.member?(viewers, &1))
      else
        MapSet.member?(viewers, viewer)
      end
    end
  end

  defp top_of_library_authorized?(omni, pid, top_oid, entering_bf, viewer, nil) do
    not MapSet.member?(entering_bf, top_oid) and
      not library_top_frozen?(omni, pid, top_oid) and
      viewer_authorized?(
        viewer,
        omni.objects |> Map.get(top_oid, %{}) |> Map.get(:visible_to, []),
        omni.turn_order
      )
  end

  defp check_entering_battlefield_projection(proj, entering_bf, live_visible, viewer) do
    case Map.fetch(proj, :entering_battlefield) do
      :error ->
        {:fail,
         "CR 400.6 projection check for #{viewer}: missing required :entering_battlefield key"}

      {:ok, entries} when not is_list(entries) ->
        {:fail,
         "CR 400.6 projection check for #{viewer}: entering_battlefield must be a list, got #{inspect(entries)}"}

      {:ok, entries} ->
        validate_entering_battlefield_entries(entries, entering_bf, live_visible, viewer)
    end
  end

  defp validate_entering_battlefield_entries(entries, entering_bf, live_visible, viewer) do
    if Enum.all?(
         entries,
         &(is_map(&1) and not is_struct(&1) and is_integer(Map.get(&1, :object_id)))
       ) do
      validate_entering_battlefield_oids(entries, entering_bf, live_visible, viewer)
    else
      {:fail,
       "CR 400.6 projection check for #{viewer}: entering_battlefield entry must be a plain map with integer object_id"}
    end
  end

  defp validate_entering_battlefield_oids(entries, entering_bf, live_visible, viewer) do
    proj_oids = MapSet.new(entries, & &1.object_id)

    cond do
      length(entries) != MapSet.size(proj_oids) ->
        {:fail,
         "CR 400.6 projection check for #{viewer}: duplicate object_id in entering_battlefield (#{inspect(Enum.map(entries, & &1.object_id))})"}

      proj_oids != entering_bf ->
        {:fail,
         "CR 400.6 projection check for #{viewer}: entering_battlefield OIDs #{inspect(MapSet.to_list(proj_oids))} != expected #{inspect(MapSet.to_list(entering_bf))}"}

      true ->
        with :ok <- check_proj_l1(entries, "entering_battlefield", viewer) do
          check_proj_l2(entries, live_visible, "entering_battlefield", viewer)
        end
    end
  end

  # Independent CR 400.6 check: every live object moving face up to `:battlefield` in a
  # pending Stage 1 replacement prompt must be visible to all players (`visible_to == turn_order`).
  defp entering_battlefield_oids_from_prompt(
         %{
           continuation:
             {Preme.EventPipeline, :handle_replacement_choice, %{plan: %{items: items}}}
         },
         objects
       )
       when is_map(items) do
    Enum.reduce(items, MapSet.new(), fn {_idx, item}, acc ->
      collect_check_entering_bf_oids(item, objects, acc)
    end)
  end

  defp entering_battlefield_oids_from_prompt(_prompt, _objects), do: MapSet.new()

  defp collect_check_entering_bf_oids(item, objects, acc) when is_map(item) do
    acc_subs =
      item
      |> Map.get(:subs, [])
      |> List.wrap()
      |> Enum.reduce(acc, fn
        %{event: ev}, s -> put_check_entering_bf_oid(ev, objects, s)
        _, s -> s
      end)

    item
    |> Map.get(:done, [])
    |> List.wrap()
    |> Enum.reduce(acc_subs, &put_check_entering_bf_oid(&1, objects, &2))
  end

  defp collect_check_entering_bf_oids(_item, _objects, acc), do: acc

  defp put_check_entering_bf_oid(
         %Events.MoveZone{object_id: oid, to: :battlefield} = ev,
         objects,
         acc
       )
       when is_integer(oid) do
    if not Events.MoveZone.meta(ev, :face_down?, false) and Map.has_key?(objects, oid),
      do: MapSet.put(acc, oid),
      else: acc
  end

  defp put_check_entering_bf_oid(%Events.PlayLand{object_id: oid, move: nil}, objects, acc)
       when is_integer(oid) do
    if Map.has_key?(objects, oid), do: MapSet.put(acc, oid), else: acc
  end

  defp put_check_entering_bf_oid(
         %Events.PlayLand{object_id: oid, move: %Events.MoveZone{to: :battlefield}},
         objects,
         acc
       )
       when is_integer(oid) do
    if Map.has_key?(objects, oid), do: MapSet.put(acc, oid), else: acc
  end

  defp put_check_entering_bf_oid(_ev, _objects, acc), do: acc

  defp check_entering_battlefield_visible_to(omni, entering_bf) do
    expected = omni.turn_order

    Enum.reduce_while(entering_bf, :ok, fn oid, :ok ->
      case Map.get(omni.objects, oid) do
        %{visible_to: ^expected} ->
          {:cont, :ok}

        %{visible_to: vis} ->
          {:halt,
           {:fail,
            "CR 400.6 visibility check failed: entering-battlefield object #{oid} has visible_to=#{inspect(vis)}, expected #{inspect(expected)}"}}

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp collect_live_visible_oids(omni, viewer, entering_bf, rules) do
    Enum.reduce(omni.objects, MapSet.new(), fn {oid, obj}, acc ->
      if live_object_visible?(omni, oid, Map.get(obj, :zone_key), entering_bf, viewer, rules) do
        MapSet.put(acc, oid)
      else
        acc
      end
    end)
  end

  defp live_object_visible?(omni, oid, {:library, owner_id}, entering_bf, viewer, rules) do
    MapSet.member?(entering_bf, oid) or
      library_card_visible?(omni, owner_id, oid, entering_bf, viewer, rules)
  end

  defp live_object_visible?(_omni, oid, zone, entering_bf, viewer, _rules) do
    zone_visible_to?(zone, viewer) or MapSet.member?(entering_bf, oid)
  end

  defp check_stack_projections(omni, stack_entries, live_visible, viewer) do
    Enum.reduce_while(stack_entries, :ok, fn entry, :ok ->
      case check_one_stack_entry(omni, entry, live_visible, viewer) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp check_one_stack_entry(omni, entry, live_visible, viewer) do
    info = Map.get(entry, :stack_info)

    with :ok <- check_proj_l1(info, "stack_info", viewer),
         :ok <- check_proj_l2(info, live_visible, "stack_info", viewer) do
      if Map.get(entry, :kind) == :ability do
        check_stack_ability_visibility(omni, entry, live_visible, viewer)
      else
        :ok
      end
    end
  end

  defp check_stack_ability_visibility(omni, entry, live_visible, viewer) do
    omni_obj = Map.get(omni.objects, entry.object_id)
    sd = (omni_obj && Map.get(omni_obj, :stack_data)) || %{}
    src_allowed? = ability_source_identity_allowed?(omni, sd, viewer, live_visible)

    with :ok <- check_hidden_ability_identity(omni, sd, entry, src_allowed?, viewer) do
      check_public_ability_fields(entry.stack_info, sd, viewer)
    end
  end

  defp check_hidden_ability_identity(_omni, _sd, _entry, true, _viewer), do: :ok

  defp check_hidden_ability_identity(omni, sd, entry, false, viewer) do
    src = entry.stack_info.source

    cond do
      entry.name != "" ->
        {:fail,
         "projection check (1) for #{viewer}: hidden-source stack ability leaked name #{inspect(entry.name)}"}

      src.hidden? != true or src.object_id != nil or src.name != nil ->
        {:fail,
         "projection check (1) for #{viewer}: hidden-source stack ability exposed source #{inspect(src)}"}

      true ->
        check_hidden_ability_text_leaks(omni, sd, entry.stack_info, viewer)
    end
  end

  defp check_hidden_ability_text_leaks(omni, sd, info, viewer) do
    hidden_names = add_ability_source_names_from_omni(MapSet.new(), omni, sd)

    if MapSet.size(hidden_names) == 0 do
      :ok
    else
      with :ok <-
             check_text_for_hidden_names(
               info.rules_text,
               sd[:text],
               hidden_names,
               "rules_text",
               viewer
             ) do
        check_modes_for_hidden_names(
          info.modes,
          Map.get(sd, :mode_labels, %{}),
          hidden_names,
          viewer
        )
      end
    end
  end

  defp check_modes_for_hidden_names(modes, raw_labels, hidden_names, viewer)
       when is_list(modes) do
    Enum.reduce_while(modes, :ok, fn mode, :ok ->
      raw = if is_map(raw_labels), do: Map.get(raw_labels, Map.get(mode, :id)), else: nil

      case check_text_for_hidden_names(
             Map.get(mode, :label),
             raw,
             hidden_names,
             "modes[*].label",
             viewer
           ) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp check_modes_for_hidden_names(_modes, _raw_labels, _hidden_names, _viewer), do: :ok

  defp check_text_for_hidden_names(rendered, raw, hidden_names, field, viewer)
       when is_binary(rendered) do
    case Enum.find(hidden_names, fn name ->
           count_substring(rendered, name) > count_substring(raw, name)
         end) do
      nil ->
        :ok

      leaked ->
        {:fail,
         "projection check (1) for #{viewer}: hidden-source stack ability leaked name #{inspect(leaked)} in #{field}"}
    end
  end

  defp check_text_for_hidden_names(_rendered, _raw, _hidden_names, _field, _viewer), do: :ok

  defp count_substring(str, sub) when is_binary(str) and is_binary(sub) and sub != "" do
    length(String.split(str, sub)) - 1
  end

  defp count_substring(_str, _sub), do: 0

  defp check_public_ability_fields(info, sd, viewer) do
    cond do
      is_binary(sd[:text]) and not is_binary(info.rules_text) ->
        {:fail,
         "projection check (1) for #{viewer}: stack ability hid public rules_text (CR 602.2a / 603.3)"}

      info.x_value != Map.get(sd, :x_value) ->
        {:fail,
         "projection check (1) for #{viewer}: stack ability x_value mismatch (expected #{inspect(sd[:x_value])}, got #{inspect(info.x_value)})"}

      info.hybrid_choice != Map.get(sd, :hybrid_choice) ->
        {:fail,
         "projection check (1) for #{viewer}: stack ability hybrid_choice mismatch (expected #{inspect(sd[:hybrid_choice])}, got #{inspect(info.hybrid_choice)})"}

      length(info.modes) != length(Map.get(sd, :chosen_modes, [])) ->
        {:fail,
         "projection check (1) for #{viewer}: stack ability mode count mismatch (expected #{length(Map.get(sd, :chosen_modes, []))}, got #{length(info.modes)})"}

      true ->
        :ok
    end
  end

  defp check_combat_projection(nil, _live_visible, _viewer), do: :ok

  defp check_combat_projection(combat, live_visible, viewer) do
    with :ok <- check_proj_l1(combat, "combat", viewer) do
      check_proj_l2(combat, live_visible, "combat", viewer)
    end
  end

  defp check_prompt_projection(%{pending_prompt: nil}, nil, _live_visible, _viewer), do: :ok

  defp check_prompt_projection(%{pending_prompt: nil}, proj_pr, _live_visible, viewer) do
    {:fail,
     "projection check (1) for #{viewer}: unexpected pending_prompt #{inspect(proj_pr)} when state has none"}
  end

  defp check_prompt_projection(
         %{pending_prompt: %{player_id: pid}},
         proj_pr,
         live_visible,
         viewer
       )
       when pid == viewer do
    src = is_map(proj_pr) && Map.get(proj_pr, :source)

    with :ok <- check_proj_l1(src, "pending_prompt.source", viewer),
         :ok <- check_proj_l2(src, live_visible, "pending_prompt.source", viewer) do
      check_acting_prompt_options_l2(proj_pr, live_visible, viewer)
    end
  end

  defp check_prompt_projection(
         %{pending_prompt: %{player_id: pid, kind: kind}} = omni,
         proj_pr,
         live_visible,
         viewer
       ) do
    cond do
      not is_map(proj_pr) or is_struct(proj_pr) ->
        {:fail,
         "projection check (1) for #{viewer}: non-acting pending_prompt must be a plain map, got #{inspect(proj_pr)}"}

      Enum.sort(Map.keys(proj_pr)) != @non_acting_prompt_keys ->
        {:fail,
         "projection check (1) for #{viewer}: non-acting pending_prompt keys must be #{inspect(@non_acting_prompt_keys)}, got #{inspect(Map.keys(proj_pr))}"}

      proj_pr.waiting_for != pid or proj_pr.kind != kind ->
        {:fail,
         "projection check (1) for #{viewer}: non-acting pending_prompt header mismatch (expected {#{inspect(pid)}, #{inspect(kind)}}, got {#{inspect(proj_pr.waiting_for)}, #{inspect(proj_pr.kind)}})"}

      true ->
        with :ok <- check_proj_l1(proj_pr, "non-acting pending_prompt", viewer),
             :ok <- check_proj_l2(proj_pr.source, live_visible, "pending_prompt.source", viewer) do
          check_non_acting_prompt_names(omni, proj_pr, live_visible, viewer)
        end
    end
  end

  defp check_acting_prompt_options_l2(%{kind: kind, options: opts}, live_visible, viewer)
       when is_map(opts) do
    with :ok <-
           check_proj_l2(
             Map.take(opts, [:source_object_id]),
             live_visible,
             "pending_prompt.options.source_object_id",
             viewer
           ),
         :ok <- check_order_triggers_options_l2(kind, opts, live_visible, viewer) do
      check_replacement_options_l2(kind, opts, live_visible, viewer)
    end
  end

  defp check_acting_prompt_options_l2(_proj_pr, _live_visible, _viewer), do: :ok

  defp check_order_triggers_options_l2(
         :order_triggers,
         %{triggers: triggers},
         live_visible,
         viewer
       )
       when is_list(triggers) do
    oid_entries = Enum.map(triggers, &Map.take(&1, [:source_object_id]))
    check_proj_l2(oid_entries, live_visible, "pending_prompt.options.triggers", viewer)
  end

  defp check_order_triggers_options_l2(_kind, _opts, _live_visible, _viewer), do: :ok

  defp check_replacement_options_l2(:choose_prevention_split, opts, live_visible, viewer) do
    shield_oid =
      case Map.get(opts, :shield) do
        %{} = s -> Map.take(s, [:source_object_id])
        _ -> nil
      end

    entry_oids =
      case Map.get(opts, :entries) do
        entries when is_list(entries) ->
          Enum.map(entries, &Map.take(&1, [:source_object_id, :target]))

        _ ->
          nil
      end

    with :ok <-
           check_proj_l2(shield_oid, live_visible, "pending_prompt.options.shield", viewer) do
      check_proj_l2(entry_oids, live_visible, "pending_prompt.options.entries", viewer)
    end
  end

  defp check_replacement_options_l2(:choose_replacement, opts, live_visible, viewer) do
    cand_oids =
      case Map.get(opts, :candidates) do
        cands when is_list(cands) -> Enum.map(cands, &Map.take(&1, [:source_object_id]))
        _ -> nil
      end

    with :ok <-
           check_proj_l2(cand_oids, live_visible, "pending_prompt.options.candidates", viewer) do
      check_proj_l2(Map.get(opts, :event), live_visible, "pending_prompt.options.event", viewer)
    end
  end

  defp check_replacement_options_l2(_kind, _opts, _live_visible, _viewer), do: :ok

  defp check_non_acting_prompt_names(omni, proj_pr, live_visible, viewer) do
    case proj_pr.source do
      %{name: name} when is_binary(name) and name != "" ->
        allowed = state_authorized_names(omni, viewer, live_visible)

        if MapSet.member?(allowed, name) do
          :ok
        else
          {:fail,
           "projection check (1) for #{viewer}: non-acting pending_prompt leaked unauthorized card name #{inspect(name)}"}
        end

      _ ->
        :ok
    end
  end

  defp state_authorized_names(omni, viewer, live_visible) do
    from_live =
      Enum.reduce(omni.objects, MapSet.new(), fn {oid, obj}, acc ->
        add_live_obj_authorized_names(oid, obj, omni, viewer, live_visible, acc)
      end)

    from_lki =
      Enum.reduce(Map.get(omni, :lki, %{}), from_live, fn {_oid, entry}, acc ->
        if zone_visible_to?(Map.get(entry, :zone), viewer) do
          acc
          |> maybe_put_name(Map.get(entry, :name))
          |> maybe_put_name(Map.get(entry, :source_name))
        else
          acc
        end
      end)

    add_prompt_authorized_names(from_lki, omni.pending_prompt, omni)
  end

  defp add_live_obj_authorized_names(
         _oid,
         %{kind: :ability} = obj,
         omni,
         viewer,
         live_visible,
         acc
       ) do
    sd = Map.get(obj, :stack_data) || %{}

    if ability_source_identity_allowed?(omni, sd, viewer, live_visible) do
      add_ability_source_names_from_omni(acc, omni, sd)
    else
      acc
    end
  end

  defp add_live_obj_authorized_names(oid, obj, _omni, _viewer, live_visible, acc) do
    if MapSet.member?(live_visible, oid), do: maybe_put_name(acc, Map.get(obj, :name)), else: acc
  end

  defp add_prompt_authorized_names(
         acc,
         %{continuation: {Preme.EventPipeline, :handle_replacement_choice, ctx}},
         _omni
       )
       when is_map(ctx) do
    case ctx do
      %{plan: %{items: items, pending: idx}} when is_map(items) ->
        case Map.get(items, idx) do
          %{subs: [%{event: %Events.CreateToken{token_def: %{name: name}}} | _]} ->
            maybe_put_name(acc, name)

          _ ->
            acc
        end

      _ ->
        acc
    end
  end

  # CR 605.3b / CR 602.2a: Activated mana ability VM prompt (e.g. :choose_mana) reveals
  # its hidden-zone source card's name.
  defp add_prompt_authorized_names(
         acc,
         %{continuation: {mod, _fun, %{ctx: %{source_revealed?: true} = vm_ctx}}},
         omni
       )
       when mod in [Preme.Effects.VM, Preme.Effects.EachPlayer] do
    add_ability_source_names_from_omni(acc, omni, vm_ctx)
  end

  # CR 605.3b / CR 602.2a: Activated mana ability prompt reveals its source card's name.
  defp add_prompt_authorized_names(
         acc,
         %{continuation: {Preme.Stack, _fun, ctx}, options: opts},
         omni
       )
       when is_map(ctx) and is_map(opts) do
    if opts[:source_kind] == :activated_ability or Map.has_key?(ctx, :mana_ctx) do
      src_oid =
        opts[:source_object_id] || get_in(ctx, [:mana_ctx, :source_oid]) || ctx[:source_oid]

      src_name = opts[:source_name] || get_in(ctx, [:mana_ctx, :source_name]) || ctx[:source_name]

      add_ability_source_names_from_omni(acc, omni, %{
        source_object_id: src_oid,
        source_name: src_name
      })
    else
      acc
    end
  end

  defp add_prompt_authorized_names(acc, _prompt, _omni), do: acc

  defp ability_source_identity_allowed?(omni, sd, viewer, live_visible) when is_map(sd) do
    src_oid = Map.get(sd, :source_object_id)

    cond do
      # CR 602.2a / CR 701.20a: Activated ability reveals its source while on the stack.
      Map.get(sd, :kind) == :ability ->
        true

      Map.get(sd, :source_revealed?, false) == true ->
        true

      is_integer(src_oid) and Map.has_key?(omni.objects, src_oid) ->
        MapSet.member?(live_visible, src_oid)

      is_integer(src_oid) and Map.has_key?(Map.get(omni, :lki, %{}), src_oid) ->
        zone_visible_to?(get_in(omni, [:lki, src_oid, :zone]), viewer)

      true ->
        zone_visible_to?(Map.get(sd, :source_zone), viewer)
    end
  end

  defp ability_source_identity_allowed?(_omni, _sd, _viewer, _live_visible), do: false

  defp add_ability_source_names_from_omni(acc, omni, sd) do
    src_oid = Map.get(sd, :source_object_id)

    acc =
      acc
      |> maybe_put_name(Map.get(sd, :source_name))

    acc =
      case is_integer(src_oid) && Map.get(omni.objects, src_oid) do
        %{name: n} -> maybe_put_name(acc, n)
        _ -> acc
      end

    case is_integer(src_oid) && Map.get(Map.get(omni, :lki, %{}), src_oid) do
      %{name: n} -> maybe_put_name(acc, n)
      _ -> acc
    end
  end

  defp maybe_put_name(set, name) when is_binary(name) and name != "", do: MapSet.put(set, name)
  defp maybe_put_name(set, _), do: set

  defp check_proj_l1(nil, _label, _viewer), do: :ok

  defp check_proj_l1(term, label, viewer) do
    case find_l1_violation(term) do
      nil -> :ok
      msg -> {:fail, "projection check (1) for #{viewer} in #{label}: #{msg}"}
    end
  end

  defp check_proj_l2(nil, _live_visible, _label, _viewer), do: :ok

  defp check_proj_l2(term, live_visible, label, viewer) do
    case find_l2_violation(term, live_visible) do
      nil ->
        :ok

      oid ->
        {:fail,
         "projection check (1) for #{viewer} in #{label}: non-live or hidden object_id #{oid}"}
    end
  end

  # --- Prompt `cancellable?` Soundness ---

  defp check_prompt_cancellable(_state, %{pending_prompt: nil}, _projs), do: :ok

  defp check_prompt_cancellable(state, %{pending_prompt: %{id: id, player_id: pid} = pr}, projs) do
    proj_acting = Map.get(projs, pid) || Projection.for_player(state, pid)
    advertised = get_in(proj_acting, [:pending_prompt, :cancellable?])
    actual = not match?({:error, _}, Engine.handle_action(state, pid, {:respond, id, :cancel}))

    if advertised == actual do
      :ok
    else
      {:fail,
       "prompt cancellable? check (2) failed on #{pr.kind} (id=#{id}, player=#{pid}): projected cancellable?=#{inspect(advertised)}, Engine.handle_action(:cancel) accepted?=#{inspect(actual)}"}
    end
  end

  # --- `:choose_targets` Behavioral Bounds Soundness ---

  defp check_choose_targets_bounds(
         state,
         %{pending_prompt: %{kind: :choose_targets, id: id, player_id: pid, options: opts}} = omni,
         projs
       ) do
    min_t = Map.get(opts, :min_targets)
    max_t = Map.get(opts, :max_targets)
    legal = Map.get(opts, :legal_targets, [])
    spec = Map.get(opts, :spec)

    cond do
      not is_integer(min_t) or not is_integer(max_t) ->
        {:fail,
         "choose_targets bounds check (3) failed: non-integer bounds {#{inspect(min_t)}, #{inspect(max_t)}}"}

      min_t < 0 or min_t > max_t or max_t > length(legal) ->
        {:fail,
         "choose_targets bounds check (3) failed: invalid bounds {#{min_t}, #{max_t}} for #{length(legal)} legal targets"}

      true ->
        with :ok <- check_projected_choose_targets_bounds(state, projs, pid, min_t, max_t) do
          verify_target_bounds_behavior(state, omni, pid, id, spec, legal, {min_t, max_t})
        end
    end
  end

  defp check_choose_targets_bounds(_state, _omni, _projs), do: :ok

  defp check_projected_choose_targets_bounds(state, projs, pid, min_t, max_t) do
    proj_acting = Map.get(projs, pid) || Projection.for_player(state, pid)
    proj_opts = get_in(proj_acting, [:pending_prompt, :options]) || %{}
    proj_spec = Map.get(proj_opts, :spec) || %{}
    p_min = Map.get(proj_opts, :min_targets)
    p_max = Map.get(proj_opts, :max_targets)
    s_min = Map.get(proj_spec, :min)
    s_max = Map.get(proj_spec, :max)

    if {p_min, p_max, s_min, s_max} == {min_t, max_t, min_t, max_t} do
      :ok
    else
      {:fail,
       "choose_targets bounds check (3) failed: projected bounds {#{inspect(p_min)}, #{inspect(p_max)}} / spec {#{inspect(s_min)}, #{inspect(s_max)}} disagree with raw bounds {#{min_t}, #{max_t}}"}
    end
  end

  defp verify_target_bounds_behavior(state, omni, pid, id, spec, legal, {min_t, max_t}) do
    with :ok <- check_below_min_rejected(state, omni, pid, id, spec, legal, min_t),
         :ok <- check_above_max_rejected(state, omni, pid, id, spec, legal, max_t),
         :ok <- check_bound_accepted(state, omni, pid, id, spec, legal, min_t, :min_targets) do
      if max_t == min_t do
        :ok
      else
        check_bound_accepted(state, omni, pid, id, spec, legal, max_t, :max_targets)
      end
    end
  end

  defp check_below_min_rejected(_state, _omni, _pid, _id, _spec, _legal, 0), do: :ok

  defp check_below_min_rejected(state, omni, pid, id, spec, legal, min_t) do
    below = pick_constrained_subset(omni, spec, legal, min_t - 1) || Enum.take(legal, min_t - 1)

    case Engine.handle_action(state, pid, {:respond, id, below}) do
      {:error, _} ->
        :ok

      _accepted ->
        {:fail,
         "choose_targets bounds check (3) failed: selection of size #{min_t - 1} (< min_targets #{min_t}) was accepted"}
    end
  end

  defp check_above_max_rejected(state, omni, pid, id, spec, legal, max_t) do
    if length(legal) > max_t do
      above =
        pick_constrained_subset(omni, spec, legal, max_t + 1) || Enum.take(legal, max_t + 1)

      case Engine.handle_action(state, pid, {:respond, id, above}) do
        {:error, _} ->
          :ok

        _accepted ->
          {:fail,
           "choose_targets bounds check (3) failed: selection of size #{max_t + 1} (> max_targets #{max_t}) was accepted"}
      end
    else
      :ok
    end
  end

  defp check_bound_accepted(state, omni, pid, id, spec, legal, k, label) do
    first_try = pick_constrained_subset(omni, spec, legal, k) || Enum.take(legal, k)

    if match?({:error, _}, Engine.handle_action(state, pid, {:respond, id, first_try})) do
      if any_k_subset_accepted?(state, pid, id, legal, k, 64) do
        :ok
      else
        {:fail,
         "choose_targets bounds check (3) failed: no selection of size #{k} (#{label}) was accepted by Engine.handle_action"}
      end
    else
      :ok
    end
  end

  defp pick_constrained_subset(_omni, _spec, _legal, 0), do: []

  defp pick_constrained_subset(omni, %{constraint: :different_controllers}, legal, k) do
    picked =
      legal
      |> Enum.reduce_while({[], MapSet.new()}, &step_distinct_controller(omni, &1, k, &2))
      |> elem(0)
      |> Enum.reverse()

    if length(picked) == k, do: picked, else: nil
  end

  defp pick_constrained_subset(omni, %{constraint: :same_zone}, legal, k) do
    legal
    |> Enum.group_by(&omni_ref_zone(omni, &1))
    |> Map.delete(nil)
    |> Map.values()
    |> Enum.find(&(length(&1) >= k))
    |> case do
      nil -> nil
      group -> Enum.take(group, k)
    end
  end

  defp pick_constrained_subset(_omni, _spec, legal, k) do
    if length(legal) >= k, do: Enum.take(legal, k), else: nil
  end

  defp step_distinct_controller(omni, ref, k, {acc, seen}) do
    ctrl = omni_ref_controller(omni, ref)

    if not is_nil(ctrl) and not MapSet.member?(seen, ctrl) do
      next = [ref | acc]

      if length(next) == k,
        do: {:halt, {next, seen}},
        else: {:cont, {next, MapSet.put(seen, ctrl)}}
    else
      {:cont, {acc, seen}}
    end
  end

  defp omni_ref_controller(_omni, {:player, pid}), do: pid

  defp omni_ref_controller(omni, {:object, oid}) do
    case Map.get(omni.objects, oid) do
      %{controller_id: ctrl} -> ctrl
      _ -> nil
    end
  end

  defp omni_ref_controller(_omni, _ref), do: nil

  defp omni_ref_zone(omni, {:object, oid}) do
    case Map.get(omni.objects, oid) do
      %{zone_key: z} -> z
      _ -> nil
    end
  end

  defp omni_ref_zone(_omni, _ref), do: nil

  defp any_k_subset_accepted?(state, pid, id, legal, k, limit) do
    legal
    |> k_subsets(k, limit)
    |> Enum.any?(fn sel ->
      not match?({:error, _}, Engine.handle_action(state, pid, {:respond, id, sel}))
    end)
  end

  defp k_subsets(_list, 0, _limit), do: [[]]
  defp k_subsets([], _k, _limit), do: []
  defp k_subsets(_list, _k, limit) when limit <= 0, do: []

  defp k_subsets([h | t], k, limit) do
    with_h =
      t
      |> k_subsets(k - 1, limit)
      |> Enum.map(&[h | &1])

    rem_limit = limit - length(with_h)
    with_h ++ k_subsets(t, k, rem_limit)
  end

  # --- Mechanical Per-Viewer Event Leak Check (L1–L5) ---

  @doc """
  Checks `Preme.Projection.filter_events(raw_events, before_state, after_state, viewer)`
  for every player in `turn_order` plus `:spectator` against leak rules L1, L2/L2b,
  L3 (including exact `stack_object_id` on `:activate_ability`, `:trigger_stacked`,
  `:resolve_ability`, and `:counter_stack_object`), L4, L5, and plain-data rules.

  Returns `:ok` immediately when `raw_events` is empty.
  """
  @spec check_events_no_leak(term(), term(), [Events.event()], map() | nil) ::
          :ok | {:fail, String.t()}
  def check_events_no_leak(before_state, after_state, raw_events, after_omni \\ nil)

  def check_events_no_leak(_before_state, _after_state, [], _after_omni), do: :ok

  def check_events_no_leak(before_state, after_state, raw_events, after_omni)
      when is_list(raw_events) do
    after_rules = Characteristics.rule_effects(after_state)

    check_events_no_leak_with_rules(
      before_state,
      after_state,
      raw_events,
      after_omni,
      after_rules
    )
  end

  defp check_events_no_leak_with_rules(
         before_state,
         after_state,
         raw_events,
         after_omni,
         after_rules
       ) do
    before_omni = Projection.omniscient(before_state)
    after_omni = after_omni || Projection.omniscient(after_state)
    before_rules = Characteristics.rule_effects(before_state)
    viewers = viewers_for(before_omni)

    Enum.reduce_while(viewers, :ok, fn viewer, :ok ->
      case check_viewer_events(
             before_state,
             after_state,
             before_omni,
             after_omni,
             before_rules,
             after_rules,
             raw_events,
             viewer
           ) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  @doc """
  Checks a precomputed `filtered` event list for `viewer` against leak rules
  L1–L5, stack-event `stack_object_id` exactness, and plain-data validation for
  the transition `before_state -> after_state` with `raw_events`.
  """
  @spec check_filtered_events_no_leak(
          term(),
          term(),
          [term()],
          [map()],
          Projection.viewer()
        ) :: :ok | {:fail, String.t()}
  def check_filtered_events_no_leak(before_state, after_state, raw_events, filtered, viewer) do
    before_omni = Projection.omniscient(before_state)
    after_omni = Projection.omniscient(after_state)
    before_rules = Characteristics.rule_effects(before_state)
    after_rules = Characteristics.rule_effects(after_state)

    verify_filtered_for_viewer(
      before_omni,
      after_omni,
      before_rules,
      after_rules,
      raw_events,
      filtered,
      viewer
    )
  end

  defp check_viewer_events(
         before_state,
         after_state,
         before_omni,
         after_omni,
         before_rules,
         after_rules,
         raw_events,
         viewer
       ) do
    filtered = Projection.filter_events(raw_events, before_state, after_state, viewer)

    verify_filtered_for_viewer(
      before_omni,
      after_omni,
      before_rules,
      after_rules,
      raw_events,
      filtered,
      viewer
    )
  end

  defp verify_filtered_for_viewer(
         before_omni,
         after_omni,
         before_rules,
         after_rules,
         raw_events,
         filtered,
         viewer
       ) do
    with :ok <- check_l1_no_internal_ids(filtered, viewer) do
      {specs, all_known_names} =
        build_chronological_specs(
          before_omni,
          after_omni,
          before_rules,
          after_rules,
          raw_events,
          viewer
        )

      with :ok <- check_aligned_events(filtered, specs, all_known_names, viewer) do
        PlainDataCheck.check_filtered_events(filtered, viewer)
      end
    end
  end

  # --- Independent CR Visibility Predicates (CR 400.2, 401.2, 402.3, 406.3, 701.20) ---

  defp zone_visible_to?(:battlefield, _viewer), do: true
  defp zone_visible_to?(:stack, _viewer), do: true
  defp zone_visible_to?(:exile, _viewer), do: true
  defp zone_visible_to?(:command, _viewer), do: true
  defp zone_visible_to?({:graveyard, _owner}, _viewer), do: true
  defp zone_visible_to?({:hand, owner}, viewer), do: owner == viewer
  defp zone_visible_to?({:library, _owner}, _viewer), do: false
  defp zone_visible_to?(_other, _viewer), do: false

  defp viewer_authorized?(:spectator, viewers, turn_order) do
    turn_order != [] and Enum.all?(turn_order, &(&1 in viewers))
  end

  defp viewer_authorized?(viewer, viewers, _turn_order), do: viewer in viewers

  defp collect_state_visible_oids(omni, viewer, rules) do
    entering_bf = entering_battlefield_oids_from_prompt(omni.pending_prompt, omni.objects)
    from_zones = collect_live_visible_oids(omni, viewer, entering_bf, rules)
    collect_prompt_visible_oids(omni.pending_prompt, omni, viewer, from_zones)
  end

  # Only admit live OIDs from prompt option fields that `Projection.for_player/2` actually
  # projects as cards to the acting player (`pid == viewer`), never unredacted metadata keys
  # such as `:source_object_id`, `:from_object_id`, `:triggers`, `:choose_replacement`
  # `:candidates`, `:plans`, or `:permissions` (CR 400.2, 401.2, 402.3).
  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: kind, options: %{cards: card_ids} = opts},
         omni,
         viewer,
         acc
       )
       when pid == viewer and
              kind in [
                :scry,
                :surveil,
                :choose_objects,
                :choose_cast_from_exile,
                :separate_piles,
                :order_graveyard_cards,
                :order_library_cards
              ] and
              is_list(card_ids) do
    acc
    |> put_live_prompt_oid_list(card_ids, omni)
    |> put_live_prompt_oid_list(Map.get(opts, :candidates), omni)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: :choose_pile, options: %{face_up: fu_ids}},
         omni,
         viewer,
         acc
       )
       when pid == viewer and is_list(fu_ids) do
    put_live_prompt_oid_list(acc, fu_ids, omni)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: :opening_hand, options: %{candidates: cand_ids} = opts},
         omni,
         viewer,
         acc
       )
       when pid == viewer and is_list(cand_ids) do
    acc
    |> put_live_prompt_oid_list(cand_ids, omni)
    |> put_own_hand_prompt_oid_list(Map.get(opts, :hand), omni, viewer)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: kind, options: %{candidates: cand_ids} = opts},
         omni,
         viewer,
         acc
       )
       when pid == viewer and kind in [:pay_cost_objects, :sacrifice_objects, :choose_objects] and
              is_list(cand_ids) do
    acc
    |> put_live_prompt_oid_list(cand_ids, omni)
    |> put_live_prompt_oid_list(Map.get(opts, :revealed_hand), omni)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: :choose_card_name, options: opts},
         omni,
         viewer,
         acc
       )
       when pid == viewer and is_map(opts) do
    put_live_prompt_oid_list(acc, Map.get(opts, :looked_hand), omni)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: :remove_counters, options: %{candidates: cands}},
         omni,
         viewer,
         acc
       )
       when pid == viewer and is_list(cands) do
    put_live_prompt_oid_list(acc, cands, omni)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: kind, options: %{hand: hand_ids}},
         omni,
         viewer,
         acc
       )
       when pid == viewer and
              kind in [:discard, :cleanup_discard, :mulligan_decision, :mulligan_bottom] and
              is_list(hand_ids) do
    put_own_hand_prompt_oid_list(acc, hand_ids, omni, viewer)
  end

  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: :search_library, options: %{library: lib_ids}},
         omni,
         viewer,
         acc
       )
       when pid == viewer and is_list(lib_ids) do
    put_live_prompt_oid_list(acc, lib_ids, omni)
  end

  # CR 115.7d / 115.7f: `:choose_new_targets` and `:retarget_stack_object` project `slots[*].current`,
  # which may retain a dead public-zone target's LKI `object_id` (never a hidden-zone object).
  defp collect_prompt_visible_oids(
         %{player_id: pid, kind: kind, options: %{slots: slots}},
         omni,
         viewer,
         acc
       )
       when pid == viewer and kind in [:choose_new_targets, :retarget_stack_object] and
              is_list(slots) do
    Enum.reduce(slots, acc, fn
      %{current: current}, set when is_list(current) ->
        put_public_target_ref_oids(set, current, omni, viewer)

      _slot, set ->
        set
    end)
  end

  defp collect_prompt_visible_oids(_prompt, _omni, _viewer, acc), do: acc

  defp put_public_target_ref_oids(acc, refs, omni, viewer) do
    Enum.reduce(refs, acc, fn
      {:object, oid}, set when is_integer(oid) ->
        if public_or_lki_visible_oid?(omni, oid, viewer), do: MapSet.put(set, oid), else: set

      _other, set ->
        set
    end)
  end

  defp public_or_lki_visible_oid?(omni, oid, viewer) do
    case Map.get(omni.objects, oid) do
      %{zone_key: z} ->
        zone_visible_to?(z, viewer)

      nil ->
        case Map.get(Map.get(omni, :lki, %{}), oid) do
          %{zone: z} -> zone_visible_to?(z, viewer)
          _ -> false
        end
    end
  end

  defp put_live_prompt_oid_list(acc, list, omni) when is_list(list) do
    Enum.reduce(list, acc, fn
      oid, set when is_integer(oid) ->
        if Map.has_key?(omni.objects, oid), do: MapSet.put(set, oid), else: set

      %{object_id: oid}, set when is_integer(oid) ->
        if Map.has_key?(omni.objects, oid), do: MapSet.put(set, oid), else: set

      _other, set ->
        set
    end)
  end

  defp put_live_prompt_oid_list(acc, _other, _omni), do: acc

  defp put_own_hand_prompt_oid_list(acc, list, omni, viewer) when is_list(list) do
    Enum.reduce(list, acc, fn
      oid, set when is_integer(oid) ->
        if match?(%{zone_key: {:hand, ^viewer}}, Map.get(omni.objects, oid)),
          do: MapSet.put(set, oid),
          else: set

      _other, set ->
        set
    end)
  end

  defp put_own_hand_prompt_oid_list(acc, _other, _omni, _viewer), do: acc

  # --- Chronological Event-by-Event Spec Construction ---

  defp build_chronological_specs(
         before_omni,
         after_omni,
         before_rules,
         after_rules,
         raw_events,
         viewer
       ) do
    turn_order = after_omni.turn_order
    before_oids = collect_state_visible_oids(before_omni, viewer, before_rules)
    after_oids = collect_state_visible_oids(after_omni, viewer, after_rules)
    {before_lib_oids, lib_eids} = collect_omni_libraries(before_omni)
    oid_to_eid = build_oid_to_eid(before_omni, after_omni, raw_events)
    ceased_oids = collect_ceased_oids(raw_events)

    {after_public_oids, after_hidden_by_eid} =
      partition_after_oids(after_oids, before_omni, after_omni, viewer, oid_to_eid)

    {oid_to_names, eid_to_names, all_known_names} =
      build_name_indexes(before_omni, after_omni, raw_events)

    stack_targets = build_stack_targets_index(before_omni, after_omni, raw_events)

    init_auth_eids =
      Enum.reduce(before_oids, MapSet.new(), fn oid, acc ->
        case Map.get(oid_to_eid, oid) do
          eid when is_integer(eid) -> MapSet.put(acc, eid)
          _ -> acc
        end
      end)

    state = %{
      viewer: viewer,
      turn_order: turn_order,
      before_omni: before_omni,
      after_omni: after_omni,
      ceased_oids: ceased_oids,
      before_oids: before_oids,
      after_public_oids: after_public_oids,
      after_hidden_by_eid: after_hidden_by_eid,
      transient_before_oids: MapSet.new(),
      shown_after_oids: MapSet.new(),
      before_lib_oids: before_lib_oids,
      lib_eids: lib_eids,
      oid_to_eid: oid_to_eid,
      oid_to_names: oid_to_names,
      eid_to_names: eid_to_names,
      stack_targets: stack_targets,
      shown_eids: MapSet.new(),
      auth_eids: init_auth_eids,
      specs: []
    }

    final = Enum.reduce(raw_events, state, &step_chronological_event/2)
    {Enum.reverse(final.specs), all_known_names}
  end

  defp collect_ceased_oids(raw_events) do
    Enum.reduce(raw_events, MapSet.new(), fn
      %Events.CeaseToExist{object_id: oid}, acc when is_integer(oid) -> MapSet.put(acc, oid)
      _, acc -> acc
    end)
  end

  defp partition_after_oids(after_oids, before_omni, after_omni, viewer, oid_to_eid) do
    entering_bf =
      entering_battlefield_oids_from_prompt(after_omni.pending_prompt, after_omni.objects)

    prompt_oids =
      collect_prompt_visible_oids(after_omni.pending_prompt, after_omni, viewer, MapSet.new())

    info = %{
      before_objects: before_omni.objects,
      after_objects: after_omni.objects,
      viewer: viewer,
      oid_to_eid: oid_to_eid,
      entering_bf: entering_bf,
      prompt_oids: prompt_oids
    }

    Enum.reduce(after_oids, {MapSet.new(), %{}}, fn oid, acc ->
      partition_one_after_oid(Map.get(info.after_objects, oid), oid, info, acc)
    end)
  end

  defp partition_one_after_oid(%{zone_key: zone}, oid, info, {pub, hid}) do
    cond do
      zone_visible_to?(zone, info.viewer) or MapSet.member?(info.entering_bf, oid) ->
        {MapSet.put(pub, oid), hid}

      MapSet.member?(info.prompt_oids, oid) and Map.has_key?(info.before_objects, oid) ->
        {pub, index_after_hidden_oid(hid, Map.get(info.oid_to_eid, oid), oid)}

      true ->
        {pub, hid}
    end
  end

  defp partition_one_after_oid(nil, _oid, _info, {pub, hid}) do
    {pub, hid}
  end

  defp index_after_hidden_oid(hid_acc, eid, oid) when is_integer(eid) do
    Map.update(hid_acc, eid, [oid], &[oid | &1])
  end

  defp index_after_hidden_oid(hid_acc, _eid, _oid), do: hid_acc

  defp step_chronological_event(ev, st) do
    st_before = advance_before(ev, st)
    st_with_spec = record_event_spec(ev, st_before)
    advance_after(ev, st_with_spec)
  end

  defp advance_before(%Events.CardsShown{entity_ids: eids, viewers: viewers}, st) do
    if viewer_authorized?(st.viewer, viewers, st.turn_order) do
      exposed_oids =
        Enum.reduce(eids, st.shown_after_oids, fn eid, acc ->
          st.after_hidden_by_eid
          |> Map.get(eid, [])
          |> Enum.reduce(acc, &MapSet.put(&2, &1))
        end)

      %{
        st
        | shown_eids: Enum.reduce(eids, st.shown_eids, &MapSet.put(&2, &1)),
          auth_eids: Enum.reduce(eids, st.auth_eids, &MapSet.put(&2, &1)),
          shown_after_oids: exposed_oids
      }
    else
      st
    end
  end

  defp advance_before(%Events.ShuffleLibrary{player_id: pid}, st) do
    lib_eids = Map.get(st.lib_eids, pid, MapSet.new())
    lib_oids = Map.get(st.before_lib_oids, pid, MapSet.new())

    lib_transient_oids =
      Enum.reduce(lib_eids, MapSet.new(), fn eid, acc ->
        st.after_hidden_by_eid
        |> Map.get(eid, [])
        |> Enum.reduce(acc, &MapSet.put(&2, &1))
      end)

    invalidate_lib_cards(st, MapSet.union(lib_oids, lib_transient_oids), lib_eids)
  end

  defp advance_before(%Events.LibraryBottomPut{object_ids: oids}, st) when is_list(oids) do
    invalidate_lib_oids(st, oids)
  end

  defp advance_before(%Events.LibraryTopPut{object_ids: oids}, st) when is_list(oids) do
    invalidate_lib_oids(st, oids)
  end

  defp advance_before(%Events.ScryCompleted{top: top_ids, bottom: bottom_ids}, st) do
    invalidate_lib_oids(st, List.wrap(top_ids) ++ List.wrap(bottom_ids))
  end

  defp advance_before(
         %Events.SurveilCompleted{player_id: pid, top: top_ids, graveyard: gy_ids},
         st
       ) do
    lib_eids = Map.get(st.lib_eids, pid, MapSet.new())

    gy_in_lib =
      Enum.filter(List.wrap(gy_ids), fn oid ->
        eid = Map.get(st.oid_to_eid, oid)
        is_integer(eid) and MapSet.member?(lib_eids, eid)
      end)

    invalidate_lib_oids(st, List.wrap(top_ids) ++ gy_in_lib)
  end

  defp advance_before(_ev, st), do: st

  defp invalidate_lib_oids(st, oids) do
    oid_set = MapSet.new(oids)

    eid_set =
      Enum.reduce(oids, MapSet.new(), fn oid, acc ->
        case Map.get(st.oid_to_eid, oid) do
          eid when is_integer(eid) -> MapSet.put(acc, eid)
          _ -> acc
        end
      end)

    invalidate_lib_cards(st, oid_set, eid_set)
  end

  defp invalidate_lib_cards(st, oid_set, eid_set) do
    %{
      st
      | shown_eids: MapSet.difference(st.shown_eids, eid_set),
        auth_eids: MapSet.difference(st.auth_eids, eid_set),
        before_oids: MapSet.difference(st.before_oids, oid_set),
        transient_before_oids: MapSet.difference(st.transient_before_oids, oid_set),
        shown_after_oids: MapSet.difference(st.shown_after_oids, oid_set)
    }
  end

  defp advance_after(
         %Events.MoveZone{
           from: {:library, _} = from,
           to: {:library, _} = to,
           object_id: oid,
           new_object_id: new_oid,
           entity_id: eid
         },
         st
       ) do
    oids = Enum.uniq(Enum.filter([oid, new_oid], &is_integer/1))

    %{st | lib_eids: update_omni_lib_move(st.lib_eids, from, to, eid)}
    |> invalidate_lib_oids(oids)
  end

  defp advance_after(
         %Events.MoveZone{
           from: from,
           to: to,
           new_object_id: new_oid,
           entity_id: eid,
           lki_snapshot: lki
         } = ev,
         st
       ) do
    fd? = Events.MoveZone.meta(ev, :face_down?, false)
    lki_fd? = match?(%{face_down?: true}, lki)

    auth =
      if is_integer(eid) and
           ((not fd? and zone_visible_to?(to, st.viewer)) or
              (not lki_fd? and zone_visible_to?(from, st.viewer))),
         do: MapSet.put(st.auth_eids, eid),
         else: st.auth_eids

    trans =
      if is_integer(new_oid) and not MapSet.member?(st.ceased_oids, new_oid) and
           zone_visible_to?(to, st.viewer) do
        MapSet.put(st.transient_before_oids, new_oid)
      else
        st.transient_before_oids
      end

    %{
      st
      | lib_eids: update_omni_lib_move(st.lib_eids, from, to, eid),
        auth_eids: auth,
        transient_before_oids: trans
    }
  end

  defp advance_after(
         %Events.DrawCard{player_id: pid, entity_id: eid},
         st
       ) do
    auth =
      if pid == st.viewer and is_integer(eid),
        do: MapSet.put(st.auth_eids, eid),
        else: st.auth_eids

    %{
      st
      | lib_eids: remove_omni_lib_eid(st.lib_eids, pid, eid),
        auth_eids: auth
    }
  end

  defp advance_after(
         %Events.DiscardCard{player_id: pid, entity_id: eid, move: %Events.MoveZone{} = mz},
         st
       ) do
    eff_eid = eid || mz.entity_id
    hidden_dest? = mz.shuffle_after? or match?({:library, _}, mz.to)

    auth =
      if is_integer(eff_eid) and not hidden_dest? and
           (pid == st.viewer or zone_visible_to?(mz.to, st.viewer)),
         do: MapSet.put(st.auth_eids, eff_eid),
         else: st.auth_eids

    %{
      st
      | lib_eids: update_omni_lib_move(st.lib_eids, mz.from, mz.to, eff_eid),
        auth_eids: auth
    }
  end

  defp advance_after(
         %Events.PlayLand{new_object_id: new_oid, entity_id: eid, move: %Events.MoveZone{} = mz},
         st
       ) do
    eff_eid = eid || mz.entity_id

    trans =
      if is_integer(new_oid) and not MapSet.member?(st.ceased_oids, new_oid) and
           zone_visible_to?(mz.to, st.viewer),
         do: MapSet.put(st.transient_before_oids, new_oid),
         else: st.transient_before_oids

    %{
      st
      | lib_eids: update_omni_lib_move(st.lib_eids, mz.from, mz.to, eff_eid),
        auth_eids: maybe_put_int(st.auth_eids, eff_eid),
        transient_before_oids: trans
    }
  end

  defp advance_after(%Events.PlayLand{entity_id: eid}, st) do
    %{st | auth_eids: maybe_put_int(st.auth_eids, eid)}
  end

  defp advance_after(%Events.CastSpell{object_id: oid, entity_id: eid, player_id: caster_id}, st) do
    if not omni_oid_face_down?(st, oid) or st.viewer == caster_id do
      %{st | auth_eids: maybe_put_int(st.auth_eids, eid)}
    else
      st
    end
  end

  defp advance_after(%Events.CreateToken{object_ids: oids, entity_ids: eids}, st) do
    auth = Enum.reduce(List.wrap(eids), st.auth_eids, &maybe_put_int(&2, &1))
    trans = Enum.reduce(List.wrap(oids), st.transient_before_oids, &maybe_put_int(&2, &1))
    %{st | auth_eids: auth, transient_before_oids: trans}
  end

  defp advance_after(%Events.CreateEmblem{object_id: oid, entity_id: eid}, st) do
    %{
      st
      | auth_eids: maybe_put_int(st.auth_eids, eid),
        transient_before_oids: maybe_put_int(st.transient_before_oids, oid)
    }
  end

  defp advance_after(%Events.CreateSpellCopy{object: %{object_id: oid, entity_id: eid}}, st) do
    %{
      st
      | auth_eids: maybe_put_int(st.auth_eids, eid),
        transient_before_oids: maybe_put_int(st.transient_before_oids, oid)
    }
  end

  defp advance_after(%Events.PutAbilityOnStack{stack_object_id: oid}, st) do
    %{st | transient_before_oids: maybe_put_int(st.transient_before_oids, oid)}
  end

  defp advance_after(%Events.TriggerStacked{stack_object_id: oid}, st) do
    %{st | transient_before_oids: maybe_put_int(st.transient_before_oids, oid)}
  end

  defp advance_after(_ev, st), do: st

  defp current_prev_allowed_oids(st) do
    MapSet.union(st.before_oids, st.transient_before_oids)
  end

  defp current_allowed_oids(st, extra_oids \\ MapSet.new()) do
    st.before_oids
    |> MapSet.union(st.transient_before_oids)
    |> MapSet.union(st.after_public_oids)
    |> MapSet.union(st.shown_after_oids)
    |> MapSet.union(extra_oids)
  end

  defp current_event_created_oids(%Events.CreateToken{object_ids: oids}) when is_list(oids),
    do: Enum.reduce(oids, MapSet.new(), &maybe_put_int(&2, &1))

  defp current_event_created_oids(%Events.CreateSpellCopy{object: %{object_id: oid}}),
    do: maybe_put_int(MapSet.new(), oid)

  defp current_event_created_oids(%Events.CreateEmblem{object_id: oid}),
    do: maybe_put_int(MapSet.new(), oid)

  defp record_event_spec(ev, st) do
    case build_spec_for_event(ev, st) do
      nil ->
        st

      spec ->
        spec =
          spec
          |> Map.put_new(:prev_allowed_oids, current_prev_allowed_oids(st))
          |> Map.put_new(:new_allowed_oids, MapSet.new())

        %{st | specs: [spec | st.specs]}
    end
  end

  # Simple public / no-card-name events
  defp build_spec_for_event(%Events.StartingPlayerChosen{}, st),
    do: plain_spec(:starting_player_chosen, st)

  defp build_spec_for_event(%Events.MulliganDecision{}, st),
    do: plain_spec(:mulligan_decision, st)

  defp build_spec_for_event(%Events.TurnStarted{}, st), do: plain_spec(:turn_started, st)
  defp build_spec_for_event(%Events.PhaseChanged{}, st), do: plain_spec(:phase_changed, st)
  defp build_spec_for_event(%Events.StepChanged{}, st), do: plain_spec(:step_changed, st)
  defp build_spec_for_event(%Events.ScryCompleted{}, st), do: plain_spec(:scry_completed, st)

  defp build_spec_for_event(%Events.SurveilCompleted{}, st),
    do: plain_spec(:surveil_completed, st)

  defp build_spec_for_event(%Events.LibraryBottomPut{}, st),
    do: plain_spec(:library_bottom_put, st)

  defp build_spec_for_event(%Events.LibraryTopPut{}, st), do: plain_spec(:library_top_put, st)
  defp build_spec_for_event(%Events.ShuffleLibrary{}, st), do: plain_spec(:shuffle_library, st)
  defp build_spec_for_event(%Events.LifeChange{}, st), do: plain_spec(:life_change, st)

  defp build_spec_for_event(%Events.AddPlayerCounter{}, st),
    do: plain_spec(:add_player_counter, st)

  defp build_spec_for_event(%Events.RemovePlayerCounter{}, st),
    do: plain_spec(:remove_player_counter, st)

  defp build_spec_for_event(%Events.AddMana{}, st), do: plain_spec(:add_mana, st)
  defp build_spec_for_event(%Events.SpendMana{}, st), do: plain_spec(:spend_mana, st)
  defp build_spec_for_event(%Events.EmptyManaPool{}, st), do: plain_spec(:empty_mana_pool, st)
  defp build_spec_for_event(%Events.ActionCancelled{}, st), do: plain_spec(:action_cancelled, st)
  defp build_spec_for_event(%Events.PlayerLost{}, st), do: plain_spec(:player_lost, st)
  defp build_spec_for_event(%Events.PlayerWon{}, st), do: plain_spec(:player_won, st)
  defp build_spec_for_event(%Events.PlayerConceded{}, st), do: plain_spec(:player_conceded, st)
  defp build_spec_for_event(%Events.GameEnded{}, st), do: plain_spec(:game_ended, st)

  # Hidden-information sensitive events
  defp build_spec_for_event(%Events.DrawCard{failed?: true}, st) do
    %{
      type: :draw_card,
      allowed?: false,
      allowed_oids: current_allowed_oids(st),
      allowed_names: MapSet.new()
    }
  end

  defp build_spec_for_event(
         %Events.DrawCard{
           player_id: pid,
           object_id: old_oid,
           new_object_id: new_oid,
           entity_id: eid
         },
         st
       ) do
    allowed? =
      pid == st.viewer or
        (is_integer(old_oid) and MapSet.member?(st.before_oids, old_oid)) or
        (is_integer(eid) and MapSet.member?(st.shown_eids, eid))

    names =
      if allowed? do
        MapSet.new()
        |> add_oid_names(st, new_oid)
        |> add_oid_names(st, old_oid)
        |> add_eid_names(st, eid)
      else
        MapSet.new()
      end

    %{
      type: :draw_card,
      allowed?: allowed?,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.TurnedFaceUp{object_id: oid}, st) do
    allowed_oids = current_allowed_oids(st)
    names = MapSet.new() |> add_oid_names(st, oid)

    %{
      type: :turned_face_up,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.BecamePlotted{object_id: oid}, st) do
    allowed_oids = current_allowed_oids(st)
    names = MapSet.new() |> add_oid_names(st, oid)

    %{
      type: :became_plotted,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.CardForetold{object_id: oid, player_id: pid}, st) do
    allowed_oids = current_allowed_oids(st)

    names =
      if st.viewer == pid do
        MapSet.new() |> add_oid_names(st, oid)
      else
        MapSet.new()
      end

    %{
      type: :card_foretold,
      allowed?: st.viewer == pid,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(
         %Events.MoveZone{
           from: from,
           to: to,
           object_id: old_oid,
           new_object_id: new_oid,
           entity_id: eid,
           lki_snapshot: lki
         } = ev,
         st
       ) do
    fd? = Events.MoveZone.meta(ev, :face_down?, false)
    prev_allowed_oids = current_prev_allowed_oids(st)
    expected_prev_oid = expected_move_prev_oid(old_oid, prev_allowed_oids)
    expected_new_oid = expected_move_new_oid(new_oid, to, st)
    new_allowed_oids = maybe_put_int(MapSet.new(), expected_new_oid)
    allowed_oids = current_allowed_oids(st, new_allowed_oids)

    lki_fd? = match?(%{face_down?: true}, lki)

    allowed? =
      if fd? or lki_fd? do
        face_down_move_zone_allowed?(ev, lki, fd?, expected_prev_oid, st)
      else
        move_zone_allowed?(from, to, expected_prev_oid, eid, st)
      end

    names = move_zone_allowed_names(allowed?, st, old_oid, new_oid, eid, lki, allowed_oids)

    %{
      type: :move_zone,
      allowed?: allowed?,
      prev_allowed_oids: prev_allowed_oids,
      new_allowed_oids: new_allowed_oids,
      allowed_oids: allowed_oids,
      expected_move: %{
        from: from,
        to: to,
        previous_object_id: expected_prev_oid,
        new_object_id: expected_new_oid
      },
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.PlayLand{} = ev, st) do
    names =
      MapSet.new()
      |> add_oid_names(st, ev.new_object_id)
      |> add_oid_names(st, ev.object_id)
      |> add_eid_names(st, ev.entity_id)
      |> add_lki_names(ev.move && ev.move.lki_snapshot)

    %{
      type: :play_land,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.DiscardCard{} = ev, st) do
    dest = (ev.move && ev.move.to) || {:graveyard, ev.player_id}
    revealed? = match?(%Events.MoveZone{reveal?: true}, ev.move)

    allowed? =
      ev.player_id == st.viewer or
        revealed? or
        zone_visible_to?(dest, st.viewer) or
        (is_integer(ev.entity_id) and MapSet.member?(st.shown_eids, ev.entity_id))

    names =
      if allowed? do
        MapSet.new()
        |> add_oid_names(st, ev.new_object_id)
        |> add_oid_names(st, ev.object_id)
        |> add_eid_names(st, ev.entity_id)
        |> add_lki_names(ev.move && ev.move.lki_snapshot)
      else
        MapSet.new()
      end

    %{
      type: :discard_card,
      allowed?: allowed?,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.CardCycled{} = ev, st) do
    names =
      MapSet.new()
      |> add_oid_names(st, ev.new_object_id)
      |> add_oid_names(st, ev.object_id)
      |> add_eid_names(st, ev.entity_id)

    %{
      type: :card_cycled,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.CastSpell{} = ev, st) do
    allowed_oids = current_allowed_oids(st)
    card_allowed? = not omni_oid_face_down?(st, ev.object_id) or st.viewer == ev.player_id

    base_names =
      if card_allowed? do
        MapSet.new()
        |> add_oid_names(st, ev.object_id)
        |> add_eid_names(st, ev.entity_id)
      else
        MapSet.new()
      end

    names = add_stack_target_names(base_names, st, ev.object_id, allowed_oids)

    %{
      type: :cast_spell,
      allowed?: card_allowed?,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.ActivateAbility{} = ev, st) do
    allowed_oids = current_allowed_oids(st)

    # CR 602.2a / CR 605.3b / CR 701.20a: Stack activated abilities and hidden-zone mana
    # abilities flagged source_revealed?: true reveal their source card's identity to all viewers.
    src_allowed? =
      is_integer(ev.stack_object_id) or
        Map.get(ev, :source_revealed?, false) == true or
        (is_integer(ev.source_object_id) and
           (MapSet.member?(allowed_oids, ev.source_object_id) or
              lki_zone_visible?(st, ev.source_object_id))) or
        (is_integer(ev.source_entity_id) and MapSet.member?(st.auth_eids, ev.source_entity_id))

    base_names =
      if src_allowed? do
        MapSet.new()
        |> add_oid_names(st, ev.source_object_id)
        |> add_eid_names(st, ev.source_entity_id)
      else
        MapSet.new()
      end

    names =
      if is_integer(ev.stack_object_id) do
        add_stack_target_names(base_names, st, ev.stack_object_id, allowed_oids)
      else
        base_names
      end

    %{
      type: :activate_ability,
      allowed?: src_allowed?,
      expected_stack_object_id: ev.stack_object_id,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.ResolveSpell{} = ev, st) do
    fd? = omni_oid_face_down?(st, ev.object_id) or omni_oid_face_down?(st, ev.new_object_id)
    card_allowed? = not fd? or st.viewer == ev.player_id

    names =
      if card_allowed? do
        MapSet.new()
        |> add_oid_names(st, ev.object_id)
        |> add_oid_names(st, ev.new_object_id)
        |> add_eid_names(st, ev.entity_id)
      else
        MapSet.new()
      end

    %{
      type: :resolve_spell,
      allowed?: card_allowed?,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.ResolveAbility{} = ev, st) do
    prev_allowed_oids = current_prev_allowed_oids(st)
    allowed_oids = current_allowed_oids(st)
    names = add_stack_object_names(MapSet.new(), st, ev.object_id, ev.lki_snapshot, allowed_oids)

    %{
      type: :resolve_ability,
      allowed?: true,
      prev_allowed_oids: prev_allowed_oids,
      expected_stack_object_id: ev.object_id,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.CounterStackObject{} = ev, st) do
    prev_allowed_oids = current_prev_allowed_oids(st)
    allowed_oids = current_allowed_oids(st)
    names = add_stack_object_names(MapSet.new(), st, ev.object_id, ev.lki_snapshot, allowed_oids)

    %{
      type: :counter_stack_object,
      allowed?: true,
      prev_allowed_oids: prev_allowed_oids,
      expected_stack_object_id: ev.object_id,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.CreateSpellCopy{object: obj} = ev, st) do
    allowed_oids = current_allowed_oids(st, current_event_created_oids(ev))
    oid = obj && obj.object_id
    base_name = obj && obj.base && obj.base.name

    names =
      singleton_name_set(base_name)
      |> add_oid_names(st, oid)
      |> add_target_map_names(st, obj && obj.stack_data && obj.stack_data[:targets], allowed_oids)

    %{
      type: :create_spell_copy,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.RetargetStackObject{} = ev, st) do
    allowed_oids = current_allowed_oids(st)

    names =
      MapSet.new()
      |> add_stack_object_names(st, ev.object_id, nil, allowed_oids)
      |> add_target_map_names(st, ev.new_targets, allowed_oids)

    %{
      type: :retarget_stack_object,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.TriggerQueued{} = ev, st) do
    trigger_spec(
      :trigger_queued,
      ev.source_zone,
      ev.source_object_id,
      ev.source_entity_id,
      ev.source_name,
      nil,
      nil,
      st
    )
  end

  defp build_spec_for_event(%Events.TriggerStacked{} = ev, st) do
    trigger_spec(
      :trigger_stacked,
      ev.source_zone,
      ev.source_object_id,
      ev.source_entity_id,
      ev.source_name,
      ev.stack_data && ev.stack_data[:targets],
      ev.stack_object_id,
      st
    )
  end

  defp build_spec_for_event(%Events.TriggerRemoved{} = ev, st) do
    trigger_spec(
      :trigger_removed,
      nil,
      ev.source_object_id,
      ev.source_entity_id,
      ev.source_name,
      nil,
      nil,
      st
    )
  end

  defp build_spec_for_event(%Events.CardsShown{entity_ids: eids, viewers: viewers}, st) do
    allowed? = viewer_authorized?(st.viewer, viewers, st.turn_order)

    names =
      if allowed? do
        Enum.reduce(eids, MapSet.new(), &add_eid_names(&2, st, &1))
      else
        MapSet.new()
      end

    %{
      type: :cards_shown,
      allowed?: allowed?,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.DeclareAttackers{attackers: attackers}, st) do
    allowed_oids = current_allowed_oids(st)

    names =
      Enum.reduce(attackers, MapSet.new(), fn {aid, target}, acc ->
        acc
        |> add_oid_names(st, aid)
        |> add_target_ref_name(st, target, allowed_oids)
      end)

    %{
      type: :declare_attackers,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.DeclareBlockers{blockers: blockers}, st) do
    names =
      Enum.reduce(blockers, MapSet.new(), fn {bid, aids}, acc ->
        acc = add_oid_names(acc, st, bid)
        Enum.reduce(aids, acc, &add_oid_names(&2, st, &1))
      end)

    %{
      type: :declare_blockers,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.DealDamage{} = ev, st) do
    allowed_oids = current_allowed_oids(st)

    names =
      MapSet.new()
      |> add_oid_names(st, ev.source_id)
      |> add_target_ref_name(st, ev.target, allowed_oids)

    %{
      type: :deal_damage,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.PhaseOut{object_id: oid}, st),
    do: single_oid_public_spec(:phase_out, oid, st)

  defp build_spec_for_event(%Events.PhaseIn{object_id: oid}, st),
    do: single_oid_public_spec(:phase_in, oid, st)

  defp build_spec_for_event(%Events.TapPermanent{object_id: oid}, st),
    do: single_oid_public_spec(:tap_permanent, oid, st)

  defp build_spec_for_event(%Events.UntapPermanent{object_id: oid}, st),
    do: single_oid_public_spec(:untap_permanent, oid, st)

  defp build_spec_for_event(%Events.ControlChanged{object_id: oid}, st),
    do: single_oid_public_spec(:control_changed, oid, st)

  defp build_spec_for_event(%Events.UnattachPermanent{object_id: oid}, st),
    do: single_oid_public_spec(:unattach_permanent, oid, st)

  defp build_spec_for_event(%Events.DestroyPermanent{} = ev, st) do
    names =
      MapSet.new()
      |> add_oid_names(st, ev.object_id)
      |> add_oid_names(st, ev.new_object_id)
      |> add_lki_names(ev.lki_snapshot)

    %{
      type: :destroy_permanent,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.RegeneratePermanent{object_id: oid}, st),
    do: single_oid_public_spec(:regenerate_permanent, oid, st)

  defp build_spec_for_event(%Events.AttachPermanent{object_id: oid, target_id: tid}, st) do
    allowed_oids = current_allowed_oids(st)

    names =
      MapSet.new()
      |> add_oid_names(st, oid)
      |> then(fn acc ->
        if is_integer(tid) and MapSet.member?(allowed_oids, tid),
          do: add_oid_names(acc, st, tid),
          else: acc
      end)

    %{
      type: :attach_permanent,
      allowed?: true,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.CreateToken{token_def: tdef, object_ids: oids} = ev, st) do
    names =
      singleton_name_set(tdef && tdef.name)
      |> then(fn acc -> Enum.reduce(List.wrap(oids), acc, &add_oid_names(&2, st, &1)) end)

    %{
      type: :create_token,
      allowed?: true,
      allowed_oids: current_allowed_oids(st, current_event_created_oids(ev)),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.Investigate{object_ids: oids}, st) do
    names = Enum.reduce(List.wrap(oids), MapSet.new(), &add_oid_names(&2, st, &1))

    %{
      type: :investigate,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.Explore{}, _st), do: nil

  defp build_spec_for_event(%Events.ExploreCompleted{object_id: oid}, st) do
    %{
      type: :explore_completed,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: add_oid_names(MapSet.new(), st, oid)
    }
  end

  defp build_spec_for_event(%Events.CreateEmblem{emblem_name: ename, object_id: oid} = ev, st) do
    names =
      singleton_name_set(ename)
      |> add_oid_names(st, oid)

    %{
      type: :create_emblem,
      allowed?: true,
      allowed_oids: current_allowed_oids(st, current_event_created_oids(ev)),
      allowed_names: names
    }
  end

  defp build_spec_for_event(%Events.BecomeRenowned{object_id: oid}, st) do
    counter_spec(:become_renowned, oid, st)
  end

  defp build_spec_for_event(%Events.AddCounter{object_id: oid}, st) do
    counter_spec(:add_counter, oid, st)
  end

  defp build_spec_for_event(%Events.RemoveCounter{object_id: oid}, st) do
    counter_spec(:remove_counter, oid, st)
  end

  # Internal plumbing events (produce no filtered event)
  defp build_spec_for_event(%mod{}, _)
       when mod in [
              Events.BecomesTargeted,
              Events.CeaseToExist,
              Events.ClearDamage,
              Events.CreateDelayedTrigger,
              Events.ExpireContinuousEffects,
              Events.MoveCounter,
              Events.OptionalActionDeclined,
              Events.PutAbilityOnStack,
              Events.RecordAbilityResolution,
              Events.RegisterContinuousEffect,
              Events.RegisterReplacementEffect,
              Events.ReplacementsOrdered,
              Events.ScheduleExtraPhase,
              Events.UpdatePreventionShield
            ],
       do: nil

  defp build_spec_for_event(event, _),
    do: raise(ArgumentError, "unhandled oracle/checks event #{inspect(event)}")

  defp expected_move_prev_oid(oid, prev_allowed_oids) when is_integer(oid) do
    if MapSet.member?(prev_allowed_oids, oid), do: oid, else: nil
  end

  defp expected_move_prev_oid(_oid, _prev_allowed_oids), do: nil

  defp expected_move_new_oid(oid, to, st) when is_integer(oid) do
    if not MapSet.member?(st.ceased_oids, oid) and zone_visible_to?(to, st.viewer),
      do: oid,
      else: nil
  end

  defp expected_move_new_oid(_oid, _to, _st), do: nil

  defp face_down_move_zone_allowed?(ev, lki, fd?, expected_prev_oid, st) do
    from_ok? = face_down_move_from_allowed?(ev, lki, expected_prev_oid, st)
    to_ok? = not fd? and zone_visible_to?(ev.to, st.viewer)

    from_ok? or to_ok? or
      (is_integer(ev.entity_id) and MapSet.member?(st.shown_eids, ev.entity_id))
  end

  defp face_down_move_from_allowed?(
         %{from: :exile, owner_id: owner_id},
         %{face_down?: true, face_down_kind: :foretold},
         _expected_prev_oid,
         st
       ) do
    owner_id == st.viewer
  end

  defp face_down_move_from_allowed?(
         %{from: :exile},
         %{face_down?: true},
         _expected_prev_oid,
         _st
       ),
       do: false

  defp face_down_move_from_allowed?(
         _ev,
         %{face_down?: true, controller_id: lki_ctrl},
         _expected_prev_oid,
         st
       ),
       do: lki_ctrl == st.viewer

  defp face_down_move_from_allowed?(
         %{controller_id: ctrl_id},
         %{face_down?: true},
         _expected_prev_oid,
         st
       ),
       do: ctrl_id == st.viewer

  defp face_down_move_from_allowed?(%{from: from}, _lki, expected_prev_oid, st) do
    zone_visible_to?(from, st.viewer) or not is_nil(expected_prev_oid)
  end

  defp move_zone_allowed?(from, to, expected_prev_oid, eid, st) do
    zone_visible_to?(from, st.viewer) or
      zone_visible_to?(to, st.viewer) or
      not is_nil(expected_prev_oid) or
      (is_integer(eid) and MapSet.member?(st.shown_eids, eid))
  end

  defp move_zone_allowed_names(true, st, old_oid, new_oid, eid, lki, allowed_oids) do
    case find_event_stack_ability_sd(st, old_oid, lki) do
      {:ok, _sd} ->
        add_stack_object_names(MapSet.new(), st, old_oid, lki, allowed_oids)

      :not_ability ->
        MapSet.new()
        |> add_oid_names(st, new_oid)
        |> add_oid_names(st, old_oid)
        |> add_eid_names(st, eid)
        |> add_lki_names(lki)
    end
  end

  defp move_zone_allowed_names(false, _st, _old_oid, _new_oid, _eid, _lki, _allowed_oids),
    do: MapSet.new()

  defp plain_spec(type, st) do
    %{
      type: type,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: MapSet.new()
    }
  end

  defp single_oid_public_spec(type, oid, st) do
    %{
      type: type,
      allowed?: true,
      allowed_oids: current_allowed_oids(st),
      allowed_names: add_oid_names(MapSet.new(), st, oid)
    }
  end

  defp counter_spec(type, oid, st) do
    allowed_oids = current_allowed_oids(st)
    allowed? = is_integer(oid) and MapSet.member?(allowed_oids, oid)
    names = if allowed?, do: add_oid_names(MapSet.new(), st, oid), else: MapSet.new()

    %{
      type: type,
      allowed?: allowed?,
      allowed_oids: allowed_oids,
      allowed_names: names
    }
  end

  defp trigger_spec(type, src_zone, src_oid, src_eid, src_name, targets, stack_oid, st) do
    extra_oids =
      if type == :trigger_stacked, do: maybe_put_int(MapSet.new(), stack_oid), else: MapSet.new()

    allowed_oids = current_allowed_oids(st, extra_oids)

    src_allowed? =
      zone_visible_to?(src_zone, st.viewer) or
        (is_integer(src_oid) and
           (MapSet.member?(allowed_oids, src_oid) or lki_zone_visible?(st, src_oid))) or
        (is_integer(src_eid) and MapSet.member?(st.auth_eids, src_eid))

    base_names =
      if src_allowed? do
        singleton_name_set(src_name)
        |> add_oid_names(st, src_oid)
        |> add_eid_names(st, src_eid)
      else
        MapSet.new()
      end

    names = add_target_map_names(base_names, st, targets, allowed_oids)

    base = %{
      type: type,
      allowed?: src_allowed?,
      allowed_oids: allowed_oids,
      allowed_names: names
    }

    if type == :trigger_stacked do
      Map.put(base, :expected_stack_object_id, stack_oid)
    else
      base
    end
  end

  defp lki_zone_visible?(st, oid) when is_integer(oid) do
    after_z = get_in(st.after_omni, [:lki, oid, :zone])
    before_z = get_in(st.before_omni, [:lki, oid, :zone])
    zone_visible_to?(after_z, st.viewer) or zone_visible_to?(before_z, st.viewer)
  end

  defp add_stack_object_names(acc, st, oid, lki, allowed_oids) do
    case find_event_stack_ability_sd(st, oid, lki) do
      {:ok, sd} ->
        if event_ability_source_allowed?(st, sd, allowed_oids) do
          src_oid = Map.get(sd, :source_object_id)
          src_eid = Map.get(sd, :source_entity_id)

          acc
          |> MapSet.union(singleton_name_set(Map.get(sd, :source_name)))
          |> add_oid_names(st, src_oid)
          |> add_eid_names(st, src_eid)
        else
          acc
        end

      :not_ability ->
        acc
        |> add_oid_names(st, oid)
        |> add_lki_names(lki)
    end
  end

  defp find_event_stack_ability_sd(_st, _oid, %{kind: :ability, stack_data: %{} = sd}),
    do: {:ok, sd}

  defp find_event_stack_ability_sd(st, oid, _lki) when is_integer(oid) do
    cond do
      match?(%{kind: :ability, stack_data: %{}}, Map.get(st.after_omni.objects, oid)) ->
        {:ok, st.after_omni.objects[oid].stack_data}

      match?(%{kind: :ability, stack_data: %{}}, Map.get(st.before_omni.objects, oid)) ->
        {:ok, st.before_omni.objects[oid].stack_data}

      true ->
        :not_ability
    end
  end

  defp find_event_stack_ability_sd(_st, _oid, _lki), do: :not_ability

  defp event_ability_source_allowed?(st, sd, allowed_oids) do
    Map.get(sd, :kind) == :ability or
      Map.get(sd, :source_revealed?, false) == true or
      zone_visible_to?(Map.get(sd, :source_zone), st.viewer) or
      source_oid_authorized?(st, Map.get(sd, :source_object_id), allowed_oids) or
      source_eid_authorized?(st, Map.get(sd, :source_entity_id))
  end

  defp source_oid_authorized?(st, src_oid, allowed_oids) when is_integer(src_oid) do
    MapSet.member?(allowed_oids, src_oid) or lki_zone_visible?(st, src_oid)
  end

  defp source_oid_authorized?(_st, _src_oid, _allowed_oids), do: false

  defp source_eid_authorized?(st, src_eid) when is_integer(src_eid),
    do: MapSet.member?(st.auth_eids, src_eid)

  defp source_eid_authorized?(_st, _src_eid), do: false

  # --- L1: Zero Structs or Forbidden Internal Keys ---

  defp check_l1_no_internal_ids(term, viewer) do
    case find_l1_violation(term) do
      nil -> :ok
      msg -> {:fail, "event leak (L1) for #{viewer}: #{msg}"}
    end
  end

  defp find_l1_violation(term) when is_struct(term) do
    "raw struct #{inspect(term.__struct__)} leaked in filtered events"
  end

  defp find_l1_violation(map) when is_map(map) do
    Enum.find_value(map, fn {k, v} ->
      if MapSet.member?(@forbidden_keys, k) do
        "forbidden internal key #{inspect(k)} leaked"
      else
        find_l1_violation(k) || find_l1_violation(v)
      end
    end)
  end

  defp find_l1_violation(list) when is_list(list) do
    Enum.find_value(list, &find_l1_violation/1)
  end

  defp find_l1_violation(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.find_value(&find_l1_violation/1)
  end

  defp find_l1_violation(_other), do: nil

  # --- Aligned Per-Event Checks (L2, L2b, L3, L4, L5) ---

  defp check_aligned_events(filtered, specs, all_known_names, viewer) do
    if length(filtered) != length(specs) do
      {:fail,
       "event leak (L3) for #{viewer}: filtered event count mismatch (expected #{length(specs)}, got #{length(filtered)})"}
    else
      check_aligned_pairs(filtered, specs, all_known_names, viewer)
    end
  end

  defp check_aligned_pairs(filtered, specs, all_known_names, viewer) do
    filtered
    |> Enum.zip(specs)
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {{fev, spec}, idx}, :ok ->
      case check_one_aligned_event(fev, spec, idx, all_known_names, viewer) do
        :ok -> {:cont, :ok}
        {:fail, _} = fail -> {:halt, fail}
      end
    end)
  end

  defp check_one_aligned_event(fev, spec, idx, all_known_names, viewer) do
    if not is_map(fev) or Map.get(fev, :type) != spec.type do
      {:fail,
       "event leak (L3) for #{viewer}: event type mismatch at index #{idx} (expected #{inspect(spec.type)}, got #{inspect(is_map(fev) && Map.get(fev, :type))})"}
    else
      with :ok <- check_l2_authorized_oids(fev, spec, viewer),
           :ok <- check_l3_event(fev, spec, viewer),
           :ok <- check_l5_move_zone_links(fev, spec, viewer) do
        check_l4_event_names(fev, spec.allowed_names, all_known_names, viewer)
      end
    end
  end

  # --- L2 & L2b: Object IDs Anywhere Must Be Authorized (With Role-Specific Before/After Checks) ---

  defp check_l2_authorized_oids(term, spec, viewer) do
    with :ok <- check_l2b_role_oids(term, spec.prev_allowed_oids, spec.new_allowed_oids, viewer) do
      case find_l2_violation(term, spec.allowed_oids) do
        nil -> :ok
        oid -> {:fail, "event leak (L2) for #{viewer}: unauthorized object_id #{oid}"}
      end
    end
  end

  defp check_l2b_role_oids(term, prev_allowed, new_allowed, viewer) do
    case find_l2b_violation(term, prev_allowed, new_allowed) do
      nil ->
        :ok

      {:prev, oid} ->
        {:fail,
         "event leak (L2b) for #{viewer}: previous_object_id #{oid} was not visible before the event"}

      {:new, oid} ->
        {:fail,
         "event leak (L2b) for #{viewer}: new_object_id #{oid} is not visible after the event"}
    end
  end

  defp find_l2b_violation(map, prev_allowed, new_allowed) when is_map(map) do
    Enum.find_value(map, fn {k, v} ->
      check_l2b_kv(k, v, prev_allowed, new_allowed) ||
        find_l2b_violation(k, prev_allowed, new_allowed) ||
        find_l2b_violation(v, prev_allowed, new_allowed)
    end)
  end

  defp find_l2b_violation(list, prev_allowed, new_allowed) when is_list(list) do
    Enum.find_value(list, &find_l2b_violation(&1, prev_allowed, new_allowed))
  end

  defp find_l2b_violation(tuple, prev_allowed, new_allowed) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.find_value(&find_l2b_violation(&1, prev_allowed, new_allowed))
  end

  defp find_l2b_violation(_other, _prev_allowed, _new_allowed), do: nil

  defp check_l2b_kv(k, oid, prev_allowed, new_allowed) when is_integer(oid) do
    cond do
      MapSet.member?(@prev_object_id_keys, k) and not MapSet.member?(prev_allowed, oid) ->
        {:prev, oid}

      MapSet.member?(@new_object_id_keys, k) and not MapSet.member?(new_allowed, oid) ->
        {:new, oid}

      true ->
        nil
    end
  end

  defp check_l2b_kv(_k, _v, _prev_allowed, _new_allowed), do: nil

  defp find_l2_violation({:object, oid}, allowed_oids) when is_integer(oid) do
    if MapSet.member?(allowed_oids, oid), do: nil, else: oid
  end

  defp find_l2_violation(tuple, allowed_oids) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.find_value(&find_l2_violation(&1, allowed_oids))
  end

  defp find_l2_violation(map, allowed_oids) when is_map(map) do
    Enum.find_value(map, fn {k, v} ->
      check_l2_kv(k, v, allowed_oids) ||
        find_l2_violation(k, allowed_oids) ||
        find_l2_violation(v, allowed_oids)
    end)
  end

  defp find_l2_violation(list, allowed_oids) when is_list(list) do
    Enum.find_value(list, &find_l2_violation(&1, allowed_oids))
  end

  defp find_l2_violation(_other, _allowed_oids), do: nil

  defp check_l2_kv(k, oid, allowed_oids) when is_integer(oid) do
    if MapSet.member?(@object_id_keys, k) and not MapSet.member?(allowed_oids, oid) do
      oid
    else
      nil
    end
  end

  defp check_l2_kv(k, list, allowed_oids) when is_list(list) do
    if MapSet.member?(@object_id_list_keys, k) do
      Enum.find(list, fn
        oid when is_integer(oid) -> not MapSet.member?(allowed_oids, oid)
        _ -> false
      end)
    else
      nil
    end
  end

  defp check_l2_kv(_k, _v, _allowed_oids), do: nil

  # --- L3: Per-Event Hidden Identity Checks ---

  defp omni_oid_face_down?(_st, nil), do: false

  defp omni_oid_face_down?(st, oid) do
    match?(%{face_down?: true}, Map.get(st.after_omni.objects, oid)) or
      match?(%{face_down?: true}, Map.get(st.before_omni.objects, oid)) or
      match?(%{face_down?: true}, Map.get(st.after_omni.lki, oid)) or
      match?(%{face_down?: true}, Map.get(st.before_omni.lki, oid))
  end

  defp check_l3_event(%{type: type} = fev, %{allowed?: false}, viewer)
       when type in [
              :draw_card,
              :move_zone,
              :discard_card,
              :become_renowned,
              :add_counter,
              :remove_counter,
              :cast_spell,
              :resolve_spell,
              :card_foretold
            ] do
    if Map.get(fev, :card) != nil do
      {:fail, "event leak (L3) for #{viewer}: hidden #{type} exposed #{inspect(fev[:card])}"}
    else
      :ok
    end
  end

  defp check_l3_event(%{type: type} = fev, %{allowed?: false} = spec, viewer)
       when type in [:activate_ability, :trigger_queued, :trigger_stacked, :trigger_removed] do
    with :ok <- check_stack_event_oid(fev, spec, viewer) do
      if Map.get(fev, :source) != nil do
        {:fail, "event leak (L3) for #{viewer}: hidden #{type} exposed #{inspect(fev[:source])}"}
      else
        :ok
      end
    end
  end

  defp check_l3_event(%{type: type} = fev, spec, viewer)
       when type in [:activate_ability, :trigger_stacked, :resolve_ability, :counter_stack_object] do
    check_stack_event_oid(fev, spec, viewer)
  end

  defp check_l3_event(%{type: :cards_shown} = fev, %{allowed?: false}, viewer) do
    if Map.get(fev, :cards) != nil do
      {:fail,
       "event leak (L3) for #{viewer}: unauthorized cards_shown exposed #{inspect(fev[:cards])}"}
    else
      :ok
    end
  end

  defp check_l3_event(%{type: type} = fev, _spec, viewer)
       when type in @hidden_library_event_types do
    case Enum.find(@hidden_library_leak_keys, &Map.has_key?(fev, &1)) do
      nil ->
        :ok

      bad_key ->
        {:fail, "event leak (L3) for #{viewer}: #{type} exposed key #{inspect(bad_key)}"}
    end
  end

  defp check_l3_event(_fev, _spec, _viewer), do: :ok

  # Verifies exact `stack_object_id` presence and value on filtered stack-ability
  # and stack-counter events (`:activate_ability`, `:trigger_stacked`,
  # `:resolve_ability`, and `:counter_stack_object`).
  defp check_stack_event_oid(
         %{type: :activate_ability} = fev,
         %{expected_stack_object_id: expected},
         viewer
       ) do
    has_key? = Map.has_key?(fev, :stack_object_id)
    actual = Map.get(fev, :stack_object_id)

    if has_key? and actual == expected do
      :ok
    else
      {:fail,
       "stack_object_id check (4) for #{viewer} on :activate_ability: expected #{inspect(expected)}, got #{if(has_key?, do: inspect(actual), else: :missing)}"}
    end
  end

  defp check_stack_event_oid(
         %{type: :trigger_stacked} = fev,
         %{expected_stack_object_id: expected},
         viewer
       ) do
    actual = Map.get(fev, :stack_object_id)

    if is_integer(expected) and actual == expected do
      :ok
    else
      {:fail,
       "stack_object_id check (4) for #{viewer} on :trigger_stacked: expected #{inspect(expected)}, got #{inspect(actual)}"}
    end
  end

  defp check_stack_event_oid(
         %{type: type} = fev,
         %{expected_stack_object_id: expected, prev_allowed_oids: prev_allowed_oids},
         viewer
       )
       when type in [:resolve_ability, :counter_stack_object] do
    has_key? = Map.has_key?(fev, :stack_object_id)
    actual = Map.get(fev, :stack_object_id)

    cond do
      not (is_integer(expected) and MapSet.member?(prev_allowed_oids, expected)) ->
        {:fail,
         "stack_object_id check (4) for #{viewer} on #{inspect(type)}: raw stack object_id #{inspect(expected)} is not in prev_allowed_oids"}

      has_key? and actual == expected ->
        :ok

      true ->
        {:fail,
         "stack_object_id check (4) for #{viewer} on #{inspect(type)}: expected #{inspect(expected)}, got #{if(has_key?, do: inspect(actual), else: :missing)}"}
    end
  end

  defp check_stack_event_oid(_fev, _spec, _viewer), do: :ok

  # --- L5: Visible-Move Link Completeness on :move_zone ---

  defp check_l5_move_zone_links(
         %{type: :move_zone} = fev,
         %{
           expected_move: %{
             from: exp_from,
             to: exp_to,
             previous_object_id: exp_prev,
             new_object_id: exp_new
           }
         },
         viewer
       ) do
    cond do
      not Map.has_key?(fev, :previous_object_id) ->
        {:fail,
         "event link check (L5) for #{viewer} on :move_zone: missing :previous_object_id (expected #{inspect(exp_prev)})"}

      not Map.has_key?(fev, :new_object_id) ->
        {:fail,
         "event link check (L5) for #{viewer} on :move_zone: missing :new_object_id (expected #{inspect(exp_new)})"}

      Map.get(fev, :from) != exp_from or Map.get(fev, :to) != exp_to ->
        {:fail,
         "event link check (L5) for #{viewer} on :move_zone: expected #{inspect(exp_from)} -> #{inspect(exp_to)}, got #{inspect(Map.get(fev, :from))} -> #{inspect(Map.get(fev, :to))}"}

      Map.get(fev, :previous_object_id) != exp_prev ->
        {:fail,
         "event link check (L5) for #{viewer} on :move_zone: expected previous_object_id #{inspect(exp_prev)}, got #{inspect(Map.get(fev, :previous_object_id))}"}

      Map.get(fev, :new_object_id) != exp_new ->
        {:fail,
         "event link check (L5) for #{viewer} on :move_zone: expected new_object_id #{inspect(exp_new)}, got #{inspect(Map.get(fev, :new_object_id))}"}

      true ->
        :ok
    end
  end

  defp check_l5_move_zone_links(_fev, _spec, _viewer), do: :ok

  # --- L4: Per-Event Chronological Card/Object Name Authorization ---

  defp check_l4_event_names(fev, allowed_names, all_known_names, viewer) do
    case find_l4_violation(fev, allowed_names, all_known_names) do
      nil -> :ok
      name -> {:fail, "event leak (L4) for #{viewer}: unauthorized card name #{inspect(name)}"}
    end
  end

  defp find_l4_violation(map, allowed_names, all_known_names) when is_map(map) do
    Enum.find_value(map, fn {k, v} ->
      check_l4_kv(k, v, allowed_names, all_known_names)
    end)
  end

  defp find_l4_violation(list, allowed_names, all_known_names) when is_list(list) do
    Enum.find_value(list, &find_l4_violation(&1, allowed_names, all_known_names))
  end

  defp find_l4_violation(tuple, allowed_names, all_known_names) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.find_value(&find_l4_violation(&1, allowed_names, all_known_names))
  end

  defp find_l4_violation(str, allowed_names, all_known_names)
       when is_binary(str) and str != "" do
    if MapSet.member?(all_known_names, str) and not MapSet.member?(allowed_names, str) do
      str
    else
      nil
    end
  end

  defp find_l4_violation(_other, _allowed_names, _all_known_names), do: nil

  defp check_l4_kv(k, v, allowed_names, all_known_names) do
    cond do
      MapSet.member?(@name_keys, k) and is_binary(v) and v != "" ->
        if MapSet.member?(allowed_names, v), do: nil, else: v

      MapSet.member?(@non_name_string_keys, k) and is_binary(v) ->
        find_l4_violation(k, allowed_names, all_known_names)

      true ->
        find_l4_violation(k, allowed_names, all_known_names) ||
          find_l4_violation(v, allowed_names, all_known_names)
    end
  end

  # --- Index Builders & Lookup Helpers ---

  defp collect_omni_libraries(before_omni) do
    Enum.reduce(before_omni.objects, {%{}, %{}}, fn
      {oid, %{zone_key: {:library, pid}, entity_id: eid}}, {oids_acc, eids_acc} ->
        o = Map.update(oids_acc, pid, MapSet.new([oid]), &MapSet.put(&1, oid))

        e =
          if is_integer(eid),
            do: Map.update(eids_acc, pid, MapSet.new([eid]), &MapSet.put(&1, eid)),
            else: eids_acc

        {o, e}

      _, acc ->
        acc
    end)
  end

  defp build_oid_to_eid(before_omni, after_omni, raw_events) do
    base =
      %{}
      |> merge_omni_oid_to_eid(before_omni)
      |> merge_omni_oid_to_eid(after_omni)

    Enum.reduce(raw_events, base, &add_raw_event_oid_to_eid/2)
  end

  defp merge_omni_oid_to_eid(acc, omni) do
    from_objs =
      Enum.reduce(omni.objects, acc, fn
        {oid, %{entity_id: eid}}, m when is_integer(eid) -> Map.put(m, oid, eid)
        _, m -> m
      end)

    Enum.reduce(Map.get(omni, :lki, %{}), from_objs, fn
      {oid, %{entity_id: eid}}, m when is_integer(eid) -> Map.put_new(m, oid, eid)
      _, m -> m
    end)
  end

  defp add_raw_event_oid_to_eid(
         %Events.MoveZone{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc |> maybe_put_map(old_oid, eid) |> maybe_put_map(new_oid, eid)
  end

  defp add_raw_event_oid_to_eid(
         %Events.DrawCard{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc |> maybe_put_map(old_oid, eid) |> maybe_put_map(new_oid, eid)
  end

  defp add_raw_event_oid_to_eid(
         %Events.DiscardCard{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc |> maybe_put_map(old_oid, eid) |> maybe_put_map(new_oid, eid)
  end

  defp add_raw_event_oid_to_eid(
         %Events.PlayLand{object_id: old_oid, new_object_id: new_oid, entity_id: eid},
         acc
       )
       when is_integer(eid) do
    acc |> maybe_put_map(old_oid, eid) |> maybe_put_map(new_oid, eid)
  end

  defp add_raw_event_oid_to_eid(
         %Events.CeaseToExist{object_id: oid, lki_snapshot: %{entity_id: eid}},
         acc
       )
       when is_integer(oid) and is_integer(eid) do
    Map.put_new(acc, oid, eid)
  end

  defp add_raw_event_oid_to_eid(_ev, acc), do: acc

  defp build_name_indexes(before_omni, after_omni, raw_events) do
    acc0 = {%{}, %{}, MapSet.new()}

    acc1 =
      acc0
      |> merge_omni_names(before_omni)
      |> merge_omni_names(after_omni)

    Enum.reduce(raw_events, acc1, &add_raw_event_names/2)
  end

  defp merge_omni_names(acc, omni) do
    from_objs =
      Enum.reduce(omni.objects, acc, fn {oid, obj}, {o_map, e_map, all} ->
        eid = Map.get(obj, :entity_id)

        if Map.get(obj, :kind) == :ability do
          # Record source_name in all_known_names so L4 detects leaks, without binding
          # it to the stack ability's oid unconditionally.
          put_all_names({o_map, e_map, all}, extract_omni_obj_names(obj))
        else
          names = extract_omni_obj_names(obj)
          put_indexed_names({o_map, e_map, all}, oid, eid, names)
        end
      end)

    Enum.reduce(Map.get(omni, :lki, %{}), from_objs, fn {oid, entry}, {o_map, e_map, all} ->
      eid = Map.get(entry, :entity_id)
      names = extract_lki_entry_names(entry)

      if Map.get(entry, :zone) == :stack and is_binary(Map.get(entry, :source_name)) do
        put_all_names({o_map, e_map, all}, names)
      else
        put_indexed_names({o_map, e_map, all}, oid, eid, names)
      end
    end)
  end

  defp extract_lki_entry_names(entry) do
    n1 = if is_binary(entry[:name]) and entry.name != "", do: [entry.name], else: []

    if is_binary(entry[:source_name]) and entry.source_name != "",
      do: [entry.source_name | n1],
      else: n1
  end

  defp extract_omni_obj_names(obj) do
    base =
      if is_binary(obj[:name]) and obj.name != "", do: [obj.name], else: []

    case obj[:stack_data] do
      %{source_name: sn} when is_binary(sn) and sn != "" -> [sn | base]
      _ -> base
    end
  end

  defp add_raw_event_names(
         %Events.MoveZone{
           object_id: old_oid,
           new_object_id: new_oid,
           entity_id: eid,
           lki_snapshot: lki
         },
         acc
       ) do
    names = extract_lki_names(lki)

    if match?(%{kind: :ability}, lki) do
      put_all_names(acc, names)
    else
      acc
      |> put_indexed_names(old_oid, eid, names)
      |> put_indexed_names(new_oid, eid, names)
    end
  end

  defp add_raw_event_names(%Events.CreateToken{token_def: tdef, object_ids: oids}, acc) do
    names = if (tdef && is_binary(tdef.name)) and tdef.name != "", do: [tdef.name], else: []

    Enum.reduce(List.wrap(oids), put_all_names(acc, names), fn oid, a ->
      put_indexed_names(a, oid, nil, names)
    end)
  end

  defp add_raw_event_names(
         %Events.CreateEmblem{emblem_name: name, object_id: oid, entity_id: eid},
         acc
       ) do
    names = if is_binary(name) and name != "", do: [name], else: []
    put_indexed_names(acc, oid, eid, names)
  end

  defp add_raw_event_names(%Events.CreateSpellCopy{object: obj}, acc) do
    names =
      case obj do
        %{base: %{name: name}} when is_binary(name) and name != "" -> [name]
        _ -> []
      end

    put_indexed_names(acc, obj && obj.object_id, obj && obj.entity_id, names)
  end

  defp add_raw_event_names(
         %Events.DestroyPermanent{object_id: oid, new_object_id: noid, lki_snapshot: lki},
         acc
       ) do
    names = extract_lki_names(lki)
    acc |> put_indexed_names(oid, nil, names) |> put_indexed_names(noid, nil, names)
  end

  defp add_raw_event_names(%Events.CounterStackObject{object_id: oid, lki_snapshot: lki}, acc) do
    if match?(%{kind: :ability}, lki) do
      put_all_names(acc, extract_lki_names(lki))
    else
      put_indexed_names(acc, oid, nil, extract_lki_names(lki))
    end
  end

  defp add_raw_event_names(%Events.ResolveAbility{lki_snapshot: lki}, acc) do
    put_all_names(acc, extract_lki_names(lki))
  end

  defp add_raw_event_names(%Events.CeaseToExist{object_id: oid, lki_snapshot: lki}, acc) do
    names = extract_lki_names(lki)

    if match?(%{kind: :ability}, lki) do
      put_all_names(acc, names)
    else
      eid = is_map(lki) && Map.get(lki, :entity_id)
      put_indexed_names(acc, oid, eid, names)
    end
  end

  defp add_raw_event_names(
         %{source_object_id: oid, source_entity_id: eid, source_name: sn},
         acc
       )
       when is_binary(sn) and sn != "" do
    put_indexed_names(acc, oid, eid, [sn])
  end

  defp add_raw_event_names(_ev, acc), do: acc

  defp put_indexed_names({o_map, e_map, all}, oid, eid, names) do
    o_map =
      if is_integer(oid) and names != [] do
        Map.update(
          o_map,
          oid,
          MapSet.new(names),
          &Enum.reduce(names, &1, fn n, s -> MapSet.put(s, n) end)
        )
      else
        o_map
      end

    e_map =
      if is_integer(eid) and names != [] do
        Map.update(
          e_map,
          eid,
          MapSet.new(names),
          &Enum.reduce(names, &1, fn n, s -> MapSet.put(s, n) end)
        )
      else
        e_map
      end

    all = Enum.reduce(names, all, &MapSet.put(&2, &1))
    {o_map, e_map, all}
  end

  defp put_all_names({o_map, e_map, all}, names) do
    {o_map, e_map, Enum.reduce(names, all, &MapSet.put(&2, &1))}
  end

  defp extract_lki_names(lki) when is_map(lki) do
    n1 =
      case lki do
        %{characteristics: %{name: name}} when is_binary(name) and name != "" -> [name]
        _ -> []
      end

    case lki do
      %{stack_data: %{source_name: name}} when is_binary(name) and name != "" -> [name | n1]
      _ -> n1
    end
  end

  defp extract_lki_names(_), do: []

  defp build_stack_targets_index(before_omni, after_omni, raw_events) do
    base =
      %{}
      |> merge_omni_stack_targets(before_omni)
      |> merge_omni_stack_targets(after_omni)

    Enum.reduce(raw_events, base, fn
      %Events.MoveZone{new_object_id: oid, stack_data: %{targets: t}}, acc
      when is_integer(oid) and is_map(t) ->
        Map.put(acc, oid, t)

      %Events.PutAbilityOnStack{stack_object_id: oid, stack_data: %{targets: t}}, acc
      when is_integer(oid) and is_map(t) ->
        Map.put(acc, oid, t)

      %Events.TriggerStacked{stack_object_id: oid, stack_data: %{targets: t}}, acc
      when is_integer(oid) and is_map(t) ->
        Map.put(acc, oid, t)

      %Events.CreateSpellCopy{object: %{object_id: oid, stack_data: %{targets: t}}}, acc
      when is_integer(oid) and is_map(t) ->
        Map.put(acc, oid, t)

      %Events.CeaseToExist{object_id: oid, lki_snapshot: %{stack_data: %{targets: t}}}, acc
      when is_integer(oid) and is_map(t) ->
        Map.put(acc, oid, t)

      %Events.RetargetStackObject{object_id: oid, new_targets: t}, acc
      when is_integer(oid) and is_map(t) ->
        Map.put(acc, oid, t)

      _, acc ->
        acc
    end)
  end

  defp merge_omni_stack_targets(acc, omni) do
    Enum.reduce(omni.objects, acc, fn
      {oid, %{stack_data: %{targets: t}}}, m when is_map(t) -> Map.put(m, oid, t)
      _, m -> m
    end)
  end

  defp add_oid_names(acc, st, oid) when is_integer(oid) do
    case Map.get(st.oid_to_names, oid) do
      nil -> acc
      set -> MapSet.union(acc, set)
    end
  end

  defp add_oid_names(acc, _st, _oid), do: acc

  defp add_eid_names(acc, st, eid) when is_integer(eid) do
    case Map.get(st.eid_to_names, eid) do
      nil -> acc
      set -> MapSet.union(acc, set)
    end
  end

  defp add_eid_names(acc, _st, _eid), do: acc

  defp add_lki_names(acc, lki) do
    Enum.reduce(extract_lki_names(lki), acc, &MapSet.put(&2, &1))
  end

  defp singleton_name_set(name) when is_binary(name) and name != "", do: MapSet.new([name])
  defp singleton_name_set(_), do: MapSet.new()

  defp add_stack_target_names(acc, st, stack_oid, allowed_oids) when is_integer(stack_oid) do
    add_target_map_names(acc, st, Map.get(st.stack_targets, stack_oid), allowed_oids)
  end

  defp add_stack_target_names(acc, _st, _stack_oid, _allowed_oids), do: acc

  defp add_target_map_names(acc, st, targets, allowed_oids) when is_map(targets) do
    Enum.reduce(targets, acc, fn {_slot, refs}, a ->
      refs
      |> List.wrap()
      |> Enum.reduce(a, &add_target_ref_name(&2, st, &1, allowed_oids))
    end)
  end

  defp add_target_map_names(acc, _st, _targets, _allowed_oids), do: acc

  defp add_target_ref_name(acc, st, {:object, oid}, allowed_oids) when is_integer(oid) do
    if MapSet.member?(allowed_oids, oid) do
      add_stack_object_names(acc, st, oid, nil, allowed_oids)
    else
      acc
    end
  end

  defp add_target_ref_name(acc, _st, _ref, _allowed_oids), do: acc

  defp maybe_put_int(set, n) when is_integer(n), do: MapSet.put(set, n)
  defp maybe_put_int(set, _), do: set

  defp maybe_put_map(map, k, v) when is_integer(k), do: Map.put(map, k, v)
  defp maybe_put_map(map, _k, _v), do: map

  defp update_omni_lib_move(lib_map, from, to, eid) when is_integer(eid) do
    lib_map
    |> maybe_remove_omni_lib_zone(from, eid)
    |> maybe_add_omni_lib_zone(to, eid)
  end

  defp update_omni_lib_move(lib_map, _from, _to, _eid), do: lib_map

  defp maybe_remove_omni_lib_zone(lib_map, {:library, pid}, eid),
    do: remove_omni_lib_eid(lib_map, pid, eid)

  defp maybe_remove_omni_lib_zone(lib_map, _zone, _eid), do: lib_map

  defp maybe_add_omni_lib_zone(lib_map, {:library, pid}, eid) do
    Map.update(lib_map, pid, MapSet.new([eid]), &MapSet.put(&1, eid))
  end

  defp maybe_add_omni_lib_zone(lib_map, _zone, _eid), do: lib_map

  defp remove_omni_lib_eid(lib_map, pid, eid) when is_integer(eid) do
    Map.update(lib_map, pid, MapSet.new(), &MapSet.delete(&1, eid))
  end

  defp remove_omni_lib_eid(lib_map, _pid, _eid), do: lib_map
end
