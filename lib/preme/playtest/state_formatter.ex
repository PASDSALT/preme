defmodule Preme.Playtest.StateFormatter do
  @moduledoc """
  Serializes `Preme.Projection.for_player/2` views, projected objects, legal
  actions, and recent events into compact, token-efficient plain text for
  decision-model policies (`Preme.Playtest.Policy.GeminiDecision`,
  `Preme.Playtest.Policy.LocalQwen`) and game transcripts
  (`Preme.Playtest.Runner`).

  Also provides lightweight projection query helpers
  (`count_untapped_mana_sources/2`, `index_objects/1`, `find_object/2`) shared
  across playtest policies.
  """

  alias Preme.ManaCost

  @doc """
  Renders a redacted player projection `proj` and optional `recent_events`
  (showing up to the last 4) into a multi-section plain-text board summary.

  Includes game header, player summaries, stack (top first), active combat,
  battlefield (with plain basic lands grouped compactly), viewer's hand,
  graveyards (up to 8 cards per player), and recent events, omitting empty
  sections.
  """
  @spec format_view(map(), [map()]) :: String.t()
  def format_view(proj, recent_events \\ []) do
    me = proj.viewer_id
    other_ids = Enum.reject(proj.turn_order, &(&1 == me))
    player_order = if me in proj.turn_order, do: [me | other_ids], else: proj.turn_order

    header =
      "GAME STATE | You: #{me} | Turn #{proj.turn_number} | " <>
        "Phase: #{proj.phase}/#{proj.step} | Active: #{proj.active_player_id} | " <>
        "Priority: #{inspect(proj.priority_player_id)} | Untapped mana sources: #{count_untapped_mana_sources(proj, me)}"

    players_block =
      proj.turn_order
      |> Enum.map(&format_player_summary(Map.fetch!(proj.players, &1), &1 == me))
      |> Enum.join("\n")

    stack_block = format_stack(proj.stack)
    combat_block = format_combat(proj.combat, proj)
    bf_block = format_battlefield(proj.battlefield, player_order)

    hand_block =
      case Map.get(proj.players, me) do
        %{hand: h} -> format_hand(h)
        _ -> ""
      end

    gy_block = format_graveyards(proj)
    events_block = format_recent_events(recent_events)

    [
      header,
      "PLAYERS:\n" <> players_block,
      stack_block,
      combat_block,
      bf_block,
      hand_block,
      gy_block,
      events_block
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp format_player_summary(p, me?) do
    tag = if me?, do: "#{p.id} (YOU)", else: "#{p.id} (OPP)"
    hand_n = if is_list(p.hand), do: length(p.hand), else: Map.get(p.hand, :count, 0)
    lib_n = Map.get(p.library, :count, 0)
    gy_n = length(p.graveyard)
    mana = format_mana_pool(p.mana_pool)
    counters = if map_size(p.counters) > 0, do: " counters=#{inspect(p.counters)}", else: ""
    emblems = if p.emblems != [], do: " emblems=#{Enum.join(p.emblems, ", ")}", else: ""
    lost = if Map.get(p, :lost?, false), do: " [LOST]", else: ""

    "  #{tag}: life=#{p.life} hand=#{hand_n} lib=#{lib_n} gy=#{gy_n}#{mana}#{counters}#{emblems}#{lost}"
  end

  defp format_mana_pool(pool) when map_size(pool) == 0, do: ""

  defp format_mana_pool(pool) do
    str =
      pool
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("", fn {k, v} -> "#{v}#{k}" end)

    " mana=#{str}"
  end

  defp format_stack([]), do: ""

  defp format_stack(stack) do
    lines =
      stack
      |> Enum.with_index(1)
      |> Enum.map(fn {obj, idx} ->
        info = Map.get(obj, :stack_info, %{})
        name = obj.name || Map.get(info, :source_name) || "Ability"
        targets = format_stack_targets(Map.get(info, :targets, []))
        text = Map.get(info, :text) || compact_abilities(obj)

        "  #{idx}. [##{obj.object_id}] #{name} (ctrl=#{obj.controller_id})#{targets}#{suffix_text(text)}"
      end)

    "STACK (top first):\n" <> Enum.join(lines, "\n")
  end

  defp format_stack_targets([]), do: ""

  defp format_stack_targets(targets) when is_list(targets) do
    rendered =
      Enum.map_join(targets, ", ", fn
        %{player_id: pid} -> "player #{pid}"
        %{object_id: oid, name: name} -> "#{name || "obj"} ##{oid}"
        {:player, pid} -> "player #{pid}"
        {:object, oid} -> "##{oid}"
        other -> inspect(other)
      end)

    " -> [#{rendered}]"
  end

  defp format_stack_targets(_), do: ""

  defp format_combat(nil, _proj), do: ""

  defp format_combat(combat, proj) when is_map(combat) do
    attackers = Map.get(combat, :attackers, [])

    if attackers == [] do
      ""
    else
      by_id = index_objects(proj)

      lines =
        Enum.map(attackers, fn atk ->
          aid = Map.get(atk, :attacker_id) || Map.get(atk, :object_id)
          a_label = short_obj_label(Map.get(by_id, aid), aid)
          target = Map.get(atk, :defending) || Map.get(atk, :target)
          blockers = Map.get(atk, :blockers, [])

          b_str =
            if blockers == [] do
              "unblocked"
            else
              "blocked by " <>
                Enum.map_join(blockers, ", ", fn bid ->
                  short_obj_label(Map.get(by_id, bid), bid)
                end)
            end

          "  #{a_label} -> #{inspect(target)} (#{b_str})"
        end)

      "COMBAT:\n" <> Enum.join(lines, "\n")
    end
  end

  defp format_battlefield(bf, player_order) do
    grouped = Enum.group_by(bf, & &1.controller_id)

    sections =
      Enum.map(player_order, fn pid ->
        objs = Map.get(grouped, pid, [])

        {lands, nonlands} =
          Enum.split_with(objs, &(:land in &1.types and :creature not in &1.types))

        land_summary = summarize_lands(lands)
        nonland_lines = Enum.map(nonlands, &("    " <> format_object(&1, true)))

        body =
          ([land_summary] ++ nonland_lines)
          |> Enum.reject(&(&1 == ""))
          |> Enum.join("\n")

        body = if body == "", do: "    (empty)", else: body
        "  #{pid}:\n" <> body
      end)

    "BATTLEFIELD:\n" <> Enum.join(sections, "\n")
  end

  @doc """
  Legacy projection estimate summing untapped battlefield lands/mana-like
  permanents and unspent floating mana in `player_id`'s mana pool.

  > #### Already includes floating mana {: .warning}
  >
  > Despite its name, this function **already adds** `proj.players[player_id].mana_pool`
  > to its battlefield count. Callers must **not** add floating mana a second time.
  >
  > This helper is preserved for backwards compatibility with existing playtest
  > callers. It ignores summoning sickness, multi-mana yields, extra activation
  > costs, CR 106.6 spending restrictions, external cost modifiers, and
  > alternate-face costs. Prefer `Preme.Projection.mana_summary/2` for a
  > clearly separated view of floating mana and projection-fact untapped source
  > counts, and use `Preme.PaymentPlanner` / `Preme.LegalActions` for
  > engine-verified payment feasibility.
  """
  @spec count_untapped_mana_sources(map(), term()) :: non_neg_integer()
  def count_untapped_mana_sources(proj, player_id) do
    bf_sources =
      Enum.count(proj.battlefield, fn o ->
        o.controller_id == player_id and not o.tapped? and
          (:land in o.types or
             Enum.any?(Map.get(o, :abilities, []), fn ab ->
               Map.get(ab, :kind) == :mana or
                 (is_binary(Map.get(ab, :text)) and
                    (String.contains?(ab.text, "Add {") or
                       String.contains?(ab.text, "Add one mana")))
             end))
      end)

    pool_mana =
      proj.players
      |> Map.get(player_id, %{})
      |> Map.get(:mana_pool, %{})
      |> Map.values()
      |> Enum.sum()

    bf_sources + pool_mana
  end

  defp summarize_lands([]), do: ""

  defp summarize_lands(lands) do
    # Group plain basic lands by `{name, tapped?}` to save prompt tokens while
    # preserving full lines for nonbasic, countered, or enchanted lands.
    {simple, special} =
      Enum.split_with(lands, fn l ->
        :basic in l.supertypes and map_size(l.counters) == 0 and is_nil(l.attached_to)
      end)

    simple_str =
      if simple == [] do
        ""
      else
        grouped =
          simple
          |> Enum.group_by(fn l -> {l.name, l.tapped?} end)
          |> Enum.sort()
          |> Enum.map_join(", ", fn {{name, tapped?}, list} ->
            st = if tapped?, do: "t", else: "u"
            "#{length(list)}x #{name}(#{st})"
          end)

        "    Lands: #{grouped}"
      end

    special_lines = Enum.map(special, &("    " <> format_object(&1, true)))
    Enum.reject([simple_str | special_lines], &(&1 == "")) |> Enum.join("\n")
  end

  defp format_hand(hand) when is_list(hand) do
    if hand == [] do
      "YOUR HAND: (empty)"
    else
      lines = Enum.map(hand, &("  " <> format_object(&1, false)))
      "YOUR HAND:\n" <> Enum.join(lines, "\n")
    end
  end

  defp format_hand(_), do: ""

  defp format_graveyards(proj) do
    lines =
      proj.turn_order
      |> Enum.flat_map(fn pid ->
        gy = Map.fetch!(proj.players, pid).graveyard

        if gy == [] do
          []
        else
          names = gy |> Enum.take(8) |> Enum.map_join(", ", &(&1.name || "card"))
          extra = if length(gy) > 8, do: " (+#{length(gy) - 8} more)", else: ""
          ["  #{pid}: #{names}#{extra}"]
        end
      end)

    if lines == [], do: "", else: "GRAVEYARDS:\n" <> Enum.join(lines, "\n")
  end

  defp format_recent_events([]), do: ""

  defp format_recent_events(events) do
    lines =
      events
      |> Enum.take(-4)
      |> Enum.map(&("  - " <> summarize_event(&1)))

    "RECENT:\n" <> Enum.join(lines, "\n")
  end

  defp summarize_event(%{type: type} = ev) do
    card_name =
      case Map.get(ev, :card) do
        %{name: n} when is_binary(n) -> n
        _ -> Map.get(ev, :name) || Map.get(ev, :source_name)
      end

    details =
      ev
      |> Map.take([:player_id, :from, :to, :amount, :phase, :step, :turn_number, :reason])
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{inspect(v)}" end)

    name_part = if card_name, do: " #{card_name}", else: ""
    "#{type}#{name_part} #{details}" |> String.trim()
  end

  defp summarize_event(ev), do: inspect(ev, limit: 8)

  @doc """
  Formats a single projected object map as
  `[#<object_id>] <name> <cost> (<types> <stats>) [<flags>] — <abilities>`.

  When `on_bf?` is `true`, includes battlefield-only status flags (`TAPPED`,
  `sick`, `dmg=<n>`) in addition to counters and attachment targets.
  """
  @spec format_object(map(), boolean()) :: String.t()
  def format_object(obj, on_bf?) do
    name = obj.name || "Face-down"
    cost = format_cost(obj.mana_cost)
    types = format_types(obj)
    pt = format_stats(obj)
    flags = format_flags(obj, on_bf?)
    text = compact_abilities(obj)
    "[##{obj.object_id}] #{name}#{cost} (#{types}#{pt})#{flags}#{suffix_text(text)}"
  end

  @doc """
  Formats a short `[#<object_id>] <name> <stats> [<keywords>]` label for an
  object map, or `"#<oid>"` when `obj` is `nil`.
  """
  @spec short_obj_label(map() | nil, integer()) :: String.t()
  def short_obj_label(nil, oid), do: "##{oid}"

  def short_obj_label(obj, oid) do
    pt = format_stats(obj)
    kw = format_keywords(obj)
    "[##{oid}] #{obj.name || "Card"}#{pt}#{kw}"
  end

  @doc """
  Converts a `Preme.Engine.legal_action()` term into a readable description
  enriched with object names, mana costs, and ability text looked up in `proj`.
  """
  @spec describe_legal_action(term(), map()) :: String.t()
  def describe_legal_action(:pass_priority, _proj), do: "Pass priority"
  def describe_legal_action(:concede, _proj), do: "Concede the game"

  def describe_legal_action({:play_land, oid}, proj) do
    obj = find_object(proj, oid)
    "Play land: #{short_obj_label(obj, oid)}"
  end

  def describe_legal_action({:play_land, oid, opts}, proj) do
    obj = find_object(proj, oid)
    "Play land: #{short_obj_label(obj, oid)} (#{inspect(opts)})"
  end

  def describe_legal_action({:cast_spell, oid, opts}, proj) do
    obj = find_object(proj, oid)
    using = Map.get(opts, :using, :normal)
    via = if using == :normal, do: "", else: " via #{using}"

    extra =
      case Map.get(opts, :extra, []) do
        [] -> ""
        list -> " + #{Enum.join(list, ",")}"
      end

    if obj do
      cost = format_cost(obj.mana_cost)
      "Cast#{via}#{extra}: [##{oid}] #{obj.name}#{cost}"
    else
      "Cast#{via}#{extra} spell ##{oid}"
    end
  end

  def describe_legal_action({:cast_spell, oid}, proj) do
    describe_legal_action({:cast_spell, oid, %{using: :normal}}, proj)
  end

  def describe_legal_action({:activate_ability, oid, ab_id}, proj) do
    obj = find_object(proj, oid)
    ab_text = find_ability_text(obj, ab_id)
    name = (obj && obj.name) || "##{oid}"
    "Activate #{name} [##{oid}]: #{ab_text}"
  end

  def describe_legal_action({:activate_mana_ability, oid, ab_id}, proj) do
    obj = find_object(proj, oid)
    ab_text = find_ability_text(obj, ab_id)
    name = (obj && obj.name) || "##{oid}"
    "Mana ability #{name} [##{oid}]: #{ab_text}"
  end

  def describe_legal_action({:special_action, oid, kind, _opts}, proj) do
    obj = find_object(proj, oid)
    "Special action #{kind} on #{short_obj_label(obj, oid)}"
  end

  def describe_legal_action(other, _proj), do: inspect(other)

  @doc """
  Builds an `%{object_id => object_map}` index of every visible object in `proj`
  across the battlefield, stack, exile, command, entering-battlefield buffer,
  visible hands, and graveyards.
  """
  @spec index_objects(map()) :: %{optional(integer()) => map()}
  def index_objects(proj) do
    hand_objs =
      proj.players
      |> Map.values()
      |> Enum.flat_map(fn p -> if is_list(p.hand), do: p.hand, else: [] end)

    gy_objs =
      proj.players
      |> Map.values()
      |> Enum.flat_map(& &1.graveyard)

    all =
      proj.battlefield ++
        proj.stack ++
        proj.exile ++
        proj.command ++
        Map.get(proj, :entering_battlefield, []) ++
        hand_objs ++
        gy_objs

    Map.new(all, &{&1.object_id, &1})
  end

  @doc """
  Looks up a visible object by `oid` in `proj` via `index_objects/1`, returning
  the projected object map or `nil`.
  """
  @spec find_object(map(), integer()) :: map() | nil
  def find_object(proj, oid), do: Map.get(index_objects(proj), oid)

  defp find_ability_text(nil, ab_id), do: inspect(ab_id)

  defp find_ability_text(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(&1.id == ab_id)) do
      %{text: text} when is_binary(text) and text != "" -> truncate(text, 140)
      _ -> inspect(ab_id)
    end
  end

  defp format_cost(nil), do: ""

  defp format_cost(mc) when is_map(mc) do
    case ManaCost.format(mc) do
      "" -> ""
      s -> " #{s}"
    end
  end

  defp format_cost(_), do: ""

  defp format_types(obj) do
    base = Enum.map_join(obj.types, " ", &Atom.to_string/1)

    case obj.subtypes do
      [] -> base
      subs when length(subs) > 12 -> "#{base} - All Creature Types"
      subs -> "#{base} - #{Enum.join(subs, " ")}"
    end
  end

  defp format_stats(obj) do
    cond do
      not is_nil(obj.power) and not is_nil(obj.toughness) ->
        " #{obj.power}/#{obj.toughness}"

      not is_nil(obj.loyalty) ->
        " loyalty=#{obj.loyalty}"

      not is_nil(obj.defense) ->
        " def=#{obj.defense}"

      true ->
        ""
    end
  end

  defp format_keywords(obj) do
    case Map.get(obj, :keywords, []) do
      [] -> ""
      kws -> " [" <> Enum.map_join(kws, ", ", &format_kw/1) <> "]"
    end
  end

  defp format_kw(k) when is_atom(k), do: Atom.to_string(k)
  defp format_kw({k, v}), do: "#{k} #{inspect(v)}"
  defp format_kw(other), do: inspect(other)

  defp format_flags(obj, on_bf?) do
    parts =
      []
      |> maybe_add(on_bf? and obj.tapped?, "TAPPED")
      |> maybe_add(on_bf? and Map.get(obj, :summoning_sick?, false), "sick")
      |> maybe_add(on_bf? and obj.damage_marked > 0, "dmg=#{obj.damage_marked}")
      |> maybe_add(map_size(obj.counters) > 0, "ctr=#{format_counters(obj.counters)}")
      |> maybe_add(not is_nil(obj.attached_to), "on=##{obj.attached_to}")

    if parts == [], do: "", else: " [" <> Enum.join(parts, ", ") <> "]"
  end

  defp format_counters(counters) do
    Enum.map_join(counters, ",", fn {k, v} -> "#{v}x#{k}" end)
  end

  defp maybe_add(list, true, item), do: list ++ [item]
  defp maybe_add(list, _, _item), do: list

  defp compact_abilities(obj) do
    obj
    |> Map.get(:abilities, [])
    |> Enum.map(& &1.text)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join(" / ")
    |> truncate(180)
  end

  defp suffix_text(""), do: ""
  defp suffix_text(text), do: " — #{text}"

  defp truncate(str, max_len) do
    if String.length(str) > max_len do
      String.slice(str, 0, max_len - 1) <> "…"
    else
      str
    end
  end
end
