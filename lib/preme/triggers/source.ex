defmodule Preme.Triggers.Source do
  @moduledoc "Capture an observer and its last known information on the selected board."
  alias Preme.Characteristics
  alias Preme.LKI
  alias Preme.Triggers.Observer
  import Preme.Triggers.Observation, only: [matcher_in_pass?: 2]

  def observer(pass, oid, obj, chars) do
    %{
      pass: pass,
      oid: oid,
      obj: obj,
      chars: chars,
      identity: Observer.identify(pass, oid, obj, chars)
    }
  end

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
