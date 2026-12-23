defmodule Preme.Triggers.ObserverTest do
  use ExUnit.Case, async: true
  alias Preme.Triggers.Observer

  test "identity follows the observed object, including a change of control or zone" do
    for {pass, id, zone} <- [
          {:before, 5, :battlefield},
          {:after, 7, {:graveyard, :owner}},
          {:state, 5, :battlefield},
          {:deferred, 5, :battlefield}
        ],
        controller <- [:owner, :other, nil] do
      expected = if controller == nil and pass != :deferred, do: :owner, else: controller

      assert Observer.identify(pass, id, %{entity_id: 4, zone: zone, owner_id: :owner}, %{
               name: "Source",
               controller_id: controller
             }) == %{
               source_object_id: id,
               source_entity_id: 4,
               source_zone: zone,
               source_name: "Source",
               controller_id: expected
             }
    end
  end
end
