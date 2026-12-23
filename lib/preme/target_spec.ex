defmodule Preme.TargetSpec do
  @moduledoc """
  Declarative target slot specification for spells and activated or triggered
  abilities (CR 115, CR 601.2c, CR 602.2b, CR 603.3d, CR 608.2b).

  Each `%Preme.TargetSpec{}` describes one target phrase using a closed set of
  slot atoms (`:t1`..`:t4` for positional slots, `:enchant` for Aura spells) and
  a pure `Preme.Predicate` AST filter with no function callbacks. Keeping specs
  pure data allows serialization, cross-slot dependency inspection, and safe
  slot remapping when composing modal spells (`Preme.ModeSpec`).
  """

  alias Preme.GameObject
  alias Preme.IR.EffectScope
  alias Preme.Player
  alias Preme.Predicate

  @typedoc "Closed target slot identifier (`:t1`..`:t4` for positional slots, `:enchant` for Auras)."
  @type slot_id :: :t1 | :t2 | :t3 | :t4 | :enchant

  @typedoc "Tagged reference to a targeted game object or player."
  @type target_ref :: {:object, GameObject.object_id()} | {:player, Player.id()}

  @typedoc """
  Declared target cardinality for a slot: an exact count, `{:up_to, max}`, an
  inclusive `{:range, min, max | :infinity}`, or a kicker-conditional count
  `{:if_kicked, kicked_count, base_count}` resolved at cast time (CR 601.2b,
  CR 702.33d).
  """
  @type target_count ::
          non_neg_integer()
          | {:up_to, pos_integer()}
          | {:range, non_neg_integer(), pos_integer() | :infinity}
          | {:if_kicked, target_count(), target_count()}

  @typedoc "Optional group constraint across multiple targets chosen for the same slot."
  @type constraint :: nil | :different_controllers | :same_zone

  @typedoc """
  Specification for a single target slot, pairing its `id` and `filter` with
  optional `count`, group `constraint`, and CR 601.2d `divide` total (`nil`, a
  positive integer, or `:x`).
  """
  @type t :: %__MODULE__{
          id: slot_id(),
          filter: Predicate.t(),
          count: target_count(),
          constraint: constraint(),
          divide: nil | pos_integer() | :x
        }

  @slot_ids [:t1, :t2, :t3, :t4]

  @enforce_keys [:id, :filter]
  defstruct [
    :id,
    :filter,
    count: 1,
    constraint: nil,
    divide: nil
  ]

  @doc "Returns the closed, ordered list of positional target slot atoms (`:t1`..`:t4`)."
  @spec slot_ids() :: [slot_id()]
  def slot_ids, do: @slot_ids

  @doc """
  Returns `true` if `filter` references another target slot via an attachment,
  exclusion, or slot-controller predicate.

  Pass a `MapSet` as `slots` to restrict the check to a specific set of slot IDs
  (defaults to `:any`).
  """
  @spec references_slot?(term(), :any | MapSet.t()) :: boolean()
  def references_slot?(filter, slots \\ :any) do
    find_reference(filter, fn _, id -> slots == :any or MapSet.member?(slots, id) end) || false
  end

  @doc """
  Traverses `filter` in printed left-to-right order through `:and`, `:or`, and
  `:not` combinators, invoking `visit.(kind, slot_id)` for each cross-slot
  reference until `visit` returns a truthy value (or returning `nil`).

  Reference `kind` is `:attached_to_slot`, `:not_in_slot`, or `:controller_slot`
  (for `{:controller, {:slot, id}}`).
  """
  @spec find_reference(term(), (atom(), slot_id() -> term())) :: term()
  def find_reference({tag, id}, visit) when tag in [:attached_to_slot, :not_in_slot],
    do: visit.(tag, id)

  def find_reference({:controller, {:slot, id}}, visit), do: visit.(:controller_slot, id)

  def find_reference({op, preds}, visit) when op in [:and, :or] and is_list(preds),
    do: Enum.find_value(preds, &find_reference(&1, visit))

  def find_reference({:not, inner}, visit), do: find_reference(inner, visit)
  def find_reference(_, _), do: nil

  @doc "Returns `true` if `id` is a valid closed target slot atom (`:t1`..`:t4` or `:enchant`)."
  @spec valid_slot_id?(term()) :: boolean()
  def valid_slot_id?(id), do: id in [:t1, :t2, :t3, :t4, :enchant]

  @doc """
  Returns `{min_count, max_count}` bounds for `spec`.

  For an unresolved `{:if_kicked, kicked_c, base_c}` count, returns the bounds
  of `base_c`; call `resolve_for_kicker/2` first when kicker status is known.
  """
  @spec count_bounds(t()) :: {non_neg_integer(), non_neg_integer() | :infinity}
  def count_bounds(%__MODULE__{count: 0}), do: {0, 0}
  def count_bounds(%__MODULE__{count: n}) when is_integer(n) and n > 0, do: {n, n}
  def count_bounds(%__MODULE__{count: {:up_to, n}}) when is_integer(n) and n > 0, do: {0, n}

  def count_bounds(%__MODULE__{count: {:range, min_n, :infinity}})
      when is_integer(min_n) and min_n >= 0 do
    {min_n, :infinity}
  end

  def count_bounds(%__MODULE__{count: {:range, min_n, max_n}})
      when is_integer(min_n) and is_integer(max_n) and min_n >= 0 and max_n >= min_n and max_n > 0 do
    {min_n, max_n}
  end

  def count_bounds(%__MODULE__{count: {:if_kicked, _kicked_c, base_c}} = spec) do
    count_bounds(%{spec | count: base_c})
  end

  @doc """
  Resolves a `{:if_kicked, kicked_c, base_c}` target count on `spec` according
  to whether the spell was kicked (CR 601.2b, CR 702.33d).

  Leaves specs with any other `count` unchanged.
  """
  @spec resolve_for_kicker(t(), boolean()) :: t()
  def resolve_for_kicker(%__MODULE__{count: {:if_kicked, kicked_c, base_c}} = spec, kicked?) do
    %{spec | count: if(kicked?, do: kicked_c, else: base_c)}
  end

  def resolve_for_kicker(%__MODULE__{} = spec, _kicked?), do: spec

  @doc """
  Rewrites target slot references recursively inside an IR effect or predicate
  term according to `remap` (CR 115.3, CR 601.2c).

  Rewrites `{:slot, id}`, `{:divided, id}`, `{:not_in_slot, id}`, and
  `{:attached_to_slot, id}` references in the outer ability scope via
  `Preme.IR.EffectScope.map_outer_ability/2`, leaving nested granted or delayed
  abilities untouched.
  """
  @spec remap_slots(term(), %{optional(slot_id()) => slot_id()}) :: term()
  def remap_slots(term, remap) when map_size(remap) == 0, do: term
  def remap_slots(term, remap), do: do_remap_slots(term, remap)

  defp do_remap_slots({tag, id}, remap)
       when tag in [:slot, :divided, :not_in_slot, :attached_to_slot] and is_atom(id),
       do: {tag, Map.get(remap, id, id)}

  defp do_remap_slots(term, remap),
    do: EffectScope.map_outer_ability(term, &do_remap_slots(&1, remap))
end
