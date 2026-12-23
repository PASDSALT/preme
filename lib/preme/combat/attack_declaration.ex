defmodule Preme.Combat.AttackDeclaration do
  @moduledoc """
  Pure CR 508.1c–d attacker-declaration planner and atomic validator, used by
  `Preme.Combat.Attacks`, `Preme.Combat`, and `Preme.Combat.Offer`.

  Resolves attack obligations only after attack restrictions (including
  CR 506.5 solo-attack bans). Retains the full per-attacker `allowed` target
  map separately from requirement-narrowed prompt options so validation can
  distinguish an illegal target (`:illegal_attack_target`) from an unmet
  requirement (`:must_attack_requirement_violated`).
  """
  alias Preme.Combat.Company

  @typedoc "A legal attack destination: `{:player, player_id}` or `{:object, planeswalker_id}`."
  @type target :: {:player | :object, term()}

  @typedoc """
  Per-attacker declaration inputs `{attacker_id, legal_targets, must_attack?, must_attack_players}`
  computed from a single characteristics and rule-effects snapshot.
  """
  @type fact :: {integer(), [target()], boolean(), MapSet.t()}

  @typedoc """
  Prepared attacker-declaration plan containing prompt `options`, the full
  per-attacker `allowed` target lists, and the set of creatures `restricted`
  from attacking alone.
  """
  @type t :: %{options: map(), allowed: map(), restricted: MapSet.t()}

  @doc """
  Builds an `AttackDeclaration` plan from per-attacker `facts`, all opponent
  `targets`, and the `restricted` set of creatures that cannot attack alone.

  Omits a lone available attacker when it belongs to `restricted` (since no
  legal non-empty attack can include it), narrows `targets_by_attacker` to
  required players when any legal player target is demanded, and attaches
  `:needs_company` via `Preme.Combat.Company.options/2`.
  """
  @spec new([fact()], [target()], MapSet.t()) :: t()
  def new(facts, targets, restricted) do
    allowed = Map.new(facts, fn {id, legal, _, _} -> {id, legal} end)
    available = for {id, [_ | _], _, _} <- facts, do: id

    # A lone available creature that cannot attack alone has no legal attack.
    candidates =
      case available do
        [id] -> if id in restricted, do: [], else: [id]
        _ -> available
      end

    # When specific required players are legally attackable, narrow the
    # prompt-exposed targets to those players and mark the attacker required.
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

  @doc """
  Validates an attacker declaration map `%{attacker_id => target}` atomically
  against `plan` (CR 508.1c–d).

  Checks, in order:

    1. Every declared creature and target is in `plan.allowed`
       (`{:error, {:illegal_attacker, id}}` or
       `{:error, {:illegal_attack_target, id, target}}`).
    2. No creature in `plan.restricted` is declared attacking alone
       (`{:error, {:cant_attack_alone, id}}`).
    3. Every attacker in `options.required_attackers` is declared against one
       of its required destinations
       (`{:error, {:must_attack_requirement_violated, id}}`).
  """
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
