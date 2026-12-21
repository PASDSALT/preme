defmodule Preme.Combat.DamageAssignment do
  @moduledoc """
  CR 510.1c–e. Check a whole division against the offered recipients and
  power, then check trample against all actual hits, including forced ones.
  Bare IDs denote creatures in combat. Tagged targets denote defenders.
  """
  alias Preme.Combat.Trample

  @type recipient :: integer() | {:player | :object, term()}
  @type distribution :: %{optional(recipient()) => non_neg_integer()}
  @type spec :: %{
          power: pos_integer(),
          blockers: [integer()],
          trample?: boolean(),
          attack_target: recipient() | nil,
          lethal: map()
        }
  @type specs :: %{optional(integer()) => spec()}
  @type assignments :: %{optional(integer()) => distribution()}
  @type blockers :: %{optional(integer()) => {integer() | nil, non_neg_integer()}}

  @type attacker :: %{
          power: pos_integer(),
          deathtouch?: boolean(),
          trample?: boolean(),
          target: recipient() | nil
        }

  @doc """
  Compute the choice for a blocked attacker. Keep blocker order for the
  prompt. Support lists possible hits by other attackers on a lone blocker.
  """
  @spec offer(attacker(), nonempty_list(integer()), blockers(), [Trample.hit()]) ::
          {:ok, spec()} | :none
  def offer(
        %{power: power, deathtouch?: dt?, trample?: trample?, target: target},
        ids,
        blockers,
        support
      ) do
    target = if trample?, do: target
    # For a single blocker all eligible co-attackers can simultaneously
    # assign their full power there. Two blockers always allow a choice.
    choice? =
      case ids do
        [id] -> target != nil and power > required(blockers, id, support, dt?)
        [_, _ | _] -> true
      end

    if choice? do
      lethal = Map.new(ids, &{&1, required(blockers, &1, [], dt?)})

      {:ok,
       %{power: power, blockers: ids, trample?: trample?, attack_target: target, lethal: lethal}}
    else
      :none
    end
  end

  @spec validate(map(), specs()) :: {:ok, assignments()} | {:error, term()}
  def validate(answer, specs) do
    if map_size(answer) == map_size(specs) and
         Enum.all?(Map.keys(specs), &Map.has_key?(answer, &1)) do
      Enum.reduce_while(specs, {:ok, answer}, fn {id, spec}, acc ->
        case validate_one(answer[id], id, spec) do
          :ok -> {:cont, acc}
          error -> {:halt, error}
        end
      end)
    else
      {:error, :damage_assignment_attacker_mismatch}
    end
  end

  defp validate_one(dist, id, _) when not is_map(dist) or is_struct(dist),
    do: {:error, {:invalid_damage_distribution, id}}

  defp validate_one(dist, _, spec) do
    recipients = MapSet.new(spec.blockers)

    total =
      Enum.reduce_while(dist, 0, fn {recipient, amount}, sum ->
        cond do
          not (MapSet.member?(recipients, recipient) or
                   (spec.trample? and spec.attack_target != nil and
                      recipient == spec.attack_target)) ->
            {:halt, {:error, {:illegal_damage_recipient, recipient}}}

          not (is_integer(amount) and amount >= 0) ->
            {:halt, {:error, {:invalid_damage_amount, amount}}}

          true ->
            {:cont, sum + amount}
        end
      end)

    case total do
      {:error, _} = error -> error
      n when n == spec.power -> :ok
      n -> {:error, {:damage_assignment_wrong_total, n, spec.power}}
    end
  end

  @doc "Check the complete set of distributions, including automatic assignments."
  @spec check_trample(specs(), blockers(), %{optional(integer()) => {distribution(), boolean()}}) ::
          :ok | {:error, term()}
  def check_trample(specs, blockers, sources) do
    hits =
      for {_, {dist, dt?}} <- sources,
          {id, amount} <- dist,
          is_integer(id),
          amount > 0,
          reduce: %{} do
        acc -> Map.update(acc, id, [{amount, dt?}], &[{amount, dt?} | &1])
      end

    short =
      Enum.find_value(specs, fn {id, spec} ->
        {dist, _} = Map.get(sources, id, {%{}, false})

        if spec.trample? and spec.attack_target != nil and
             Map.get(dist, spec.attack_target, 0) > 0 do
          Enum.find(spec.blockers, &(required(blockers, &1, Map.get(hits, &1, []), false) > 0))
        end
      end)

    if short, do: {:error, {:trample_less_than_lethal, short}}, else: :ok
  end

  defp required(blockers, id, hits, dt?) do
    {toughness, marked} = Map.fetch!(blockers, id)
    Trample.required(toughness, marked, hits, dt?)
  end
end
