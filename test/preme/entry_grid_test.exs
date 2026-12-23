defmodule Preme.EntryGridTest do
  # Compare every reachable outcome of an entry with a small independent model of CR 616.1.
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Templates}

  setup_all do: %{lib: Templates.load!()}

  @selfs %{
    "reveal" => {{:optional, {:reveal, {:type, :creature}, nil}, [], [:tapped]}, [:pay]},
    "bloodthirst" => {[{:counters, "+1/+1", {:bloodthirst, 2}}], [{:add, 2}]},
    "converge" => {[{:counters, "+1/+1", :colors_spent}], []},
    "choose and counters" => {[{:choose, :creature_type}, {:counters, "+1/+1", 2}], [{:add, 2}]},
    "plain" => {"", []},
    "tapped" => {"{SELF} enters tapped.", [:tap]},
    "two counters" => {"{SELF} enters with two +1/+1 counters on it.", [{:add, 2}]},
    "tapped with two" =>
      {"{SELF} enters tapped with two +1/+1 counters on it.", [:tap, {:add, 2}]},
    "color" => {"As {SELF} enters, choose a color.", [:color]},
    "tapped and color, one line" =>
      {"{SELF} enters tapped. As it enters, choose a color.", [:tap, :color]},
    "tapped, color, two lines" =>
      {"{SELF} enters tapped.\nAs {SELF} enters, choose a color.", [:tap, :color]},
    "tapped and color, one line, counters" =>
      {"{SELF} enters tapped. As it enters, choose a color.\n{SELF} enters with two +1/+1 counters on it.",
       [:tap, :color, {:add, 2}]},
    "three lines" =>
      {"{SELF} enters tapped.\nAs {SELF} enters, choose a color.\n{SELF} enters with two +1/+1 counters on it.",
       [:tap, :color, {:add, 2}]},
    "riot" => {"Riot", [:riot]},
    "unleash" => {"Unleash", [:unleash]},
    "devour 2" => {"Devour 2", [{:devour, 2}]},
    "graft 2" => {"Graft 2", [{:add, 2}]},
    "riot and unleash" => {"Riot\nUnleash", [:riot, :unleash]},
    "riot and two counters" =>
      {"Riot\n{SELF} enters with two +1/+1 counters on it.", [:riot, {:add, 2}]},
    "riot and tapped" => {"Riot\n{SELF} enters tapped.", [:riot, :tap]},
    "devour and riot" => {"Devour 1\nRiot", [{:devour, 1}, :riot]},
    "return for a counter" =>
      {"As {SELF} enters, you may return a nonland permanent you control to its owner's hand. If you do, {SELF} enters with a +1/+1 counter on it.",
       [:return]},
    "pay life or tapped" =>
      {"As {SELF} enters, you may pay 2 life. If you don't, it enters tapped.", [:pay]},
    "pay life or tapped, counters" =>
      {"As {SELF} enters, you may pay 2 life. If you don't, it enters tapped.\n{SELF} enters with two +1/+1 counters on it.",
       [:pay, {:add, 2}]}
  }
  @globals %{
    "none" => {[], [], []},
    "their tapper" => {[], ["Authority of the Consuls"], [:tap]},
    "their doubling season" => {[], ["Doubling Season"], []},
    "adder" => {[:adder], [], [{:add, 1}]},
    "doubler" => {["Doubling Season"], [], [:double]},
    "their halver" => {[], ["Vorinclex, Monstrous Raider"], [:half]},
    "adder and doubler" => {[:adder, "Doubling Season"], [], [{:add, 1}, :double]},
    "doubler and their halver" =>
      {["Doubling Season"], ["Vorinclex, Monstrous Raider"], [:double, :half]},
    "adder and their tapper" => {[:adder], ["Authority of the Consuls"], [{:add, 1}, :tap]}
  }
  @paths [:cast, :clone, :token_copy, :reanimate]

  def raw(name, type, text, c, more \\ %{}) do
    card =
      Map.merge(
        %{
          "name" => name,
          "oracle_id" => name <> text,
          "type_line" => type,
          "layout" => "normal",
          "mana_cost" => "{0}",
          "oracle_text" => String.replace(text, "{SELF}", name)
        },
        more
      )
      |> CardLoader.parse_card(c.lib)

    if card.supported?,
      do: %{card_def: card},
      else: raise("unsupported #{inspect({text, card.unsupported_reason})}")
  end

  def subject(effect, c) when not is_binary(effect) do
    %{card_def: base} = subject("", c)

    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: effect
    }

    %{card_def: %{base | abilities: [ab]}}
  end

  def subject(text, c),
    do: raw("Test Scout", "Creature — Scout", text, c, %{"power" => "2", "toughness" => "3"})

  def adder(c),
    do:
      raw(
        "Adder",
        "Enchantment",
        "Each other creature you control enters with an additional +1/+1 counter on it.",
        c
      )

  def free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  # --- model: one event, each effect at most once, applicability rechecked every round
  def model(parts, food), do: walk({false, 0, false}, parts, food) |> MapSet.new()

  defp walk({_, n, _} = ev, parts, food) do
    case Enum.filter(Enum.uniq(parts), &applies?(&1, n, food)) do
      [] ->
        [ev]

      ps ->
        Enum.flat_map(ps, fn p ->
          Enum.flat_map(step(p, ev, food), fn {e, f} -> walk(e, parts -- [p], f) end)
        end)
    end
  end

  defp applies?(p, n, _) when p in [:double, :half], do: n > 0
  defp applies?({:devour, _}, _, food), do: food > 0
  defp applies?(_, _, _), do: true
  defp step(:tap, {_, n, h}, f), do: [{{true, n, h}, f}]
  defp step(:color, e, f), do: [{e, f}]
  defp step({:add, k}, {t, n, h}, f), do: [{{t, n + k, h}, f}]
  defp step(:double, {t, n, h}, f), do: [{{t, n * 2, h}, f}]
  defp step(:half, {t, n, h}, f), do: [{{t, div(n, 2), h}, f}]
  defp step(:riot, {t, n, h}, f), do: [{{t, n + 1, h}, f}, {{t, n, true}, f}]
  defp step(:unleash, {t, n, h}, f), do: [{{t, n + 1, h}, f}, {{t, n, h}, f}]
  defp step(:return, {t, n, h}, f), do: [{{t, n + 1, h}, f}, {{t, n, h}, f}]
  defp step(:pay, {_, n, h} = e, f), do: [{e, f}, {{true, n, h}, f}]
  defp step({:devour, m}, {t, n, h}, f), do: for(k <- 0..f, do: {{t, n + m * k, h}, f - k})

  # --- engine: answer every question every way
  def explore(s, before, target, stats) do
    case s.pending_prompt do
      nil ->
        if s.zones.stack == [] do
          new =
            Enum.filter(
              s.zones.battlefield -- before,
              &(s.objects[&1].face_down? or
                  Characteristics.get!(s, &1).name in [
                    "Test Scout",
                    "Adaptive Automaton",
                    "Metallic Mimic",
                    "Clockwork Beetle"
                  ])
            )

          case new do
            [id] ->
              o = s.objects[id]

              result =
                {o.tapped?, Map.get(o.counters, "+1/+1", 0),
                 :haste in Characteristics.get!(s, id).keywords}

              outcome =
                if target == :paragraph do
                  {result, o.choices[:creature_type] == "Bear", o.choices[:color] == :red,
                   s.players.a.life == 18, Enum.any?(before, &(&1 not in s.zones.battlefield))}
                else
                  result
                end

              {MapSet.new([outcome]), stats}

            other ->
              {MapSet.new([{:wrong_objects, length(other)}]), stats}
          end
        else
          s |> act(s.priority_player_id, :pass_priority) |> explore(before, target, stats)
        end

      p ->
        {sets, stats} =
          Enum.map_reduce(answers(s, p, target), stats, fn a, st ->
            {set, st} = s |> act(p.player_id, {:respond, p.id, a}) |> explore(before, target, st)
            {set, st}
          end)

        stats =
          if p.kind == :choose_replacement do
            same = length(Enum.uniq(sets)) == 1
            Map.update(stats, if(same, do: :needless, else: :useful), 1, &(&1 + 1))
          else
            stats
          end

        {Enum.reduce(sets, MapSet.new(), &MapSet.union/2), stats}
    end
  end

  defp answers(_, %{kind: :choose_replacement, options: o}, _),
    do: Enum.map(o.candidates, & &1.id)

  defp answers(_, %{kind: :confirm_may}, _), do: [true, false]
  defp answers(_, %{kind: :order_graveyard_cards, options: %{cards: c}}, _), do: [c]

  defp answers(_, %{kind: :order_triggers, options: %{triggers: t}}, _),
    do: [Enum.map(t, & &1.id)]

  defp answers(_, %{kind: :choose_creature_type}, {_, type}), do: [type]

  defp answers(_, %{kind: :choose_objects, options: %{reason: :enter_as_copy}}, {id, _}),
    do: [[id]]

  defp answers(_, %{kind: :choose_creature_type}, _), do: ["Bear"]
  defp answers(_, %{kind: :pay_mana}, _), do: [:auto_pay]
  defp answers(_, %{kind: :choose_color}, _), do: [:red]
  defp answers(_, %{kind: :choose_targets}, t), do: [[{:object, t}]]
  defp answers(_, %{kind: :pay_optional_cost}, _), do: [%{pay: %{}}, :decline]
  defp answers(_, %{kind: :choose_objects, options: %{reason: :enter_as_copy}}, t), do: [[t]]

  defp answers(_, %{kind: :choose_objects, options: %{candidates: c, max: m}}, _),
    do: subsets(c, m)

  defp answers(_, p, _),
    do: raise("unexpected prompt #{inspect(p.kind)} #{inspect(p.options, limit: 20)}")

  defp subsets(c, m),
    do:
      Enum.reduce(c, [[]], fn x, acc -> acc ++ Enum.map(acc, &[x | &1]) end)
      |> Enum.filter(&(length(&1) <= m))

  defp act(s, pid, a) do
    case Engine.handle_action(s, pid, a) do
      {:ok, n, _} -> n
      {:awaiting_input, _, _, n, _} -> n
      e -> raise("rejected #{inspect(a)}: #{inspect(e, limit: 8)}")
    end
  end

  def board(path, subj, {mine, theirs, _}, c) do
    # Doubling Season would also double the token, so use Vorinclex to double counters there
    mine =
      if path == :token_copy,
        do:
          Enum.map(
            mine,
            &if(&1 == "Doubling Season", do: "Vorinclex, Monstrous Raider", else: &1)
          ),
        else: mine

    mine = Enum.map(mine, &if(&1 == :adder, do: adder(c), else: entry(&1)))
    fodder = [entry("Bear Cub")]

    {hand, bf, gy} =
      case path do
        :direct ->
          {[subj], [], []}

        :cast ->
          {[subj], [], []}

        :clone ->
          {[free("Clone")], [subj], []}

        :token_copy ->
          {[raw("Copier", "Sorcery", "Create a token that's a copy of target creature.", c)],
           [subj], []}

        :reanimate ->
          {[
             raw(
               "Raiser",
               "Sorcery",
               "Return target creature card from your graveyard to the battlefield.",
               c
             )
           ], [], [subj]}
      end

    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b],
        players: %{
          a: %{
            hand: hand ++ [entry("Bear Cub")],
            battlefield: mine ++ fodder ++ bf,
            graveyard: gy,
            library: List.duplicate(entry("Island"), 5)
          },
          b: %{
            battlefield: Enum.map(theirs, &entry/1),
            library: List.duplicate(entry("Island"), 5)
          }
        }
      })

    target = Enum.find(Map.keys(s.objects), &(s.objects[&1].base.name == subj.card_def.name))

    {put_in(s.turn_history.damage_dealt_to_players, %{b: 3}), target}
  end

  def done(s, _, events), do: {:ok, s, events}

  # Generate test-only paragraphs and send them through the real template
  # loader. The model uses the labels, never the decoded replacement effect.
  @parts %{
    tap: {"tap it", "tapped"},
    counters: {"put two +1/+1 counters on it", ["counters", "+1/+1", 2]},
    color: {"choose a color", ["choose", "color"]},
    type: {"choose a creature type", ["choose", "creature_type"]},
    haste: {"it gains haste", ["grant", "haste"]}
  }
  @costs %{
    life: {"pay 2 life", ["pay_life", 2]},
    reveal: {"reveal a creature card from your hand", ["reveal", ["type", "creature"], nil]},
    return: {"return a Bear you control to its owner's hand", ["return", ["subtype", "Bear"]]}
  }

  defp lists(_, 0), do: [[]]
  defp lists(parts, n), do: for(p <- parts, rest <- lists(parts -- [p], n - 1), do: [p | rest])

  defp paragraph({parts, cost, branch}, i) do
    {words, ir} = Enum.map(parts, &Map.fetch!(@parts, &1)) |> Enum.unzip()
    text = Enum.join(words, ", then ")

    {body, effect} =
      if cost do
        {payment, raw} = Map.fetch!(@costs, cost)
        {condition, yes, no} = if branch == :yes, do: {"do", ir, []}, else: {"don't", [], ir}
        {"you may #{payment}. If you #{condition}, #{text}", ["optional", raw, yes, no]}
      else
        {text, ir}
      end

    %{
      id: "grid_entry_#{i}",
      pattern: "As {SELF} enters the battlefield, #{body}.",
      kind: "replacement",
      cr: "614.1c",
      ir: %{
        kind: "replacement",
        event: "enters_battlefield",
        applies_to: "self",
        replace_with: effect
      }
    }
  end

  test "generated paragraphs commute across fields and ask precisely for distinct orders", c do
    keys = Map.keys(@parts)
    plain = for n <- 1..3, parts <- lists(keys, n), do: {parts, nil, nil}
    offers = for cost <- Map.keys(@costs), p <- keys, side <- [:yes, :no], do: {[p], cost, side}
    rows = plain ++ offers
    templates = Enum.with_index(rows, &paragraph/2)

    path =
      Path.join(
        System.tmp_dir!(),
        "entry-grid-#{System.pid()}-#{System.unique_integer([:positive])}.yaml"
      )

    on_exit(fn -> File.rm(path) end)
    File.write!(path, JSON.encode!(%{abilities: templates}))
    assert {:ok, %{merged: lib}} = Templates.Loader.load_with_additions("templates", path)

    for {{parts, cost, side}, template} <- Enum.zip(rows, templates) do
      entrant = subject(template.pattern, %{c | lib: lib})
      assert [%{kind: :replacement}] = entrant.card_def.abilities

      for observe <- [false, true] do
        mine = if observe, do: [:adder, "Vorinclex, Monstrous Raider"], else: []
        {s, id} = board(:direct, entrant, {mine, [], []}, c)

        move = %Preme.Events.MoveZone{
          object_id: id,
          to: :battlefield,
          controller_id: :a,
          reason: :effect
        }

        token = %Preme.Events.CreateToken{controller_id: :a, token_def: entrant.card_def}
        expected = paragraph_model(parts, cost, side, observe)

        for event <- [move, token] do
          result =
            Preme.EventPipeline.apply_all_and_continue(s, [event], {__MODULE__, :done, %{}}, [])

          next =
            case result do
              {:ok, n, _} -> n
              {:awaiting_input, _, _, n, _} -> n
            end

          {got, stats} = explore(next, s.zones.battlefield, :paragraph, %{})

          assert got == expected,
                 inspect({template.pattern, event.__struct__, observe, got, expected})

          refute Map.has_key?(stats, :needless), template.pattern

          assert Map.has_key?(stats, :useful) == (observe and :counters in parts),
                 template.pattern
        end
      end
    end
  end

  defp paragraph_model(parts, cost, side, observe) do
    for paid <- if(cost, do: [:yes, :no], else: [nil]),
        active = if(paid == side, do: parts, else: []),
        # The observer doubles once after either or both additions.
        n <-
          (case {observe, :counters in active} do
             {true, true} -> [4, 5, 6]
             {true, false} -> [2]
             {false, true} -> [2]
             {false, false} -> [0]
           end),
        into: MapSet.new() do
      {{:tap in active, n, :haste in active}, :type in active, :color in active,
       cost == :life and paid == :yes, cost == :return and paid == :yes}
    end
  end

  # Submit a single batch so entrants must share the available payments.
  defp enter_batch(c, effects, battlefield, extra_hand \\ [], life \\ 20) do
    entrants = Enum.map(effects, &subject(&1, c))

    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b, :c],
        players: %{
          a: %{
            life: life,
            hand: entrants ++ Enum.map(extra_hand, &entry/1),
            battlefield: Enum.map(battlefield, &entry/1)
          },
          b: %{},
          c: %{}
        }
      })

    moves =
      for id <- Enum.take(s.zones[{:hand, :a}], length(entrants)) do
        %Preme.Events.MoveZone{
          object_id: id,
          to: :battlefield,
          controller_id: :a,
          reason: :effect
        }
      end

    {s, moves}
  end

  defp start_batch({s, moves}) do
    case Preme.EventPipeline.apply_all_and_continue(s, moves, {__MODULE__, :done, %{}}, []) do
      {:ok, n, _} -> n
      {:awaiting_input, _, _, n, _} -> n
    end
  end

  defp respond(s, answer), do: act(s, :a, {:respond, s.pending_prompt.id, answer})

  defp entrants(s) do
    assert is_nil(s.pending_prompt)
    for id <- s.zones.battlefield, o = s.objects[id], o.base.name == "Test Scout", do: o
  end

  test "a pending return restarts only when its object leaves", c do
    effect =
      {:optional, {:return, {:type, :creature}}, [{:choose, :color}, {:counters, "+1/+1", 2}],
       [:tapped]}

    {s, moves} = enter_batch(c, [effect], ["Goblin Piker"])
    [payment] = s.zones.battlefield
    s = put_in(s.objects[payment].owner_id, :c)
    paused = start_batch({s, moves}) |> respond([payment])
    assert %{kind: :choose_color, id: original} = paused.pending_prompt

    unchanged = act(paused, :b, :concede)
    assert unchanged.pending_prompt.id == original
    [paid] = unchanged |> respond(:red) |> entrants()
    assert paid.choices.color == :red
    assert paid.counters == %{"+1/+1" => 2}
    refute paid.tapped?

    restarted = act(paused, :c, :concede)
    refute Map.has_key?(restarted.objects, payment)
    [unpaid] = entrants(restarted)
    assert unpaid.tapped?
    assert unpaid.counters == %{}
    assert unpaid.choices == %{}
  end

  test "controlling an artifact waives the penalty but only a reveal earns the reward", c do
    effect =
      {:optional, {:reveal, {:type, :creature}, {:type, :artifact}}, [{:counters, "+1/+1", 2}],
       [:tapped]}

    for control <- [false, true], reveal <- [:unavailable, :decline, :show] do
      hand = if reveal == :unavailable, do: [], else: ["Bear Cub"]
      field = if control, do: ["Coldsteel Heart"], else: []
      offered = start_batch(enter_batch(c, [effect], field, hand))

      final =
        case reveal do
          :unavailable -> offered
          :decline -> respond(offered, [])
          :show -> respond(offered, offered.pending_prompt.options.candidates)
        end

      [o] = entrants(final)
      assert o.tapped? == (not control and reveal != :show)
      assert o.counters == if(reveal == :show, do: %{"+1/+1" => 2}, else: %{})
    end
  end

  test "another permanent may only tap the entrant or add counters" do
    alias Preme.IR.Validator

    assert :ok =
             Validator.validate_replacement_modification([:tapped, {:counters, "charge", 1}], %{})

    for part <- [{:choose, :color}, {:choose, :creature_type}, {:grant, :haste}] do
      assert {:error, _} = Validator.validate_replacement_modification([:tapped, part], %{})
    end
  end

  test "the count sees the type chosen earlier in this paragraph", c do
    count = {:count, {:objects_in, :battlefield, {:subtype, {:chosen, :creature_type}}}}
    effect = [{:choose, :creature_type}, {:counters, "charge", count}]

    for {type, n} <- [{"Bear", 2}, {"Goblin", 1}, {"Dragon", 0}] do
      [o] =
        enter_batch(c, [effect], ["Bear Cub", "Bear Cub", "Goblin Piker"])
        |> start_batch()
        |> respond(type)
        |> entrants()

      assert o.choices.creature_type == type
      assert Map.get(o.counters, "charge", 0) == n
    end
  end

  test "simultaneous entrants cannot spend the same life twice", c do
    effect = {:optional, {:pay_life, 2}, [], [:tapped]}
    s = enter_batch(c, [effect, effect], [], [], 3) |> start_batch() |> respond(%{pay: %{}})
    assert Enum.sort(Enum.map(entrants(s), & &1.tapped?)) == [false, true]
    assert s.players.a.life == 1
  end

  test "simultaneous entrants cannot return the same permanent twice", c do
    effect = {:optional, {:return, {:type, :creature}}, [{:counters, "charge", 1}], []}
    {s, moves} = enter_batch(c, [effect, effect], ["Bear Cub"])
    next = start_batch({s, moves}) |> respond(s.zones.battlefield)
    assert Enum.sort(Enum.map(entrants(next), & &1.counters)) == [%{}, %{"charge" => 1}]
  end

  test "zero X cannot compete with a choice for entry order", c do
    effect = [{:counters, "charge", :x}]
    {s, [move]} = enter_batch(c, [effect], [])
    id = move.object_id
    [choice] = subject([{:choose, :color}], c).card_def.abilities
    s = update_in(s.objects[id].base.abilities, &(&1 ++ [%{choice | id: {:line, 2}, line: 2}]))
    paused = start_batch({s, [%{move | x_value: 0}]})
    assert paused.pending_prompt.kind == :choose_color
    [o] = paused |> respond(:red) |> entrants()
    assert o.counters == %{}
  end

  test "adding a type cannot disable an existing Construct bonus", c do
    {s, id} = board(:cast, free("Adaptive Automaton"), {["Metallic Mimic"], [], []}, c)
    [mimic | _] = s.zones.battlefield
    s = put_in(s.objects[mimic].choices, %{creature_type: "Construct"})

    {got, stats} =
      s |> act(:a, {:cast_spell, id}) |> explore(s.zones.battlefield, {id, "Bear"}, %{})

    assert got == MapSet.new([{false, 1, false}])
    assert stats == %{}
  end

  test "creature type can disable Grumgully before it grants counters", c do
    for name <- ["Adaptive Automaton", "Metallic Mimic"],
        path <- [:cast, :clone],
        type <- ["Human", "Bear"],
        grumgully <- [[], ["Grumgully, the Generous"]],
        doubles <- [[], ["Doubling Season"]] do
      {s, id} =
        board(path, free(name), {grumgully ++ doubles, ["Authority of the Consuls"], []}, c)

      [spell | _] = s.zones[{:hand, :a}]

      {got, stats} =
        s |> act(:a, {:cast_spell, spell}) |> explore(s.zones.battlefield, {id, type}, %{})

      n = if doubles == [], do: 1, else: 2

      amounts =
        cond do
          grumgully == [] -> [0]
          type == "Human" -> [0, n]
          true -> [n]
        end

      assert got == MapSet.new(amounts, &{true, &1, false}),
             inspect({name, path, type, grumgully, doubles, got})

      if grumgully == [], do: assert(stats == %{})
    end
  end

  test "Bloodthirst remains a separate first ordering option beside a literal bonus", c do
    {s, id} =
      board(
        :cast,
        free("Duskhunter Bat"),
        {["Grumgully, the Generous", "Doubling Season"], [], []},
        c
      )

    next = s |> act(:a, {:cast_spell, id}) |> act(:a, :pass_priority) |> act(:b, :pass_priority)
    assert %{kind: :choose_replacement, options: %{candidates: candidates}} = next.pending_prompt
    assert Enum.map(candidates, & &1.source_name) == ["Duskhunter Bat", "Grumgully, the Generous"]
  end

  test "three identical doublers need no order", c do
    {s, id} =
      board(:cast, free("Clockwork Beetle"), {List.duplicate("Doubling Season", 3), [], []}, c)

    {got, stats} = s |> act(:a, {:cast_spell, id}) |> explore(s.zones.battlefield, id, %{})
    assert got == MapSet.new([{false, 16, false}])
    assert stats == %{}
  end

  test "move, token, simultaneous entry, loss of abilities and face down", c do
    for {row, {text, parts}} <- @selfs, {column, {mine, theirs, global}} <- @globals do
      original = mine
      # Keep token count fixed when comparing entry instructions.
      mine =
        Enum.map(mine, &if(&1 == "Doubling Season", do: "Vorinclex, Monstrous Raider", else: &1))

      subj = subject(text, c)
      {s, id} = board(:direct, subj, {mine, theirs, global}, c)

      move = %Preme.Events.MoveZone{
        object_id: id,
        to: :battlefield,
        controller_id: :a,
        reason: :effect
      }

      token = %Preme.Events.CreateToken{controller_id: :a, token_def: subj.card_def}
      simultaneous = %{token | token_def: adder(c).card_def}
      down = %{move | meta: %{face_down?: true, face_down_kind: :manifest}}

      {blank, blank_id} =
        board(
          :direct,
          subj,
          {original, ["Dress Down" | theirs], global},
          c
        )

      food =
        Enum.count(s.zones.battlefield, fn oid ->
          ch = Characteristics.get!(s, oid)
          :creature in ch.types and ch.controller_id == :a
        end)

      for {mode, state, batch, own} <- [
            {:move, s, [move], parts},
            {:create, s, [token], parts},
            {:simultaneous, s, [simultaneous, move], parts},
            {:face_down, s, [down], []},
            {:blank, blank, [%{move | object_id: blank_id}], []}
          ] do
        result =
          Preme.EventPipeline.apply_all_and_continue(state, batch, {__MODULE__, :done, %{}}, [])

        next =
          case result do
            {:ok, n, _} -> n
            {:awaiting_input, _, _, n, _} -> n
          end

        {got, stats} = explore(next, state.zones.battlefield, id, %{})
        changes = if mode == :blank, do: List.delete(global, :half), else: global
        assert got == model(own ++ changes, food), inspect({row, column, mode, got, own, global})
        if row == "tapped" and column == "their tapper", do: assert(stats == %{})
      end
    end
  end

  test "engine outcomes equal the model over the whole grid", c do
    cells =
      for {sn, {text, parts}} <- @selfs,
          {gn, g} <- @globals,
          path <- @paths,
          do: {sn, text, parts, gn, g, path}

    rows =
      Task.async_stream(
        cells,
        fn {sn, text, parts, gn, {_, _, gparts} = g, path} ->
          try do
            {s, target} =
              board(path, subject(text, c), g, c)

            # A cast with two distinct colors exercises nonzero converge.
            # Copies and noncast entries in the other paths see no mana spent.
            [spell | _] = s.zones[{:hand, :a}]

            {s, parts} =
              if sn == "converge" and path == :cast do
                s = put_in(s.objects[spell].base.mana_cost, %{G: 1, U: 1})

                pool =
                  Preme.ManaPool.new() |> Preme.ManaPool.add(:G, 1) |> Preme.ManaPool.add(:U, 1)

                {put_in(s.players.a.mana_pool, pool), [{:add, 2}]}
              else
                {s, parts}
              end

            food =
              Enum.count(s.zones.battlefield, fn id ->
                ch = Characteristics.get!(s, id)
                :creature in ch.types and ch.controller_id == :a
              end)

            want = model(parts ++ gparts, food)

            {got, stats} =
              s |> act(:a, {:cast_spell, spell}) |> explore(s.zones.battlefield, target, %{})

            status =
              if got == want,
                do: :ok,
                else:
                  {:diff, Enum.sort(MapSet.difference(got, want)),
                   Enum.sort(MapSet.difference(want, got))}

            {sn, gn, path, status, stats}
          rescue
            e -> {sn, gn, path, {:crash, e |> Exception.message() |> String.slice(0, 160)}, %{}}
          end
        end,
        max_concurrency: 6,
        timeout: 120_000,
        ordered: true
      )
      |> Enum.map(fn {:ok, r} -> r end)

    bad = Enum.reject(rows, fn {_, _, _, st, _} -> st == :ok end)

    assert bad == [],
           "#{length(bad)} of #{length(rows)} cells differ: #{inspect(Enum.map(bad, fn {a, b, p, st, _} -> {a, b, p, st} end), limit: 60, printable_limit: 200)}"
  end
end
