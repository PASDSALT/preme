defmodule Preme.Oracle.ChoicePool do
  @moduledoc """
  Strict per-step choice tracker for `Preme.Oracle.StepExecutor` and its prompt
  helpers.

  Holds both legal and `illegal` choices declared for a scenario step, tracks
  which entries have been consumed, and stores multi-prompt continuations
  (`replacement_rest`, `trigger_target_rest`, `trigger_divide`, and
  `mulligan_state`). Every provided legal and `illegal` choice must be consumed
  by the end of a legal step (`check_all_used/1`), and any unanswered required
  prompt or unused entry fails the scenario.
  """

  @player_map %{"alice" => :alice, "bob" => :bob}

  @typedoc """
  Per-step choice pool tracking remaining legal/illegal choices, consumed keys,
  and in-progress multi-prompt continuations.
  """
  @type t :: %__MODULE__{
          legal: %{optional({atom(), String.t()}) => term()},
          illegal: %{optional({atom(), String.t()}) => term()},
          used_legal: MapSet.t({atom(), String.t()}),
          used_illegal: MapSet.t({atom(), String.t()}),
          replacement_rest: %{optional(atom()) => map()},
          trigger_target_rest: %{optional({atom(), term()}) => trigger_target_rest_val()},
          trigger_divide: %{optional({atom(), pos_integer()}) => trigger_divide_val()},
          mulligan_state: %{optional(atom()) => {non_neg_integer(), non_neg_integer()}}
        }

  @typedoc "Remaining target labels or per-mode target queues for an in-progress triggered ability."
  @type trigger_target_rest_val :: [term()] | {:mode_queues, [map()]}

  @typedoc "Label-to-amount division map bound to an in-progress trigger instance."
  @type trigger_divide_val :: %{optional(String.t()) => integer()}

  defstruct legal: %{},
            illegal: %{},
            used_legal: MapSet.new(),
            used_illegal: MapSet.new(),
            # Continuation labels still to apply after the first `:choose_replacement`
            # prompt of the step, keyed by player ID.
            replacement_rest: %{},
            # Remaining target labels (or modal queues) after slot 1 of a multi-slot
            # triggered ability, keyed by `{pid, trigger_id}`.
            trigger_target_rest: %{},
            # Division map still to answer for one in-progress trigger instance,
            # bound to `{pid, trigger_id}` (CR 601.2d, CR 603.3d).
            trigger_divide: %{},
            # Per-player `{remaining_mulligans, original_k}` tracker across pregame rounds.
            mulligan_state: %{}

  @doc "Returns the active replacement-order continuation for `pid`, or `nil` before the first prompt."
  @spec replacement_rest(t(), atom()) :: map() | nil
  def replacement_rest(%__MODULE__{replacement_rest: rest}, pid), do: Map.get(rest, pid)

  @doc "Stores the remaining replacement-order continuation `entry` for `pid`."
  @spec put_replacement_rest(t(), atom(), map()) :: t()
  def put_replacement_rest(%__MODULE__{replacement_rest: rest} = pool, pid, entry),
    do: %{pool | replacement_rest: Map.put(rest, pid, entry)}

  @doc "Clears any replacement-order continuation stored for `pid`."
  @spec delete_replacement_rest(t(), atom()) :: t()
  def delete_replacement_rest(%__MODULE__{replacement_rest: rest} = pool, pid),
    do: %{pool | replacement_rest: Map.delete(rest, pid)}

  @doc "Returns remaining target labels or mode queues for an in-progress multi-slot trigger `{pid, trigger_id}`, or `nil`."
  @spec trigger_target_rest(t(), atom(), term()) :: trigger_target_rest_val() | nil
  def trigger_target_rest(%__MODULE__{trigger_target_rest: rest}, pid, trigger_id),
    do: Map.get(rest, {pid, trigger_id})

  @doc "Stores remaining target labels or mode queues for an in-progress trigger `{pid, trigger_id}`."
  @spec put_trigger_target_rest(t(), atom(), term(), trigger_target_rest_val()) :: t()
  def put_trigger_target_rest(
        %__MODULE__{trigger_target_rest: rest} = pool,
        pid,
        trigger_id,
        targets
      ),
      do: %{pool | trigger_target_rest: Map.put(rest, {pid, trigger_id}, targets)}

  @doc "Deletes any remaining target continuation stored for `{pid, trigger_id}`."
  @spec delete_trigger_target_rest(t(), atom(), term()) :: t()
  def delete_trigger_target_rest(%__MODULE__{trigger_target_rest: rest} = pool, pid, trigger_id),
    do: %{pool | trigger_target_rest: Map.delete(rest, {pid, trigger_id})}

  @doc "Returns `true` if `pid` still has unconsumed multi-slot trigger target labels from another trigger."
  @spec has_other_trigger_target_rest?(t(), atom(), term()) :: boolean()
  def has_other_trigger_target_rest?(%__MODULE__{trigger_target_rest: rest}, pid, trigger_id) do
    Enum.any?(rest, fn
      {{^pid, other_tid}, rem} when other_tid != trigger_id -> non_empty_trigger_rest?(rem)
      _ -> false
    end)
  end

  defp non_empty_trigger_rest?(rem) when is_list(rem), do: rem != []
  defp non_empty_trigger_rest?({:mode_queues, queues}) when is_list(queues), do: queues != []
  defp non_empty_trigger_rest?(_), do: false

  @doc """
  Binds a `trigger_targets.divide` map to the in-progress trigger instance
  `{pid, trigger_id}` (CR 601.2d, CR 603.3d).

  Deliberately accepts only an integer `trigger_id` and a map `divide_map` so
  a required division can never be silently dropped; callers validate these
  preconditions before binding via `Preme.Oracle.TargetDivision.bind/6`.
  """
  @spec put_trigger_divide(t(), atom(), pos_integer(), trigger_divide_val()) :: t()
  def put_trigger_divide(
        %__MODULE__{trigger_divide: divides} = pool,
        pid,
        trigger_id,
        divide_map
      )
      when is_integer(trigger_id) and is_map(divide_map),
      do: %{pool | trigger_divide: Map.put(divides, {pid, trigger_id}, divide_map)}

  @doc "Returns the `divide` map bound to `{pid, trigger_id}`, or `nil`, without consuming it."
  @spec get_trigger_divide(t(), atom(), term()) :: trigger_divide_val() | nil
  def get_trigger_divide(%__MODULE__{trigger_divide: divides}, pid, trigger_id),
    do: Map.get(divides, {pid, trigger_id})

  @doc """
  Consumes the `divide` map bound to `{pid, trigger_id}`.

  Returns `{:ok, divide_map, next_pool}` or `:none`.
  """
  @spec pop_trigger_divide(t(), atom(), term()) :: {:ok, trigger_divide_val(), t()} | :none
  def pop_trigger_divide(%__MODULE__{trigger_divide: divides} = pool, pid, trigger_id) do
    case Map.pop(divides, {pid, trigger_id}) do
      {nil, _} -> :none
      {divide_map, rest} -> {:ok, divide_map, %{pool | trigger_divide: rest}}
    end
  end

  @doc """
  Returns `true` if `pid` still has an unconsumed `trigger_targets.divide` bound to a trigger
  other than `trigger_id`, so it can never leak onto another trigger instance.
  """
  @spec has_other_trigger_divide?(t(), atom(), term()) :: boolean()
  def has_other_trigger_divide?(%__MODULE__{trigger_divide: divides}, pid, trigger_id) do
    Enum.any?(divides, fn
      {{^pid, other_tid}, _div} -> other_tid != trigger_id
      _ -> false
    end)
  end

  @doc "Marks a legal answer as used without consuming it through a prompt."
  @spec mark_used(t(), atom(), String.t()) :: t()
  def mark_used(%__MODULE__{used_legal: used} = pool, pid, key),
    do: %{pool | used_legal: MapSet.put(used, {pid, key})}

  @doc "Marks an illegal answer as used without consuming it through a prompt."
  @spec mark_illegal_used(t(), atom(), String.t()) :: t()
  def mark_illegal_used(%__MODULE__{used_illegal: used} = pool, pid, key),
    do: %{pool | used_illegal: MapSet.put(used, {pid, key})}

  @doc "Returns `{pid, value}` for every unused legal answer under `key`."
  @spec unused_legal(t(), String.t()) :: [{atom(), term()}]
  def unused_legal(%__MODULE__{legal: leg, used_legal: used}, key) do
    for {{pid, k}, v} <- leg, k == key, not MapSet.member?(used, {pid, k}), do: {pid, v}
  end

  @doc "Returns `{pid, value}` for every unused illegal answer under `key`."
  @spec unused_illegal(t(), String.t()) :: [{atom(), term()}]
  def unused_illegal(%__MODULE__{illegal: ill, used_illegal: used}, key) do
    for {{pid, k}, v} <- ill, k == key, not MapSet.member?(used, {pid, k}), do: {pid, v}
  end

  @doc """
  Builds a choice pool from a step's `choices` map (or returns an empty pool
  for `nil`), separating each player's `"illegal"` submap from their legal
  choices.
  """
  @spec new(map() | nil) :: t()
  def new(nil), do: %__MODULE__{}

  def new(choices) when is_map(choices) do
    Enum.reduce(choices, %__MODULE__{}, fn {player_str, pchoices}, acc ->
      pid = Map.fetch!(@player_map, player_str)

      acc
      |> put_choices_map(:legal, pid, Map.delete(pchoices, "illegal"))
      |> put_illegal_choices_map(pid, pchoices["illegal"])
    end)
  end

  defp put_illegal_choices_map(acc, pid, ill) when is_map(ill),
    do: put_choices_map(acc, :illegal, pid, ill)

  defp put_illegal_choices_map(acc, _pid, _other), do: acc

  defp put_choices_map(acc, field, pid, entries) do
    updated =
      Enum.reduce(entries, Map.fetch!(acc, field), fn {k, v}, map ->
        Map.put(map, {pid, k}, v)
      end)

    Map.put(acc, field, updated)
  end

  @doc "Pops an unused illegal choice `{pid, key}` and marks it consumed, or returns `:none`."
  @spec pop_illegal(t(), atom(), String.t()) :: {:ok, term(), t()} | :none
  def pop_illegal(%__MODULE__{illegal: ill, used_illegal: used} = pool, pid, key) do
    k = {pid, key}

    if Map.has_key?(ill, k) and not MapSet.member?(used, k) do
      {:ok, Map.fetch!(ill, k), %{pool | used_illegal: MapSet.put(used, k)}}
    else
      :none
    end
  end

  @doc "Returns `{:ok, value}` for an unused legal choice `{pid, key}` without consuming it, or `:none`."
  @spec peek_legal(t(), atom(), String.t()) :: {:ok, term()} | :none
  def peek_legal(%__MODULE__{legal: leg, used_legal: used}, pid, key) do
    k = {pid, key}

    if Map.has_key?(leg, k) and not MapSet.member?(used, k) do
      {:ok, Map.fetch!(leg, k)}
    else
      :none
    end
  end

  @doc "Pops an unused legal choice `{pid, key}` and marks it consumed, or returns `:none`."
  @spec pop_legal(t(), atom(), String.t()) :: {:ok, term(), t()} | :none
  def pop_legal(%__MODULE__{legal: leg, used_legal: used} = pool, pid, key) do
    k = {pid, key}

    if Map.has_key?(leg, k) and not MapSet.member?(used, k) do
      {:ok, Map.fetch!(leg, k), %{pool | used_legal: MapSet.put(used, k)}}
    else
      :none
    end
  end

  @doc """
  Pops one `"choose"` answer list for `pid`, supporting both a single list
  (`choose: [a]`) and a FIFO queue (`choose: { each: [[a], [b]] }`).

  Returns `{:ok, list, next_pool}`, `:none` if `"choose"` was omitted, or
  `:exhausted` if all provided entries were already consumed.
  """
  @spec pop_legal_choose(t(), atom()) :: {:ok, list(), t()} | :none | :exhausted
  def pop_legal_choose(%__MODULE__{legal: leg, used_legal: used} = pool, pid) do
    k = {pid, "choose"}

    cond do
      not Map.has_key?(leg, k) ->
        :none

      MapSet.member?(used, k) ->
        :exhausted

      true ->
        case Map.fetch!(leg, k) do
          %{"each" => [head | tail]} when is_list(head) ->
            next_used = mark_used_if_empty(used, k, tail)

            {:ok, head,
             %{pool | legal: Map.put(leg, k, %{"each" => tail}), used_legal: next_used}}

          %{"each" => []} ->
            :exhausted

          list when is_list(list) ->
            {:ok, list, %{pool | used_legal: MapSet.put(used, k)}}
        end
    end
  end

  @doc """
  Pops one `"may"` boolean answer for `pid`, supporting both a single boolean
  (`may: true`) and a FIFO list (`may: [false, true]`).

  Returns `{:ok, boolean, next_pool}`, `:none`, or `:exhausted`.
  """
  @spec pop_legal_may(t(), atom()) :: {:ok, boolean(), t()} | :none | :exhausted
  def pop_legal_may(%__MODULE__{legal: leg, used_legal: used} = pool, pid) do
    k = {pid, "may"}

    cond do
      not Map.has_key?(leg, k) ->
        :none

      MapSet.member?(used, k) ->
        :exhausted

      true ->
        case Map.fetch!(leg, k) do
          b when is_boolean(b) ->
            {:ok, b, %{pool | used_legal: MapSet.put(used, k)}}

          [head | tail] when is_boolean(head) ->
            next_used = mark_used_if_empty(used, k, tail)
            {:ok, head, %{pool | legal: Map.put(leg, k, tail), used_legal: next_used}}

          [] ->
            :exhausted
        end
    end
  end

  @doc """
  Pops the legal `"library_order"` label list for `side` (`"top"` or `"bottom"`).

  Supports both a flat label list (`library_order: [a, b]`) and a split map
  (`library_order: %{"top" => [...], "bottom" => [...]}`), marking the key used
  once all sides have been consumed.
  """
  @spec pop_legal_library_order(t(), atom(), String.t()) :: {:ok, list(), t()} | :none
  def pop_legal_library_order(%__MODULE__{legal: leg, used_legal: used} = pool, pid, side) do
    pop_library_order_from(pool, :legal, :used_legal, leg, used, {pid, "library_order"}, side)
  end

  @doc """
  Pops the illegal `"library_order"` label list for `side` (`"top"` or `"bottom"`),
  supporting both flat lists and split maps.
  """
  @spec pop_illegal_library_order(t(), atom(), String.t()) :: {:ok, list(), t()} | :none
  def pop_illegal_library_order(%__MODULE__{illegal: ill, used_illegal: used} = pool, pid, side) do
    pop_library_order_from(pool, :illegal, :used_illegal, ill, used, {pid, "library_order"}, side)
  end

  defp pop_library_order_from(pool, map_field, used_field, entries, used, k, side) do
    if Map.has_key?(entries, k) and not MapSet.member?(used, k) do
      case Map.fetch!(entries, k) do
        list when is_list(list) ->
          {:ok, list, Map.put(pool, used_field, MapSet.put(used, k))}

        map when is_map(map) ->
          pop_library_order_side(pool, map_field, used_field, entries, used, k, map, side)
      end
    else
      :none
    end
  end

  defp pop_library_order_side(pool, map_field, used_field, entries, used, k, map, side) do
    case Map.pop(map, side) do
      {nil, _} ->
        :none

      {list, rest} when is_list(list) ->
        next_used = if map_size(rest) == 0, do: MapSet.put(used, k), else: used

        next_pool =
          pool
          |> Map.put(map_field, Map.put(entries, k, rest))
          |> Map.put(used_field, next_used)

        {:ok, list, next_pool}
    end
  end

  @doc """
  Pops one `"new_targets"` retargeting answer for `pid`, supporting `"keep"`, a
  target list, or `%{"each" => [...]}` (FIFO per copy).
  """
  @spec pop_legal_new_targets(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted
  def pop_legal_new_targets(%__MODULE__{legal: leg, used_legal: used} = pool, pid) do
    k = {pid, "new_targets"}

    cond do
      not Map.has_key?(leg, k) ->
        :none

      MapSet.member?(used, k) ->
        :exhausted

      true ->
        case Map.fetch!(leg, k) do
          %{"each" => [head | tail]} ->
            next_used = mark_used_if_empty(used, k, tail)

            {:ok, head,
             %{pool | legal: Map.put(leg, k, %{"each" => tail}), used_legal: next_used}}

          %{"each" => []} ->
            :exhausted

          val ->
            {:ok, val, %{pool | used_legal: MapSet.put(used, k)}}
        end
    end
  end

  @doc """
  Pops one `"scry"` answer for `pid`, supporting both a single answer
  (`%{"top" => [...], "bottom" => [...]}`) and a FIFO queue
  (`%{"each" => [answer, ...]}`), one answer per scry in resolution order.
  """
  @spec pop_legal_scry(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted
  def pop_legal_scry(%__MODULE__{} = pool, pid), do: pop_legal_each(pool, pid, "scry")

  @doc """
  Pops one `"surveil"` answer for `pid`, supporting both a single answer and a
  FIFO queue (`%{"each" => [answer, ...]}`), one answer per surveil in
  resolution order.
  """
  @spec pop_legal_surveil(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted
  def pop_legal_surveil(%__MODULE__{} = pool, pid), do: pop_legal_each(pool, pid, "surveil")

  @doc """
  Pops one `"replacement_order"` label list for `pid`, supporting both a single
  list (`replacement_order: [a, b]`) and a FIFO queue
  (`%{"each" => [[a, b], [c, d]]}`), one list per replacement-order choice in
  the order asked.
  """
  @spec pop_legal_replacement_order(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted
  def pop_legal_replacement_order(%__MODULE__{} = pool, pid),
    do: pop_legal_each(pool, pid, "replacement_order")

  # A single answer answers exactly one question: the key is marked used on the first
  # pop, so a second question in the same step finds it exhausted. An `each` entry is
  # marked used only once the tail empties, leaving an unconsumed tail for
  # `check_all_used/1` to report. The `map_size(val) == 1` guard keeps a malformed
  # `%{"each" => ..., "top" => ...}` (only reachable when StepExecutor is driven without
  # Preflight) whole, for the translator to reject, rather than unpacked and silently
  # dropping the sibling keys.
  defp pop_legal_each(%__MODULE__{legal: leg, used_legal: used} = pool, pid, key) do
    k = {pid, key}

    cond do
      not Map.has_key?(leg, k) ->
        :none

      MapSet.member?(used, k) ->
        :exhausted

      true ->
        case Map.fetch!(leg, k) do
          %{"each" => [head | tail]} = val when map_size(val) == 1 ->
            next_used = mark_used_if_empty(used, k, tail)

            {:ok, head,
             %{pool | legal: Map.put(leg, k, %{"each" => tail}), used_legal: next_used}}

          %{"each" => []} = val when map_size(val) == 1 ->
            :exhausted

          val ->
            {:ok, val, %{pool | used_legal: MapSet.put(used, k)}}
        end
    end
  end

  @doc """
  Pops one `:mulligan` or `:keep` declaration for `pid` from `"mulligans"`.

  Marks `{pid, "mulligans"}` used once the player keeps (`k < 7`) or takes their
  7th mulligan (`k == 7`). Any further question after that returns `:none` so the
  scenario fails as unanswered.
  """
  @spec pop_mulligan_decision(t(), atom()) :: {:ok, :keep | :mulligan, t()} | :none
  def pop_mulligan_decision(
        %__MODULE__{legal: leg, used_legal: used, mulligan_state: mstate} = pool,
        pid
      ) do
    k = {pid, "mulligans"}

    if Map.has_key?(leg, k) and not MapSet.member?(used, k) do
      {remaining, orig_k} =
        case Map.fetch(mstate, pid) do
          {:ok, pair} -> pair
          :error -> {Map.fetch!(leg, k), Map.fetch!(leg, k)}
        end

      advance_mulligan_state(pool, pid, k, remaining, orig_k)
    else
      :none
    end
  end

  defp advance_mulligan_state(pool, pid, k, 0, _orig_k) do
    next_pool = %{
      pool
      | used_legal: MapSet.put(pool.used_legal, k),
        mulligan_state: Map.delete(pool.mulligan_state, pid)
    }

    {:ok, :keep, next_pool}
  end

  defp advance_mulligan_state(pool, pid, k, 1, 7) do
    next_pool = %{
      pool
      | used_legal: MapSet.put(pool.used_legal, k),
        mulligan_state: Map.delete(pool.mulligan_state, pid)
    }

    {:ok, :mulligan, next_pool}
  end

  defp advance_mulligan_state(pool, pid, _k, remaining, orig_k) when remaining > 0 do
    next_pool = %{
      pool
      | mulligan_state: Map.put(pool.mulligan_state, pid, {remaining - 1, orig_k})
    }

    {:ok, :mulligan, next_pool}
  end

  @doc """
  Pops the next mulligan round's legal `"bottom"` list for `pid`.

  Distinguishes `:none` (no `"bottom"` key was provided, so interchangeable
  auto-answer may apply) from `:exhausted` (`"bottom"` was provided with fewer
  rounds than mulligans).
  """
  @spec pop_legal_bottom(t(), atom()) :: {:ok, list(), t()} | :none | :exhausted
  def pop_legal_bottom(%__MODULE__{legal: leg, used_legal: used} = pool, pid) do
    k = {pid, "bottom"}

    cond do
      not Map.has_key?(leg, k) ->
        :none

      MapSet.member?(used, k) ->
        :exhausted

      true ->
        case Map.fetch!(leg, k) do
          [head | tail] ->
            next_used = mark_used_if_empty(used, k, tail)
            {:ok, head, %{pool | legal: Map.put(leg, k, tail), used_legal: next_used}}

          [] ->
            :exhausted
        end
    end
  end

  @doc """
  Pops the next mulligan round's `illegal.bottom` entry (`nil` or a list to
  offer and expect rejection) for `pid`.
  """
  @spec pop_illegal_bottom(t(), atom()) :: {:ok, nil | list(), t()} | :none | :exhausted
  def pop_illegal_bottom(%__MODULE__{illegal: ill, used_illegal: used} = pool, pid) do
    k = {pid, "bottom"}

    cond do
      not Map.has_key?(ill, k) ->
        :none

      MapSet.member?(used, k) ->
        :exhausted

      true ->
        case Map.fetch!(ill, k) do
          [head | tail] ->
            next_used = mark_used_if_empty(used, k, tail)
            {:ok, head, %{pool | illegal: Map.put(ill, k, tail), used_illegal: next_used}}

          [] ->
            :exhausted
        end
    end
  end

  @doc """
  Pops `"mode"` from the last matching legal `trigger_targets` entry for
  `{pid, source_entity_id, line}`. If that entry also carries `"targets"`, keeps
  the entry (with `"mode"` removed) for the immediately following `:choose_targets`
  prompt; otherwise removes the entry completely.
  """
  @spec pop_trigger_mode(t(), atom(), pos_integer() | nil, pos_integer(), map(), keyword()) ::
          {:ok, term(), t()} | :none
  def pop_trigger_mode(
        %__MODULE__{legal: leg, used_legal: used} = pool,
        pid,
        source_eid,
        line,
        labels,
        opts \\ []
      ) do
    k = {pid, "trigger_targets"}

    with entries when is_list(entries) and entries != [] <- Map.get(leg, k),
         {:ok, mode_val, next_entries} <-
           pop_last_trigger_mode_entry(entries, source_eid, line, labels, opts) do
      next_used = mark_used_if_empty(used, k, next_entries)
      {:ok, mode_val, %{pool | legal: Map.put(leg, k, next_entries), used_legal: next_used}}
    else
      _ -> :none
    end
  end

  @doc """
  Pops the entire last matching legal `trigger_targets` entry carrying `"mode"` for
  `{pid, source_entity_id, line}` (used when `"mode"` is a list and `"targets"` is
  per-mode nested lists that must be aligned with the chosen modes).
  """
  @spec pop_trigger_mode_entry(t(), atom(), pos_integer() | nil, pos_integer(), map(), keyword()) ::
          {:ok, map(), t()} | :none
  def pop_trigger_mode_entry(
        %__MODULE__{legal: leg, used_legal: used} = pool,
        pid,
        source_eid,
        line,
        labels,
        opts \\ []
      ) do
    k = {pid, "trigger_targets"}

    with entries when is_list(entries) and entries != [] <- Map.get(leg, k),
         {:ok, entry, rest} <-
           pop_last_matching_mode_entry(entries, source_eid, line, labels, opts) do
      next_used = mark_used_if_empty(used, k, rest)
      {:ok, entry, %{pool | legal: Map.put(leg, k, rest), used_legal: next_used}}
    else
      _ -> :none
    end
  end

  @doc """
  Pops the last matching illegal `trigger_targets` entry carrying `"mode"`.
  """
  @spec pop_illegal_trigger_mode(
          t(),
          atom(),
          pos_integer() | nil,
          pos_integer(),
          map(),
          keyword()
        ) ::
          {:ok, map(), t()} | :none
  def pop_illegal_trigger_mode(
        %__MODULE__{illegal: ill, used_illegal: used} = pool,
        pid,
        source_eid,
        line,
        labels,
        opts \\ []
      ) do
    k = {pid, "trigger_targets"}

    with entries when is_list(entries) and entries != [] <- Map.get(ill, k),
         {:ok, entry, rest} <-
           pop_last_matching_mode_entry(entries, source_eid, line, labels, opts) do
      next_used = mark_used_if_empty(used, k, rest)
      {:ok, entry, %{pool | illegal: Map.put(ill, k, rest), used_illegal: next_used}}
    else
      _ -> :none
    end
  end

  @doc """
  Pops the last (bottom-most) matching legal `trigger_targets` entry for
  `{pid, source_eid, line}` (scenarios list multiple instances top-of-stack
  first while the engine stacks them bottom-to-top).
  """
  @spec pop_trigger_target(t(), atom(), pos_integer() | nil, pos_integer(), map(), keyword()) ::
          {:ok, map(), t()} | :none
  def pop_trigger_target(
        %__MODULE__{legal: leg, used_legal: used} = pool,
        pid,
        source_eid,
        line,
        labels,
        opts \\ []
      ) do
    k = {pid, "trigger_targets"}

    with entries when is_list(entries) and entries != [] <- Map.get(leg, k),
         {:ok, entry, rest} <-
           pop_last_matching_trigger_entry(entries, source_eid, line, labels, opts) do
      next_used = mark_used_if_empty(used, k, rest)
      {:ok, entry, %{pool | legal: Map.put(leg, k, rest), used_legal: next_used}}
    else
      _ -> :none
    end
  end

  @doc """
  Pops the last matching illegal `trigger_targets` entry for `{pid, source_entity_id, line}`.
  """
  @spec pop_illegal_trigger_target(
          t(),
          atom(),
          pos_integer() | nil,
          pos_integer(),
          map(),
          keyword()
        ) ::
          {:ok, map(), t()} | :none
  def pop_illegal_trigger_target(
        %__MODULE__{illegal: ill, used_illegal: used} = pool,
        pid,
        source_eid,
        line,
        labels,
        opts \\ []
      ) do
    k = {pid, "trigger_targets"}

    with entries when is_list(entries) and entries != [] <- Map.get(ill, k),
         {:ok, entry, rest} <-
           pop_last_matching_trigger_entry(entries, source_eid, line, labels, opts) do
      next_used = mark_used_if_empty(used, k, rest)
      {:ok, entry, %{pool | illegal: Map.put(ill, k, rest), used_illegal: next_used}}
    else
      _ -> :none
    end
  end

  @doc "Returns `true` if `pid` has an unconsumed legal choice under `key`."
  @spec has_unused_legal_choice?(t(), atom(), String.t()) :: boolean()
  def has_unused_legal_choice?(%__MODULE__{legal: leg, used_legal: used_leg}, pid, key) do
    k = {pid, key}
    Map.has_key?(leg, k) and not MapSet.member?(used_leg, k)
  end

  @doc "Returns `true` if `pid` has an unconsumed legal or illegal choice under `key`."
  @spec has_unused_choice?(t(), atom(), String.t()) :: boolean()
  def has_unused_choice?(
        %__MODULE__{
          legal: leg,
          illegal: ill,
          used_legal: used_leg,
          used_illegal: used_ill
        },
        pid,
        key
      ) do
    k = {pid, key}

    (Map.has_key?(leg, k) and not MapSet.member?(used_leg, k)) or
      (Map.has_key?(ill, k) and not MapSet.member?(used_ill, k))
  end

  @doc """
  Verifies that every legal choice, illegal choice, multi-slot trigger target
  continuation, and bound trigger division in the pool was consumed during the
  step.

  Returns `:ok` or `{:error, message}` listing all unconsumed entries.
  """
  @spec check_all_used(t()) :: :ok | {:error, String.t()}
  def check_all_used(%__MODULE__{
        replacement_rest: replacements,
        legal: legal,
        illegal: illegal,
        used_legal: used_legal,
        used_illegal: used_illegal,
        trigger_target_rest: tt_rest,
        trigger_divide: tt_divide
      }) do
    unused_legal =
      for {pid, k} <- Map.keys(legal), not MapSet.member?(used_legal, {pid, k}) do
        "#{pid}.#{k}"
      end

    unused_illegal =
      for {pid, k} <- Map.keys(illegal), not MapSet.member?(used_illegal, {pid, k}) do
        "#{pid}.illegal.#{k}"
      end

    unused_tt =
      for {{pid, _tid}, rem} <- tt_rest, non_empty_trigger_rest?(rem) do
        "#{pid}.trigger_targets(remaining: #{inspect(rem)})"
      end

    unused_divide =
      for {{pid, _tid}, div} <- tt_divide do
        "#{pid}.trigger_targets.divide(#{inspect(div)})"
      end

    # The whole ranking is consumed on round zero. A prevention can end
    # the event before the lower-ranked competitors need another prompt.
    unused_replacements =
      for {pid, %{rest: rest, listed_eids: competitors}} <- replacements,
          {label, eid} <- rest,
          not MapSet.member?(competitors, eid) do
        "#{pid}.replacement_order(remaining: #{inspect(label)})"
      end

    case unused_replacements ++ unused_legal ++ unused_illegal ++ unused_tt ++ unused_divide do
      [] -> :ok
      unused -> {:error, "unused choices: #{Enum.join(unused, ", ")}"}
    end
  end

  defp mark_used_if_empty(used, k, []), do: MapSet.put(used, k)
  defp mark_used_if_empty(used, _k, _rest), do: used

  defp pop_last_trigger_mode_entry(entries, source_eid, line, labels, opts) do
    case pick_entry_index(entries, source_eid, line, labels, opts, &Map.has_key?(&1, "mode")) do
      nil ->
        :none

      idx ->
        entry = Enum.at(entries, idx)
        mode_val = Map.fetch!(entry, "mode")

        next_entries =
          if Map.has_key?(entry, "targets"),
            do: List.replace_at(entries, idx, Map.delete(entry, "mode")),
            else: List.delete_at(entries, idx)

        {:ok, mode_val, next_entries}
    end
  end

  defp pop_last_matching_mode_entry(entries, source_eid, line, labels, opts) do
    case pick_entry_index(entries, source_eid, line, labels, opts, &Map.has_key?(&1, "mode")) do
      nil -> :none
      idx -> {:ok, Enum.at(entries, idx), List.delete_at(entries, idx)}
    end
  end

  defp pop_last_matching_trigger_entry(entries, source_eid, line, labels, opts) do
    case pick_entry_index(entries, source_eid, line, labels, opts, fn _ -> true end) do
      nil -> :none
      idx -> {:ok, Enum.at(entries, idx), List.delete_at(entries, idx)}
    end
  end

  # Among entries matching `{source_eid, line}` origin (and the prompt trigger's
  # `for_entity_id`), prefer the last entry that explicitly carries a `"for"` resolving
  # to that `for_entity_id` over one that omits `"for"`, so an explicit
  # `{ trigger: src, for: lbl, ... }` entry always matches that exact instance even in a
  # mixed list. `extra?` additionally requires a key (e.g. `"mode"`).
  defp pick_entry_index(entries, source_eid, line, labels, opts, extra?) do
    for_eid = Keyword.get(opts, :for_entity_id)

    candidates =
      entries
      |> Enum.with_index()
      |> Enum.filter(fn {e, _idx} ->
        extra?.(e) and trigger_entry_matches?(e, source_eid, line, labels, opts)
      end)

    cond do
      candidates == [] ->
        nil

      is_nil(for_eid) ->
        candidates |> List.last() |> elem(1)

      true ->
        explicit = Enum.filter(candidates, fn {e, _idx} -> Map.has_key?(e, "for") end)
        (List.last(explicit) || List.last(candidates)) |> elem(1)
    end
  end

  defp trigger_entry_matches?(%{"trigger" => lbl} = entry, source_eid, line, labels, opts) do
    Map.fetch(labels, lbl) == {:ok, source_eid} and
      trigger_origin_matches?(entry, line, labels, opts) and
      trigger_for_matches?(entry, labels, opts)
  end

  defp trigger_entry_matches?(_, _, _, _, _), do: false

  # `"for"` on an entry matches only the trigger instance whose trigger event names the
  # object `for` labels; an entry carrying `"for"` never matches a trigger with no event
  # object (`for_entity_id` nil), and an unknown label never matches.
  defp trigger_for_matches?(entry, labels, opts) do
    case Map.fetch(entry, "for") do
      {:ok, for_lbl} when is_binary(for_lbl) ->
        for_eid = Keyword.get(opts, :for_entity_id)
        not is_nil(for_eid) and Map.fetch(labels, for_lbl) == {:ok, for_eid}

      {:ok, _other} ->
        false

      :error ->
        true
    end
  end

  defp trigger_origin_matches?(entry, line, labels, opts) do
    from_eid = Keyword.get(opts, :from_entity_id)
    from_line = Keyword.get(opts, :from_line)

    case Map.fetch(entry, "from") do
      {:ok, from_lbl} ->
        not is_nil(from_eid) and Map.fetch(labels, from_lbl) == {:ok, from_eid} and
          trigger_line_matches?(entry, from_line)

      :error ->
        trigger_ungranted_line_matches?(entry, from_eid, line)
    end
  end

  defp trigger_line_matches?(entry, expected_line) do
    case Map.fetch(entry, "line") do
      {:ok, l} -> l == expected_line
      :error -> true
    end
  end

  defp trigger_ungranted_line_matches?(entry, from_eid, line) do
    is_nil(from_eid) and trigger_line_matches?(entry, line)
  end
end
