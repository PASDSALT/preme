Code.require_file("release_projection.exs", __DIR__)

defmodule ActivationMana do
  alias Preme.{CardDefinition, CardStore, Engine, ManaPool}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Oracle.Setup

  def run do
    for mode <- [:activate_ability, :activate_mana_ability] do
      rows =
        for cost <- [
              %{X: 1},
              %{{:hybrid, :W, :U} => 1},
              %{{:hybrid_2, :U} => 1, X: 1},
              %{{:hybrid, :W, :U} => 2, X: 1}
            ],
            tap <- [[], [:tap]] do
          effect =
            if mode == :activate_ability,
              do: {:change_life, :gain, :controller, 1},
              else: {:add_mana, :G, 1}

          ability = %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:mana, cost} | tap],
            effect: effect
          }

          card = %CardDefinition{
            oracle_id: "source",
            name: "Source",
            layout: "normal",
            types: [:artifact],
            abilities: [ability],
            supported?: true
          }

          scenario = %{
            "setup" => %{
              "alice" => %{"filler" => 0, "battlefield" => ["Source"]},
              "bob" => %{"filler" => 0}
            }
          }

          {:ok, state, _} = Setup.build(scenario, CardStore.new([card]))

          state =
            update_in(
              state.players.alice.mana_pool,
              &(&1 |> ManaPool.add(:U, 4) |> ManaPool.add(:W, 4))
            )

          [id] = state.zones.battlefield

          {:awaiting_input, _, _, _, _} =
            start = Engine.handle_action(state, :alice, {mode, id, {:line, 1}})

          follow(start)
        end

      digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
      IO.puts("#{mode} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
    end
  end

  defp follow({:awaiting_input, :alice, prompt, state, _} = result) do
    choices =
      case prompt.kind do
        :choose_x -> [-1, 0, 2]
        :choose_hybrid -> [%{} | prompt.options.alternatives]
        :pay_mana -> [%{pay: %{}}, :auto_pay]
      end

    replies =
      for answer <- [:cancel | choices],
          do: follow(Engine.handle_action(state, :alice, {:respond, answer}))

    {result, Projection.for_player(state, :alice), replies}
  end

  defp follow(result), do: result
end

ActivationMana.run()
