defmodule Preme.Effects.Movement do
  @moduledoc false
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
  alias Preme.Zones

  def non_bf_zone_dest(:hand, owner_id, _opts), do: {{:hand, owner_id}, :bottom}
  def non_bf_zone_dest(:graveyard, owner_id, _opts), do: {{:graveyard, owner_id}, :top}
  def non_bf_zone_dest(:exile, _owner_id, _opts), do: {:exile, :bottom}

  def non_bf_zone_dest(:library, owner_id, opts),
    do: {{:library, owner_id}, effective_move_zone_opts(:library, opts).position}

  def filter_live_battlefield(state, oids) do
    Enum.filter(oids, &match?(%GameObject{zone: :battlefield}, Map.get(state.objects, &1)))
  end

  def resolve_choose_max(:any_number, cand_len), do: cand_len
  def resolve_choose_max(n, cand_len) when is_integer(n), do: min(n, cand_len)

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
      {:var, var, :controller} ->
        env
        |> Map.get(var, [])
        |> Enum.reduce(MapSet.new(), fn
          %Events.MoveZone{
            reason: :sacrifice,
            entity_id: eid,
            lki_snapshot: %{characteristics: %{controller_id: ^pid}}
          },
          acc
          when not is_nil(eid) ->
            MapSet.put(acc, eid)

          _, acc ->
            acc
        end)

      {:var, var} ->
        env
        |> Map.get(var, [])
        |> Enum.reduce(MapSet.new(), fn
          %Events.MoveZone{entity_id: eid}, acc when not is_nil(eid) -> MapSet.put(acc, eid)
          _, acc -> acc
        end)

      _ ->
        MapSet.new()
    end
  end

  # CR 109.5 / CR 603.3a: `{:move_zone, :self, ..., %{from: :graveyard}}` compiles from
  # "{SELF} from your graveyard", so "your graveyard" is the effect controller's graveyard.
  def effective_move_from(:self, %{from: :graveyard}), do: :your_graveyard
  def effective_move_from(_subj, opts), do: Map.get(opts, :from)

  def from_zone_matches?(_zone, nil, _ctx), do: true

  def from_zone_matches?(zone, :your_graveyard, ctx),
    do: zone == {:graveyard, Map.get(ctx, :controller_id)}

  def from_zone_matches?(zone, expected, _ctx), do: Zones.zone_kind(zone) == expected

  @doc """
  Effective runtime options for `{:move_zone, subj, dest, opts}` as used by the VM
  (CR 110.2a, CR 400.3).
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

  @doc "Effective runtime options for `{:choose_and_move, ...}` as used by the VM."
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
