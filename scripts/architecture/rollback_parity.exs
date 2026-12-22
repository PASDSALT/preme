Code.require_file("../../test/support/payment_helper.exs", __DIR__)
Code.require_file("checkpoint_replay.exs", __DIR__)

defmodule RollbackReplay do
  import Preme.Test.Payment, only: [activate: 2, game: 1, card: 3]

  def checkpoints do
    for resource <- [:mana, :restricted, :energy, :life],
        refund <- [false, true],
        early <- [false, true],
        {paying, order} = history(resource, refund, early),
        stage <- 1..length(order) do
      state = Enum.reduce(Enum.take(order, stage), paying, &activate(&2, &1))
      :erlang.term_to_binary(state, [:deterministic])
    end
  end

  defp history(resource, refund, early) do
    {gain, cost, restore} =
      case resource do
        :mana ->
          {{:add_mana, :R, 1}, {:mana, %{R: 1}}, {:add_mana, :R, 1}}

        :restricted ->
          {{:add_mana, :R, 1, %{only_for: {:forbid_spell, :any}}}, {:mana, %{R: 1}},
           {:add_mana, :R, 1}}

        :energy ->
          {{:modify_player_counters, :add, :controller, "energy", 1}, {:pay_energy, 1},
           {:modify_player_counters, :add, :controller, "energy", 1}}

        :life ->
          {{:change_life, :gain, :controller, 2}, {:pay_life, 21},
           {:change_life, :gain, :controller, 21}}
      end

    add = {:add_mana, :C, 1}
    produce = {:seq, [gain, add]}
    spend = if refund, do: {:seq, [restore, add]}, else: add

    sources = [
      card("First", [:tap], produce),
      card("Second", [:tap], if(resource == :restricted, do: restore, else: produce)),
      card("Spend", [:tap, cost], spend)
    ]

    {_, [first, second, last], _, paying} = game(sources)
    step = if resource in [:mana, :restricted], do: {last, :R}, else: last
    {paying, if(early, do: [first, step, second], else: [first, second, step])}
  end

  def actions(state) do
    {_, _, ctx} = state.pending_prompt.continuation
    ids = Enum.map(ctx.mana_abilities_activated, & &1.object_id)
    for keep <- subsets(ids), do: {:a, {:respond, state.pending_prompt.id, {:cancel, keep: keep}}}
  end

  defp subsets([]), do: [[]]
  defp subsets([h | t]), do: for(rest <- subsets(t), prefix <- [[], [h]], do: prefix ++ rest)
end

CheckpointReplay.compare(
  "f32b19f65462f963a5691f9c2fba31eb60293fc5",
  [
    {Preme.ManaPool, "mana_pool"},
    {Preme.Stack.PaymentResources, "stack/payment_resources"},
    {Preme.Stack.ManaRollback, "stack/mana_rollback"},
    {Preme.Stack, "stack"}
  ],
  RollbackReplay
)
