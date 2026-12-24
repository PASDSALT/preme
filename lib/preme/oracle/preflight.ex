defmodule Preme.Oracle.Preflight do
  @moduledoc """
  Recursive pre-execution AST validator for oracle scenarios, invoked by
  `Preme.Oracle.Runner` before `Preme.Oracle.Setup.build/3`.

  Walks `seed`, `setup`, and every step (including `illegal` actions,
  `choices`, `choices.illegal`, and `expect`) to verify that all referenced
  cards and tokens compile and every scenario construct is supported by the
  oracle adapter.
  """

  alias Preme.CardStore
  alias Preme.Oracle.TokenIndex

  @players ~w(alice bob)
  @reserved_labels ~w(alice bob card token_of)
  @legal_colors ~w(white blue black red green)
  @step_names ~w(start pregame upkeep draw precombat_main beginning_of_combat declare_attackers
                 declare_blockers combat_damage end_of_combat postcombat_main end)
  @supported_player_counters ~w(poison energy)
  @printed_counter_kinds ~w(loyalty defense)
  @supported_setup_keys ~w(turn alice bob)
  @supported_turn_keys ~w(active step chooser)
  @supported_player_setup_keys ~w(life counters hand library graveyard exile battlefield filler)
  @supported_object_setup_keys ~w(card token_of token_name tapped sick counters count attached_to)
  @supported_cast_keys ~w(card mode targets divide kicked squad pay using x as with face extra convoke improvise delve)
  @supported_casts_entry_keys ~w(card mode targets divide kicked squad using x face extra convoke improvise delve pay)
  @supported_cast_using ~w(flashback retrace jump_start without_paying alternative bestow madness dash foretell plot morph megamorph disguise)
  @supported_cast_extra ~w(buyback)
  @supported_special_actions ~w(suspend foretell plot turn_face_up)
  @supported_special_keys ~w(card action using pay x)
  @supported_turn_face_up_using ~w(mana_cost morph megamorph disguise)
  @supported_cast_as ~w(artifact battle creature enchantment land planeswalker)
  @supported_activate_keys ~w(card line ability from mode targets divide mana pay x sacrifice tap)
  @supported_mana_choices ~w(W U B R G C)
  @supported_choice_keys ~w(damage discard sacrifice option casts scry surveil search may mode choose return color mana remove_counters pay_cost trigger_order trigger_targets creature_type card_name replacement_order new_targets keep attach piles opening_hand starting_player mulligans bottom library_order graveyard_order)
  @supported_option_choices ~w(conspire casualty offspring decline sacrifice pay discard lose_life pay_life exile reveal return put_counter top bottom face_up face_down)
  @supported_trigger_target_keys ~w(trigger from line for mode targets divide)
  @supported_player_expect_keys ~w(life counters mana_pool hand library graveyard exile battlefield emblems)
  @supported_zone_expect_keys ~w(count includes excludes top bottom tokens)
  @supported_object_expect_keys ~w(zone owner controller tapped counters power toughness damage
                                   has lacks lacks_ability attached_to types supertypes subtypes colors token
                                   name mana_value visible_to shown_to face_down phased_out)
  @supported_lacks_ability_keys ~w(line from ability)

  @doc """
  Validates a parsed `scenario` map against `store` and optional `token_index`.

  Returns:

    * `:ok` — all setup cards/tokens compile and all scenario constructs are
      supported;
    * `{:fail, reason}` — a referenced card, token, or basic land filler is
      unknown, invalid, resolves to a non-token layout, or fails to compile;
    * `{:blocked, reason}` — an unsupported or malformed scenario schema key
      or value is encountered.
  """
  @spec check(map(), CardStore.t(), TokenIndex.t() | nil) ::
          :ok | {:fail, String.t()} | {:blocked, String.t()}
  def check(scenario, %CardStore{} = store, token_index \\ nil) when is_map(scenario) do
    tidx = token_index || %{by_maker: %{}, token_meta: %{}}
    setup = scenario["setup"] || %{}
    steps = scenario["steps"] || []
    known_labels = collect_declared_labels(setup, steps)

    with :ok <- check_optional_seed(scenario),
         :ok <- check_setup(setup, store, tidx) do
      check_steps(steps, store, known_labels)
    end
  end

  defp check_optional_seed(scenario) do
    case Map.fetch(scenario, "seed") do
      :error -> :ok
      {:ok, n} when is_integer(n) -> :ok
      {:ok, other} -> {:blocked, "unsupported seed value: #{inspect(other)}"}
    end
  end

  # --- Setup ---

  defp check_setup(setup, store, tidx) do
    bad_keys = Map.keys(setup) -- @supported_setup_keys

    if bad_keys != [] do
      {:blocked, "unsupported setup key(s): #{Enum.join(bad_keys, ", ")}"}
    else
      with :ok <- check_turn(setup["turn"] || %{}),
           :ok <- check_pregame_battlefield(setup),
           :ok <- check_start_setup(setup) do
        check_players_setup(setup, store, tidx)
      end
    end
  end

  defp check_pregame_battlefield(setup) do
    if get_in(setup, ["turn", "step"]) == "pregame" and
         Enum.any?(@players, &non_empty_battlefield?(setup, &1)) do
      {:blocked, "pregame setup must have an empty battlefield"}
    else
      :ok
    end
  end

  defp check_start_setup(setup) do
    if get_in(setup, ["turn", "step"]) == "start" do
      check_start_players(setup)
    else
      :ok
    end
  end

  defp check_start_players(setup) do
    Enum.reduce_while(@players, :ok, fn player, :ok ->
      case check_start_player(setup[player] || %{}, player) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_start_player(ps, player) do
    cond do
      Map.has_key?(ps, "life") ->
        {:blocked, "start setup forbids life for #{player}"}

      Map.has_key?(ps, "counters") ->
        {:blocked, "start setup forbids counters for #{player}"}

      Enum.any?(~w(battlefield hand graveyard exile), &(Map.get(ps, &1) not in [nil, []])) ->
        {:blocked,
         "start setup requires empty battlefield, hand, graveyard, and exile for #{player}"}

      true ->
        :ok
    end
  end

  defp non_empty_battlefield?(setup, player) do
    match?([_ | _], get_in(setup, [player, "battlefield"]))
  end

  defp check_turn(turn) do
    bad_keys = Map.keys(turn) -- @supported_turn_keys
    step = turn["step"]

    cond do
      bad_keys != [] ->
        {:blocked, "unsupported turn key(s): #{Enum.join(bad_keys, ", ")}"}

      not (is_nil(step) or step in @step_names) ->
        {:blocked, "unsupported starting step: #{step}"}

      step == "start" ->
        check_start_turn(turn)

      Map.has_key?(turn, "chooser") ->
        {:blocked, "chooser is only allowed with step: start"}

      true ->
        :ok
    end
  end

  defp check_start_turn(turn) do
    cond do
      Map.has_key?(turn, "active") ->
        {:blocked, "start setup forbids turn.active"}

      turn["chooser"] not in @players ->
        {:blocked, "start setup requires turn.chooser to be alice or bob"}

      true ->
        :ok
    end
  end

  defp check_players_setup(setup, store, tidx) do
    Enum.reduce_while(@players, :ok, fn player, :ok ->
      ps = setup[player] || %{}

      case check_player_setup(ps, store, tidx) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_player_setup(ps, store, tidx) do
    bad_keys = Map.keys(ps) -- @supported_player_setup_keys

    if bad_keys != [] do
      {:blocked, "unsupported player setup key(s): #{Enum.join(bad_keys, ", ")}"}
    else
      with :ok <- check_optional_life(ps),
           :ok <- check_player_counters(ps["counters"] || %{}),
           :ok <- check_filler(Map.get(ps, "filler", 20), store),
           :ok <- check_zone_entries(ps["battlefield"] || [], store, tidx),
           :ok <- check_zone_entries(ps["hand"] || [], store, tidx),
           :ok <- check_zone_entries(ps["library"] || [], store, tidx),
           :ok <- check_zone_entries(ps["graveyard"] || [], store, tidx) do
        check_zone_entries(ps["exile"] || [], store, tidx)
      end
    end
  end

  defp check_optional_life(ps) do
    case Map.fetch(ps, "life") do
      :error -> :ok
      {:ok, n} when is_integer(n) -> :ok
      {:ok, other} -> {:blocked, "unsupported life value: #{inspect(other)}"}
    end
  end

  defp check_player_counters(counters) when is_map(counters) do
    Enum.reduce_while(counters, :ok, fn {kind, n}, :ok ->
      cond do
        to_string(kind) not in @supported_player_counters ->
          {:halt, {:blocked, "unsupported player counter: #{kind}"}}

        not (is_integer(n) and n > 0) ->
          {:halt, {:blocked, "unsupported player counter count for #{kind}: #{inspect(n)}"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp check_player_counters(other),
    do: {:blocked, "unsupported player counters value: #{inspect(other)}"}

  defp check_filler(0, _store), do: :ok

  defp check_filler(n, store) when is_integer(n) and n > 0 do
    case find_basic_land(store, "Plains") do
      {:ok, %{supported?: true}} -> :ok
      _ -> {:fail, "filler basic land Plains does not compile"}
    end
  end

  defp check_filler(other, _store), do: {:blocked, "unsupported filler value: #{inspect(other)}"}

  defp check_zone_entries(entries, store, tidx) when is_list(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check_entry(entry, store, tidx) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_entry(name, store, _tidx) when is_binary(name), do: check_card_supported(name, store)

  defp check_entry(%{"card" => _, "token_of" => _} = obj, _store, _tidx) do
    {:blocked, "setup entry cannot specify both card and token_of: #{inspect(obj)}"}
  end

  defp check_entry(%{"card" => _, "token_name" => _} = obj, _store, _tidx) do
    {:blocked, "setup entry cannot specify token_name with card: #{inspect(obj)}"}
  end

  defp check_entry(%{"token_of" => maker} = obj, store, tidx) do
    with :ok <- check_token_supported(maker, obj["token_name"], store, tidx) do
      check_object_setup_opts(obj)
    end
  end

  defp check_entry(%{"card" => name} = obj, store, _tidx) do
    with :ok <- check_card_supported(name, store) do
      check_object_setup_opts(obj)
    end
  end

  defp check_entry(map, store, tidx) when is_map(map) and map_size(map) == 1 do
    [{label, val}] = Map.to_list(map)

    if label in @reserved_labels do
      {:blocked, "reserved label cannot be used in setup: #{label}"}
    else
      check_entry(val, store, tidx)
    end
  end

  defp check_entry(other, _store, _tidx),
    do: {:blocked, "unsupported setup entry: #{inspect(other)}"}

  defp check_token_supported(maker, _token_name, _store, _tidx) when not is_binary(maker) do
    {:fail, "invalid non-string token_of: #{inspect(maker)}"}
  end

  defp check_token_supported(maker, token_name, _store, _tidx)
       when not (is_nil(token_name) or is_binary(token_name)) do
    {:fail, "invalid non-string token_name for #{maker}: #{inspect(token_name)}"}
  end

  defp check_token_supported(maker, token_name, store, tidx) do
    case TokenIndex.resolve(tidx, store, maker, token_name) do
      {:ok, %{layout: "emblem", name: name}} ->
        {:fail, "token_of #{maker} resolves to emblem #{name}, not a token (CR 114)"}

      {:ok, %{layout: layout, name: name}} when layout != "token" ->
        {:fail, "token_of #{maker} resolves to non-token layout #{inspect(layout)} (#{name})"}

      {:ok, %{supported?: true}} ->
        :ok

      {:ok, defn} ->
        {:fail,
         "token of #{maker} does not compile: #{defn.name} (#{inspect(defn.unsupported_reason)})"}

      {:error, reason} ->
        {:fail, "cannot resolve token_of #{maker}: #{inspect(reason)}"}
    end
  end

  defp check_object_setup_opts(obj) do
    with :ok <- check_known_keys(obj, @supported_object_setup_keys, "setup option"),
         :ok <- check_optional_boolean(obj, "tapped", "tapped value"),
         :ok <- check_optional_boolean(obj, "sick", "sick value"),
         :ok <- check_optional_string(obj, "attached_to", "attached_to value"),
         :ok <- check_optional_positive_int(obj, "count", "count value") do
      if Map.has_key?(obj, "counters"), do: check_permanent_counters(obj["counters"]), else: :ok
    end
  end

  defp check_optional_boolean(map, key, label) do
    case Map.fetch(map, key) do
      :error -> :ok
      {:ok, v} when is_boolean(v) -> :ok
      {:ok, other} -> {:blocked, "unsupported #{label}: #{inspect(other)}"}
    end
  end

  defp check_permanent_counters(counters) when is_map(counters) do
    Enum.reduce_while(counters, :ok, fn {kind, n}, :ok ->
      kind_str = to_string(kind)
      # CR 306.5b, 310.4b: a permanent enters with these, so a setup may also say that they are
      # gone. `Setup` refuses 0 on a permanent of another type.
      printed? = kind_str in @printed_counter_kinds
      valid_count? = is_integer(n) and (n > 0 or (n == 0 and printed?))

      cond do
        not printed? and not Preme.Characteristics.valid_permanent_counter_kind?(kind_str) ->
          {:halt, {:blocked, "unsupported permanent counter: #{kind}"}}

        not valid_count? ->
          {:halt, {:blocked, "unsupported permanent counter count for #{kind}: #{inspect(n)}"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp check_permanent_counters(other),
    do: {:blocked, "unsupported permanent counters value: #{inspect(other)}"}

  defp check_card_supported(name, _store) when not is_binary(name) do
    {:fail, "invalid non-string card: #{inspect(name)}"}
  end

  defp check_card_supported(name, store) do
    case CardStore.fetch_by_name(store, name) do
      {:ok, %{supported?: true}} ->
        :ok

      {:ok, defn} ->
        {:fail, "card does not compile: #{name} (#{inspect(defn.unsupported_reason)})"}

      {:error, _} ->
        check_non_normal_or_unknown_card(name, store)
    end
  end

  defp check_non_normal_or_unknown_card(name, %CardStore{by_oracle_id: by_id}) do
    case Enum.find(Map.values(by_id), &(&1.name == name and &1.layout not in ["token", "emblem"])) do
      %{unsupported_reason: reason} ->
        {:fail, "card does not compile: #{name} (#{inspect(reason)})"}

      nil ->
        {:fail, "unknown card in setup: #{name}"}
    end
  end

  # --- Steps ---

  defp check_steps(steps, store, known_labels) when is_list(steps) do
    Enum.reduce_while(steps, :ok, fn step, :ok ->
      case check_step(step, store, known_labels) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_step(step, store, known_labels) when is_map(step) do
    actions = Map.keys(step) -- ["choices", "asked"]

    case actions do
      ["expect"] ->
        with :ok <- check_expect(step["expect"], store, known_labels),
             :ok <- check_choices(step["choices"]) do
          check_asked(step["asked"], step["choices"])
        end

      [action] ->
        with :ok <- check_action(action, step[action], store),
             :ok <- check_choices(step["choices"]) do
          check_asked(step["asked"], step["choices"])
        end

      _ ->
        {:blocked, "unsupported step shape: #{inspect(step)}"}
    end
  end

  defp check_asked(nil, _choices), do: :ok

  defp check_asked(asked, choices) do
    cond do
      not (is_list(asked) and Enum.sort(asked) == @players) ->
        {:blocked, "unsupported asked value: #{inspect(asked)}"}

      not (is_map(choices) and
               Enum.all?(@players, &(is_map(choices[&1]) and map_size(choices[&1]) > 0))) ->
        {:blocked, "asked requires choices for both players"}

      true ->
        :ok
    end
  end

  defp check_action("illegal", inner, store) when is_map(inner) and map_size(inner) == 1 do
    [{action, val}] = Map.to_list(inner)

    if action in ["expect", "illegal"] do
      {:blocked, "unsupported illegal inner action: #{action}"}
    else
      check_action(action, val, store)
    end
  end

  defp check_action("cast", spec, _store) when is_map(spec),
    do: check_cast_spec(spec, "cast", false)

  defp check_action("activate", spec, _store) when is_map(spec) do
    with :ok <- check_known_keys(spec, @supported_activate_keys, "activate"),
         :ok <- check_positive_int(spec["line"], "activate line"),
         :ok <- check_optional_positive_int(spec, "ability", "activate.ability"),
         :ok <- check_optional_mode(spec, "activate.mode value"),
         :ok <- check_optional_mana(spec),
         :ok <- check_optional_non_neg_int(spec, "x", "activate.x"),
         :ok <- check_optional_string_list(spec, "sacrifice", "activate.sacrifice"),
         :ok <- check_optional_string_list(spec, "tap", "activate.tap"),
         :ok <- check_optional_divide(spec, "activate.divide"),
         :ok <- check_optional_targets_for_mode(spec["targets"], spec["mode"], "activate.targets") do
      check_optional_pay(spec)
    end
  end

  defp check_action("play_land", label, _store) when is_binary(label), do: :ok

  defp check_action("play_land", map, _store) when is_map(map) do
    with :ok <- check_known_keys(map, ~w(card face), "play_land"),
         :ok <- check_required_string(map, "card", "play_land.card") do
      check_optional_face(map, "play_land.face", false)
    end
  end

  defp check_action("special", spec, _store) when is_map(spec) do
    with :ok <- check_known_keys(spec, @supported_special_keys, "special"),
         :ok <- check_required_string(spec, "card", "special.card"),
         :ok <- check_required_in(spec, "action", @supported_special_actions, "special.action"),
         :ok <- check_special_using(spec),
         :ok <- check_optional_non_neg_int(spec, "x", "special.x") do
      check_optional_pay(spec)
    end
  end

  defp check_action("attack", list, _store) when is_list(list), do: :ok

  defp check_action("attack", map, _store) when is_map(map) do
    bad_target = Enum.find(Map.values(map), &(not is_binary(&1)))

    if bad_target do
      {:blocked, "unsupported attack target: #{inspect(bad_target)}"}
    else
      :ok
    end
  end

  defp check_action("block", map, _store) when is_map(map) do
    valid? =
      Enum.all?(map, fn
        {k, v} when is_binary(k) and is_binary(v) -> true
        {k, v} when is_binary(k) and is_list(v) -> Enum.all?(v, &is_binary/1)
        _ -> false
      end)

    if valid?, do: :ok, else: {:blocked, "unsupported block value: #{inspect(map)}"}
  end

  defp check_action("pass", p, _store) when p in @players, do: :ok
  defp check_action("concede", p, _store) when p in @players, do: :ok

  defp check_action("pass_until", pt, _store)
       when pt == "stack_empty" or (pt in @step_names and pt not in ["pregame", "start"]),
       do: :ok

  defp check_action(action, _val, _store), do: {:blocked, "unsupported action: #{action}"}

  defp check_cast_spec(spec, where, illegal?) when is_map(spec) do
    allowed_keys =
      if where == "casts", do: @supported_casts_entry_keys, else: @supported_cast_keys

    with :ok <- check_known_keys(spec, allowed_keys, where),
         :ok <- check_required_string(spec, "card", "#{where}.card"),
         :ok <- check_cast_using(spec, where, illegal?),
         :ok <- check_optional_face(spec, "#{where}.face", true),
         :ok <- check_optional_extra(spec, "#{where}.extra"),
         :ok <- check_optional_string_list(spec, "convoke", "#{where}.convoke"),
         :ok <- check_optional_string_list(spec, "improvise", "#{where}.improvise"),
         :ok <- check_optional_string_list(spec, "delve", "#{where}.delve"),
         :ok <- check_optional_in(spec, "as", @supported_cast_as, "#{where}.as value"),
         :ok <- check_optional_string(spec, "with", "#{where}.with value"),
         :ok <- check_optional_non_neg_int(spec, "x", "#{where}.x"),
         :ok <- check_optional_non_neg_int(spec, "squad", "#{where}.squad"),
         :ok <- check_optional_kicked(spec, where),
         :ok <- check_optional_mode(spec, "#{where}.mode value"),
         :ok <- check_optional_divide(spec, "#{where}.divide"),
         :ok <-
           check_optional_targets_for_cast(
             spec["targets"],
             spec["mode"],
             spec["face"],
             "#{where}.targets"
           ) do
      check_optional_pay(spec)
    end
  end

  defp check_cast_spec(other, where, _illegal?),
    do: {:blocked, "unsupported #{where} value: #{inspect(other)}"}

  defp check_known_keys(spec, allowed_keys, label) do
    case Map.keys(spec) -- allowed_keys do
      [] -> :ok
      unknown -> {:blocked, "unsupported #{label} key(s): #{Enum.join(unknown, ", ")}"}
    end
  end

  defp check_positive_int(val, _label) when is_integer(val) and val >= 1, do: :ok
  defp check_positive_int(val, label), do: {:blocked, "unsupported #{label}: #{inspect(val)}"}

  defp check_required_string(spec, key, label) do
    if is_binary(spec[key]),
      do: :ok,
      else: {:blocked, "unsupported #{label} value: #{inspect(spec[key])}"}
  end

  defp check_optional_string(spec, key, label) do
    case Map.fetch(spec, key) do
      {:ok, val} when not is_binary(val) -> {:blocked, "unsupported #{label}: #{inspect(val)}"}
      _ -> :ok
    end
  end

  defp check_optional_mana(%{"mana" => list}) when is_list(list) and list != [] do
    if Enum.all?(list, &(&1 in @supported_mana_choices)),
      do: :ok,
      else: {:blocked, "unsupported activate mana: #{inspect(list)}"}
  end

  defp check_optional_mana(spec),
    do: check_optional_in(spec, "mana", @supported_mana_choices, "activate mana")

  defp check_optional_in(spec, key, allowed, label) do
    case Map.fetch(spec, key) do
      {:ok, val} ->
        if val in allowed, do: :ok, else: {:blocked, "unsupported #{label}: #{inspect(val)}"}

      :error ->
        :ok
    end
  end

  defp check_optional_non_neg_int(spec, key, label) do
    case Map.fetch(spec, key) do
      {:ok, val} when not (is_integer(val) and val >= 0) ->
        {:blocked, "unsupported #{label} value: #{inspect(val)}"}

      _ ->
        :ok
    end
  end

  defp check_optional_string_list(spec, key, label) do
    case Map.fetch(spec, key) do
      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: :ok,
          else: {:blocked, "unsupported #{label} value: #{inspect(list)}"}

      {:ok, other} ->
        {:blocked, "unsupported #{label} value: #{inspect(other)}"}

      :error ->
        :ok
    end
  end

  defp check_optional_divide(spec, label) do
    case Map.fetch(spec, "divide") do
      {:ok, val} ->
        if valid_divide_map?(val),
          do: :ok,
          else: {:blocked, "unsupported #{label} value: #{inspect(val)}"}

      :error ->
        :ok
    end
  end

  defp check_optional_pay(spec) do
    case Map.fetch(spec, "pay") do
      {:ok, pay} -> check_pay_list(pay)
      :error -> :ok
    end
  end

  defp check_cast_using(spec, where, _illegal?) do
    case Map.fetch(spec, "using") do
      :error ->
        :ok

      {:ok, val} ->
        if val in @supported_cast_using,
          do: :ok,
          else: {:blocked, "unsupported #{where}.using value: #{inspect(val)}"}
    end
  end

  defp check_required_in(spec, key, allowed, label) do
    case Map.fetch(spec, key) do
      {:ok, val} ->
        if val in allowed, do: :ok, else: {:blocked, "unsupported #{label}: #{inspect(val)}"}

      :error ->
        {:blocked, "missing required #{label}"}
    end
  end

  defp check_optional_face(spec, label, allow_fuse?) do
    case Map.fetch(spec, "face") do
      :error -> :ok
      {:ok, f} when f in [1, 2] -> :ok
      {:ok, [1, 2]} when allow_fuse? -> :ok
      {:ok, other} -> {:blocked, "unsupported #{label} value: #{inspect(other)}"}
    end
  end

  defp check_optional_extra(spec, label) do
    case Map.fetch(spec, "extra") do
      :error ->
        :ok

      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &(&1 in @supported_cast_extra)),
          do: :ok,
          else: {:blocked, "unsupported #{label} value: #{inspect(list)}"}

      {:ok, other} ->
        {:blocked, "unsupported #{label} value: #{inspect(other)}"}
    end
  end

  defp check_optional_targets_for_cast(targets, _mode, [1, 2], where) when is_list(targets) do
    if length(targets) == 2 and Enum.all?(targets, &is_list/1) do
      check_nested_target_lists(targets, where)
    else
      {:blocked, "unsupported fuse #{where} value: #{inspect(targets)}"}
    end
  end

  defp check_optional_targets_for_cast(targets, mode, _face, where) do
    check_optional_targets_for_mode(targets, mode, where)
  end

  defp check_optional_kicked(spec, where) do
    case Map.fetch(spec, "kicked") do
      {:ok, val} when not (is_boolean(val) or is_integer(val)) ->
        {:blocked, "unsupported #{where}.kicked value: #{inspect(val)}"}

      _ ->
        :ok
    end
  end

  defp check_optional_mode(spec, label) do
    case Map.fetch(spec, "mode") do
      {:ok, val} ->
        if valid_mode_choice?(val),
          do: :ok,
          else: {:blocked, "unsupported #{label}: #{inspect(val)}"}

      :error ->
        :ok
    end
  end

  defp valid_divide_map?(map) when is_map(map) do
    Enum.all?(map, fn {k, v} -> is_binary(k) and is_integer(v) end)
  end

  defp valid_divide_map?(_), do: false

  defp check_pay_list(list) when is_list(list) do
    Enum.reduce_while(list, :ok, fn
      item, :ok when is_binary(item) ->
        {:cont, :ok}

      %{"ability" => lbl, "line" => line} = m, :ok
      when is_binary(lbl) and is_integer(line) and line >= 1 and map_size(m) == 2 ->
        {:cont, :ok}

      other, :ok ->
        {:halt, {:blocked, "unsupported pay entry: #{inspect(other)}"}}
    end)
  end

  defp check_pay_list(other), do: {:blocked, "unsupported pay value: #{inspect(other)}"}

  # --- Choices ---

  defp check_choices(nil), do: :ok

  defp check_choices(choices) when is_map(choices) do
    Enum.reduce_while(choices, :ok, fn {player, pchoices}, :ok ->
      case check_player_choices_entry(player, pchoices) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_player_choices_entry(player, pchoices) when player in @players,
    do: check_player_choices(pchoices)

  defp check_player_choices_entry(player, _pchoices),
    do: {:blocked, "unsupported player in choices: #{inspect(player)}"}

  defp check_player_choices(pchoices) when is_map(pchoices) do
    legal_map = Map.delete(pchoices, "illegal")
    bad_legal = Map.keys(legal_map) -- @supported_choice_keys

    if bad_legal != [] do
      {:blocked, "unsupported choice key(s): #{Enum.join(bad_legal, ", ")}"}
    else
      with :ok <- check_choice_values(legal_map, false) do
        check_illegal_choices(pchoices["illegal"])
      end
    end
  end

  defp check_player_choices(other),
    do: {:blocked, "unsupported player choices value: #{inspect(other)}"}

  defp check_illegal_choices(nil), do: :ok

  defp check_illegal_choices(ill) when is_map(ill) do
    bad_ill = Map.keys(ill) -- @supported_choice_keys

    if bad_ill != [] do
      {:blocked, "unsupported choices.illegal key(s): #{Enum.join(bad_ill, ", ")}"}
    else
      check_choice_values(ill, true)
    end
  end

  defp check_illegal_choices(other),
    do: {:blocked, "unsupported choices.illegal value: #{inspect(other)}"}

  defp check_choice_values(choice_map, illegal?) when is_map(choice_map) do
    Enum.reduce_while(choice_map, :ok, fn {k, v}, :ok ->
      case check_single_choice_value(k, v, illegal?) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_single_choice_value("color", str, true) when is_binary(str) and byte_size(str) > 0,
    do: :ok

  defp check_single_choice_value("color", str, false) when str in @legal_colors, do: :ok

  defp check_single_choice_value("color", other, _illegal?),
    do: {:blocked, "unsupported color choice value: #{inspect(other)}"}

  defp check_single_choice_value("mana", str, _illegal?) when str in @supported_mana_choices,
    do: :ok

  defp check_single_choice_value("mana", list, _illegal?) when is_list(list) and list != [] do
    if Enum.all?(list, &(&1 in @supported_mana_choices)),
      do: :ok,
      else: {:blocked, "unsupported mana choice value: #{inspect(list)}"}
  end

  defp check_single_choice_value("mana", other, _illegal?),
    do: {:blocked, "unsupported mana choice value: #{inspect(other)}"}

  defp check_single_choice_value("choose", %{"each" => lists} = val, false)
       when is_list(lists) and lists != [] and map_size(val) == 1 do
    Enum.reduce_while(lists, :ok, fn entry, :ok ->
      case check_choose_list(entry) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_single_choice_value("choose", %{"each" => _} = val, true),
    do: {:blocked, "unsupported illegal choose choice value: #{inspect(val)}"}

  defp check_single_choice_value("choose", val, _illegal?), do: check_choose_list(val)

  defp check_single_choice_value("casts", entries, illegal?) when is_list(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check_cast_spec(entry, "casts", illegal?) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_single_choice_value("casts", other, _illegal?),
    do: {:blocked, "unsupported casts choice value: #{inspect(other)}"}

  defp check_single_choice_value("starting_player", _val, true),
    do: {:blocked, "starting_player has no illegal form"}

  defp check_single_choice_value("starting_player", player, false) when player in @players,
    do: :ok

  defp check_single_choice_value("starting_player", other, false),
    do: {:blocked, "unsupported starting_player choice value: #{inspect(other)}"}

  defp check_single_choice_value("mulligans", _val, true),
    do: {:blocked, "mulligans has no illegal form"}

  defp check_single_choice_value("mulligans", n, false)
       when is_integer(n) and n >= 0 and n <= 7,
       do: :ok

  defp check_single_choice_value("mulligans", other, false),
    do: {:blocked, "unsupported mulligans choice value: #{inspect(other)}"}

  defp check_single_choice_value("bottom", rounds, illegal?) when is_list(rounds) do
    Enum.reduce_while(rounds, :ok, fn round, :ok ->
      case check_bottom_round(round, illegal?) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_single_choice_value("bottom", other, _illegal?),
    do: {:blocked, "unsupported bottom choice value: #{inspect(other)}"}

  defp check_single_choice_value("may", b, _illegal?) when is_boolean(b), do: :ok

  defp check_single_choice_value("may", list, false) when is_list(list) and list != [] do
    if Enum.all?(list, &is_boolean/1),
      do: :ok,
      else: {:blocked, "unsupported may choice value: #{inspect(list)}"}
  end

  defp check_single_choice_value("may", other, _illegal?),
    do: {:blocked, "unsupported may choice value: #{inspect(other)}"}

  defp check_single_choice_value("new_targets", "keep", _illegal?), do: :ok

  defp check_single_choice_value("new_targets", list, _illegal?) when is_list(list),
    do: check_new_targets_list(list)

  defp check_single_choice_value("new_targets", %{"each" => list} = m, false)
       when is_list(list) and list != [] and map_size(m) == 1 do
    Enum.reduce_while(list, :ok, fn
      "keep", :ok ->
        {:cont, :ok}

      inner, :ok when is_list(inner) ->
        case check_new_targets_list(inner) do
          :ok -> {:cont, :ok}
          {:blocked, _} = b -> {:halt, b}
        end

      other, :ok ->
        {:halt, {:blocked, "unsupported new_targets.each entry: #{inspect(other)}"}}
    end)
  end

  defp check_single_choice_value("new_targets", other, _illegal?),
    do: {:blocked, "unsupported new_targets choice value: #{inspect(other)}"}

  # `scry` and `surveil` hold either one answer or `%{"each" => [...]}` with at
  # least two entries (one per scry/surveil in resolution order, reserved for
  # resolutions that look more than once), rejecting zero- or one-entry `each`
  # lists and disallowing `each` inside `choices.illegal`.
  defp check_single_choice_value("scry", val, illegal?),
    do: check_look_choice(val, ["top", "bottom"], "scry", illegal?)

  defp check_single_choice_value("surveil", val, illegal?),
    do: check_look_choice(val, ["top", "graveyard"], "surveil", illegal?)

  defp check_single_choice_value("replacement_order", %{"each" => _} = val, true),
    do: {:blocked, "unsupported illegal replacement_order choice value: #{inspect(val)}"}

  defp check_single_choice_value("replacement_order", %{"each" => lists} = val, false)
       when is_list(lists) and length(lists) >= 2 and map_size(val) == 1 do
    Enum.reduce_while(lists, :ok, fn entry, :ok ->
      case check_replacement_order_list(entry) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_single_choice_value("replacement_order", val, _illegal?),
    do: check_replacement_order_list(val)

  defp check_single_choice_value(key, val, _illegal?), do: check_single_choice_value(key, val)

  defp check_replacement_order_list(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported replacement_order choice entry: #{inspect(list)}"}
  end

  defp check_replacement_order_list(other),
    do: {:blocked, "unsupported replacement_order choice value: #{inspect(other)}"}

  defp check_bottom_round(nil, true), do: :ok

  defp check_bottom_round(list, _illegal?) when is_list(list),
    do: check_match_or_label_list(list, "bottom")

  defp check_bottom_round(other, _illegal?),
    do: {:blocked, "unsupported bottom round: #{inspect(other)}"}

  defp check_match_or_label_list(list, key_name) do
    Enum.reduce_while(list, :ok, fn
      lbl, :ok when is_binary(lbl) ->
        {:cont, :ok}

      %{"match" => matcher} = entry, :ok when is_map(matcher) and map_size(entry) == 1 ->
        case check_object_expect_spec(matcher) do
          :ok -> {:cont, :ok}
          {:blocked, _} = b -> {:halt, b}
        end

      other, :ok ->
        {:halt, {:blocked, "unsupported #{key_name} choice entry: #{inspect(other)}"}}
    end)
  end

  # A `trigger_order` map entry may carry `trigger`, `from`, `line`, and `for`
  # (the object named by the trigger event); any other key is rejected.
  @trigger_order_entry_keys ["trigger", "from", "line", "for"]

  defp check_trigger_order_entry(entry) do
    with :ok <- reject_unknown_trigger_order_keys(entry),
         :ok <- check_optional_trigger_order_key(entry, "from", &is_binary/1),
         :ok <- check_optional_trigger_order_key(entry, "line", &valid_trigger_order_line?/1) do
      check_optional_trigger_order_key(entry, "for", &is_binary/1)
    end
  end

  defp reject_unknown_trigger_order_keys(entry) do
    case Map.keys(entry) -- @trigger_order_entry_keys do
      [] ->
        :ok

      bad_keys ->
        {:blocked, "unsupported trigger_order entry key(s): #{Enum.join(bad_keys, ", ")}"}
    end
  end

  defp check_optional_trigger_order_key(entry, key, valid?),
    do: check_optional_choice_key(entry, key, "trigger_order", valid?)

  defp valid_trigger_order_line?(line), do: is_integer(line) and line >= 1

  defp check_optional_choice_key(entry, key, field_name, valid?) do
    case Map.fetch(entry, key) do
      :error ->
        :ok

      {:ok, val} ->
        if valid?.(val),
          do: :ok,
          else: {:blocked, "unsupported #{field_name}.#{key}: #{inspect(val)}"}
    end
  end

  defp check_single_choice_value("piles", piles_map) when is_map(piles_map) do
    bad_keys = Map.keys(piles_map) -- ["face_down", "face_up"]
    missing_keys = ["face_down", "face_up"] -- Map.keys(piles_map)

    cond do
      bad_keys != [] ->
        {:blocked, "unsupported piles choice key(s): #{Enum.join(bad_keys, ", ")}"}

      missing_keys != [] ->
        {:blocked, "missing piles choice key(s): #{Enum.join(missing_keys, ", ")}"}

      not Enum.all?(Map.values(piles_map), fn v -> is_list(v) and Enum.all?(v, &is_binary/1) end) ->
        {:blocked, "unsupported piles choice value: #{inspect(piles_map)}"}

      true ->
        :ok
    end
  end

  defp check_single_choice_value("piles", other),
    do: {:blocked, "unsupported piles choice value: #{inspect(other)}"}

  defp check_single_choice_value("opening_hand", list) when is_list(list) do
    check_match_or_label_list(list, "opening_hand")
  end

  defp check_single_choice_value("opening_hand", other),
    do: {:blocked, "unsupported opening_hand choice value: #{inspect(other)}"}

  defp check_single_choice_value("search", list) when is_list(list), do: :ok

  defp check_single_choice_value("search", other),
    do: {:blocked, "unsupported search choice value: #{inspect(other)}"}

  defp check_single_choice_value("mode", val) do
    if valid_mode_choice?(val),
      do: :ok,
      else: {:blocked, "unsupported mode choice value: #{inspect(val)}"}
  end

  defp check_single_choice_value("pay_cost", b) when is_boolean(b), do: :ok
  defp check_single_choice_value("pay_cost", n) when is_integer(n) and n >= 0, do: :ok

  defp check_single_choice_value("pay_cost", other),
    do: {:blocked, "unsupported pay_cost choice value: #{inspect(other)}"}

  defp check_single_choice_value("sacrifice", list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported sacrifice choice entry: #{inspect(list)}"}
  end

  defp check_single_choice_value("sacrifice", other),
    do: {:blocked, "unsupported sacrifice choice value: #{inspect(other)}"}

  defp check_single_choice_value("return", list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported return choice entry: #{inspect(list)}"}
  end

  defp check_single_choice_value("return", other),
    do: {:blocked, "unsupported return choice value: #{inspect(other)}"}

  # CR 201.4: Allow any non-empty string for `card_name` so `choices.illegal.card_name`
  # (a token's name, or a name outside the card reference) reaches the engine for validation.
  defp check_single_choice_value("card_name", str) when is_binary(str) and byte_size(str) > 0,
    do: :ok

  defp check_single_choice_value("card_name", other),
    do: {:blocked, "unsupported card_name choice value: #{inspect(other)}"}

  defp check_single_choice_value("remove_counters", map) when is_map(map) do
    valid? =
      Enum.all?(map, fn
        {lbl, kinds} when is_binary(lbl) and is_map(kinds) ->
          Enum.all?(kinds, fn {k, n} -> is_binary(k) and is_integer(n) and n >= 0 end)

        _ ->
          false
      end)

    if valid?,
      do: :ok,
      else: {:blocked, "unsupported remove_counters choice value: #{inspect(map)}"}
  end

  defp check_single_choice_value("remove_counters", other),
    do: {:blocked, "unsupported remove_counters choice value: #{inspect(other)}"}

  defp check_single_choice_value("option", val) when val in @supported_option_choices, do: :ok

  defp check_single_choice_value("option", other),
    do: {:blocked, "unsupported option choice value: #{inspect(other)}"}

  # `graveyard_order` is a flat list of labels, top first (CR 404.3). Empty or
  # single-entry lists are accepted here so strictness checks fail loudly in
  # execution rather than blocking at preflight.
  defp check_single_choice_value("graveyard_order", list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported graveyard_order choice value: #{inspect(list)}"}
  end

  defp check_single_choice_value("graveyard_order", other),
    do: {:blocked, "unsupported graveyard_order choice value: #{inspect(other)}"}

  defp check_single_choice_value("library_order", list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported library_order choice value: #{inspect(list)}"}
  end

  defp check_single_choice_value("library_order", map) when is_map(map) do
    valid? =
      map_size(map) > 0 and
        Enum.all?(map, fn {k, v} ->
          k in ["top", "bottom"] and is_list(v) and Enum.all?(v, &is_binary/1)
        end)

    if valid?,
      do: :ok,
      else: {:blocked, "unsupported library_order choice value: #{inspect(map)}"}
  end

  defp check_single_choice_value("library_order", other),
    do: {:blocked, "unsupported library_order choice value: #{inspect(other)}"}

  defp check_single_choice_value("keep", map) when is_map(map) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do: :ok,
      else: {:blocked, "unsupported keep choice value: #{inspect(map)}"}
  end

  defp check_single_choice_value("keep", other),
    do: {:blocked, "unsupported keep choice value: #{inspect(other)}"}

  defp check_single_choice_value("attach", map) when is_map(map) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do: :ok,
      else: {:blocked, "unsupported attach choice value: #{inspect(map)}"}
  end

  defp check_single_choice_value("attach", other),
    do: {:blocked, "unsupported attach choice value: #{inspect(other)}"}

  defp check_single_choice_value("trigger_order", entries) when is_list(entries) do
    Enum.reduce_while(entries, :ok, fn
      lbl, :ok when is_binary(lbl) ->
        {:cont, :ok}

      %{"trigger" => lbl} = entry, :ok when is_binary(lbl) ->
        case check_trigger_order_entry(entry) do
          :ok -> {:cont, :ok}
          {:blocked, _} = b -> {:halt, b}
        end

      other, :ok ->
        {:halt, {:blocked, "unsupported trigger_order entry: #{inspect(other)}"}}
    end)
  end

  defp check_single_choice_value("trigger_order", other),
    do: {:blocked, "unsupported trigger_order value: #{inspect(other)}"}

  defp check_single_choice_value("trigger_targets", entries) when is_list(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check_trigger_target_entry(entry) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_single_choice_value("trigger_targets", other),
    do: {:blocked, "unsupported trigger_targets value: #{inspect(other)}"}

  defp check_single_choice_value("damage", map) when is_map(map) do
    valid? =
      Enum.all?(map, fn
        {atk, splits} when is_binary(atk) and is_map(splits) ->
          Enum.all?(splits, fn {rec, amt} -> is_binary(rec) and is_integer(amt) and amt >= 0 end)

        _ ->
          false
      end)

    if valid?,
      do: :ok,
      else: {:blocked, "unsupported damage choice value: #{inspect(map)}"}
  end

  defp check_single_choice_value("damage", other),
    do: {:blocked, "unsupported damage choice value: #{inspect(other)}"}

  defp check_single_choice_value("discard", list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported discard choice entry: #{inspect(list)}"}
  end

  defp check_single_choice_value("discard", other),
    do: {:blocked, "unsupported discard choice value: #{inspect(other)}"}

  defp check_single_choice_value("creature_type", str) when is_binary(str) and byte_size(str) > 0,
    do: :ok

  defp check_single_choice_value("creature_type", other),
    do: {:blocked, "unsupported creature_type choice value: #{inspect(other)}"}

  defp check_single_choice_value(other_key, _val),
    do: {:blocked, "unsupported choice key: #{inspect(other_key)}"}

  defp check_trigger_target_entry(entry) when is_map(entry) do
    with :ok <- check_known_keys(entry, @supported_trigger_target_keys, "trigger_targets entry"),
         :ok <- check_required_trigger_label(entry),
         :ok <- check_optional_string(entry, "from", "trigger_targets.from"),
         :ok <- check_optional_string(entry, "for", "trigger_targets.for"),
         :ok <- check_optional_positive_int(entry, "line", "trigger_targets.line"),
         :ok <- check_optional_mode(entry, "trigger_targets.mode"),
         :ok <- check_optional_divide(entry, "trigger_targets.divide"),
         :ok <- check_trigger_entry_has_payload(entry) do
      check_optional_targets_for_mode(entry["targets"], entry["mode"], "trigger_targets.targets")
    end
  end

  defp check_trigger_target_entry(other),
    do: {:blocked, "unsupported trigger_targets entry: #{inspect(other)}"}

  defp check_required_trigger_label(%{"trigger" => lbl}) when is_binary(lbl), do: :ok

  defp check_required_trigger_label(entry),
    do: {:blocked, "unsupported trigger_targets.trigger: #{inspect(entry["trigger"])}"}

  defp check_optional_positive_int(entry, key, label) do
    case Map.fetch(entry, key) do
      {:ok, val} -> check_positive_int(val, label)
      :error -> :ok
    end
  end

  defp check_trigger_entry_has_payload(entry) do
    if Map.has_key?(entry, "targets") or Map.has_key?(entry, "mode"),
      do: :ok,
      else:
        {:blocked, "unsupported trigger_targets entry without targets or mode: #{inspect(entry)}"}
  end

  defp valid_mode_choice?(m) when is_integer(m) and m >= 1, do: true

  defp valid_mode_choice?(list) when is_list(list) and list != [] do
    Enum.all?(list, &(is_integer(&1) and &1 >= 1))
  end

  defp valid_mode_choice?(_), do: false

  defp check_optional_targets_for_mode(nil, _mode, _where), do: :ok

  defp check_optional_targets_for_mode(targets, mode, where) when is_list(mode) do
    cond do
      not is_list(targets) ->
        {:blocked, "unsupported #{where} value: #{inspect(targets)}"}

      length(targets) != length(mode) ->
        {:blocked,
         "unsupported #{where} length #{length(targets)} does not match mode list length #{length(mode)}"}

      true ->
        check_nested_target_lists(targets, where)
    end
  end

  defp check_optional_targets_for_mode(targets, _mode, where),
    do: check_optional_target_list(targets, where)

  defp check_new_targets_list([]), do: :ok

  defp check_new_targets_list(list) when is_list(list) do
    if Enum.any?(list, &is_list/1) do
      check_nested_target_lists(list, "new_targets")
    else
      check_optional_target_list(list, "new_targets")
    end
  end

  defp check_nested_target_lists(lists, where) do
    Enum.reduce_while(lists, :ok, fn
      inner, :ok when is_list(inner) ->
        case check_optional_target_list(inner, where) do
          :ok -> {:cont, :ok}
          {:blocked, _} = b -> {:halt, b}
        end

      bad, :ok ->
        {:halt, {:blocked, "unsupported mode target list in #{where}: #{inspect(bad)}"}}
    end)
  end

  defp check_optional_target_list(list, where) when is_list(list) do
    case Enum.find(list, &(not valid_target_entry?(&1))) do
      nil -> :ok
      bad -> {:blocked, "unsupported target in #{where}: #{inspect(bad)}"}
    end
  end

  defp check_optional_target_list(other, where),
    do: {:blocked, "unsupported #{where} value: #{inspect(other)}"}

  defp valid_target_entry?(lbl) when is_binary(lbl), do: true

  defp valid_target_entry?(%{"ability" => lbl, "line" => line} = m)
       when is_binary(lbl) and is_integer(line) and line >= 1 and map_size(m) == 2,
       do: true

  defp valid_target_entry?(%{"ability" => lbl, "from" => from_lbl, "line" => line} = m)
       when is_binary(lbl) and is_binary(from_lbl) and is_integer(line) and line >= 1 and
              map_size(m) == 3,
       do: true

  defp valid_target_entry?(%{"trigger" => lbl} = m) when is_binary(lbl) and map_size(m) == 1,
    do: true

  defp valid_target_entry?(%{"trigger" => lbl, "line" => line} = m)
       when is_binary(lbl) and is_integer(line) and line >= 1 and map_size(m) == 2,
       do: true

  defp valid_target_entry?(%{"trigger" => lbl, "from" => from_lbl} = m)
       when is_binary(lbl) and is_binary(from_lbl) and map_size(m) == 2,
       do: true

  defp valid_target_entry?(%{"trigger" => lbl, "from" => from_lbl, "line" => line} = m)
       when is_binary(lbl) and is_binary(from_lbl) and is_integer(line) and line >= 1 and
              map_size(m) == 3,
       do: true

  defp valid_target_entry?(%{"spell" => lbl} = m) when is_binary(lbl) and map_size(m) == 1,
    do: true

  defp valid_target_entry?(_), do: false

  # --- Expect ---

  defp check_expect(expect, store, known_labels) when is_map(expect) do
    Enum.reduce_while(expect, :ok, fn entry, :ok ->
      case check_expect_entry(entry, store, known_labels) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_expect(other, _store, _known_labels),
    do: {:blocked, "unsupported expect value: #{inspect(other)}"}

  defp check_expect_entry({bind_key, bind_map}, _store, _known_labels)
       when bind_key in ["bind", "bind_any"] and is_map(bind_map) do
    check_bind_map(bind_map)
  end

  defp check_expect_entry({bind_key, other}, _store, _known_labels)
       when bind_key in ["bind", "bind_any"],
       do: {:blocked, "unsupported #{bind_key} value: #{inspect(other)}"}

  defp check_expect_entry({"priority", _}, _store, _known_labels), do: :ok
  defp check_expect_entry({"winner", _}, _store, _known_labels), do: :ok
  defp check_expect_entry({"stack", items}, _store, _known_labels), do: check_stack_expect(items)

  defp check_expect_entry({p, pspec}, store, known_labels) when p in @players,
    do: check_player_expect(pspec, store, known_labels)

  defp check_expect_entry({_label, ospec}, _store, _known_labels) when is_map(ospec),
    do: check_object_expect_spec(ospec)

  defp check_expect_entry({k, _}, _store, _known_labels),
    do: {:blocked, "unsupported expect entry: #{k}"}

  defp check_bind_map(bind_map) do
    Enum.reduce_while(bind_map, :ok, fn {label, matcher}, :ok ->
      case check_bind_entry(label, matcher) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_bind_entry(label, _matcher) when label in @reserved_labels,
    do: {:blocked, "reserved label cannot be used in bind: #{label}"}

  defp check_bind_entry(_label, matcher) when is_map(matcher),
    do: check_object_expect_spec(matcher)

  defp check_bind_entry(_label, matcher),
    do: {:blocked, "unsupported bind matcher: #{inspect(matcher)}"}

  defp check_object_expect_spec(ospec) do
    bad = Map.keys(ospec) -- @supported_object_expect_keys

    cond do
      bad != [] ->
        {:blocked, "unsupported object expect key(s): #{Enum.join(bad, ", ")}"}

      not valid_optional_boolean?(ospec, "face_down") ->
        {:blocked, "unsupported face_down expect value: #{inspect(ospec["face_down"])}"}

      not valid_optional_boolean?(ospec, "phased_out") ->
        {:blocked, "unsupported phased_out expect value: #{inspect(ospec["phased_out"])}"}

      not valid_optional_name_expect?(ospec) ->
        {:blocked, "unsupported name expect value: #{inspect(ospec["name"])}"}

      true ->
        with :ok <- check_optional_subtypes_expect(ospec),
             :ok <- check_optional_lacks_ability_expect(ospec) do
          :ok
        end
    end
  end

  defp check_optional_subtypes_expect(%{"subtypes" => sub}) when is_map(sub),
    do: check_subtypes_expect_map(sub)

  defp check_optional_subtypes_expect(_), do: :ok

  defp check_optional_lacks_ability_expect(%{"lacks_ability" => [_ | _] = entries}) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check_lacks_ability_entry(entry) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_optional_lacks_ability_expect(%{"lacks_ability" => other}),
    do: {:blocked, "unsupported lacks_ability expect value: #{inspect(other)}"}

  defp check_optional_lacks_ability_expect(_), do: :ok

  defp check_lacks_ability_entry(entry) when is_map(entry) do
    with :ok <- check_known_keys(entry, @supported_lacks_ability_keys, "lacks_ability"),
         :ok <- check_positive_int(entry["line"], "lacks_ability.line"),
         :ok <- check_optional_positive_int(entry, "ability", "lacks_ability.ability") do
      check_optional_lacks_ability_from(entry)
    end
  end

  defp check_lacks_ability_entry(other),
    do: {:blocked, "unsupported lacks_ability entry: #{inspect(other)}"}

  defp check_optional_lacks_ability_from(%{"from" => from})
       when is_binary(from) and from != "" and from not in @players,
       do: :ok

  defp check_optional_lacks_ability_from(%{"from" => other}),
    do: {:blocked, "unsupported lacks_ability.from value: #{inspect(other)}"}

  defp check_optional_lacks_ability_from(_), do: :ok

  defp valid_optional_boolean?(map, key) do
    case Map.fetch(map, key) do
      :error -> true
      {:ok, b} when is_boolean(b) -> true
      {:ok, _} -> false
    end
  end

  defp valid_optional_name_expect?(map) do
    case Map.fetch(map, "name") do
      :error -> true
      {:ok, nil} -> true
      {:ok, s} when is_binary(s) -> true
      {:ok, [a, b]} when is_binary(a) and is_binary(b) -> true
      {:ok, _} -> false
    end
  end

  defp check_subtypes_expect_map(sub) do
    bad_sub = Map.keys(sub) -- ~w(includes excludes)

    cond do
      bad_sub != [] ->
        {:blocked, "unsupported subtypes expect key(s): #{Enum.join(bad_sub, ", ")}"}

      map_size(sub) == 0 ->
        {:blocked, "empty subtypes expectation map is invalid"}

      not valid_optional_string_list?(sub, "includes") ->
        {:blocked, "unsupported subtypes.includes value: #{inspect(sub["includes"])}"}

      not valid_optional_string_list?(sub, "excludes") ->
        {:blocked, "unsupported subtypes.excludes value: #{inspect(sub["excludes"])}"}

      true ->
        :ok
    end
  end

  defp valid_optional_string_list?(map, key) do
    case Map.fetch(map, key) do
      :error -> true
      {:ok, list} when is_list(list) -> Enum.all?(list, &is_binary/1)
      {:ok, _} -> false
    end
  end

  defp check_stack_expect(items) when is_list(items) do
    case Enum.find(items, &(not valid_stack_expect_item?(&1))) do
      nil -> :ok
      other -> {:blocked, "unsupported stack expectation item: #{inspect(other)}"}
    end
  end

  defp valid_stack_expect_item?(%{"spell" => lbl} = m) when is_binary(lbl) and map_size(m) == 1,
    do: true

  defp valid_stack_expect_item?(%{"ability" => lbl, "line" => line} = m)
       when is_binary(lbl) and is_integer(line) and line >= 1 and map_size(m) == 2,
       do: true

  defp valid_stack_expect_item?(%{"ability" => lbl, "from" => from_lbl, "line" => line} = m)
       when is_binary(lbl) and is_binary(from_lbl) and is_integer(line) and line >= 1 and
              map_size(m) == 3,
       do: true

  defp valid_stack_expect_item?(%{"trigger" => lbl} = m) when is_binary(lbl) do
    bad_keys = Map.keys(m) -- ["trigger", "from", "line", "for"]

    bad_keys == [] and
      (not Map.has_key?(m, "from") or is_binary(m["from"])) and
      (not Map.has_key?(m, "line") or (is_integer(m["line"]) and m["line"] >= 1)) and
      (not Map.has_key?(m, "for") or is_binary(m["for"]))
  end

  defp valid_stack_expect_item?(_), do: false

  defp check_player_expect(pspec, store, known_labels) when is_map(pspec) do
    with :ok <- check_known_keys(pspec, @supported_player_expect_keys, "player expect"),
         :ok <- check_optional_emblems_expect(pspec["emblems"]) do
      check_player_zone_expects(pspec, store, known_labels)
    end
  end

  defp check_player_expect(other, _store, _known_labels),
    do: {:blocked, "unsupported player expect: #{inspect(other)}"}

  defp check_player_zone_expects(pspec, store, known_labels) do
    Enum.reduce_while(~w(hand library graveyard exile battlefield), :ok, fn z, :ok ->
      case check_zone_expect(pspec[z], store, known_labels) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_zone_expect(nil, _store, _known_labels), do: :ok

  defp check_zone_expect(zspec, store, known_labels) when is_map(zspec) do
    with :ok <- check_known_keys(zspec, @supported_zone_expect_keys, "zone expect"),
         :ok <- check_zone_expect_refs(zspec["includes"], "includes", store, known_labels),
         :ok <- check_zone_expect_refs(zspec["excludes"], "excludes", store, known_labels) do
      check_optional_tokens_expect(zspec["tokens"])
    end
  end

  defp check_zone_expect(other, _store, _known_labels),
    do: {:blocked, "unsupported zone expect: #{inspect(other)}"}

  defp check_zone_expect_refs(nil, _key, _store, _known_labels), do: :ok

  defp check_zone_expect_refs(refs, key, store, known_labels) when is_list(refs) do
    case Enum.find(refs, &(not valid_zone_expect_ref?(&1, store, known_labels))) do
      nil -> :ok
      bad -> {:blocked, "unknown label or card name in zone #{key}: #{inspect(bad)}"}
    end
  end

  defp check_zone_expect_refs(other, key, _store, _known_labels),
    do: {:blocked, "unsupported zone #{key} value: #{inspect(other)}"}

  defp valid_zone_expect_ref?(ref, store, known_labels) when is_binary(ref) do
    MapSet.member?(known_labels, ref) or
      MapSet.member?(store.valid_card_names, ref) or
      String.ends_with?(ref, " Token")
  end

  defp valid_zone_expect_ref?(_, _store, _known_labels), do: false

  defp collect_declared_labels(setup, steps) do
    setup_labels =
      for p <- @players,
          ps = Map.get(setup, p),
          is_map(ps),
          z <- ~w(battlefield hand library graveyard exile),
          entries = Map.get(ps, z),
          is_list(entries),
          entry <- entries,
          lbl <- setup_entry_labels(entry) do
        lbl
      end

    bind_labels =
      for step <- steps,
          is_map(step),
          expect = Map.get(step, "expect"),
          is_map(expect),
          bind_key <- ["bind", "bind_any"],
          bmap = Map.get(expect, bind_key),
          is_map(bmap),
          lbl <- Map.keys(bmap),
          is_binary(lbl) do
        lbl
      end

    MapSet.new(setup_labels ++ bind_labels)
  end

  defp setup_entry_labels(entry) when is_map(entry) do
    if Map.has_key?(entry, "card") or Map.has_key?(entry, "token_of") do
      []
    else
      Enum.filter(Map.keys(entry), &(is_binary(&1) and &1 not in @reserved_labels))
    end
  end

  defp setup_entry_labels(_), do: []

  defp check_optional_tokens_expect(nil), do: :ok

  defp check_optional_tokens_expect(list) when is_list(list) do
    case Enum.find(list, &(not valid_token_expect_entry?(&1))) do
      nil -> :ok
      other -> {:blocked, "unsupported tokens expect entry: #{inspect(other)}"}
    end
  end

  defp check_optional_tokens_expect(other),
    do: {:blocked, "unsupported tokens expect value: #{inspect(other)}"}

  defp valid_token_expect_entry?(%{"name" => name, "count" => count} = m)
       when is_binary(name) and is_integer(count) and count > 0 and map_size(m) == 2,
       do: true

  defp valid_token_expect_entry?(_), do: false

  defp check_optional_emblems_expect(nil), do: :ok

  defp check_optional_emblems_expect(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: :ok,
      else: {:blocked, "unsupported emblems expect value: #{inspect(list)}"}
  end

  defp check_optional_emblems_expect(other),
    do: {:blocked, "unsupported emblems expect value: #{inspect(other)}"}

  @doc """
  Finds the non-snow basic land card in `store` carrying the CR 305.6 basic land
  type `subtype` (exact supertypes `[:basic]` and name matching `subtype`).
  """
  @spec find_basic_land(CardStore.t(), String.t()) :: {:ok, Preme.CardDefinition.t()} | :error
  def find_basic_land(%CardStore{by_name: by_name}, subtype) when is_binary(subtype) do
    Enum.find_value(by_name, :error, fn {name, defn} ->
      if name == subtype and defn.layout == "normal" and defn.supertypes == [:basic] and
           defn.types == [:land] and defn.subtypes == [subtype] and defn.stripped_text == "" do
        {:ok, defn}
      end
    end)
  end

  defp check_choose_list(list) when is_list(list) do
    Enum.reduce_while(list, :ok, fn
      lbl, :ok when is_binary(lbl) ->
        {:cont, :ok}

      %{"match" => matcher} = entry, :ok when is_map(matcher) and map_size(entry) == 1 ->
        case check_object_expect_spec(matcher) do
          :ok -> {:cont, :ok}
          {:blocked, _} = b -> {:halt, b}
        end

      other, :ok ->
        {:halt, {:blocked, "unsupported choose choice entry: #{inspect(other)}"}}
    end)
  end

  defp check_choose_list(other),
    do: {:blocked, "unsupported choose choice value: #{inspect(other)}"}

  # `scry` / `surveil` answers accept one map or `%{"each" => [...]}` with two or
  # more entries (one per look in resolution order). `choices.illegal` holds at
  # most one answer of each kind, so `each` is rejected when `illegal?` is true.
  defp check_look_choice(%{"each" => _} = val, _allowed_keys, kind, true),
    do: {:blocked, "unsupported illegal #{kind} choice value: #{inspect(val)}"}

  defp check_look_choice(%{"each" => entries} = val, allowed_keys, kind, false)
       when is_list(entries) and length(entries) >= 2 and map_size(val) == 1 do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check_look_entry(entry, allowed_keys, kind) do
        :ok -> {:cont, :ok}
        {:blocked, _} = b -> {:halt, b}
      end
    end)
  end

  defp check_look_choice(%{"each" => _} = val, _allowed_keys, kind, _illegal?),
    do: {:blocked, "unsupported #{kind} choice value: #{inspect(val)}"}

  defp check_look_choice(val, allowed_keys, kind, _illegal?),
    do: check_look_answer(val, allowed_keys, kind)

  defp check_look_entry(entry, allowed_keys, kind) when is_map(entry),
    do: check_look_answer(entry, allowed_keys, kind)

  defp check_look_entry(entry, _allowed_keys, kind),
    do: {:blocked, "unsupported #{kind} choice entry: #{inspect(entry)}"}

  defp check_look_answer(val, allowed_keys, kind) when is_map(val) do
    bad_keys = Map.keys(val) -- allowed_keys

    cond do
      bad_keys != [] ->
        {:blocked, "unsupported #{kind} choice key(s): #{Enum.join(bad_keys, ", ")}"}

      not Enum.all?(Map.values(val), &valid_look_label_list?/1) ->
        {:blocked, "unsupported #{kind} choice value: #{inspect(val)}"}

      true ->
        :ok
    end
  end

  defp check_look_answer(val, _allowed_keys, kind),
    do: {:blocked, "unsupported #{kind} choice value: #{inspect(val)}"}

  defp valid_look_label_list?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

  defp check_special_using(spec) do
    case Map.fetch(spec, "using") do
      :error ->
        :ok

      {:ok, val} ->
        cond do
          Map.get(spec, "action") != "turn_face_up" ->
            {:blocked, "unsupported special.using on action #{inspect(Map.get(spec, "action"))}"}

          val in @supported_turn_face_up_using ->
            :ok

          true ->
            {:blocked, "unsupported special.using value: #{inspect(val)}"}
        end
    end
  end
end
