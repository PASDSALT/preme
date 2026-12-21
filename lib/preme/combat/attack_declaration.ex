defmodule Preme.Combat.AttackDeclaration do
  @moduledoc """
  CR 508.1c–d. Resolve obligations only after restrictions. Preserve all
  legal destinations to distinguish an illegal target from an unmet demand.
  The prompt exposes the destinations that satisfy applicable requirements.
  """
  alias Preme.Combat.Company
  @type target :: {:player | :object, term()}
  @type fact :: {integer(), [target()], boolean(), MapSet.t()}
  @type t :: %{options: map(), allowed: map(), restricted: MapSet.t()}

  @spec new([fact()], [target()], MapSet.t()) :: t()
  def new(facts, targets, restricted) do
    allowed = Map.new(facts, fn {id, legal, _, _} -> {id, legal} end)
    available = for {id, [_ | _], _, _} <- facts, do: id

    candidates =
      case available do
        [id] -> if id in restricted, do: [], else: [id]
        _ -> available
      end

    choices =
      Map.new(facts, fn {id, legal, must, players} ->
        specific = for {:player, pid} = target <- legal, pid in players, do: target
        if specific == [], do: {id, {legal, must}}, else: {id, {specific, true}}
      end)

    options = %{
      candidates: candidates,
      valid_targets: targets,
      targets_by_attacker: Map.new(candidates, &{&1, elem(choices[&1], 0)}),
      required_attackers: Enum.filter(candidates, &elem(choices[&1], 1))
    }

    %{options: Company.options(options, restricted), allowed: allowed, restricted: restricted}
  end

  @spec validate(t(), map()) :: :ok | {:error, term()}
  def validate(%{options: options, allowed: allowed, restricted: restricted}, answer) do
    with :ok <- validate_targets(answer, allowed),
         :ok <- Company.validate(answer, restricted, :cant_attack_alone) do
      missing =
        Enum.find(MapSet.new(options.required_attackers), fn id ->
          Map.get(answer, id) not in options.targets_by_attacker[id]
        end)

      if missing, do: {:error, {:must_attack_requirement_violated, missing}}, else: :ok
    end
  end

  defp validate_targets(answer, allowed) do
    Enum.reduce_while(answer, :ok, fn {id, target}, :ok ->
      cond do
        not Map.has_key?(allowed, id) -> {:halt, {:error, {:illegal_attacker, id}}}
        target not in allowed[id] -> {:halt, {:error, {:illegal_attack_target, id, target}}}
        true -> {:cont, :ok}
      end
    end)
  end
end
