defmodule Preme.Triggers.Source do
  @moduledoc """
  Observer identity and ability filtering for each trigger collection pass
  (CR 113.6, CR 603.3a, CR 603.10).

  Imported by `Preme.Triggers.Collection`, `Preme.Triggers.Deferred`, and
  `Preme.Triggers.StateTriggers` to connect the pure policy helpers in
  `Preme.Triggers.Observer` and `Preme.Triggers.Observation` with
  observed objects and their evaluated characteristics.
  """
  alias Preme.Characteristics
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
