defmodule Preme.Combat.DamageAssignment do
  @moduledoc """
  Combat damage division offers, validation, and trample lethal checks (CR 510.1c–e,
  CR 702.19b, CR 702.2c).

  Used by `Preme.Combat.Damage` for attacker damage assignment and by `Preme.Combat` for
  blocker damage division. Follows current CR 510.1c free multi-blocker damage division
  (no damage assignment order step): a creature with two or more blockers—or a lone
  blocker with a trampling attacker able to exceed lethal damage—produces a division spec.

  ## Recipient encoding

    * Bare integer object IDs denote creatures in combat (blockers receiving attacker
      damage, or blocked attackers receiving blocker damage).
    * Tagged tuples `{:player, player_id}` and `{:object, planeswalker_id}` denote the
      defending player or attacked planeswalker eligible for trample excess damage.

  Blocker damage division reuses the same `spec()` shape with `trample?: false`,
  `attack_target: nil`, `lethal: %{}`, and the blocked attackers' IDs stored under
  `:blockers`.
  """

  alias Preme.Combat.Trample

  @typedoc """
  A damage recipient key: a bare integer object ID for a creature in combat, or a tagged
  `{:player, player_id}` / `{:object, planeswalker_id}` tuple for a trample defender.
  """
  @type recipient :: integer() | {:player | :object, term()}

  @typedoc "Mapping from each recipient to the non-negative combat damage assigned to it."
  @type distribution :: %{optional(recipient()) => non_neg_integer()}

  @typedoc """
  Prompt specification for one creature that must divide its combat damage.

    * `:power` — positive total combat damage the creature must assign.
    * `:blockers` — ordered bare object IDs of opposing creatures in combat (blockers for
      an attacker prompt, or blocked attackers for a blocker prompt).
    * `:trample?` — whether excess damage may spill onto `:attack_target`.
    * `:attack_target` — live tagged defending player or planeswalker when `:trample?` is
      `true`, or `nil` otherwise.
    * `:lethal` — informational map of each blocker's solo lethal damage threshold for
      this attacker (empty for blocker prompts).
  """
  @type spec :: %{
          power: pos_integer(),
          blockers: [integer()],
          trample?: boolean(),
          attack_target: recipient() | nil,
          lethal: map()
        }

  @typedoc "Map of assigning creature object IDs to their `spec()`."
  @type specs :: %{optional(integer()) => spec()}

  @typedoc "Map of assigning creature object IDs to their submitted `distribution()`."
  @type assignments :: %{optional(integer()) => distribution()}

  @typedoc "Map of blocker object IDs to `{toughness, damage_marked}` tuples."
  @type blockers :: %{optional(integer()) => {integer() | nil, non_neg_integer()}}

  @typedoc "Attacker characteristics and live attack target needed to compute an offer."
  @type attacker :: %{
          power: pos_integer(),
          deathtouch?: boolean(),
          trample?: boolean(),
          target: recipient() | nil
        }

  @doc """
  Computes whether a blocked attacker requires a player damage-assignment choice.

  Preserves the blocker order of `ids` for prompt display. When `ids` has a single
  blocker, returns `{:ok, spec}` only if the attacker has trample, a live `:target`, and
  power strictly greater than the lethal damage still required after accounting for
  `support` (potential hits from co-attackers blocked by that same lone blocker). When
  `ids` has two or more blockers, always returns `{:ok, spec}`. Returns `:none` when the
  full assignment is forced.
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
    # For a single blocker, all eligible co-attackers can simultaneously assign their
    # full power there. Two or more blockers always admit a free division choice.
    choice? =
      case ids do
        [id] -> target != nil and power > required(blockers, id, support, dt?)
        [_, _ | _] -> true
      end

    if choice? do
      # Store each blocker's standalone lethal threshold as a prompt hint; actual
      # cross-attacker trample legality is verified later in check_trample/3.
      lethal = Map.new(ids, &{&1, required(blockers, &1, [], dt?)})

      {:ok,
       %{power: power, blockers: ids, trample?: trample?, attack_target: target, lethal: lethal}}
    else
      :none
    end
  end

  @doc """
  Validates a player's submitted `answer` map against the offered `specs` (CR 510.1c–d).

  Verifies that `answer` covers the exact set of creature IDs in `specs`, that each
  distribution is a plain map assigning non-negative integers only to offered recipients
  (including `:attack_target` when `:trample?` is `true` and `:attack_target` is live),
  and that each distribution sums to `spec.power`.

  Does not check trample lethal thresholds; call `check_trample/3` once automatic
  single-blocker assignments are also known.

  Returns `{:ok, answer}` or one of:

    * `{:error, :damage_assignment_attacker_mismatch}`
    * `{:error, {:invalid_damage_distribution, source_id}}`
    * `{:error, {:illegal_damage_recipient, recipient}}`
    * `{:error, {:invalid_damage_amount, amount}}`
    * `{:error, {:damage_assignment_wrong_total, actual, expected}}`
  """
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

  @doc """
  Verifies CR 702.19b / CR 702.2c trample lethal requirements across all attacking sources.

  `sources` maps every damage-assigning attacker ID (both prompted choices and automatic
  single-blocker assignments) to `{distribution, deathtouch?}`. Every attacker in `specs`
  that assigns positive damage to its `:attack_target` must leave zero remaining lethal
  damage across every blocker in `spec.blockers` once all positive blocker hits in
  `sources` are combined.

  Returns `:ok` or `{:error, {:trample_less_than_lethal, blocker_id}}`.
  """
  @spec check_trample(specs(), blockers(), %{optional(integer()) => {distribution(), boolean()}}) ::
          :ok | {:error, term()}
  def check_trample(specs, blockers, sources) do
    # Aggregate every positive combat damage hit to each blocker across all attackers so
    # co-attackers (including deathtouch sources) count toward shared lethal thresholds.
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
          # Pass deathtouch? = false because this attacker's own hits are already in hits.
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
