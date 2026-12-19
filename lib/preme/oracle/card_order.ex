defmodule Preme.Oracle.CardOrder do
  @moduledoc """
  Selects an answer to a graveyard or library ordering prompt.

  Probe the scenario's illegal answer first, without advancing the live state.
  Only the caller submits the selected answer and resumes its action loop.
  An unanswered library order returns the pool after the probe so the caller
  can apply the scenario's illegal-action policy.
  """

  alias Preme.Engine
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.LiveLabels
  alias Preme.Projection
  alias Preme.Prompt

  def answer(%{state: state, labels: labels}, pid, prompt, pool) do
    view = Projection.omniscient(state)
    cards = Map.get(prompt.options, :cards, [])
    order = order_key(prompt)

    with {:ok, checked} <- check_illegal(state, view, labels, pid, pool, order) do
      case pop_legal(checked, pid, order) do
        :none -> default(order, view, labels, cards, checked)
        choice -> translate(choice, view, labels, pid, key(order))
      end
    end
  end

  defp order_key(%Prompt{kind: :order_graveyard_cards}), do: :graveyard

  defp order_key(%Prompt{kind: :order_library_cards, options: %{destination: :top_any_order}}),
    do: :top

  defp order_key(%Prompt{kind: :order_library_cards}), do: :bottom

  defp key(:graveyard), do: "graveyard_order"
  defp key(_side), do: "library_order"

  defp pop_legal(pool, pid, :graveyard), do: ChoicePool.pop_legal(pool, pid, "graveyard_order")

  defp pop_legal(pool, pid, side),
    do: ChoicePool.pop_legal_library_order(pool, pid, Atom.to_string(side))

  defp pop_illegal(pool, pid, :graveyard),
    do: ChoicePool.pop_illegal(pool, pid, "graveyard_order")

  defp pop_illegal(pool, pid, side),
    do: ChoicePool.pop_illegal_library_order(pool, pid, Atom.to_string(side))

  defp check_illegal(state, view, labels, pid, pool, order) do
    case pop_illegal(pool, pid, order) do
      :none ->
        {:ok, pool}

      choice ->
        key = "illegal #{key(order)}"

        with {:ok, next_pool, ids} <- translate(choice, view, labels, pid, key) do
          verify_rejection(state, pid, ids, next_pool, key)
        end
    end
  end

  defp verify_rejection(state, pid, ids, next_pool, key) do
    case Engine.handle_action(state, pid, {:respond, ids}) do
      {:error, _} -> {:ok, next_pool}
      _ -> {:fail, "#{key} choice was accepted for #{pid}"}
    end
  end

  defp translate({:ok, names, next_pool}, view, labels, _pid, _key) when is_list(names) do
    with {:ok, ids} <- LiveLabels.translate_label_list(view, labels, names),
         do: {:ok, next_pool, ids}
  end

  defp translate({:ok, other, _pool}, _view, _labels, pid, key),
    do: {:fail, "invalid #{key} choice for #{pid}: #{inspect(other)}"}

  # SCENARIOS.md permits the presented order for every graveyard batch (CR 404.3).
  defp default(:graveyard, _view, _labels, cards, pool), do: {:ok, pool, cards}

  defp default(_side, view, labels, cards, pool) do
    if cards_interchangeable?(view, labels, cards),
      do: {:ok, pool, cards},
      else: {:unanswered, pool}
  end

  defp cards_interchangeable?(_view, _labels, cards) when length(cards) <= 1, do: true

  defp cards_interchangeable?(view, labels, cards) do
    labeled_eids = MapSet.new(Map.values(labels))

    keys =
      Enum.map(cards, fn oid ->
        obj = Map.fetch!(view.objects, oid)

        cond do
          Map.get(obj, :face_down?, false) -> {:face_down, obj.entity_id}
          MapSet.member?(labeled_eids, obj.entity_id) -> {:labeled, obj.entity_id}
          true -> {obj.name, obj.owner_id}
        end
      end)

    length(Enum.uniq(keys)) <= 1
  end
end
