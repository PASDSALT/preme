defmodule Preme.Effects.Movement do
  @moduledoc """
  Zone-destination resolution, move-option normalization, source-zone matching, and
  choose-and-move candidate filtering for `Preme.Effects.VM`, `Preme.Effects.ZoneMove`, and
  `Preme.Effects.OptionalAction`.

  Instruments its destination and option-normalization helpers with
  `Preme.Templates.ClauseRecorder` so compile-time manifest checks stay aligned with runtime
  defaults (CR 110.2a, CR 400.3).
  """
  use Preme.Templates.ClauseRecorder,
    functions: [
      :non_bf_zone_dest,
      :excluded_entities_from_opts,
      :effective_move_zone_opts,
      :effective_choose_and_move_opts
    ]

  alias Preme.Effects.ObjectChoices
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Variables
  alias Preme.Zones

  @doc """
  Resolves `{zone_id, position}` for a non-battlefield destination (`:hand`, `:graveyard`,
  `:exile`, or `:library`), routing owned zones to `owner_id` (CR 400.3).
  """
  def non_bf_zone_dest(:hand, owner_id, _opts), do: {{:hand, owner_id}, :bottom}
  def non_bf_zone_dest(:graveyard, owner_id, _opts), do: {{:graveyard, owner_id}, :top}
  def non_bf_zone_dest(:exile, _owner_id, _opts), do: {:exile, :bottom}

  def non_bf_zone_dest(:library, owner_id, opts),
    do: {{:library, owner_id}, effective_move_zone_opts(:library, opts).position}

  @doc """
  Filters `oids` to object IDs currently on `:battlefield` in `state.objects`.
  """
  def filter_live_battlefield(state, oids) do
    Enum.filter(oids, &match?(%GameObject{zone: :battlefield}, Map.get(state.objects, &1)))
  end

  @doc """
  Computes the effective maximum number of objects a player may choose (`:any_number` or an
  integer capped at `cand_len`).
  """
  def resolve_choose_max(:any_number, cand_len), do: cand_len
  def resolve_choose_max(n, cand_len) when is_integer(n), do: min(n, cand_len)

  @doc """
  Returns candidate object IDs in `from_zone` for `pid`, applying any `:exclude_from_var`
  entity exclusions recorded in `env`.
  """
  def choose_and_move_candidates(state, pid, from_zone, pred, opts, ctx, env) do
    ObjectChoices.choose_and_move_candidates(
      state,
      pid,
      from_zone,
      pred,
      excluded_entities_from_opts(opts, env, pid),
      ctx
    )
  end

  defp excluded_entities_from_opts(opts, env, pid) do
    case Map.get(opts, :exclude_from_var) do
      {:var, var, :controller} -> excluded_entities(env, var, {:controller, pid})
      {:var, var} -> excluded_entities(env, var, :all)
      _ -> MapSet.new()
    end
  end

  defp excluded_entities(env, var, filter) do
    for %Events.MoveZone{entity_id: id} = move <- Variables.get(env, var, []),
        not is_nil(id),
        exclude_move?(move, filter),
        into: MapSet.new(),
        do: id
  end

  defp exclude_move?(_, :all), do: true

  defp exclude_move?(
         %{reason: :sacrifice, lki_snapshot: %{characteristics: %{controller_id: pid}}},
         {:controller, pid}
       ),
       do: true

  defp exclude_move?(_, _), do: false

  @doc """
  Normalizes the `:from` zone requirement for a move instruction.

  Maps `{:self, %{from: :graveyard}}` to `:your_graveyard` so self-return abilities check the
  effect controller's graveyard (CR 109.5, CR 603.3a).
  """
  def effective_move_from(:self, %{from: :graveyard}), do: :your_graveyard
  def effective_move_from(_subj, opts), do: Map.get(opts, :from)

  @doc """
  Returns `true` when `zone` matches the normalized `expected` source-zone constraint (`nil`
  accepts any zone, `:your_graveyard` matches the effect controller's graveyard, and other
  atoms match `Preme.Zones.zone_kind/1`).
  """
  def from_zone_matches?(_zone, nil, _ctx), do: true

  def from_zone_matches?(zone, :your_graveyard, ctx),
    do: zone == {:graveyard, Map.get(ctx, :controller_id)}

  def from_zone_matches?(zone, expected, _ctx), do: Zones.zone_kind(zone) == expected

  @doc """
  Normalizes runtime option defaults for `{:move_zone, subj, dest, opts}` by destination
  kind (CR 110.2a, CR 400.3).
  """
  @spec effective_move_zone_opts(atom(), map()) :: map()
  def effective_move_zone_opts(:battlefield, opts) when is_map(opts) do
    %{
      controller: Map.get(opts, :controller, :controller),
      tapped?: Map.get(opts, :tapped?, false),
      counters: Map.get(opts, :counters, []),
      from: Map.get(opts, :from),
      effects: Map.get(opts, :effects, [])
    }
  end

  def effective_move_zone_opts(:library, opts) when is_map(opts) do
    %{
      zone_owner: :owner,
      position: Map.get(opts, :position, :top),
      from: Map.get(opts, :from)
    }
  end

  def effective_move_zone_opts(dest, opts) when dest in [:hand, :graveyard] and is_map(opts) do
    %{
      zone_owner: :owner,
      from: Map.get(opts, :from)
    }
  end

  def effective_move_zone_opts(_dest, opts) when is_map(opts) do
    %{
      from: Map.get(opts, :from),
      counters: Map.get(opts, :counters, [])
    }
  end

  @doc """
  Normalizes runtime option defaults (`min`, `max`, `prompt_reason`) for
  `{:choose_and_move, ...}`.
  """
  @spec effective_choose_and_move_opts(map()) :: %{
          min: non_neg_integer(),
          max: pos_integer() | :any_number,
          prompt_reason: atom()
        }
  def effective_choose_and_move_opts(opts) when is_map(opts) do
    %{
      min: Map.get(opts, :min, 0),
      max: Map.get(opts, :max, 1),
      prompt_reason: Map.get(opts, :prompt_reason, :return)
    }
  end
end
