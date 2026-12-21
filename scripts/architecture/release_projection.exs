defmodule Preme.Architecture.ReleaseProjection do
  @moduledoc """
  Compare the original t07 fields against the frozen hashes. Only omit
  additive observation fields at their documented locations.
  """
  defdelegate omniscient(state), to: Preme.Projection

  def for_player(state, pid) do
    view = Preme.Projection.for_player(state, pid)
    players = Map.new(view.players, fn {id, p} -> {id, Map.delete(p, :mana_supply)} end)

    battlefield =
      Enum.map(
        view.battlefield,
        &Map.drop(&1, [:summoning_sick?, :keyword_spec, :repeatable_mana_colors])
      )

    prompt = view.pending_prompt && Map.delete(view.pending_prompt, :revealed_cards)
    %{view | players: players, battlefield: battlefield, pending_prompt: prompt}
  end

  def filter_events(events, before_state, state, pid) do
    Preme.Projection.filter_events(events, before_state, state, pid)
    |> Enum.map(&Map.delete(&1, :actor_player_id))
  end
end
