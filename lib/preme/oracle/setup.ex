defmodule Preme.Oracle.Setup do
  @moduledoc """
  Translates a scenario YAML `setup` block into an opaque engine state and
  initial `%{label => entity_id}` registry.

  Uses `Preme.Engine.new_game/1` for `step: "start"` scenarios (extracting
  library labels from the resulting omniscient projection) and
  `Preme.Engine.from_setup/1` for `"pregame"` and mid-game step setups.
  Enforces setup invariants including label uniqueness, zone-legal object types
  and attributes, printed loyalty/defense counter initialization (CR 306.5b,
  CR 310.4b), and basic land library filler.
  """

  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection

  @step_map %{
    "start" => :start,
    "pregame" => :pregame,
    "upkeep" => :upkeep,
    "draw" => :draw,
    "precombat_main" => :precombat_main,
    "beginning_of_combat" => :beginning_of_combat,
    "declare_attackers" => :declare_attackers,
    "declare_blockers" => :declare_blockers,
    "combat_damage" => :combat_damage,
    "end_of_combat" => :end_of_combat,
    "postcombat_main" => :postcombat_main,
    "end" => :end_step
  }

  @player_map %{
    "alice" => :alice,
    "bob" => :bob
  }

  @doc """
  Builds the initial opaque engine state and `%{label => entity_id}` map for a
  parsed `scenario` map using `store` and optional `token_index`.

  Defaults to `step: "precombat_main"`, `active: "alice"`, `life: 20`,
  `seed: 0`, and `20` basic Plains filler cards at the bottom of each library
  unless overridden. Rejects unreachable setup states (tokens outside the
  battlefield, instants or sorceries on the battlefield, battlefield-only
  attributes in other zones, counters outside battlefield/exile, unattachable
  permanents with `attached_to`, duplicate or reserved labels, and invalid
  start/pregame configurations).

  Returns `{:ok, state, labels}` or `{:error, reason}`.
  """
  @spec build(map(), CardStore.t(), TokenIndex.t() | nil) ::
          {:ok, term(), %{optional(String.t()) => pos_integer()}}
          | {:error, term()}
  def build(scenario, %CardStore{} = store, token_index \\ nil) do
    tidx = token_index || %{by_maker: %{}, token_meta: %{}}
    setup = scenario["setup"] || %{}
    turn = setup["turn"] || %{}
    step_str = Map.get(turn, "step", "precombat_main")

    alice_raw = setup["alice"] || %{}
    bob_raw = setup["bob"] || %{}

    with {:ok, step_atom} <- Map.fetch(@step_map, step_str),
         {:ok, turn_info} <- validate_setup_turn(turn, step_atom),
         {:ok, alice_filler} <- validate_filler_count(Map.get(alice_raw, "filler", 20)),
         {:ok, bob_filler} <- validate_filler_count(Map.get(bob_raw, "filler", 20)),
         {:ok, filler_def} <- fetch_optional_filler_def(store, alice_filler > 0 or bob_filler > 0),
         {:ok, alice_spec} <- build_player(alice_raw, store, tidx, filler_def, step_atom),
         {:ok, bob_spec} <- build_player(bob_raw, store, tidx, filler_def, step_atom),
         :ok <- validate_unique_labels([alice_spec, bob_spec]) do
      build_engine_state(step_atom, turn_info, scenario, store, alice_spec, bob_spec)
    else
      :error -> {:error, :invalid_setup_turn}
      {:error, _} = err -> err
    end
  end

  defp validate_setup_turn(turn, :start) do
    cond do
      Map.has_key?(turn, "active") ->
        {:error, :active_in_start_setup}

      not Map.has_key?(turn, "chooser") ->
        {:error, :missing_chooser_in_start_setup}

      true ->
        case Map.fetch(@player_map, turn["chooser"]) do
          {:ok, chooser_pid} -> {:ok, {:start, chooser_pid}}
          :error -> {:error, {:invalid_chooser, turn["chooser"]}}
        end
    end
  end

  defp validate_setup_turn(turn, _step_atom) do
    if Map.has_key?(turn, "chooser") do
      {:error, :chooser_outside_start}
    else
      active_str = Map.get(turn, "active", "alice")

      case Map.fetch(@player_map, active_str) do
        {:ok, active_pid} -> {:ok, {:normal, active_pid}}
        :error -> {:error, :invalid_setup_turn}
      end
    end
  end

  defp build_engine_state(:start, {:start, chooser_pid}, scenario, store, alice_spec, bob_spec) do
    decks = %{
      alice: Enum.map(alice_spec.library, & &1.card_def),
      bob: Enum.map(bob_spec.library, & &1.card_def)
    }

    case Engine.new_game(%{
           turn_order: [:alice, :bob],
           decks: decks,
           seed: Map.get(scenario, "seed", 0),
           chooser: chooser_pid,
           player_names: %{alice: "alice", bob: "bob"},
           predefined_tokens: CardStore.predefined_tokens(store)
         }) do
      {:awaiting_input, _pid, _prompt, state, []} ->
        labels = extract_start_labels(state, alice_spec.library, bob_spec.library)
        {:ok, state, labels}

      {:awaiting_input, _pid, _prompt, _state, events} when is_list(events) ->
        {:error, {:unexpected_new_game_events, events}}

      {:error, _} = err ->
        err
    end
  end

  defp build_engine_state(
         step_atom,
         {:normal, active_pid},
         scenario,
         store,
         alice_spec,
         bob_spec
       ) do
    Engine.from_setup(%{
      turn_order: [:alice, :bob],
      active_player_id: active_pid,
      step: step_atom,
      seed: Map.get(scenario, "seed", 0),
      predefined_tokens: CardStore.predefined_tokens(store),
      players: %{
        alice: Map.put(alice_spec, :name, "alice"),
        bob: Map.put(bob_spec, :name, "bob")
      }
    })
  end

  defp extract_start_labels(state, alice_entries, bob_entries) do
    view = Projection.omniscient(state)

    %{}
    |> bind_library_labels(view, :alice, alice_entries)
    |> bind_library_labels(view, :bob, bob_entries)
  end

  defp bind_library_labels(labels, view, pid, entries) do
    lib_oids = view.players[pid].library

    entries
    |> Enum.zip(lib_oids)
    |> Enum.reduce(labels, fn {entry, oid}, acc ->
      case Map.get(entry, :label) do
        nil -> acc
        lbl -> Map.put(acc, lbl, Map.fetch!(view.objects, oid).entity_id)
      end
    end)
  end

  defp validate_filler_count(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp validate_filler_count(other), do: {:error, {:invalid_filler_count, other}}

  defp fetch_optional_filler_def(store, true), do: fetch_filler_def(store)
  defp fetch_optional_filler_def(_store, false), do: {:ok, nil}

  defp fetch_filler_def(store) do
    case Preflight.find_basic_land(store, "Plains") do
      {:ok, %{supported?: true} = defn} ->
        {:ok, defn}

      {:ok, defn} ->
        {:error, {:unsupported_card, defn.name, defn.unsupported_reason}}

      :error ->
        {:error, :missing_filler_basic_land}
    end
  end

  @reserved_labels MapSet.new(["alice", "bob", "card", "token_of"])

  defp build_player(ps, store, tidx, filler_def, step_atom) do
    bf_raw = ps["battlefield"] || []

    with :ok <- validate_pregame_battlefield(step_atom, bf_raw),
         :ok <- validate_start_player(step_atom, ps),
         {:ok, counters} <- normalize_counters(ps["counters"]),
         {:ok, bf} <- expand_entries(bf_raw, store, tidx, :battlefield),
         {:ok, hand} <- expand_entries(ps["hand"] || [], store, tidx, :hand),
         {:ok, lib} <- expand_entries(ps["library"] || [], store, tidx, :library),
         {:ok, gy} <- expand_entries(ps["graveyard"] || [], store, tidx, :graveyard),
         {:ok, ex} <- expand_entries(ps["exile"] || [], store, tidx, :exile) do
      filler = build_filler(filler_def, Map.get(ps, "filler", 20))

      {:ok,
       %{
         life: Map.get(ps, "life", 20),
         counters: counters,
         battlefield: bf,
         hand: hand,
         library: lib ++ filler,
         graveyard: gy,
         exile: ex
       }}
    end
  end

  defp validate_pregame_battlefield(:pregame, [_ | _]), do: {:error, :battlefield_in_pregame}
  defp validate_pregame_battlefield(_step_atom, _bf_raw), do: :ok

  defp validate_start_player(:start, ps) do
    cond do
      Map.has_key?(ps, "life") ->
        {:error, :life_in_start_setup}

      Map.has_key?(ps, "counters") ->
        {:error, :counters_in_start_setup}

      Enum.any?(~w(battlefield hand graveyard exile), &(Map.get(ps, &1) not in [nil, []])) ->
        {:error, :non_empty_zone_in_start_setup}

      true ->
        :ok
    end
  end

  defp validate_start_player(_step_atom, _ps), do: :ok

  defp build_filler(_filler_def, 0), do: []

  defp build_filler(filler_def, filler_count) do
    for _ <- 1..filler_count//1 do
      %{card_def: filler_def, label: nil}
    end
  end

  # `zero_ok` names the counters that may be set to 0.
  defp normalize_counters(counters, zero_ok \\ [])

  defp normalize_counters(nil, _zero_ok), do: {:ok, %{}}

  defp normalize_counters(counters, zero_ok) when is_map(counters) do
    Enum.reduce_while(counters, {:ok, %{}}, fn
      {k, v}, {:ok, acc} when is_integer(v) and v > 0 ->
        {:cont, {:ok, Map.put(acc, to_string(k), v)}}

      {k, v}, {:ok, acc} ->
        if v == 0 and to_string(k) in zero_ok,
          do: {:cont, {:ok, acc}},
          else: {:halt, {:error, {:invalid_counter_count, k, v}}}
    end)
  end

  defp normalize_counters(other, _zero_ok), do: {:error, {:invalid_counters, other}}

  defp validate_unique_labels(player_specs) do
    all_labels =
      for spec <- player_specs,
          zone <- [:battlefield, :hand, :library, :graveyard, :exile],
          entry <- Map.get(spec, zone, []),
          label = Map.get(entry, :label),
          not is_nil(label) do
        label
      end

    Enum.reduce_while(all_labels, {:ok, MapSet.new()}, fn label, {:ok, seen} ->
      cond do
        MapSet.member?(@reserved_labels, label) ->
          {:halt, {:error, {:reserved_label, label}}}

        MapSet.member?(seen, label) ->
          {:halt, {:error, {:duplicate_label, label}}}

        true ->
          {:cont, {:ok, MapSet.put(seen, label)}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp expand_entries(entries, store, tidx, zone_kind) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case expand_entry(entry, store, tidx, zone_kind) do
        {:ok, list} -> {:cont, {:ok, acc ++ list}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp expand_entry(name, store, _tidx, zone_kind) when is_binary(name) do
    with {:ok, defn} <- CardStore.fetch_by_name(store, name),
         :ok <- validate_entry_constraints(defn, nil, %{}, :card, zone_kind),
         {:ok, entry} <- build_object_entry(defn, nil, %{}, :card, zone_kind) do
      {:ok, [entry]}
    end
  end

  defp expand_entry(%{"card" => _, "token_of" => _} = obj, _store, _tidx, _zone_kind) do
    {:error, {:conflicting_setup_keys, obj}}
  end

  defp expand_entry(%{"card" => _, "token_name" => _} = obj, _store, _tidx, _zone_kind) do
    {:error, {:conflicting_setup_keys, obj}}
  end

  defp expand_entry(%{"card" => name} = obj, store, _tidx, zone_kind) do
    with {:ok, count} <- validate_entry_count(Map.get(obj, "count", 1)),
         {:ok, defn} <- CardStore.fetch_by_name(store, name),
         :ok <- validate_entry_constraints(defn, nil, obj, :card, zone_kind),
         {:ok, entry} <- build_object_entry(defn, nil, obj, :card, zone_kind) do
      {:ok, List.duplicate(entry, count)}
    end
  end

  defp expand_entry(%{"token_of" => maker} = obj, store, tidx, zone_kind) do
    with {:ok, count} <- validate_entry_count(Map.get(obj, "count", 1)),
         {:ok, defn} <- TokenIndex.resolve(tidx, store, maker, obj["token_name"]),
         :ok <- validate_entry_constraints(defn, nil, obj, :token, zone_kind),
         {:ok, entry} <- build_object_entry(defn, nil, obj, :token, zone_kind) do
      {:ok, List.duplicate(entry, count)}
    end
  end

  defp expand_entry(map, store, tidx, zone_kind) when is_map(map) and map_size(map) == 1 do
    [{label, val}] = Map.to_list(map)

    case val do
      name when is_binary(name) ->
        with {:ok, defn} <- CardStore.fetch_by_name(store, name),
             :ok <- validate_entry_constraints(defn, label, %{}, :card, zone_kind),
             {:ok, entry} <- build_object_entry(defn, label, %{}, :card, zone_kind) do
          {:ok, [entry]}
        end

      %{"card" => _, "token_of" => _} = obj ->
        {:error, {:conflicting_setup_keys, label, obj}}

      %{"card" => _, "token_name" => _} = obj ->
        {:error, {:conflicting_setup_keys, label, obj}}

      %{"card" => name} = obj ->
        with {:ok, defn} <- CardStore.fetch_by_name(store, name),
             :ok <- validate_entry_constraints(defn, label, obj, :card, zone_kind),
             {:ok, entry} <- build_object_entry(defn, label, obj, :card, zone_kind) do
          {:ok, [entry]}
        end

      %{"token_of" => maker} = obj ->
        with {:ok, defn} <- TokenIndex.resolve(tidx, store, maker, obj["token_name"]),
             :ok <- validate_entry_constraints(defn, label, obj, :token, zone_kind),
             {:ok, entry} <- build_object_entry(defn, label, obj, :token, zone_kind) do
          {:ok, [entry]}
        end

      other ->
        {:error, {:invalid_setup_entry, label, other}}
    end
  end

  defp validate_entry_count(count) when is_integer(count) and count >= 1, do: {:ok, count}
  defp validate_entry_count(other), do: {:error, {:invalid_count, other}}

  @attachable_subtypes ["Aura", "Equipment", "Fortification"]

  # CR 111.7 / CR 114 / CR 122.1 / CR 304.4 / CR 307.4 / CR 701.3b: Reject unreachable setup states.
  defp validate_entry_constraints(defn, label, obj, kind, zone_kind) do
    with :ok <- validate_token_layout(defn, kind),
         :ok <- validate_supported_defn(defn),
         :ok <- validate_label_count(label, obj),
         :ok <- validate_boolean_attrs(obj),
         :ok <- validate_object_zone(defn, kind, zone_kind),
         :ok <- validate_battlefield_only_attrs(obj, zone_kind),
         :ok <- validate_attachable_subtype(defn, obj) do
      validate_counters_zone(obj, zone_kind)
    end
  end

  defp validate_token_layout(%{layout: "emblem", name: name}, :token),
    do: {:error, {:emblem_as_token, name}}

  defp validate_token_layout(%{layout: layout, name: name}, :token) when layout != "token",
    do: {:error, {:non_token_as_token, name, layout}}

  defp validate_token_layout(_defn, _kind), do: :ok

  defp validate_supported_defn(%{supported?: true}), do: :ok

  defp validate_supported_defn(defn),
    do: {:error, {:unsupported_card, defn.name, defn.unsupported_reason}}

  defp validate_boolean_attrs(obj) do
    Enum.reduce_while(["tapped", "sick"], :ok, fn key, :ok ->
      case Map.fetch(obj, key) do
        :error -> {:cont, :ok}
        {:ok, v} when is_boolean(v) -> {:cont, :ok}
        {:ok, other} -> {:halt, {:error, {:invalid_boolean_attr, key, other}}}
      end
    end)
  end

  defp validate_attachable_subtype(defn, obj) do
    if Map.has_key?(obj, "attached_to") and
         not Enum.any?(@attachable_subtypes, &(&1 in defn.subtypes)) do
      {:error, {:unattachable_permanent, defn.name}}
    else
      :ok
    end
  end

  defp validate_label_count(label, obj) when not is_nil(label) do
    if Map.has_key?(obj, "count"), do: {:error, {:count_on_labeled_entry, label}}, else: :ok
  end

  defp validate_label_count(nil, _obj), do: :ok

  defp validate_object_zone(_defn, :token, zone_kind) when zone_kind != :battlefield,
    do: {:error, :token_outside_battlefield}

  defp validate_object_zone(defn, _kind, :battlefield) do
    if :instant in defn.types or :sorcery in defn.types,
      do: {:error, {:nonpermanent_on_battlefield, defn.name}},
      else: :ok
  end

  defp validate_object_zone(_defn, _kind, _zone_kind), do: :ok

  defp validate_battlefield_only_attrs(_obj, :battlefield), do: :ok

  defp validate_battlefield_only_attrs(obj, zone_kind) do
    case Enum.find(["tapped", "sick", "attached_to"], &Map.has_key?(obj, &1)) do
      nil -> :ok
      attr -> {:error, {:battlefield_only_attr, attr, zone_kind}}
    end
  end

  defp validate_counters_zone(_obj, zone_kind) when zone_kind in [:battlefield, :exile], do: :ok

  defp validate_counters_zone(obj, zone_kind) do
    if Map.has_key?(obj, "counters"),
      do: {:error, {:counters_in_invalid_zone, zone_kind}},
      else: :ok
  end

  defp build_object_entry(defn, label, obj, kind, zone_kind) do
    # CR 306.5b / CR 310.4b: Battlefield planeswalkers and battles start with
    # their printed loyalty/defense counters unless `counters` overrides them (including 0).
    printed =
      for {type, kind, number} <- [
            {:planeswalker, "loyalty", defn.loyalty},
            {:battle, "defense", defn.defense}
          ],
          zone_kind == :battlefield and type in defn.types,
          do: {kind, number}

    with {:ok, counters} <- normalize_counters(obj["counters"], Enum.map(printed, &elem(&1, 0))) do
      raw_counters = obj["counters"] || %{}

      counters =
        for {kind, number} <- printed,
            is_integer(number) and number > 0 and not Map.has_key?(raw_counters, kind),
            into: counters,
            do: {kind, number}

      {:ok,
       %{
         card_def: defn,
         kind: kind,
         label: label,
         tapped?: Map.get(obj, "tapped", false),
         sick?: Map.get(obj, "sick", false),
         attached_to_label: Map.get(obj, "attached_to"),
         counters: counters
       }}
    end
  end
end
