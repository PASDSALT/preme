defmodule Preme.GameInvariantsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events, GameState, Projection}
  alias Preme.Playtest.{Invariants, Policy.Heuristic}

  # Generate positions with reversible mana sources. Payments, targets,
  # discard costs, optional entry, combat and triggered draws all run
  # through the real engine. No catalogue legality oracle is used to
  # decide whether a sequence of answers succeeded.
  @pool [
    "Bear Cub",
    "Hill Giant",
    "Elvish Visionary",
    "Giant Growth",
    "Lightning Bolt",
    "Divination",
    "Shock",
    "Thrill of Possibility",
    "Raging Goblin",
    "Wind Drake",
    "Civic Stalwart",
    "Grizzly Bears",
    "Doom Blade",
    "Village Rites",
    "Llanowar Elves",
    "Coldsteel Heart"
  ]
  defp player do
    %{
      battlefield:
        Enum.map(
          ["Mountain", "Island", "Forest", "Swamp", "Plains", "Bear Cub", "Prodigal Sorcerer"],
          &entry/1
        ),
      hand: Enum.map(["Forest" | Enum.take_random(@pool, 4)], &entry/1),
      library: Enum.map(Enum.shuffle(@pool), &entry/1)
    }
  end

  for property <- [:hidden, :resume, :complete] do
    test "#{property} across seeded games" do
      for seed <- 1..6 do
        :rand.seed(:exsss, {seed, 734, 616})

        {:ok, start, _} =
          Engine.from_setup(%{
            turn_order: [:a, :b],
            active_player_id: :a,
            seed: seed,
            step: :precombat_main,
            players: %{a: player(), b: player()}
          })

        start = if unquote(property) == :hidden, do: manifest_bears(start), else: start
        count = walk(start, unquote(property), 0, nil, 0)
        assert count > 0
      end
    end
  end

  defp manifest_bears(s) do
    for id <- s.zones.battlefield, s.objects[id].base.name == "Bear Cub", reduce: s do
      acc ->
        update_in(
          acc.objects[id],
          &%{&1 | face_down?: true, meta: %{&1.meta | face_down_kind: :manifest}}
        )
    end
  end

  defp walk(%{status: :finished}, _, _, _, count), do: count
  defp walk(_, _, 45, _, count), do: count

  defp walk(s, property, step, before, count) do
    p = s.pending_prompt
    pid = if p, do: p.player_id, else: s.priority_player_id
    legal = Engine.legal_actions(s, pid)

    action =
      cond do
        is_nil(p) ->
          choose(legal)

        p.kind == :pay_mana and :rand.uniform(2) == 1 ->
          lands =
            Enum.filter(legal, &match?({:activate_mana_ability, _, {:intrinsic_mana, _}}, &1))

          if lands == [], do: answer(s), else: Enum.random(lands)

        true ->
          answer(s)
      end

    result = Engine.handle_action(s, pid, action)

    case property do
      :hidden ->
        for viewer <- s.turn_order do
          for id <- s.zones.battlefield, s.objects[id].face_down? do
            assert Projection.visible_to(s, id) == [s.objects[id].controller_id]
          end

          swapped = swap(s, viewer)
          assert swapped != s
          assert [] == Invariants.check_hidden_swap(s, swapped, viewer, step)
        end

      :resume ->
        if p do
          assert [] == Invariants.check_checkpoint(before, s, step, [])
          {:ok, restored} = GameState.from_binary(GameState.to_binary(s))
          assert result == Engine.handle_action(restored, pid, action)
        end

      :complete ->
        for player <- s.turn_order, offer <- Engine.legal_actions(s, player) do
          actions = if match?({:respond_prompt, _, _}, offer), do: answers(s), else: [offer]

          for act <- actions do
            assert finishes?(Engine.handle_action(s, player, act), 20),
                   inspect({s.seed, step, player, offer, act})
          end
        end
    end

    next =
      case result do
        {:ok, n, _} -> n
        {:awaiting_input, _, _, n, _} -> n
      end

    walk(
      next,
      property,
      step + 1,
      if(p, do: before, else: s),
      count + if(p && Preme.Prompt.cancellable?(p), do: 1, else: 0)
    )
  end

  defp choose(legal) do
    actions =
      Enum.filter(legal, fn
        {:cast_spell, _, _} -> true
        {:cast_spell, _} -> true
        {:play_land, _} -> true
        {:activate_ability, _, _} -> true
        _ -> false
      end)

    if actions == [], do: :pass_priority, else: Enum.random(actions)
  end

  # The pool uses single-target spells and abilities. Exercise each advertised
  # target, including prompts reached while completing a different offer.
  defp answers(%{pending_prompt: %{kind: :choose_targets, options: opts}}) do
    assert opts.min_targets == 1 and opts.max_targets == 1
    assert opts.legal_targets != []
    Enum.map(opts.legal_targets, &{:respond, [&1]})
  end

  defp answers(s), do: [answer(s)]

  defp answer(%{pending_prompt: %{kind: :pay_mana}}), do: {:respond, :auto_pay}

  defp answer(%{pending_prompt: p} = s) do
    view = Projection.for_player(s, p.player_id)
    prompt = Projection.describe_prompt(s, p.player_id)
    {answer, _} = Heuristic.default_prompt_answer(view, prompt, %{})
    {:respond, answer}
  end

  defp finishes?({:ok, _, events}, _), do: not Events.cancelled?(events)

  defp finishes?({:awaiting_input, pid, _, next, events}, n) when n > 0 do
    not Events.cancelled?(events) and
      Enum.all?(answers(next), &finishes?(Engine.handle_action(next, pid, &1), n - 1))
  end

  defp finishes?(_, _), do: false

  defp swap(s, viewer) do
    Enum.reduce(s.turn_order, s, fn pid, acc ->
      ids = s.zones[{:hand, pid}] ++ s.zones[{:library, pid}]

      down =
        for id <- s.zones.battlefield,
            s.objects[id].face_down?,
            s.objects[id].controller_id == pid,
            pid != viewer,
            do: id

      hidden = down ++ Enum.reject(ids, &(viewer in Projection.visible_to(s, &1)))
      # Move identities between fixed slots, preserving object and entity
      # IDs so a leak of either a name or a rule can change the observation.
      Enum.zip(hidden, Enum.reverse(hidden))
      |> Enum.reduce(acc, fn {id, from}, a ->
        other = s.objects[from]
        update_in(a.objects[id], &%{&1 | base: other.base, definition_id: other.definition_id})
      end)
    end)
  end
end
