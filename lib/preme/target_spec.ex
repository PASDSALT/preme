defmodule Preme.TargetSpec do
  @moduledoc """
  Declarative target slot specification for spells and activated/triggered abilities
  (CR 115, CR 601.2c, CR 602.2b, CR 603.3d, CR 608.2b).

  Ported subset of `Pie.TargetSpec` (D16 / D18 — closed slot atoms, zero `{:mfa, _}`).
  """

  alias Preme.GameObject
  alias Preme.Player
  alias Preme.Predicate

  @type slot_id :: :t1 | :t2 | :t3 | :t4 | :enchant
  @type target_ref :: {:object, GameObject.object_id()} | {:player, Player.id()}

  @type target_count ::
          non_neg_integer()
          | {:up_to, pos_integer()}
          | {:range, non_neg_integer(), pos_integer() | :infinity}
          | {:if_kicked, target_count(), target_count()}

  @type constraint :: nil | :different_controllers | :same_zone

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

  @doc "Closed ordered list of positional target slot atoms."
  @spec slot_ids() :: [slot_id()]
  def slot_ids, do: @slot_ids

  @doc "Does this target filter depend on a previous slot, optionally one of a given set?"
  @spec references_slot?(term(), :any | MapSet.t()) :: boolean()
  def references_slot?(filter, slots \\ :any) do
    find_reference(filter, fn _, id -> slots == :any or MapSet.member?(slots, id) end) || false
  end

  @doc "Visit target filter references in printed order until the visitor returns a truthy value."
  @spec find_reference(term(), (atom(), slot_id() -> term())) :: term()
  def find_reference({tag, id}, visit) when tag in [:attached_to_slot, :not_in_slot],
    do: visit.(tag, id)

  def find_reference({:controller, {:slot, id}}, visit), do: visit.(:controller_slot, id)

  def find_reference({op, preds}, visit) when op in [:and, :or] and is_list(preds),
    do: Enum.find_value(preds, &find_reference(&1, visit))

  def find_reference({:not, inner}, visit), do: find_reference(inner, visit)
  def find_reference(_, _), do: nil

  @doc "All valid closed target slot atoms (including `:enchant` for Aura spells)."
  @spec valid_slot_id?(term()) :: boolean()
  def valid_slot_id?(id), do: id in [:t1, :t2, :t3, :t4, :enchant]

  @doc "Returns `{min_count, max_count}` bounds for `spec`."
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

  @doc "CR 601.2b / CR 702.33d: Resolves any `{:if_kicked, kicked_c, base_c}` count on `spec`."
  @spec resolve_for_kicker(t(), boolean()) :: t()
  def resolve_for_kicker(%__MODULE__{count: {:if_kicked, kicked_c, base_c}} = spec, kicked?) do
    %{spec | count: if(kicked?, do: kicked_c, else: base_c)}
  end

  def resolve_for_kicker(%__MODULE__{} = spec, _kicked?), do: spec

  @doc """
  CR 115.3 / CR 601.2c: Rewrites all target slot references (`{:slot, id}`,
  `{:divided, id}`, `{:not_in_slot, id}`, `{:attached_to_slot, id}`) recursively
  inside an IR effect or predicate term according to `remap`.
  """
  @spec remap_slots(term(), %{optional(slot_id()) => slot_id()}) :: term()
  def remap_slots(term, remap) when map_size(remap) == 0, do: term
  def remap_slots({:slot, id}, remap) when is_atom(id), do: {:slot, Map.get(remap, id, id)}
  def remap_slots({:divided, id}, remap) when is_atom(id), do: {:divided, Map.get(remap, id, id)}

  def remap_slots({:not_in_slot, id}, remap) when is_atom(id),
    do: {:not_in_slot, Map.get(remap, id, id)}

  def remap_slots({:attached_to_slot, id}, remap) when is_atom(id),
    do: {:attached_to_slot, Map.get(remap, id, id)}

  # CR 603.7 / CR 603.12 / CR 603.3d / CR 114: Stop at nested ability boundaries
  # so inner abilities keep their own independent target scopes starting at `:t1`.
  def remap_slots({:create_delayed_trigger, _spec} = term, _remap), do: term
  def remap_slots({:layer6, {:grant_ability, _ab}} = term, _remap), do: term

  def remap_slots({:copy_of, obj_subj, exc}, remap),
    do: {:copy_of, remap_slots(obj_subj, remap), exc}

  def remap_slots({:create_emblem, subj, inner_ab}, remap),
    do: {:create_emblem, remap_slots(subj, remap), inner_ab}

  def remap_slots({:add_mana_tracked, m, mult, spec}, remap),
    do: {:add_mana_tracked, m, remap_slots(mult, remap), spec}

  def remap_slots({:may_pay_cost, payer, cost, {:reflexive_trigger, body}}, remap) do
    {:may_pay_cost, remap_slots(payer, remap), remap_slots(cost, remap),
     {:reflexive_trigger, body}}
  end

  def remap_slots({:queue_reflexive_trigger, _body} = term, _remap), do: term

  def remap_slots({:custom, _spec, _kws} = term, _remap), do: term

  def remap_slots(tuple, remap) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> Enum.map(&remap_slots(&1, remap))
    |> List.to_tuple()
  end

  def remap_slots(list, remap) when is_list(list), do: Enum.map(list, &remap_slots(&1, remap))
  def remap_slots(%_{} = struct, _remap), do: struct

  def remap_slots(map, remap) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, remap_slots(v, remap)} end)
  end

  def remap_slots(other, _remap), do: other
end
