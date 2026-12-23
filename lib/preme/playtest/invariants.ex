defmodule Preme.Playtest.Invariants do
  @moduledoc """
  Zero-false-positive structural, projection, event-filtering, serialization,
  layer-determinism, multiplayer-departure, and CR 734.1 rollback invariant
  checks executed during playtest games (`Preme.Playtest.Runner`) and replay
  verification (`Preme.Playtest.Reproducer`).

  ## Invariant families

    * **Per-transition checks (`check_transition/5`)** — zone/object bijection,
      live-player and post-SBA (CR 117.5) battlefield attachment integrity,
      duplicate single-step event detection, life-total vs `LifeChange` event
      accounting, and projection / event-filter leak checks (rejecting structs,
      `:entity_id`, and unrendered `{SELF}` / `{GRANTOR}` placeholders).
    * **Periodic deep checks (every 25 steps in `check_transition/5`)** —
      `Preme.GameState.to_binary/1` / `from_binary/1` exact equality round-trip,
      `Preme.Layers.evaluate_snapshot/1` determinism, and
      `Preme.Projection.omniscient/1` crash safety.
    * **Shadow rollback & departure probes (`probe_rollback?: true`)** —
      forked CR 734.1 `:cancel` and `{:cancel, keep: :all}` rollback checks
      (including after activating an allowed mana ability) and CR 104.3a /
      CR 800.4a non-game-ending `:concede` probes in 3+ player games.
    * **Targeted probes** — `check_shadow_legal_actions/6` (forked execution of
      confirmed-legal priority actions), `check_checkpoint/4` (exact
      announcement rollback equality), and `check_hidden_swap/4`
      (hidden-information indistinguishability).
  """

  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Zones

  @typedoc """
  Structured defect report emitted when an invariant check fails:

    * `:kind` — machine-readable finding atom classified by
      `Preme.Playtest.Reproducer.classify_finding/1`.
    * `:step` — completed-step index where the failure was observed.
    * `:turn` — `state.turn_number` at the failure point.
    * `:detail` — human-readable diagnostic summary.
    * `:meta` — structured context map for triage and replay matching.
  """
  @type finding :: %{
          kind: atom(),
          step: non_neg_integer(),
          turn: non_neg_integer(),
          detail: String.t(),
          meta: map()
        }

  @doc """
  Runs all per-transition invariant checks on `after_state` and `events` at
  `step`, returning any findings in check order.

  `before_state` may be `nil` when validating an initial state (skipping
  delta-based life and event-filter checks). Every 25th step additionally runs
  binary serialization round-trip, layer-snapshot determinism, and omniscient
  projection checks.

  ## Options

    * `:probe_rollback?` — when `true`, forks the state to run CR 734.1
      cancellable-prompt rollback probes and (in 3+ live-player games)
      CR 104.3a / CR 800.4a departure probes (default `false`).
    * `:engine_opts` — keyword options forwarded to forked
      `Preme.Engine.handle_action/4` probes (default `[]`).
  """
  @spec check_transition(
          GameState.t() | nil,
          GameState.t(),
          [term()],
          non_neg_integer(),
          keyword()
        ) :: [finding()]
  def check_transition(before_state, %GameState{} = after_state, events, step, opts \\ []) do
    findings = []

    findings = check_zone_bijection(after_state, step, findings)
    findings = check_live_player_and_attachment_invariants(after_state, step, findings)
    findings = check_duplicate_events(after_state, events, step, findings)
    findings = check_life_event_consistency(before_state, after_state, events, step, findings)
    findings = check_projections(after_state, step, findings)

    findings =
      if before_state != nil do
        check_event_filters(before_state, after_state, events, step, findings)
      else
        findings
      end

    findings =
      if Keyword.get(opts, :probe_rollback?, false) do
        findings
        |> then(
          &check_shadow_rollback(
            before_state,
            after_state,
            step,
            Keyword.get(opts, :engine_opts, []),
            &1
          )
        )
        |> then(
          &check_shadow_departure(after_state, step, Keyword.get(opts, :engine_opts, []), &1)
        )
      else
        findings
      end

    findings =
      if rem(step, 25) == 0 do
        findings
        |> check_serialization_roundtrip(after_state, step)
        |> check_layers_determinism(after_state, step)
        |> check_omniscient_projection(after_state, step)
      else
        findings
      end

    Enum.reverse(findings)
  end

  @doc """
  Shadow-probes up to 12 confirmed-legal (non-unsure, non-pass, non-concede)
  priority actions on a forked state.

  Verifies zero crashes, zero rejections, zero immediate cancellations, clean
  zone bijection and projections, and CR 734.1 `:cancel` state restoration when
  an action opens a cancellable prompt. Returns `[]` unless `state` is
  `:in_progress` with no `pending_prompt`.
  """
  @spec check_shadow_legal_actions(
          GameState.t(),
          term(),
          [term()],
          [term()],
          non_neg_integer(),
          keyword()
        ) ::
          [finding()]
  def check_shadow_legal_actions(
        %GameState{status: :in_progress, pending_prompt: nil} = state,
        pid,
        legal,
        unsure_actions,
        step,
        engine_opts
      ) do
    unsure_set = MapSet.new(unsure_actions)
    expected_fp = rollback_fingerprint(state)

    candidates =
      legal
      |> Enum.reject(&(&1 in [:pass_priority, :concede] or MapSet.member?(unsure_set, &1)))
      |> Enum.take(12)

    candidates
    |> Enum.reduce([], fn act, acc ->
      try do
        case Engine.handle_action(state, pid, act, engine_opts) do
          {:ok, ns, evs} ->
            acc =
              if Events.cancelled?(evs) do
                [
                  finding(
                    :shadow_confirmed_legal_cancelled,
                    step,
                    state,
                    "Shadow probe: confirmed-legal #{inspect(act)} immediately returned ActionCancelled",
                    %{player: pid, action: act}
                  )
                  | acc
                ]
              else
                acc
              end

            acc
            |> then(&check_zone_bijection(ns, step, &1))
            |> then(&check_projections(ns, step, &1))

          {:awaiting_input, _, %Prompt{} = p, ns, _evs} ->
            acc =
              acc
              |> then(&check_zone_bijection(ns, step, &1))
              |> then(&check_projections(ns, step, &1))

            if Prompt.cancellable?(p) do
              run_cancel_probe(ns, p, :cancel, step, engine_opts, expected_fp, act, acc)
            else
              acc
            end

          {:error, reason} ->
            [
              finding(
                :shadow_confirmed_legal_rejected,
                step,
                state,
                "Shadow probe: confirmed-legal #{inspect(act)} returned {:error, #{inspect(reason)}}",
                %{player: pid, action: act, reason: reason}
              )
              | acc
            ]
        end
      rescue
        e ->
          [
            finding(
              :shadow_legal_action_crash,
              step,
              state,
              "Shadow probe: confirmed-legal #{inspect(act)} crashed: #{Exception.message(e)}",
              %{
                player: pid,
                action: act,
                exception: inspect(e.__struct__),
                stack: Exception.format_stacktrace(Enum.take(__STACKTRACE__, 10))
              }
            )
            | acc
          ]
      end
    end)
    |> Enum.reverse()
  end

  def check_shadow_legal_actions(_state, _pid, _legal, _unsure, _step, _opts), do: []

  defp check_live_player_and_attachment_invariants(
         %GameState{status: :in_progress} = state,
         step,
         acc
       ) do
    live_count =
      Enum.count(state.turn_order, fn pid ->
        case Map.get(state.players, pid) do
          %{lost?: false} -> true
          _ -> false
        end
      end)

    acc =
      if live_count < 2 do
        [
          finding(
            :single_survivor_not_finished,
            step,
            state,
            "Game is still :in_progress with only #{live_count} live player(s)",
            %{live_count: live_count}
          )
          | acc
        ]
      else
        acc
      end

    acc =
      case state.pending_prompt do
        %Prompt{player_id: ppid, kind: kind} ->
          case Map.get(state.players, ppid) do
            %{lost?: true} ->
              [
                finding(
                  :dead_player_prompted,
                  step,
                  state,
                  "Lost/conceded player #{ppid} has pending prompt #{kind}",
                  %{player: ppid, prompt_kind: kind}
                )
                | acc
              ]

            _ ->
              acc
          end

        nil ->
          acc =
            case state.priority_player_id do
              nil ->
                acc

              prio_pid ->
                case Map.get(state.players, prio_pid) do
                  %{lost?: true} ->
                    [
                      finding(
                        :dead_player_has_priority,
                        step,
                        state,
                        "Lost/conceded player #{prio_pid} holds priority",
                        %{player: prio_pid}
                      )
                      | acc
                    ]

                  _ ->
                    acc
                end
            end

          # At priority (after CR 117.5 SBAs), every battlefield permanent
          # attached to an object ID must reference an object on :battlefield.
          dangling =
            state
            |> Zones.ids(:battlefield)
            |> Enum.flat_map(fn oid ->
              case Map.get(state.objects, oid) do
                %{attached_to: host_oid} when is_integer(host_oid) ->
                  case Map.get(state.objects, host_oid) do
                    %{zone: :battlefield} -> []
                    other -> [{oid, host_oid, other && other.zone}]
                  end

                _ ->
                  []
              end
            end)

          if dangling != [] do
            [
              finding(
                :dangling_attachment_at_priority,
                step,
                state,
                "Battlefield permanent(s) attached to non-battlefield object at priority (post-SBA)",
                %{dangling: Enum.take(dangling, 5)}
              )
              | acc
            ]
          else
            acc
          end
      end

    acc
  end

  defp check_live_player_and_attachment_invariants(_state, _step, acc), do: acc

  defp check_duplicate_events(%GameState{} = state, events, step, acc) when is_list(events) do
    checks = [
      {:duplicate_move_zone_event,
       for(%Events.MoveZone{new_object_id: nid} when is_integer(nid) <- events, do: nid)},
      {:duplicate_counter_event,
       for(%Events.CounterStackObject{object_id: oid} when is_integer(oid) <- events, do: oid)},
      {:duplicate_cast_spell_event,
       for(%Events.CastSpell{object_id: oid} when is_integer(oid) <- events, do: oid)},
      {:duplicate_resolve_spell_event,
       for(%Events.ResolveSpell{object_id: oid} when is_integer(oid) <- events, do: oid)},
      {:duplicate_resolve_ability_event,
       for(%Events.ResolveAbility{object_id: oid} when is_integer(oid) <- events, do: oid)}
    ]

    Enum.reduce(checks, acc, fn {kind, ids}, findings ->
      dups = ids -- Enum.uniq(ids)

      if dups != [] do
        uniq_dups = Enum.uniq(dups)

        sample_context =
          events
          |> Enum.filter(fn
            %Events.MoveZone{new_object_id: nid} -> nid in uniq_dups
            %Events.CounterStackObject{object_id: oid} -> oid in uniq_dups
            %Events.CastSpell{object_id: oid} -> oid in uniq_dups
            %Events.ResolveSpell{object_id: oid} -> oid in uniq_dups
            %Events.ResolveAbility{object_id: oid} -> oid in uniq_dups
            _ -> false
          end)
          |> Enum.take(4)
          |> Enum.map(fn ev ->
            oid = Map.get(ev, :new_object_id) || Map.get(ev, :object_id)
            obj = Map.get(state.objects, oid)
            name = (obj && obj.base && obj.base.name) || nil

            %{
              event: ev.__struct__,
              oid: oid,
              name: name,
              to: Map.get(ev, :to),
              reason: Map.get(ev, :reason)
            }
          end)

        [
          finding(
            kind,
            step,
            state,
            "Single Engine.handle_action emitted duplicate #{kind} for object_id(s) #{inspect(uniq_dups)}",
            %{duplicate_ids: uniq_dups, event_count: length(events), context: sample_context}
          )
          | findings
        ]
      else
        findings
      end
    end)
  end

  defp check_duplicate_events(_state, _events, _step, acc), do: acc

  defp check_life_event_consistency(nil, _after_state, _events, _step, acc), do: acc

  defp check_life_event_consistency(
         %GameState{} = before_state,
         %GameState{} = after_state,
         events,
         step,
         acc
       ) do
    if Events.cancelled?(events) do
      acc
    else
      life_evs = for %Events.LifeChange{} = ev <- events, do: ev

      Enum.reduce(after_state.turn_order, acc, fn pid, findings ->
        b_life = before_state.players[pid].life
        a_life = after_state.players[pid].life
        actual_delta = a_life - b_life

        event_delta =
          life_evs |> Enum.filter(&(&1.player_id == pid)) |> Enum.map(& &1.delta) |> Enum.sum()

        if actual_delta != event_delta do
          [
            finding(
              :life_change_event_mismatch,
              step,
              after_state,
              "Player #{pid} life changed by #{actual_delta} (#{b_life} -> #{a_life}) but LifeChange events summed to #{event_delta}",
              %{
                player: pid,
                before_life: b_life,
                after_life: a_life,
                actual_delta: actual_delta,
                event_delta: event_delta
              }
            )
            | findings
          ]
        else
          findings
        end
      end)
    end
  end

  defp check_zone_bijection(%GameState{objects: objects, zones: zones} = state, step, acc) do
    zone_entries =
      Enum.flat_map(zones, fn {zone_key, ids} ->
        Enum.map(ids, &{&1, zone_key})
      end)

    zone_id_list = Enum.map(zone_entries, &elem(&1, 0))
    unique_zone_ids = MapSet.new(zone_id_list)
    object_ids = MapSet.new(Map.keys(objects))

    acc =
      if length(zone_id_list) != MapSet.size(unique_zone_ids) do
        [
          finding(
            :duplicate_object_in_zones,
            step,
            state,
            "An object_id appears in more than one zone list",
            %{zone_count: length(zone_id_list), unique_count: MapSet.size(unique_zone_ids)}
          )
          | acc
        ]
      else
        acc
      end

    missing_from_objects = MapSet.difference(unique_zone_ids, object_ids)
    missing_from_zones = MapSet.difference(object_ids, unique_zone_ids)

    acc =
      if MapSet.size(missing_from_objects) > 0 do
        [
          finding(
            :dangling_zone_object_id,
            step,
            state,
            "Zone references object_id(s) absent from state.objects",
            %{ids: MapSet.to_list(missing_from_objects)}
          )
          | acc
        ]
      else
        acc
      end

    acc =
      if MapSet.size(missing_from_zones) > 0 do
        [
          finding(
            :orphan_state_object,
            step,
            state,
            "state.objects contains object_id(s) absent from all zones",
            %{ids: MapSet.to_list(missing_from_zones)}
          )
          | acc
        ]
      else
        acc
      end

    mismatched_zones =
      Enum.filter(zone_entries, fn {oid, zkey} ->
        case Map.get(objects, oid) do
          %{zone: ^zkey} -> false
          %{zone: _other} -> true
          nil -> false
        end
      end)

    if mismatched_zones != [] do
      [
        finding(
          :zone_field_mismatch,
          step,
          state,
          "Object.zone disagrees with state.zones membership",
          %{mismatches: Enum.take(mismatched_zones, 5)}
        )
        | acc
      ]
    else
      acc
    end
  end

  defp check_projections(%GameState{} = state, step, acc) do
    viewers = state.turn_order ++ [:spectator]

    Enum.reduce(viewers, acc, fn viewer, findings ->
      try do
        proj = Projection.for_player(state, viewer)

        case find_projection_leak(proj, []) do
          nil ->
            findings

          {reason, path} ->
            [
              finding(
                :projection_contract_violation,
                step,
                state,
                "Projection.for_player(#{inspect(viewer)}) leaked #{reason} at #{Enum.join(path, ".")}",
                %{viewer: viewer, reason: reason, path: path}
              )
              | findings
            ]
        end
      rescue
        e ->
          [
            finding(
              :projection_crash,
              step,
              state,
              "Projection.for_player(#{inspect(viewer)}) crashed: #{Exception.message(e)}",
              %{viewer: viewer, exception: inspect(e.__struct__)}
            )
            | findings
          ]
      end
    end)
  end

  defp check_event_filters(before_state, after_state, events, step, acc) do
    viewers = after_state.turn_order ++ [:spectator]
    filter = Projection.event_filter(events, before_state, after_state)

    Enum.reduce(viewers, acc, fn viewer, findings ->
      try do
        filtered = filter.(viewer)

        case find_projection_leak(filtered, []) do
          nil ->
            findings

          {reason, path} ->
            [
              finding(
                :event_filter_contract_violation,
                step,
                after_state,
                "Projection.filter_events(#{inspect(viewer)}) leaked #{reason} at #{Enum.join(path, ".")}",
                %{viewer: viewer, reason: reason, path: path}
              )
              | findings
            ]
        end
      rescue
        e ->
          [
            finding(
              :event_filter_crash,
              step,
              after_state,
              "Projection.filter_events(#{inspect(viewer)}) crashed: #{Exception.message(e)}",
              %{viewer: viewer, exception: inspect(e.__struct__)}
            )
            | findings
          ]
      end
    end)
  end

  @doc """
  Verifies binary serialization round-trip on `state` and, when
  `state.pending_prompt` is cancellable, forks a `:cancel` response (CR 734.1)
  and asserts exact `==` equality against `before`.

  The caller supplies `before` from the start of the reversible announcement,
  even after intermediate prompt answers and mana payments have occurred.
  """
  def check_checkpoint(before, %GameState{pending_prompt: %Prompt{} = prompt} = state, step, opts) do
    findings = check_serialization_roundtrip([], state, step)

    if Prompt.cancellable?(prompt) do
      run_cancel_probe(state, prompt, :cancel, step, opts, {:exact, before}, nil, findings)
    else
      findings
    end
  end

  @doc """
  Compares every observation visible to `viewer` (`Preme.Projection.for_player/2`,
  `Preme.Projection.describe_prompt/2`, and `Preme.Engine.legal_actions/2`)
  between `state` and `swapped`, which differ only in hidden cards.

  Returns `[]` when the observations match or a single `:hidden_card_leak`
  finding when hidden information affected any visible output.
  """
  def check_hidden_swap(state, swapped, viewer, step) do
    observe = fn s ->
      {Projection.for_player(s, viewer), Projection.describe_prompt(s, viewer),
       Engine.legal_actions(s, viewer)}
    end

    if observe.(state) == observe.(swapped) do
      []
    else
      [
        finding(:hidden_card_leak, step, state, "Hidden cards changed a player observation", %{
          viewer: viewer
        })
      ]
    end
  end

  defp check_shadow_rollback(
         before_state,
         %GameState{pending_prompt: %Prompt{} = prompt} = state,
         step,
         engine_opts,
         acc
       ) do
    if Prompt.cancellable?(prompt) do
      expected_fp =
        if match?(%GameState{pending_prompt: nil}, before_state) do
          rollback_fingerprint(before_state)
        else
          nil
        end

      acc = run_cancel_probe(state, prompt, :cancel, step, engine_opts, expected_fp, nil, acc)

      # CR 734.1 deeper probe: when mana abilities are permitted during this
      # prompt, activate one legal mana ability on the forked state and test
      # both full `:cancel` and partial `{:cancel, keep: :all}` rollback.
      if prompt.allow_mana_abilities? do
        legal = Engine.legal_actions(state, prompt.player_id)

        case Enum.find(legal, &match?({:activate_mana_ability, _, _}, &1)) do
          nil ->
            acc

          mana_act ->
            try do
              case Engine.handle_action(state, prompt.player_id, mana_act, engine_opts) do
                {:awaiting_input, _, %Prompt{} = p2, st2, _} ->
                  acc
                  |> then(
                    &run_cancel_probe(st2, p2, :cancel, step, engine_opts, nil, mana_act, &1)
                  )
                  |> then(
                    &run_cancel_probe(
                      st2,
                      p2,
                      {:cancel, keep: :all},
                      step,
                      engine_opts,
                      nil,
                      mana_act,
                      &1
                    )
                  )

                _ ->
                  acc
              end
            rescue
              e ->
                [
                  finding(
                    :shadow_mana_rollback_crash,
                    step,
                    state,
                    "Shadow mana activation #{inspect(mana_act)} during #{prompt.kind} crashed: #{Exception.message(e)}",
                    %{
                      prompt_kind: prompt.kind,
                      action: mana_act,
                      exception: inspect(e.__struct__)
                    }
                  )
                  | acc
                ]
            end
        end
      else
        acc
      end
    else
      acc
    end
  end

  defp check_shadow_rollback(_before_state, _state, _step, _engine_opts, acc), do: acc

  # CR 104.3a / CR 800.4a: In N>=3 player games, test non-game-ending departure
  # (both prompted-player and non-prompted-player concession) on forked states,
  # verifying zone bijection, projections, event filtering, and that cancelling a
  # surviving cancellable prompt never rolls back the concession.
  defp check_shadow_departure(%GameState{status: :in_progress} = state, step, engine_opts, acc) do
    live_players =
      state.turn_order
      |> Enum.filter(fn pid ->
        case Map.get(state.players, pid) do
          %{lost?: false} -> true
          _ -> false
        end
      end)

    if length(live_players) >= 3 do
      targets =
        case state.pending_prompt do
          %Prompt{player_id: ppid} ->
            other = Enum.find(live_players, &(&1 != ppid))
            Enum.reject([ppid, other], &is_nil/1)

          nil ->
            [List.last(live_players)]
        end

      Enum.reduce(targets, acc, fn leaver, findings ->
        run_departure_probe(state, leaver, step, engine_opts, findings)
      end)
    else
      acc
    end
  end

  defp check_shadow_departure(_state, _step, _engine_opts, acc), do: acc

  defp run_departure_probe(state, leaver, step, engine_opts, acc) do
    try do
      case Engine.handle_action(state, leaver, :concede, engine_opts) do
        {:ok, after_st, evs} ->
          acc
          |> then(&check_zone_bijection(after_st, step, &1))
          |> then(&check_projections(after_st, step, &1))
          |> then(&check_event_filters(state, after_st, evs, step, &1))

        {:awaiting_input, _pid, %Prompt{} = next_p, after_st, evs} ->
          acc =
            acc
            |> then(&check_zone_bijection(after_st, step, &1))
            |> then(&check_projections(after_st, step, &1))
            |> then(&check_event_filters(state, after_st, evs, step, &1))

          if Prompt.cancellable?(next_p) do
            case Engine.handle_action(
                   after_st,
                   next_p.player_id,
                   {:respond, next_p.id, :cancel},
                   engine_opts
                 ) do
              {:ok, rolled, _} ->
                verify_concession_retained(rolled, leaver, step, next_p.kind, acc)

              {:awaiting_input, _, _, rolled, _} ->
                verify_concession_retained(rolled, leaver, step, next_p.kind, acc)

              {:error, reason} ->
                [
                  finding(
                    :post_departure_cancel_rejected,
                    step,
                    after_st,
                    "After #{leaver} conceded, cancellable prompt #{next_p.kind} rejected :cancel with #{inspect(reason)}",
                    %{leaver: leaver, prompt_kind: next_p.kind, reason: reason}
                  )
                  | acc
                ]
            end
          else
            acc
          end

        {:error, reason} ->
          [
            finding(
              :live_player_concede_rejected,
              step,
              state,
              "Live player #{leaver} :concede returned {:error, #{inspect(reason)}}",
              %{leaver: leaver, reason: reason}
            )
            | acc
          ]
      end
    rescue
      e ->
        [
          finding(
            :departure_crash,
            step,
            state,
            "Shadow :concede by #{leaver} crashed: #{Exception.message(e)}",
            %{
              leaver: leaver,
              prompt_kind: state.pending_prompt && state.pending_prompt.kind,
              exception: inspect(e.__struct__),
              stack: Exception.format_stacktrace(Enum.take(__STACKTRACE__, 10))
            }
          )
          | acc
        ]
    end
  end

  defp verify_concession_retained(rolled_state, leaver, step, prompt_kind, acc) do
    acc = check_zone_bijection(rolled_state, step, acc)

    case Map.get(rolled_state.players, leaver) do
      %{lost?: true, conceded?: true} ->
        acc

      other ->
        [
          finding(
            :concession_rolled_back,
            step,
            rolled_state,
            "CR 104.3a/800.4a violation: :cancel on #{prompt_kind} rolled back #{leaver}'s concession!",
            %{leaver: leaver, prompt_kind: prompt_kind, player: inspect(other)}
          )
          | acc
        ]
    end
  end

  defp run_cancel_probe(
         state,
         prompt,
         cancel_ans,
         step,
         engine_opts,
         expected_fp,
         source_action,
         acc
       ) do
    try do
      case Engine.handle_action(
             state,
             prompt.player_id,
             {:respond, prompt.id, cancel_ans},
             engine_opts
           ) do
        {:ok, rolled_state, _evs} ->
          acc
          |> then(&check_zone_bijection(rolled_state, step, &1))
          |> then(&check_projections(rolled_state, step, &1))
          |> then(
            &check_rollback_fingerprint(
              rolled_state,
              expected_fp,
              prompt.kind,
              source_action,
              step,
              &1
            )
          )

        {:awaiting_input, _pid, _next_p, rolled_state, _evs} ->
          acc
          |> then(
            &check_rollback_fingerprint(
              rolled_state,
              expected_fp,
              prompt.kind,
              source_action,
              step,
              &1
            )
          )
          |> then(&check_zone_bijection(rolled_state, step, &1))
          |> then(&check_projections(rolled_state, step, &1))

        {:error, reason} ->
          [
            finding(
              :cancellable_prompt_rejected_cancel,
              step,
              state,
              "Prompt.cancellable? was true for #{prompt.kind} but #{inspect(cancel_ans)} returned {:error, #{inspect(reason)}}",
              %{
                prompt_kind: prompt.kind,
                cancel_ans: cancel_ans,
                source_action: source_action,
                reason: reason
              }
            )
            | acc
          ]
      end
    rescue
      e ->
        [
          finding(
            :rollback_crash,
            step,
            state,
            "Shadow #{inspect(cancel_ans)} on #{prompt.kind} crashed: #{Exception.message(e)}",
            %{
              prompt_kind: prompt.kind,
              cancel_ans: cancel_ans,
              source_action: source_action,
              exception: inspect(e.__struct__),
              stack: Exception.format_stacktrace(Enum.take(__STACKTRACE__, 6))
            }
          )
          | acc
        ]
    end
  end

  defp rollback_fingerprint(%GameState{} = state) do
    %{
      zones: state.zones,
      players:
        Map.new(state.players, fn {pid, p} ->
          {pid,
           %{
             life: p.life,
             mana_pool: p.mana_pool,
             lands_played: p.lands_played_this_turn,
             counters: p.counters,
             lost?: p.lost?,
             conceded?: p.conceded?
           }}
        end),
      bf_status:
        state
        |> Zones.ids(:battlefield)
        |> Map.new(fn oid ->
          obj = Map.fetch!(state.objects, oid)

          {oid,
           %{
             tapped?: obj.tapped?,
             counters: obj.counters,
             controller_id: obj.controller_id,
             attached_to: obj.attached_to,
             face_down?: obj.face_down?
           }}
        end)
    }
  end

  defp check_rollback_fingerprint(state, {:exact, before}, kind, _, step, acc) do
    if state == before do
      acc
    else
      keys = for {k, v} <- Map.from_struct(before), Map.fetch!(state, k) != v, do: k

      [
        finding(:rollback_state_leak, step, state, "Cancel did not restore the announcement", %{
          prompt_kind: kind,
          diff_keys: keys
        })
        | acc
      ]
    end
  end

  defp check_rollback_fingerprint(_rolled_state, nil, _kind, _src, _step, acc), do: acc

  defp check_rollback_fingerprint(
         rolled_state,
         expected_fp,
         prompt_kind,
         source_action,
         step,
         acc
       ) do
    actual_fp = rollback_fingerprint(rolled_state)

    if actual_fp == expected_fp do
      acc
    else
      diffs =
        [:zones, :players, :bf_status]
        |> Enum.filter(&(Map.get(actual_fp, &1) != Map.get(expected_fp, &1)))

      [
        finding(
          :rollback_state_leak,
          step,
          rolled_state,
          "CR 734.1 :cancel on #{prompt_kind} (action=#{inspect(source_action)}) did not restore #{inspect(diffs)}",
          %{prompt_kind: prompt_kind, source_action: source_action, diff_keys: diffs}
        )
        | acc
      ]
    end
  end

  defp check_omniscient_projection(acc, state, step) do
    try do
      _omni = Projection.omniscient(state)
      acc
    rescue
      e ->
        [
          finding(
            :omniscient_projection_crash,
            step,
            state,
            "Projection.omniscient crashed: #{Exception.message(e)}",
            %{
              exception: inspect(e.__struct__),
              stack: Exception.format_stacktrace(Enum.take(__STACKTRACE__, 8))
            }
          )
          | acc
        ]
    end
  end

  defp check_serialization_roundtrip(acc, state, step) do
    try do
      bin = GameState.to_binary(state)

      case GameState.from_binary(bin) do
        {:ok, restored} when restored == state ->
          acc

        {:ok, _other} ->
          [
            finding(
              :gamestate_roundtrip_mismatch,
              step,
              state,
              "GameState.to_binary/from_binary did not equal original state",
              %{}
            )
            | acc
          ]

        {:error, reason} ->
          [
            finding(
              :gamestate_roundtrip_error,
              step,
              state,
              "GameState.from_binary failed: #{inspect(reason)}",
              %{reason: reason}
            )
            | acc
          ]
      end
    rescue
      e ->
        [
          finding(
            :gamestate_serialization_crash,
            step,
            state,
            "GameState.to_binary/from_binary crashed: #{Exception.message(e)}",
            %{exception: inspect(e.__struct__)}
          )
          | acc
        ]
    end
  end

  defp check_layers_determinism(acc, state, step) do
    try do
      s1 = Layers.evaluate_snapshot(state)
      s2 = Layers.evaluate_snapshot(state)

      if s1 == s2 do
        acc
      else
        [
          finding(
            :layers_nondeterministic,
            step,
            state,
            "Layers.evaluate_snapshot/1 returned different results on identical state",
            %{}
          )
          | acc
        ]
      end
    rescue
      e ->
        [
          finding(
            :layers_crash,
            step,
            state,
            "Layers.evaluate_snapshot/1 crashed: #{Exception.message(e)}",
            %{exception: inspect(e.__struct__)}
          )
          | acc
        ]
    end
  end

  # Walks projected plain data and rejects Elixir structs, forbidden internal
  # keys (`:entity_id`), and unrendered `{SELF}` / `{GRANTOR}` placeholders.
  defp find_projection_leak(%mod{}, path), do: {"struct #{inspect(mod)}", Enum.reverse(path)}

  defp find_projection_leak(map, path) when is_map(map) do
    Enum.find_value(map, fn {k, v} ->
      if k == :entity_id do
        {"forbidden key :entity_id", Enum.reverse([inspect(k) | path])}
      else
        find_projection_leak(v, [to_path_seg(k) | path])
      end
    end)
  end

  defp find_projection_leak(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.find_value(fn {v, idx} ->
      find_projection_leak(v, ["[#{idx}]" | path])
    end)
  end

  defp find_projection_leak(tuple, path) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> find_projection_leak(path)
  end

  defp find_projection_leak(str, path) when is_binary(str) do
    cond do
      String.contains?(str, "{SELF}") ->
        {"unrendered {SELF} placeholder", Enum.reverse(path)}

      String.contains?(str, "{GRANTOR}") ->
        {"unrendered {GRANTOR} placeholder", Enum.reverse(path)}

      true ->
        nil
    end
  end

  defp find_projection_leak(_primitive, _path), do: nil

  defp to_path_seg(k) when is_atom(k), do: Atom.to_string(k)
  defp to_path_seg(k) when is_binary(k), do: k
  defp to_path_seg(k), do: inspect(k)

  defp finding(kind, step, state, detail, meta) do
    %{
      kind: kind,
      step: step,
      turn: state.turn_number,
      detail: detail,
      meta: meta
    }
  end
end
