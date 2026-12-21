Code.require_file("release_projection.exs", __DIR__)

# Replay X choices through public actions with deterministic mana in the pool.
defmodule XPayments do
  alias Preme.{CardDefinition, CardStore, Engine, ManaPool, PaymentPlanner, Prompt}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Oracle.Setup

  def replay(mode, amount, x) do
    cost = %{X: 1, generic: 1}

    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      targets: [],
      source_zones: [:battlefield],
      cost: [{:mana, cost}],
      effect: {:change_life, :gain, :controller, 1}
    }

    card = %CardDefinition{
      oracle_id: "source",
      name: "Source",
      layout: "normal",
      types: [:artifact],
      mana_cost: cost,
      mana_value: 1,
      abilities: [ability],
      supported?: true
    }

    zone = if mode == :spell, do: "hand", else: "battlefield"
    alice = %{"filler" => 0, zone => [%{"source" => "Source"}]}
    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, labels} = Setup.build(scenario, CardStore.new([card]))
    state = update_in(state.players[:alice].mana_pool, &ManaPool.add(&1, :C, amount))
    id = Map.fetch!(Projection.omniscient(state).entity_to_object, labels["source"])

    action =
      case mode do
        :spell -> {:cast_spell, id, %{using: :normal}}
        :ability -> {:activate_ability, id, {:line, 1}}
      end

    actions = Engine.legal_actions(state, :alice)
    true = action in actions
    start = Engine.handle_action(state, :alice, action)
    {:awaiting_input, :alice, %Prompt{kind: :choose_x}, choosing, _} = start
    chosen = Engine.handle_action(choosing, :alice, {:respond, x})
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pending, _} = chosen
    cancel = Engine.handle_action(pending, :alice, {:respond, :cancel})
    payment = Engine.handle_action(pending, :alice, {:respond, :auto_pay})
    {:ok, paid, _} = payment
    {:ok, _, _} = cancel

    views =
      for st <- [choosing, pending, paid],
          viewer <- [:alice, :bob],
          do: Projection.for_player(st, viewer)

    {actions, start, chosen, PaymentPlanner.plan(pending, :alice), cancel, payment, views}
  end
end

for mode <- [:spell, :ability], {available, x} <- [{1, 0}, {4, 2}, {4, 3}] do
  row = XPayments.replay(mode, available, x)
  bytes = :erlang.term_to_binary(row, [:deterministic])

  IO.puts(
    "#{mode} #{available} #{x} #{Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}"
  )
end
