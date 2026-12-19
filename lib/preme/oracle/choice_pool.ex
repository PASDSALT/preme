defmodule Preme.Oracle.ChoicePool do
  @moduledoc """
  Strict per-step choice tracker for the oracle adapter (`oracle/docs/SCENARIOS.md`).

  Every legal and `illegal` choice provided in a step's `choices` must be
  consumed unless the step is an `illegal` action refused before prompting.
  Any unanswered required question or unused answer fails the scenario.
  """

  @player_map %{"alice" => :alice, "bob" => :bob}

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

  @type trigger_target_rest_val :: [term()] | {:mode_queues, [map()]}
  @type trigger_divide_val :: %{optional(String.t()) => integer()}

  defstruct legal: %{},
            illegal: %{},
            used_legal: MapSet.new(),
            used_illegal: MapSet.new(),
            # SCENARIOS.md `replacement_order`: the labels still to use after the first
            # `:choose_replacement` prompt of the step, per player.
            replacement_rest: %{},
            # Multi-slot `trigger_targets`: remaining target labels after slot 1 of a
            # multi-slot triggered ability, per player.
            trigger_target_rest: %{},
            # SCENARIOS.md `trigger_targets.divide`: the division still to answer for one
            # in-progress trigger instance, bound to `{pid, trigger_id}` (CR 601.2d, 603.3d).
            trigger_divide: %{},
            # SCENARIOS.md `mulligans`: per-player `{remaining_mulligans, original_k}`
            # tracker across rounds.
            mulligan_state: %{}

  @doc "Returns the active replacement-order continuation for `pid`, or `nil` before the first prompt."
  @spec replacement_rest(t(), atom()) :: map() | nil
  def replacement_rest(%__MODULE__{replacement_rest: rest}, pid), do: Map.get(rest, pid)

  @spec put_replacement_rest(t(), atom(), map()) :: t()
  def put_replacement_rest(%__MODULE__{replacement_rest: rest} = pool, pid, entry),
    do: %{pool | replacement_rest: Map.put(rest, pid, entry)}

  @spec delete_replacement_rest(t(), atom()) :: t()
  def delete_replacement_rest(%__MODULE__{replacement_rest: rest} = pool, pid),
    do: %{pool | replacement_rest: Map.delete(rest, pid)}

  @doc "Returns remaining target labels for an in-progress multi-slot trigger `{pid, trigger_id}`, or `nil`."
  @spec trigger_target_rest(t(), atom(), term()) :: trigger_target_rest_val() | nil
  def trigger_target_rest(%__MODULE__{trigger_target_rest: rest}, pid, trigger_id),
    do: Map.get(rest, {pid, trigger_id})

  @spec put_trigger_target_rest(t(), atom(), term(), trigger_target_rest_val()) :: t()
  def put_trigger_target_rest(
        %__MODULE__{trigger_target_rest: rest} = pool,
        pid,
        trigger_id,
        targets
      ),
      do: %{pool | trigger_target_rest: Map.put(rest, {pid, trigger_id}, targets)}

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
  Binds a SCENARIOS.md `trigger_targets.divide` map to the in-progress trigger instance
  `{pid, trigger_id}` (CR 601.2d, 603.3d).

  There is deliberately no clause for a `nil` `trigger_id` or a non-map division: dropping
  an answer the rules require to be used would let a scenario pass silently. Callers reject
  those cases loudly before binding (`Preme.Oracle.StepExecutor.require_trigger_id/2`).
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

  @spec pop_illegal(t(), atom(), String.t()) :: {:ok, term(), t()} | :none
  def pop_illegal(%__MODULE__{illegal: ill, used_illegal: used} = pool, pid, key) do
    k = {pid, key}

    if Map.has_key?(ill, k) and not MapSet.member?(used, k) do
      {:ok, Map.fetch!(ill, k), %{pool | used_illegal: MapSet.put(used, k)}}
    else
      :none
    end
  end

  @spec peek_legal(t(), atom(), String.t()) :: {:ok, term()} | :none
  def peek_legal(%__MODULE__{legal: leg, used_legal: used}, pid, key) do
    k = {pid, key}

    if Map.has_key?(leg, k) and not MapSet.member?(used, k) do
      {:ok, Map.fetch!(leg, k)}
    else
      :none
    end
  end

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
  SCENARIOS.md `choose`: pops one choose-list answer for `pid`, supporting both a
  single list (`choose: [a]`) and a FIFO queue (`choose: { each: [[a], [b]] }`).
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
  SCENARIOS.md `may`: pops one boolean answer for `pid`, supporting both a single
  boolean (`may: true`) and a FIFO list (`may: [false, true]`).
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
  SCENARIOS.md `library_order`: pops the list for `side` (`"top"` or `"bottom"`).
  Supports both a flat label list (`library_order: [a, b]`) and a split map
  (`library_order: %{ "top" => [...], "bottom" => [...] }`).
  """
  @spec pop_legal_library_order(t(), atom(), String.t()) :: {:ok, list(), t()} | :none
  def pop_legal_library_order(%__MODULE__{legal: leg, used_legal: used} = pool, pid, side) do
    pop_library_order_from(pool, :legal, :used_legal, leg, used, {pid, "library_order"}, side)
  end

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
  SCENARIOS.md `new_targets`: pops one retargeting answer for `pid`, supporting
  `"keep"`, a target list, or `%{"each" => [...]}` (FIFO per copy).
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
  SCENARIOS.md `scry`: pops one scry answer for `pid`, supporting both a single
  answer (`scry: { top: [...], bottom: [...] }`) and a FIFO queue
  (`scry: { each: [answer, ...] }`), one answer per scry in the order they happen
  (SCENARIOS.md 2026-12-10, where one resolution scries more than once).
  """
  @spec pop_legal_scry(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted
  def pop_legal_scry(%__MODULE__{} = pool, pid), do: pop_legal_each(pool, pid, "scry")

  @doc """
  SCENARIOS.md `surveil`: pops one surveil answer for `pid`, supporting both a single
  answer and a FIFO queue (`surveil: { each: [answer, ...] }`), one answer per surveil
  in the order they happen (SCENARIOS.md 2026-12-10).
  """
  @spec pop_legal_surveil(t(), atom()) :: {:ok, term(), t()} | :none | :exhausted
  def pop_legal_surveil(%__MODULE__{} = pool, pid), do: pop_legal_each(pool, pid, "surveil")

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
  SCENARIOS.md `mulligans`: pops one `:mulligan` or `:keep` declaration for `pid`.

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
  SCENARIOS.md `bottom`: pops the next mulligan round's legal bottom list for `pid`.

  Distinguishes `:none` (no `bottom` key was provided, so interchangeable auto-answer
  may apply) from `:exhausted` (`bottom` was provided with fewer rounds than mulligans).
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
  SCENARIOS.md `illegal.bottom`: pops the next mulligan round's illegal bottom entry
  (`nil` or a list to offer and reject) for `pid`.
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
  `{pid, source_entity_id, line}` (SCENARIOS.md lists multiple instances
  top-of-stack first while the engine stacks bottom-to-top).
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

  @spec has_unused_legal_choice?(t(), atom(), String.t()) :: boolean()
  def has_unused_legal_choice?(%__MODULE__{legal: leg, used_legal: used_leg}, pid, key) do
    k = {pid, key}
    Map.has_key?(leg, k) and not MapSet.member?(used_leg, k)
  end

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

  @spec check_all_used(t()) :: :ok | {:error, String.t()}
  def check_all_used(%__MODULE__{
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

    case unused_legal ++ unused_illegal ++ unused_tt ++ unused_divide do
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

  # SCENARIOS.md 2026-12-10: among entries matching `{source_eid, line}` origin (and the
  # prompt trigger's `for_entity_id`), prefer the last entry that explicitly carries a
  # `"for"` resolving to that `for_entity_id` over one that omits `"for"`, so an explicit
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

  # SCENARIOS.md 2026-12-10: `"for"` on an entry matches only the trigger instance whose
  # trigger event names the object `for` labels; an entry carrying `"for"` never matches a
  # trigger with no event object (`for_entity_id` nil), and an unknown label never matches.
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
