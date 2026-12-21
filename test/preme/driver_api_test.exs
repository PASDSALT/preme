defmodule Preme.DriverApiTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, CardStore, IR}
  alias Preme.Playtest.{Session, Runner, Reproducer}
  @moduletag :tmp_dir

  test "mixed seats, write-ahead records and digest", %{tmp_dir: dir} do
    store = CardStore.new([])
    decks = %{:a => [], "a" => []}
    r = Runner.play_game(%{store: store}, decks, on_attempt: &send(self(), &1))

    for attempt <- r.attempts do
      i = attempt.attempt_index
      assert_receive %{attempt_index: ^i, outcome: :started}
      assert_receive ^attempt
    end

    path =
      Reproducer.save_bundle(dir, decks, r, %{card_store_digest: CardStore.snapshot_digest(store)})

    assert {:clean, _} = Reproducer.verify_bundle(path, store)

    assert {:error, {:diverged, :card_store_digest}} =
             Reproducer.verify_bundle(path, %{store | valid_card_names: MapSet.new(["X"])})
  end

  test "killed driver leaves only a started record" do
    owner = self()

    session =
      Session.new(
        on_attempt: fn r ->
          send(owner, r)
          Process.sleep(:infinity)
        end
      )

    {pid, ref} =
      spawn_monitor(fn -> Session.run(session, %{pending_prompt: nil}, :a, :pass_priority) end)

    assert_receive %{outcome: :started, attempt_index: 1}
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    refute_received %{attempt_index: 1}
  end

  test "face aliases, snapshot identity and mechanical strings" do
    a = [%{id: 1, text: "original", effect: {:add_mana, :G}}]
    b = [%{id: 2, filter: {:name, "X"}, types: ["Goblin"], counter: "+1/+1"}]

    card = %CardDefinition{
      name: "A // B",
      oracle_id: "ab",
      layout: "split",
      faces: [%{name: "A", abilities: a}, %{name: "B", abilities: b}]
    }

    other = %CardDefinition{name: "C", oracle_id: "c", layout: "normal"}
    store = CardStore.new([card, other])
    assert {:ok, ^a} = CardStore.fetch_face_abilities(store, "A")
    assert {:ok, ^b} = CardStore.fetch_face_abilities(store, "B")
    assert {:ok, a ++ b} == CardStore.fetch_face_abilities(store, "A // B")

    assert CardStore.snapshot_digest(store) ==
             CardStore.snapshot_digest(CardStore.new([other, card]))

    refute CardStore.snapshot_digest(store) ==
             CardStore.snapshot_digest(CardStore.new([%{other | abilities: a}, card]))

    assert [
             %{id: 1, effect: {:add_mana, :G, 1, %{}}},
             %{filter: {:name, :redacted}, types: ["Goblin"], counter: "+1/+1"}
           ] = IR.mechanical_abilities(a ++ b)
  end

  test "mode and target structs retain IDs without their names or executable structs" do
    features = fn name ->
      target = %Preme.TargetSpec{id: :t1, filter: {:name, name}}

      mode = %Preme.ModeSpec{
        id: 2,
        label: name,
        targets: [target],
        effect: {:destroy, {:slot, :t1}}
      }

      IR.mechanical_abilities([%{name: name, id: {:line, 1}, modes: [mode]}])
    end

    assert features.("A") == features.("Z")
    assert [%{id: {:line, 1}, modes: [%{id: 2, targets: [%{id: :t1}]} = mode]}] = features.("A")
    refute is_struct(mode)
    refute Map.has_key?(mode, :label)
  end
end
