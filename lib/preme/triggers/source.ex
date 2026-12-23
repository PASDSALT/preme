defmodule Preme.Triggers.Source do
  @moduledoc """
  Observer packaging, last-known information capture, and pass-scoped ability
  filtering for trigger collection (CR 113.6, CR 603.3a, CR 603.10).

  Imported by `Preme.Triggers.Collection`, `Preme.Triggers.Deferred`, and
  `Preme.Triggers.StateTriggers` to connect the pure policy helpers in
  `Preme.Triggers.Observer` and `Preme.Triggers.Observation` with live
  `Preme.GameState`, `Preme.Characteristics`, and `Preme.LKI` data.
  """
  alias Preme.Characteristics
  alias Preme.LKI
  alias Preme.Triggers.Observer
  import Preme.Triggers.Observation, only: [matcher_in_pass?: 2]

  @doc """
  Builds an observer descriptor map for object `oid` in observation `pass`
  (`:before`, `:after`, `:state`, or `:deferred`), pairing the raw object and
  evaluated `chars` with the source identity computed by
  `Preme.Triggers.Observer.identify/4`.
  """
  def observer(pass, oid, obj, chars) do
    %{
      pass: pass,
      oid: oid,
      obj: obj,
      chars: chars,
      identity: Observer.identify(pass, oid, obj, chars)
    }
  end

  @doc """
  Returns the last-known information snapshot to attach to triggers from
  `source`, consulting `Preme.Triggers.Observer.last_known/2` for `source.pass`
  and any already-recorded `record` from `state.lki`.

  When capture is required (look-back `:before` passes without a recorded
  snapshot, or `:deferred` target-selection snapshots), builds a fresh
  `Preme.LKI` from `source.obj`, `source.chars`, and combat participation in
  `observed`.
  """
  def observer_lki(observed, source, record \\ nil) do
    case Observer.last_known(source.pass, record) do
      :none ->
        nil

      {:recorded, record} ->
        record

      :capture ->
        LKI.from_object(source.obj, source.chars,
          attacking?: LKI.attacking_in_state?(observed, source.oid),
          blocking?: LKI.blocking_in_state?(observed, source.oid)
        )
    end
  end

  @doc """
  Returns the triggered abilities on `chars` that both belong to the requested
  observation pass (`look_back?`) and function in `zone_kind` (CR 113.6,
  CR 603.10a).
  """
  def triggered_abilities_for_pass(%{abilities: []}, _zone_kind, _look_back?), do: []

  def triggered_abilities_for_pass(chars, zone_kind, look_back?) do
    Enum.filter(chars.abilities, fn
      %{kind: :triggered, event: ev_m} = ab ->
        matcher_in_pass?(ev_m, look_back?) and
          Characteristics.functions_in_zone?(ab, zone_kind, subtypes: chars.subtypes)

      _ ->
        false
    end)
  end
end
