defmodule Preme.Oracle.Expectations do
  @moduledoc """
  Strict checker for scenario `expect` blocks using `Preme.Projection` only,
  preserving the opaque game state boundary.

  Called by `Preme.Oracle.StepExecutor` to verify post-step and final assertions
  and to filter unlabeled candidate objects during match-based prompts.

  ## Supported expectation keys

  - `"bind"` / `"bind_any"` — binds object labels via `Preme.Oracle.Bind.apply_binds/6`.
  - `"priority"` / `"winner"` — checks priority holder (`"alice"`, `"bob"`, or `nil`)
    and game outcome (`"alice"`, `"bob"`, `"draw"`, or `nil`).
  - `"stack"` — matches stack entries strictly by position (spells, activated
    abilities, and triggered abilities with optional `from`, `line`, and `for`
    qualifiers), while allowing any order within contiguous auto-ordered
    interchangeable trigger batches.
  - `"alice"` / `"bob"` — checks player life, counters, mana pool, emblems, and
    zone expectations (`"hand"`, `"library"`, `"graveyard"`, `"exile"`,
    `"battlefield"`) supporting `"count"`, `"includes"`, `"excludes"`, `"top"`,
    `"bottom"`, and `"tokens"`.
  - Labeled object entries — checks object zone, owner, controller, tapped state,
    counters, power/toughness, marked damage, keywords (`"has"` / `"lacks"`),
    attachment, types/supertypes/subtypes, colors, token and face-down flags,
    name(s), mana value, `"visible_to"` (cross-checked against both
    `Preme.Projection.visible_to/2` and `Preme.Projection.for_player/2`), and
    `"shown_to"`.
  """

  alias Preme.Oracle.Bind
  alias Preme.Projection
  alias Preme.Projection.Descriptions

  @player_map %{"alice" => :alice, "bob" => :bob}
  @player_str %{alice: "alice", bob: "bob"}

  @type_str %{
    artifact: "Artifact",
    battle: "Battle",
    conspiracy: "Conspiracy",
    creature: "Creature",
    dungeon: "Dungeon",
    enchantment: "Enchantment",
    instant: "Instant",
    kindred: "Kindred",
    land: "Land",
    phenomenon: "Phenomenon",
    plane: "Plane",
    planeswalker: "Planeswalker",
    scheme: "Scheme",
    sorcery: "Sorcery",
    vanguard: "Vanguard"
  }

  @supertype_str %{
    basic: "Basic",
    legendary: "Legendary",
    snow: "Snow",
    world: "World",
    ongoing: "Ongoing"
  }

  @color_str %{
    white: "white",
    blue: "blue",
    black: "black",
    red: "red",
    green: "green"
  }

  @mana_key_map %{
    "W" => :W,
    "U" => :U,
    "B" => :B,
    "R" => :R,
    "G" => :G,
    "C" => :C
  }

  @doc """
  Returns the subset of `oids` whose `entity_id` is not bound in `labels` and
  whose projected properties satisfy every key in `matcher`.

  Used when resolving match-based object choices during scenario execution;
  delegates to `Preme.Oracle.Bind.matching_unlabeled/7` with this module's
  object-property checker.
  """
  @spec matching_unlabeled(term(), map(), map(), [term()], map()) :: [term()]
  def matching_unlabeled(state, matcher, labels, oids, shown_to \\ %{}) do
    Bind.matching_unlabeled(
      state,
      Projection.omniscient(state),
      matcher,
      labels,
      oids,
      &check_object_key/8,
      shown_to
    )
  end

  @doc """
  Evaluates an `expect` map against the omniscient projection of `state`.

  Applies any `"bind"` and `"bind_any"` clauses first to compute `next_labels`,
  then checks all remaining top-level expectation keys against `labels`,
  `shown_to`, and `auto_ordered_batches`.

  Returns `{:ok, next_labels}` if every expectation passes, or `{:fail, reason}`
  on the first mismatch.
  """
  @spec check(term(), map(), map(), map(), [MapSet.t(pos_integer())]) ::
          {:ok, map()} | {:fail, String.t()}
  def check(state, expect, labels, shown_to, auto_ordered_batches \\ []) do
    view = Projection.omniscient(state)

    with {:ok, next_labels} <-
           Bind.apply_binds(state, view, expect, labels, shown_to, &check_object_key/8),
         remaining = Map.drop(expect, ["bind", "bind_any"]),
         {:ok, _} <-
           check_top_keys(state, view, remaining, labels, shown_to, auto_ordered_batches) do
      {:ok, next_labels}
    end
  end

  defp check_top_keys(state, view, remaining, labels, shown_to, auto_ordered_batches) do
    Enum.reduce_while(remaining, {:ok, labels}, fn {key, expected}, {:ok, acc_labels} ->
      case check_top_key(state, view, key, expected, acc_labels, shown_to, auto_ordered_batches) do
        :ok -> {:cont, {:ok, acc_labels}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp check_top_key(_state, view, "priority", expected_str, _labels, _shown_to, _batches) do
    actual = Map.get(@player_str, view.priority_player_id)

    if actual == expected_str do
      :ok
    else
      {:fail, "expected priority #{inspect(expected_str)}, got #{inspect(actual)}"}
    end
  end

  defp check_top_key(_state, view, "winner", expected, _labels, _shown_to, _batches) do
    actual =
      case view.outcome do
        nil -> nil
        :draw -> "draw"
        {:win, pid} -> Map.fetch!(@player_str, pid)
      end

    if actual == expected do
      :ok
    else
      {:fail, "expected winner #{inspect(expected)}, got #{inspect(actual)}"}
    end
  end

  defp check_top_key(_state, view, "stack", expected_items, labels, _shown_to, batches) do
    actual_items =
      Enum.map(view.stack, fn oid ->
        obj = Map.fetch!(view.objects, oid)

        entry =
          case get_in(obj, [:stack_data, :kind]) do
            :spell ->
              {:spell, obj.entity_id}

            :ability ->
              {:ability, get_in(obj, [:stack_data, :source_entity_id]),
               get_in(obj, [:stack_data, :line]), get_in(obj, [:stack_data, :from_entity_id]),
               get_in(obj, [:stack_data, :from_line])}

            :triggered_ability ->
              {:trigger, get_in(obj, [:stack_data, :source_entity_id]),
               get_in(obj, [:stack_data, :line]), get_in(obj, [:stack_data, :from_entity_id]),
               get_in(obj, [:stack_data, :from_line]), get_in(obj, [:stack_data, :for_entity_id])}

            other ->
              {other, obj.entity_id}
          end

        {oid, entry}
      end)

    with {:ok, expected_normalized} <- normalize_expected_stack_items(expected_items, labels) do
      if stack_matches?(actual_items, expected_normalized, batches) do
        :ok
      else
        {:fail,
         "expected stack #{inspect(expected_items)}, got #{inspect(Enum.map(actual_items, &elem(&1, 1)))}"}
      end
    end
  end

  defp check_top_key(_state, view, p_str, pspec, labels, _shown_to, _batches)
       when p_str in ["alice", "bob"] do
    pid = Map.fetch!(@player_map, p_str)
    player = Map.fetch!(view.players, pid)

    Enum.reduce_while(pspec, :ok, fn {k, v}, :ok ->
      case check_player_key(view, pid, player, k, v, labels) do
        :ok -> {:cont, :ok}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp check_top_key(state, view, label, ospec, labels, shown_to, _batches) when is_map(ospec) do
    case fetch_labeled_object(view, label, labels) do
      {:ok, obj} ->
        check_object_keys(state, view, label, obj, ospec, labels, shown_to)

      {:error, :unknown_label} ->
        {:fail, "unknown label in expect: #{label}"}

      {:error, :missing_object, eid} ->
        check_phased_out_or_missing(state, label, eid, ospec)
    end
  end

  defp normalize_expected_stack_items(expected_items, labels) do
    Enum.reduce_while(expected_items, {:ok, []}, fn item, {:ok, acc} ->
      case normalize_expected_stack_item(item, labels) do
        {:ok, norm} -> {:cont, {:ok, acc ++ [norm]}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  # Require exact key sets and value types on every clause so an entry with an
  # unexpected extra key (for example `"for"` on a `"spell"` or `"ability"` entry,
  # which is valid only on `"trigger"` entries) falls through to `{:fail, ...}`
  # instead of silently matching Elixir's subset map pattern.
  defp normalize_expected_stack_item(%{"spell" => lbl} = item, labels)
       when is_binary(lbl) and map_size(item) == 1 do
    with {:ok, eid} <- fetch_stack_label(labels, lbl), do: {:ok, {:spell, eid}}
  end

  defp normalize_expected_stack_item(
         %{"ability" => lbl, "from" => from_lbl, "line" => line} = item,
         labels
       )
       when is_binary(lbl) and is_binary(from_lbl) and is_integer(line) and line >= 1 and
              map_size(item) == 3 do
    with {:ok, eid} <- fetch_stack_label(labels, lbl),
         {:ok, from_eid} <- fetch_stack_label(labels, from_lbl) do
      {:ok, {:ability, eid, :any_line, from_eid, line}}
    end
  end

  defp normalize_expected_stack_item(%{"ability" => lbl, "line" => line} = item, labels)
       when is_binary(lbl) and is_integer(line) and line >= 1 and map_size(item) == 2 do
    with {:ok, eid} <- fetch_stack_label(labels, lbl),
         do: {:ok, {:ability, eid, line, nil, :any_line}}
  end

  defp normalize_expected_stack_item(%{"trigger" => lbl} = item, labels) when is_binary(lbl) do
    if trigger_stack_item_valid?(item) do
      normalize_trigger_stack_item(labels, item, lbl, item["from"], item["line"], item["for"])
    else
      {:fail, "unsupported stack expectation item: #{inspect(item)}"}
    end
  end

  defp normalize_expected_stack_item(item, _labels),
    do: {:fail, "unsupported stack expectation item: #{inspect(item)}"}

  @stack_trigger_keys ["trigger", "from", "line", "for"]

  defp trigger_stack_item_valid?(item) do
    Map.keys(item) -- @stack_trigger_keys == [] and
      optional_stack_string?(item, "from") and
      optional_stack_line?(item, "line") and optional_stack_string?(item, "for")
  end

  defp optional_stack_string?(item, key),
    do: not Map.has_key?(item, key) or is_binary(item[key])

  defp optional_stack_line?(item, key),
    do: not Map.has_key?(item, key) or (is_integer(item[key]) and item[key] >= 1)

  # Normalizes a `"trigger"` stack expectation: a `line` with `from` pins the
  # granter's line; a `line` without `from` pins the trigger's own line and requires
  # an ungranted trigger; a bare entry matches any grant; `"for"` pins the triggering
  # event object.
  defp normalize_trigger_stack_item(labels, item, lbl, from_lbl, line, for_lbl) do
    with {:ok, eid} <- fetch_stack_label(labels, lbl),
         {:ok, from_eid} <- fetch_optional_stack_label(labels, from_lbl, item),
         {:ok, for_eid} <- fetch_optional_stack_label(labels, for_lbl, item) do
      exp_line = if is_nil(from_lbl) and not is_nil(line), do: line, else: :any_line

      exp_from_eid =
        cond do
          not is_nil(from_lbl) -> from_eid
          is_nil(line) -> :any_from
          true -> nil
        end

      exp_from_line = if not is_nil(from_lbl) and not is_nil(line), do: line, else: :any_line

      {:ok, {:trigger, eid, exp_line, exp_from_eid, exp_from_line, for_eid || :any_for}}
    end
  end

  defp fetch_optional_stack_label(_labels, nil, _item), do: {:ok, nil}

  defp fetch_optional_stack_label(labels, lbl, item) do
    case Map.fetch(labels, lbl) do
      {:ok, eid} ->
        {:ok, eid}

      :error ->
        {:fail, "unknown label in expect stack: #{inspect(lbl)} (in #{inspect(item)})"}
    end
  end

  defp fetch_stack_label(labels, lbl) do
    case Map.fetch(labels, lbl) do
      {:ok, eid} -> {:ok, eid}
      :error -> {:fail, "unknown label in expect stack: #{inspect(lbl)}"}
    end
  end

  defp fetch_labeled_object(view, label, labels) do
    with {:label, {:ok, eid}} <- {:label, Map.fetch(labels, label)},
         {:object, {:ok, oid}} <- {:object, Map.fetch(view.entity_to_object, eid)} do
      {:ok, Map.fetch!(view.objects, oid)}
    else
      {:label, :error} -> {:error, :unknown_label}
      {:object, :error} -> {:error, :missing_object, Map.fetch!(labels, label)}
    end
  end

  defp check_phased_out_or_missing(state, label, eid, ospec) do
    if Map.has_key?(Projection.phased_out_ids(state), eid) do
      check_phased_out_object(label, ospec)
    else
      {:fail, "label #{label} no longer exists in any zone"}
    end
  end

  # CR 702.26b: A phased-out permanent keeps its label and remains on the
  # battlefield, so `phased_out: true` (optionally alongside `zone: battlefield`)
  # matches while `phased_out: false` or other expectations fail.
  defp check_phased_out_object(label, ospec) do
    case Map.fetch(ospec, "phased_out") do
      {:ok, false} ->
        {:fail, "#{label}.phased_out: expected false, got true"}

      {:ok, true} ->
        Enum.reduce_while(Map.delete(ospec, "phased_out"), :ok, fn
          {"zone", "battlefield"}, :ok ->
            {:cont, :ok}

          {"zone", other}, :ok ->
            {:halt, {:fail, "#{label}.zone: expected #{other}, got battlefield"}}

          {k, _}, :ok ->
            {:halt, {:fail, "#{label}.#{k}: permanent is phased out"}}
        end)

      :error ->
        {:fail, "label #{label} is phased out"}
    end
  end

  defp check_object_keys(state, view, label, obj, ospec, labels, shown_to) do
    Enum.reduce_while(ospec, :ok, fn {k, v}, :ok ->
      case check_object_key(state, view, label, obj, k, v, labels, shown_to) do
        :ok -> {:cont, :ok}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  # --- Player expectations ---

  defp check_player_key(_view, pid, player, "life", expected, _labels) do
    if player.life == expected,
      do: :ok,
      else: {:fail, "#{pid}.life: expected #{expected}, got #{player.life}"}
  end

  defp check_player_key(_view, pid, player, "counters", expected, _labels) do
    with {:ok, norm_expected} <- normalize_expected_counters(expected, "#{pid}.counters") do
      if player.counters == norm_expected,
        do: :ok,
        else:
          {:fail,
           "#{pid}.counters: expected #{inspect(norm_expected)}, got #{inspect(player.counters)}"}
    end
  end

  defp check_player_key(_view, pid, player, "mana_pool", expected, _labels) do
    with {:ok, norm_expected} <- normalize_expected_mana_pool(expected, "#{pid}.mana_pool") do
      if player.mana_pool == norm_expected,
        do: :ok,
        else:
          {:fail,
           "#{pid}.mana_pool: expected #{inspect(norm_expected)}, got #{inspect(player.mana_pool)}"}
    end
  end

  defp check_player_key(_view, pid, player, "emblems", expected, _labels)
       when is_list(expected) do
    actual_sorted = Enum.sort(player.emblems)
    exp_sorted = Enum.sort(expected)

    if actual_sorted == exp_sorted do
      :ok
    else
      {:fail, "#{pid}.emblems: expected #{inspect(expected)}, got #{inspect(player.emblems)}"}
    end
  end

  defp check_player_key(view, pid, player, zone_str, zspec, labels)
       when zone_str in ["hand", "library", "graveyard", "exile", "battlefield"] do
    zone_oids =
      case zone_str do
        "hand" ->
          player.hand

        "library" ->
          player.library

        "graveyard" ->
          player.graveyard

        "battlefield" ->
          Enum.filter(view.battlefield, &(Map.fetch!(view.objects, &1).controller_id == pid))

        "exile" ->
          Enum.filter(view.exile, &(Map.fetch!(view.objects, &1).owner_id == pid))
      end

    zone_objs = Enum.map(zone_oids, &Map.fetch!(view.objects, &1))

    Enum.reduce_while(zspec, :ok, fn {zk, zv}, :ok ->
      case check_zone_key("#{pid}.#{zone_str}", zone_objs, zk, zv, labels) do
        :ok -> {:cont, :ok}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp check_zone_key(path, objs, "count", expected, _labels) do
    actual = length(objs)

    if actual == expected,
      do: :ok,
      else: {:fail, "#{path}.count: expected #{expected}, got #{actual}"}
  end

  defp check_zone_key(path, objs, "includes", expected_list, labels) do
    # Match labeled entries before card-name entries so a card name cannot consume a
    # labeled copy needed by a later label entry; match without replacement throughout.
    {labeled_items, name_items} = Enum.split_with(expected_list, &Map.has_key?(labels, &1))

    Enum.reduce_while(labeled_items ++ name_items, {:ok, objs}, fn item, {:ok, remaining} ->
      case pop_matching_obj(remaining, item, labels) do
        {:ok, next_rem} -> {:cont, {:ok, next_rem}}
        :none -> {:halt, {:fail, "#{path}.includes: missing #{inspect(item)}"}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:fail, _} = f -> f
    end
  end

  defp check_zone_key(path, objs, "excludes", expected_list, labels) do
    Enum.reduce_while(expected_list, :ok, fn item, :ok ->
      if zone_contains?(objs, item, labels) do
        {:halt, {:fail, "#{path}.excludes: unexpectedly present #{inspect(item)}"}}
      else
        {:cont, :ok}
      end
    end)
  end

  # `"top"` and `"bottom"` match bound labels only (unlike `"includes"` / `"excludes"`,
  # which accept either bound labels or card names).
  defp check_zone_key(path, objs, "top", expected_list, labels) do
    actual_prefix = Enum.take(objs, length(expected_list))

    if length(actual_prefix) == length(expected_list) and
         Enum.zip(actual_prefix, expected_list)
         |> Enum.all?(fn {obj, lbl} -> obj_matches_label?(obj, lbl, labels) end) do
      :ok
    else
      {:fail, "#{path}.top: expected #{inspect(expected_list)}"}
    end
  end

  defp check_zone_key(path, objs, "bottom", expected_list, labels) do
    actual_suffix = Enum.take(objs, -length(expected_list))

    if length(actual_suffix) == length(expected_list) and
         Enum.zip(actual_suffix, expected_list)
         |> Enum.all?(fn {obj, lbl} -> obj_matches_label?(obj, lbl, labels) end) do
      :ok
    else
      {:fail, "#{path}.bottom: expected #{inspect(expected_list)}"}
    end
  end

  defp check_zone_key(path, objs, "tokens", expected_list, _labels) when is_list(expected_list) do
    case build_expected_token_counts(expected_list) do
      {:error, reason} ->
        {:fail, "#{path}.tokens: #{reason}"}

      {:ok, expected_counts} ->
        actual_counts =
          objs
          |> Enum.filter(& &1.token?)
          |> Enum.reduce(%{}, fn obj, acc -> Map.update(acc, obj.name, 1, &(&1 + 1)) end)

        if actual_counts == expected_counts do
          :ok
        else
          {:fail,
           "#{path}.tokens: expected #{inspect(expected_counts)}, got #{inspect(actual_counts)}"}
        end
    end
  end

  defp build_expected_token_counts(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn
      %{"name" => name, "count" => count} = m, {:ok, acc}
      when is_binary(name) and is_integer(count) and count > 0 and map_size(m) == 2 ->
        {:cont, {:ok, Map.update(acc, name, count, &(&1 + count))}}

      other, _acc ->
        {:halt, {:error, "invalid token expectation entry #{inspect(other)}"}}
    end)
  end

  defp pop_matching_obj(objs, item, labels) do
    case Enum.find_index(objs, &obj_matches_ref?(&1, item, labels)) do
      nil -> :none
      idx -> {:ok, List.delete_at(objs, idx)}
    end
  end

  defp zone_contains?(objs, item, labels) do
    Enum.any?(objs, &obj_matches_ref?(&1, item, labels))
  end

  defp obj_matches_label?(obj, label, labels) do
    case Map.fetch(labels, label) do
      {:ok, eid} -> obj.entity_id == eid
      :error -> false
    end
  end

  defp obj_matches_ref?(obj, ref, labels) do
    case Map.fetch(labels, ref) do
      {:ok, eid} -> obj.entity_id == eid
      :error -> obj.name == ref
    end
  end

  # --- Object expectations ---

  defp check_object_key(_state, _view, label, obj, "zone", expected, _labels, _shown_to) do
    actual = Atom.to_string(obj.zone)

    if actual == expected,
      do: :ok,
      else: {:fail, "#{label}.zone: expected #{expected}, got #{actual}"}
  end

  defp check_object_key(_state, _view, label, obj, "owner", expected, _labels, _shown_to) do
    actual = Map.fetch!(@player_str, obj.owner_id)

    if actual == expected,
      do: :ok,
      else: {:fail, "#{label}.owner: expected #{expected}, got #{actual}"}
  end

  defp check_object_key(_state, _view, label, obj, "controller", expected, _labels, _shown_to) do
    actual = Map.fetch!(@player_str, obj.controller_id)

    if actual == expected,
      do: :ok,
      else: {:fail, "#{label}.controller: expected #{expected}, got #{actual}"}
  end

  defp check_object_key(_state, _view, label, obj, "tapped", expected, _labels, _shown_to) do
    if obj.tapped? == expected,
      do: :ok,
      else: {:fail, "#{label}.tapped: expected #{expected}, got #{obj.tapped?}"}
  end

  defp check_object_key(_state, _view, label, obj, "counters", expected, _labels, _shown_to) do
    with {:ok, norm_expected} <- normalize_expected_counters(expected, "#{label}.counters") do
      if obj.counters == norm_expected,
        do: :ok,
        else:
          {:fail,
           "#{label}.counters: expected #{inspect(norm_expected)}, got #{inspect(obj.counters)}"}
    end
  end

  defp check_object_key(_state, _view, label, obj, "power", expected, _labels, _shown_to) do
    if obj.power == expected,
      do: :ok,
      else: {:fail, "#{label}.power: expected #{expected}, got #{inspect(obj.power)}"}
  end

  defp check_object_key(_state, _view, label, obj, "toughness", expected, _labels, _shown_to) do
    if obj.toughness == expected,
      do: :ok,
      else: {:fail, "#{label}.toughness: expected #{expected}, got #{inspect(obj.toughness)}"}
  end

  defp check_object_key(_state, _view, label, obj, "damage", expected, _labels, _shown_to) do
    if obj.damage_marked == expected,
      do: :ok,
      else: {:fail, "#{label}.damage: expected #{expected}, got #{obj.damage_marked}"}
  end

  defp check_object_key(_state, _view, label, obj, "has", expected_kws, _labels, _shown_to) do
    actual = MapSet.new(obj.keywords, &keyword_to_string/1)

    case Enum.find(expected_kws, &(not MapSet.member?(actual, &1))) do
      nil -> :ok
      missing -> {:fail, "#{label}.has: missing keyword #{inspect(missing)}"}
    end
  end

  defp check_object_key(_state, _view, label, obj, "lacks", forbidden_kws, _labels, _shown_to) do
    actual = MapSet.new(obj.keywords, &keyword_to_string/1)

    case Enum.find(forbidden_kws, &MapSet.member?(actual, &1)) do
      nil -> :ok
      present -> {:fail, "#{label}.lacks: unexpectedly has keyword #{inspect(present)}"}
    end
  end

  defp check_object_key(
         _state,
         _view,
         label,
         obj,
         "lacks_ability",
         [_ | _] = specs,
         labels,
         _shown_to
       ) do
    Enum.reduce_while(specs, :ok, fn spec, :ok ->
      case check_lacks_ability_entry(label, obj, spec, labels) do
        :ok -> {:cont, :ok}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp check_object_key(_state, _view, label, _obj, "lacks_ability", other, _labels, _shown_to),
    do: {:fail, "#{label}.lacks_ability: expected a non-empty list, got #{inspect(other)}"}

  defp check_object_key(_state, _view, label, obj, "attached_to", nil, _labels, _shown_to) do
    if is_nil(obj.attached_to), do: :ok, else: {:fail, "#{label}.attached_to: expected nil"}
  end

  defp check_object_key(_state, view, label, obj, "attached_to", target_label, labels, _shown_to) do
    with {:ok, target_eid} <- Map.fetch(labels, target_label),
         {:ok, expected_oid} <- Map.fetch(view.entity_to_object, target_eid),
         true <- obj.attached_to == expected_oid do
      :ok
    else
      _ -> {:fail, "#{label}.attached_to: expected #{target_label}"}
    end
  end

  defp check_object_key(_state, _view, label, obj, "types", expected, _labels, _shown_to) do
    actual = MapSet.new(obj.types, &Map.fetch!(@type_str, &1))
    exp = MapSet.new(expected)

    if actual == exp,
      do: :ok,
      else:
        {:fail,
         "#{label}.types: expected #{inspect(expected)}, got #{inspect(MapSet.to_list(actual))}"}
  end

  defp check_object_key(_state, _view, label, obj, "supertypes", expected, _labels, _shown_to) do
    actual = MapSet.new(obj.supertypes, &Map.fetch!(@supertype_str, &1))
    exp = MapSet.new(expected)

    if actual == exp,
      do: :ok,
      else:
        {:fail,
         "#{label}.supertypes: expected #{inspect(expected)}, got #{inspect(MapSet.to_list(actual))}"}
  end

  defp check_object_key(_state, _view, label, obj, "subtypes", expected, _labels, _shown_to)
       when is_list(expected) do
    actual = MapSet.new(obj.subtypes)
    exp = MapSet.new(expected)

    if actual == exp,
      do: :ok,
      else:
        {:fail, "#{label}.subtypes: expected #{inspect(expected)}, got #{inspect(obj.subtypes)}"}
  end

  defp check_object_key(_state, _view, label, obj, "subtypes", %{} = spec, _labels, _shown_to) do
    with :ok <- validate_subtypes_spec(label, spec) do
      actual = MapSet.new(obj.subtypes)
      inc_ok = Enum.all?(spec["includes"] || [], &MapSet.member?(actual, &1))
      exc_ok = Enum.all?(spec["excludes"] || [], &(not MapSet.member?(actual, &1)))

      if inc_ok and exc_ok,
        do: :ok,
        else: {:fail, "#{label}.subtypes: mismatch against #{inspect(spec)}"}
    end
  end

  defp check_object_key(_state, _view, label, obj, "colors", expected, _labels, _shown_to) do
    actual = MapSet.new(obj.colors, &Map.fetch!(@color_str, &1))
    exp = MapSet.new(expected)

    if actual == exp,
      do: :ok,
      else:
        {:fail,
         "#{label}.colors: expected #{inspect(expected)}, got #{inspect(MapSet.to_list(actual))}"}
  end

  defp check_object_key(_state, _view, label, obj, "token", expected, _labels, _shown_to) do
    if obj.token? == expected,
      do: :ok,
      else: {:fail, "#{label}.token: expected #{expected}, got #{obj.token?}"}
  end

  defp check_object_key(_state, _view, label, obj, "face_down", expected, _labels, _shown_to) do
    actual = Map.get(obj, :face_down?, false)

    if actual == expected,
      do: :ok,
      else: {:fail, "#{label}.face_down: expected #{expected}, got #{actual}"}
  end

  defp check_object_key(_state, _view, label, _obj, "phased_out", expected, _labels, _shown_to) do
    if expected == false,
      do: :ok,
      else: {:fail, "#{label}.phased_out: expected #{expected}, got false"}
  end

  defp check_object_key(_state, _view, label, obj, "name", nil, _labels, _shown_to) do
    names = obj[:names] || []

    if is_nil(obj.name) and names == [],
      do: :ok,
      else:
        {:fail,
         "#{label}.name: expected null, got #{inspect(obj.name)} (names=#{inspect(names)})"}
  end

  defp check_object_key(_state, _view, label, obj, "name", expected, _labels, _shown_to)
       when is_list(expected) do
    names = obj[:names] || []

    if names == expected,
      do: :ok,
      else: {:fail, "#{label}.name: expected #{inspect(expected)}, got #{inspect(names)}"}
  end

  defp check_object_key(_state, _view, label, obj, "name", expected, _labels, _shown_to)
       when is_binary(expected) do
    names = obj[:names] || []

    cond do
      length(names) > 1 ->
        {:fail,
         "#{label}.name: split card has two names #{inspect(names)}, single string #{inspect(expected)} does not match"}

      obj.name == expected ->
        :ok

      true ->
        {:fail, "#{label}.name: expected #{inspect(expected)}, got #{inspect(obj.name)}"}
    end
  end

  defp check_object_key(_state, _view, label, obj, "mana_value", expected, _labels, _shown_to) do
    if obj.mana_value == expected,
      do: :ok,
      else: {:fail, "#{label}.mana_value: expected #{expected}, got #{obj.mana_value}"}
  end

  defp check_object_key(state, view, label, obj, "visible_to", expected, _labels, _shown_to) do
    actual_from_api =
      MapSet.new(Projection.visible_to(state, obj.object_id), &Map.fetch!(@player_str, &1))

    exp = MapSet.new(expected)

    # Also cross-check against Projection.for_player/2 so redaction agrees with visible_to/2.
    actual_from_proj =
      for pid <- [:alice, :bob],
          object_visible_in_projection?(view, Projection.for_player(state, pid), obj),
          into: MapSet.new() do
        Map.fetch!(@player_str, pid)
      end

    cond do
      actual_from_api != exp ->
        {:fail,
         "#{label}.visible_to: expected #{inspect(expected)}, got #{inspect(MapSet.to_list(actual_from_api))}"}

      actual_from_proj != exp ->
        {:fail,
         "#{label}.visible_to: projection mismatch #{inspect(MapSet.to_list(actual_from_proj))}"}

      true ->
        :ok
    end
  end

  defp check_object_key(_state, _view, label, obj, "shown_to", expected, _labels, shown_to) do
    actual =
      shown_to
      |> Map.get(obj.entity_id, MapSet.new())
      |> MapSet.new(&Map.fetch!(@player_str, &1))

    exp = MapSet.new(expected)

    if actual == exp,
      do: :ok,
      else:
        {:fail,
         "#{label}.shown_to: expected #{inspect(expected)}, got #{inspect(MapSet.to_list(actual))}"}
  end

  defp object_visible_in_projection?(view, proj, obj) do
    case Enum.find(all_projected_objects(proj), &(&1.object_id == obj.object_id)) do
      nil -> revealed_by_stack_ability_in_projection?(view, proj, obj)
      projected -> projected_object_face_visible?(obj, projected, proj.viewer_id)
    end
  end

  defp check_lacks_ability_entry(label, obj, %{"line" => line} = spec, labels)
       when is_integer(line) and line >= 1 do
    ability_idx = Map.get(spec, "ability", 1)

    with {:ok, from_eid} <- fetch_lacks_ability_from(label, spec["from"], labels) do
      matching =
        Enum.filter(
          scenario_abilities(obj.abilities, from_eid),
          &(&1.kind == :activated and ability_matches_line?(&1, line, from_eid))
        )

      case Enum.at(matching, ability_idx - 1) do
        nil ->
          :ok

        %{id: ab_id} ->
          {:fail,
           "#{label}.lacks_ability: unexpectedly has activated ability #{inspect(ab_id)} matching #{inspect(spec)}"}
      end
    end
  end

  defp check_lacks_ability_entry(label, _obj, spec, _labels),
    do: {:fail, "#{label}.lacks_ability: invalid entry #{inspect(spec)}"}

  defp fetch_lacks_ability_from(_label, nil, _labels), do: {:ok, nil}

  defp fetch_lacks_ability_from(label, from_lbl, labels) when is_binary(from_lbl) do
    case Map.fetch(labels, from_lbl) do
      {:ok, eid} -> {:ok, eid}
      :error -> {:fail, "#{label}.lacks_ability: unknown from label #{inspect(from_lbl)}"}
    end
  end

  defp fetch_lacks_ability_from(label, other, _labels),
    do: {:fail, "#{label}.lacks_ability: invalid from label #{inspect(other)}"}

  # Same line numbering as StepExecutor.find_object_ability_id/4, including CR 707.9a
  # copy-added abilities and CR 305.6 intrinsic land mana abilities.
  defp scenario_abilities(abilities, eid) when not is_nil(eid), do: abilities

  defp scenario_abilities(abilities, nil) do
    {numbered, _} =
      Enum.map_reduce(abilities, 0, fn ab, last ->
        cond do
          Map.get(ab, :copy_added?, false) ->
            {ab |> Map.delete(:from_entity_id) |> Map.put(:line, last + 1), last + 1}

          is_nil(Map.get(ab, :from_entity_id)) ->
            {ab, max(last, Map.get(ab, :line) || 0)}

          true ->
            {ab, last}
        end
      end)

    numbered
  end

  defp ability_matches_line?(ab, line, nil) do
    is_nil(Map.get(ab, :from_entity_id)) and Map.get(ab, :line) == line
  end

  defp ability_matches_line?(ab, line, from_eid) do
    Map.get(ab, :from_entity_id) == from_eid and
      Map.get(ab, :from_line, Map.get(ab, :line)) == line
  end

  defp all_projected_objects(proj) do
    proj.battlefield ++
      proj.stack ++
      proj.exile ++
      proj.command ++
      Map.get(proj, :entering_battlefield, []) ++
      Enum.flat_map(Map.values(proj.players), &player_projected_objects/1)
  end

  defp player_projected_objects(p) do
    hand_objs = if is_list(p.hand), do: p.hand, else: []

    top_lib =
      case Map.get(p.library, :top) do
        %{object_id: _} = top -> [top]
        _ -> []
      end

    hand_objs ++ p.graveyard ++ top_lib
  end

  defp projected_object_face_visible?(%{zone: :exile, face_down?: true}, projected, _viewer_id) do
    # CR 406.3a / CR 702.143a: A face-down exiled card's face is visible in
    # projection iff its name was NOT redacted to nil.
    not is_nil(projected.name)
  end

  defp projected_object_face_visible?(%{zone: z, face_down?: true}, projected, _viewer_id)
       when z in [:battlefield, :stack] do
    # CR 708.2 / CR 708.5: Layer 1 keeps the object nameless in public projection,
    # while only its controller receives its face-up identity (`:face_up`).
    projected.face_down? == true and is_nil(projected.name) and
      not is_nil(Map.get(projected, :face_up))
  end

  defp projected_object_face_visible?(_obj, _projected, _viewer_id), do: true

  # CR 602.2a / CR 701.20a: A hidden-zone card whose activated ability is on the stack,
  # or that was revealed from a hidden zone as part of a cost, is revealed to all
  # players via that stack entry's `stack_info.source` or `revealed_cost_cards` (while
  # keeping its hidden-zone `object_id` redacted to `nil` for non-owners).
  defp revealed_by_stack_ability_in_projection?(view, proj, obj) do
    oid = obj.object_id
    name = obj.name

    source_stack_oids =
      view.stack
      |> Enum.filter(fn stack_oid ->
        case Map.get(view.objects, stack_oid) do
          %{kind: :ability, stack_data: %{} = sd} ->
            Map.get(sd, :source_object_id) == oid or
              oid in Map.get(sd, :revealed_cost_object_ids, [])

          %{kind: :card, stack_data: %{revealed_cost_object_ids: oids}} when is_list(oids) ->
            oid in oids

          _ ->
            false
        end
      end)
      |> MapSet.new()

    if MapSet.size(source_stack_oids) == 0 do
      false
    else
      Enum.any?(proj.stack, fn entry ->
        MapSet.member?(source_stack_oids, entry.object_id) and
          (match?(%{stack_info: %{source: %{hidden?: false, name: ^name}}}, entry) or
             Enum.any?(
               get_in(entry, [:stack_info, :revealed_cost_cards]) || [],
               &match?(%{hidden?: false, name: ^name}, &1)
             ))
      end)
    end
  end

  defp keyword_to_string({:ward, _}), do: "ward"
  defp keyword_to_string({:squad, _}), do: "squad"
  defp keyword_to_string({:offspring, _}), do: "offspring"
  defp keyword_to_string({:hexproof_from, _}), do: "hexproof"
  defp keyword_to_string({:crew, _}), do: "crew"
  defp keyword_to_string({:bushido, _}), do: "bushido"
  defp keyword_to_string({:soulshift, _}), do: "soulshift"
  defp keyword_to_string({:bloodthirst, _}), do: "bloodthirst"
  defp keyword_to_string(:bloodthirst_x), do: "bloodthirst"
  defp keyword_to_string(:jump_start), do: "jump-start"
  defp keyword_to_string({:toxic, _}), do: "toxic"
  defp keyword_to_string({:afterlife, _}), do: "afterlife"
  defp keyword_to_string({:dredge, _}), do: "dredge"
  defp keyword_to_string({:mobilize, _}), do: "mobilize"
  defp keyword_to_string({:fabricate, _}), do: "fabricate"
  defp keyword_to_string({:renown, _}), do: "renown"
  defp keyword_to_string({:modular, _}), do: "modular"
  defp keyword_to_string({:graft, _}), do: "graft"
  defp keyword_to_string({:devour, _}), do: "devour"
  defp keyword_to_string({:rampage, _}), do: "rampage"
  defp keyword_to_string({:casualty, _}), do: "casualty"
  defp keyword_to_string({:fading, _}), do: "fading"
  defp keyword_to_string({:vanishing, _}), do: "vanishing"
  defp keyword_to_string({:backup, _}), do: "backup"
  defp keyword_to_string({:typecycling, v}) when is_binary(v), do: "#{v}cycling"
  defp keyword_to_string({:protection, :everything}), do: "protection from everything"

  defp keyword_to_string({:protection, quality}) when is_binary(quality),
    do: "protection from #{quality}"

  defp keyword_to_string({:protection, pred}),
    do: "protection from #{Descriptions.describe_hexproof_quality(pred)}"

  defp keyword_to_string({:protection, pred, {:exempt, _}}),
    do: "protection from #{Descriptions.describe_hexproof_quality(pred)}"

  defp keyword_to_string(kw) when is_atom(kw) do
    kw |> Atom.to_string() |> String.replace("_", " ")
  end

  # Compare stack entries strictly by position, except contiguous entries belonging
  # to an auto-ordered interchangeable trigger batch may match in any order.
  defp stack_matches?(actual, expected, _batches) when length(actual) != length(expected),
    do: false

  defp stack_matches?([], [], _batches), do: true

  defp stack_matches?(
         [{oid, entry} | rest_actual] = actual,
         [exp | rest_expected] = expected,
         batches
       ) do
    case Enum.find(batches, &MapSet.member?(&1, oid)) do
      nil ->
        stack_entry_matches?(entry, exp) and stack_matches?(rest_actual, rest_expected, batches)

      batch ->
        {run_actual, tail_actual} =
          Enum.split_while(actual, fn {id, _} -> MapSet.member?(batch, id) end)

        {run_expected, tail_expected} = Enum.split(expected, length(run_actual))
        run_entries = Enum.map(run_actual, &elem(&1, 1))

        unordered_match?(run_entries, run_expected) and
          stack_matches?(tail_actual, tail_expected, batches)
    end
  end

  defp stack_entry_matches?(
         {:ability, eid, line, from_eid, from_line},
         {:ability, eid, exp_line, exp_from_eid, exp_from_line}
       ) do
    line_ok? = exp_line == :any_line or line == exp_line
    from_ok? = exp_from_eid == :any_from or from_eid == exp_from_eid
    from_line_ok? = exp_from_line == :any_line or from_line == exp_from_line
    line_ok? and from_ok? and from_line_ok?
  end

  # `for` on a `"trigger"` entry pins the object named by the triggering event; it
  # matches only that exact instance and only when the stack entry carries one.
  defp stack_entry_matches?(
         {:trigger, eid, line, from_eid, from_line, for_eid},
         {:trigger, eid, exp_line, exp_from_eid, exp_from_line, exp_for}
       ) do
    line_ok? = exp_line == :any_line or line == exp_line
    from_ok? = exp_from_eid == :any_from or from_eid == exp_from_eid
    from_line_ok? = exp_from_line == :any_line or from_line == exp_from_line

    for_ok? =
      exp_for == :any_for or (not is_nil(for_eid) and for_eid == exp_for)

    line_ok? and from_ok? and from_line_ok? and for_ok?
  end

  defp stack_entry_matches?(a, b), do: a == b

  defp unordered_match?([], []), do: true

  defp unordered_match?([entry | rest], expected) do
    expected
    |> Enum.with_index()
    |> Enum.any?(fn {exp, idx} ->
      stack_entry_matches?(entry, exp) and unordered_match?(rest, List.delete_at(expected, idx))
    end)
  end

  defp normalize_expected_counters(expected, path) when is_map(expected) do
    Enum.reduce_while(expected, {:ok, %{}}, fn
      {k, v}, {:ok, acc} when is_integer(v) and v > 0 ->
        {:cont, {:ok, Map.put(acc, to_string(k), v)}}

      {k, v}, _acc ->
        {:halt, {:fail, "#{path}: invalid counter count for #{inspect(k)}: #{inspect(v)}"}}
    end)
  end

  defp normalize_expected_counters(other, path),
    do: {:fail, "#{path}: expected map, got #{inspect(other)}"}

  defp normalize_expected_mana_pool(expected, path) when is_map(expected) do
    Enum.reduce_while(expected, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      normalize_expected_mana_entry(k, v, acc, path)
    end)
  end

  defp normalize_expected_mana_pool(other, path),
    do: {:fail, "#{path}: expected map, got #{inspect(other)}"}

  defp normalize_expected_mana_entry(k, v, acc, path) when is_integer(v) and v > 0 do
    case Map.fetch(@mana_key_map, to_string(k)) do
      {:ok, mana_atom} -> {:cont, {:ok, Map.put(acc, mana_atom, v)}}
      :error -> {:halt, {:fail, "#{path}: unknown mana key #{inspect(k)}"}}
    end
  end

  defp normalize_expected_mana_entry(k, v, _acc, path) do
    case Map.fetch(@mana_key_map, to_string(k)) do
      {:ok, _} -> {:halt, {:fail, "#{path}: invalid mana count for #{inspect(k)}: #{inspect(v)}"}}
      :error -> {:halt, {:fail, "#{path}: unknown mana key #{inspect(k)}"}}
    end
  end

  defp validate_subtypes_spec(label, spec) do
    bad_keys = Map.keys(spec) -- ["includes", "excludes"]

    cond do
      bad_keys != [] ->
        {:fail, "#{label}.subtypes: unknown key(s) #{inspect(bad_keys)}"}

      map_size(spec) == 0 ->
        {:fail, "#{label}.subtypes: empty subtypes map is invalid"}

      not valid_subtypes_list?(spec, "includes") ->
        {:fail,
         "#{label}.subtypes.includes: expected list of strings, got #{inspect(spec["includes"])}"}

      not valid_subtypes_list?(spec, "excludes") ->
        {:fail,
         "#{label}.subtypes.excludes: expected list of strings, got #{inspect(spec["excludes"])}"}

      true ->
        :ok
    end
  end

  defp valid_subtypes_list?(spec, key) do
    case Map.fetch(spec, key) do
      :error -> true
      {:ok, list} when is_list(list) -> Enum.all?(list, &is_binary/1)
      {:ok, _} -> false
    end
  end
end
