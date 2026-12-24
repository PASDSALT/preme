defmodule Preme.IR.EffectShape do
  @moduledoc """
  Single executable description of every effect IR shape accepted by
  `Preme.IR.Validator` (plus the two runtime-synthesized trigger ops in
  `Preme.IR.Op`).

  Every accepted effect shape is declared once by tag, arity, and structural
  variant so effect walkers do not maintain separate copies of tuple layouts.
  Reading, traversal, rewriting, leading-child replacement, player mapping, and
  cost extraction all derive from the same per-shape specification:

    * **Shape descriptor (`describe/1`, `describe!/1`, `classified?/1`,
      `all_shapes/0`)** — returns a descriptor map carrying `:key`, `:kind`,
      `:counts_as_action?`, `:player_policy`, `:propagates_player_binding?`,
      `:introduces_object?`, `:optional_legality`, `:origin`, and
      `:non_effect_data`.
    * **Immediate children (`child_flow/1`, `immediate_children/1`,
      `map_immediate_children/2`, `leading_child/1`)** — nested effects that
      execute as part of the enclosing ability, derived from a single ordered
      child-location spec per wrapper (preserving branch order, absent keys,
      explicit `nil`, and unrelated option-map fields).
    * **Separate abilities (`separate_abilities/1`)** — delayed triggers,
      reflexive triggers, tracked-mana triggers, granted abilities, token
      abilities, and emblem abilities where the current ability ends.
    * **Payment costs & non-effect data (`payment_costs/1`,
      `describe/1`'s `:non_effect_data` field)** — cost lists extracted from
      each shape's declared `costs_arg` slot, `unless_player_acts` payment
      alternatives (not a cost list and not child effects), continuous
      entry/on-spend modifications, and replacement specifications.
    * **Player arguments (`players/1`, `map_players/2`, and `describe/1`'s
      `:player_policy` / `:propagates_player_binding?` fields)** — which
      arguments bind a player, which two-player ops disallow implicit
      `:controller` rebinding, and where player binding recurses.

  Leaves are explicit: any unclassified term returns `:unknown` from
  `describe/1` (and raises in `describe!/1`). Specialized execution and legality
  rules remain in their owning modules (`Preme.Effects.VM`,
  `Preme.Effects.OptionalAction`, `Preme.Characteristics`,
  `Preme.Templates.RuntimeSemantics`).
  """

  @typedoc "Shape identity: `{tag, tuple_size}` for tuple ops, or `{atom, :atom}` for bare atoms."
  @type shape_key :: {atom(), pos_integer() | :atom}

  @typedoc "Structural role of an effect op with respect to child effects and ability boundaries."
  @type kind :: :combinator | :action_wrapper | :ability_boundary | :leaf

  @typedoc "How player arguments on an op are rewritten by `Preme.Effects.PlayerBinding`."
  @type player_policy :: :none | :standard | :explicit_only | :implicit_sacrifice

  @typedoc "How `Preme.Effects.OptionalAction` decides whether an optional action may be offered."
  @type optional_legality ::
          :unwrapped | :custom | {:slot_object, pos_integer()} | :always_possible

  @typedoc "How immediate child effects execute within the current ability."
  @type child_flow ::
          :none
          | {:sequential, [term()]}
          | {:branch, [term()]}
          | {:optional, term()}

  @typedoc "A separate ability or nested trigger body embedded inside an effect op."
  @type separate_ability ::
          {:delayed_trigger, term()}
          | {:reflexive_trigger, term()}
          | {:tracked_mana_trigger, term()}
          | {:emblem_ability, map()}
          | {:granted_ability, map()}
          | {:token_ability, map()}

  @typedoc "Executable shape descriptor returned by `describe/1`."
  @type descriptor :: %{
          required(:key) => shape_key(),
          required(:kind) => kind(),
          required(:counts_as_action?) => boolean(),
          required(:player_policy) => player_policy(),
          required(:propagates_player_binding?) => boolean(),
          required(:introduces_object?) => boolean(),
          required(:optional_legality) => optional_legality(),
          required(:origin) => :validated | :runtime_only,
          required(:non_effect_data) => atom() | nil
        }

  @typedoc "Static shape metadata entry in `all_shapes/0`."
  @type shape_entry :: %{
          required(:key) => shape_key(),
          required(:origin) => :validated | :runtime_only
        }

  # Declarative table for simple leaf shapes that have no immediate children,
  # no separate abilities, and no special variant dispatch.
  # Format: {key, players_spec, player_policy, introduces_object?, optional_legality, opts}
  @leaf_specs [
    # --- Single player argument at tuple index 1 ---
    {{:cast_from_objects, 4}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:choose_and_move, 6}, {:arg, 1}, :standard, true, :custom, []},
    {{:choose_and_sacrifice, 4}, {:arg, 1}, :standard, true, :custom, []},
    {{:choose_and_untap, 4}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:choose_exile_from_hand_and_plot, 4}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:choose_keep_per_type_and_sacrifice, 2}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:choose_keep_per_type_and_sacrifice, 3}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:cloak, 3}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:counter_unless_pays, 4}, {:arg, 1}, :standard, false, :always_possible,
     [costs_arg: 2, non_effect_data: :payment_costs]},
    {{:deal_damage, 3}, {:arg, 1}, :standard, false, :custom, []},
    {{:discard_cards, 3}, {:arg, 1}, :standard, true, :custom, []},
    {{:discard_cards_random, 3}, {:arg, 1}, :standard, false, :custom, []},
    {{:discard_hand, 2}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:draw_cards, 3}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:exile_top, 3}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:grant_play_permission, 4}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:investigate, 3}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:look_top_and_pick, 5}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:look_top_and_pile_split, 5}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:lose_game, 2}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:lose_unspent_mana, 2}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:manifest, 4}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:manifest_dread, 3}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:mill, 3}, {:arg, 1}, :standard, true, :custom, []},
    {{:reveal_hand, 2}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:reveal_until_and_move, 4}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:sacrifice_by, 3}, {:arg, 1}, :standard, false, :custom, []},
    {{:scry, 3}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:search_library, 4}, {:arg, 1}, :standard, true, :always_possible, []},
    {{:shuffle_zone_into_library, 3}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:surveil, 3}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:tap_mana_lands, 2}, {:arg, 1}, :standard, false, :always_possible, []},
    {{:unless_player_acts, 4}, {:arg, 1}, :standard, true, :always_possible,
     [non_effect_data: :payment_alternatives]},
    {{:win_game, 2}, {:arg, 1}, :standard, false, :always_possible, []},

    # --- Single player argument at tuple index 2 ---
    {{:change_life, 4}, {:arg, 2}, :standard, false, :always_possible, []},
    {{:deal_damage_from, 4}, {:arg, 2}, :standard, false, :custom, []},
    {{:modify_player_counters, 5}, {:arg, 2}, :standard, false, :always_possible, []},

    # --- Nested player arguments ---
    {{:deal_damage_batch, 2}, :damage_batch_pairs, :standard, false, :always_possible, []},
    {{:skip_next_untap_mass_player, 2}, :skip_untap_mass_player, :standard, false,
     :always_possible, []},

    # --- Two-player ops (never implicitly rebind :controller) ---
    {{:reveal_hand_and_choose_discard, 4}, {:args, [1, 2]}, :explicit_only, true,
     :always_possible, []},
    {{:reveal_hand_and_choose_exile, 4}, {:args, [1, 2]}, :explicit_only, true, :always_possible,
     []},

    # --- Implicit controller sacrifice (rewrites to :sacrifice_by when controller is rebound) ---
    {{:sacrifice, 2}, :none, :implicit_sacrifice, false, :custom, []},

    # --- Playerless / object-only leaves ---
    {{:add_extra_phase, 3}, :none, :none, false, :always_possible, []},
    {{:add_mana, 3}, :none, :none, false, :always_possible, []},
    {{:add_mana, 4}, :none, :none, false, :always_possible, [non_effect_data: :add_mana_opts]},
    {{:add_mana_choice, 3}, :none, :none, false, :always_possible, []},
    {{:add_mana_choice, 4}, :none, :none, false, :always_possible,
     [non_effect_data: :add_mana_opts]},
    {{:attach, 3}, :none, :none, false, :custom, []},
    {{:attach_self, 2}, :none, :none, false, :custom, []},
    {{:backup_resolve, 3}, :none, :none, false, :always_possible, []},
    {{:become_renowned, 2}, :none, :none, false, :always_possible, []},
    {{:cascade, 2}, :none, :none, false, :always_possible, []},
    {{:choose_color_and_grant_protection, 3}, :none, :none, false, :always_possible, []},
    {{:copy_spell, 3}, :none, :none, true, :always_possible, []},
    {{:counter_and_suspend, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:counter_stack_object, 2}, :none, :none, false, {:slot_object, 1}, []},
    {{:cumulative_upkeep, 3}, :none, :none, false, :always_possible,
     [costs_arg: 2, non_effect_data: :payment_costs]},
    {{:destroy, 2}, :none, :none, false, {:slot_object, 1}, []},
    {{:destroy, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:double_counters, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:double_power, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:encore_create_tokens, 1}, :none, :none, false, :always_possible, []},
    {{:end_turn, :atom}, :none, :none, false, :always_possible, []},
    {{:exile_and_suspend, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:exile_until, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:explore, 3}, :none, :none, false, :custom, []},
    {{:fight, 3}, :none, :none, false, :always_possible, []},
    {{:living_swap, 2}, :none, :none, false, :always_possible, []},
    {{:mobilize, 2}, :none, :none, false, :always_possible, []},
    {{:modify_counters, 5}, :none, :none, false, :custom, []},
    {{:move_counter, 4}, :none, :none, false, :custom, []},
    {{:move_random_card, 5}, :none, :none, false, :always_possible, []},
    {{:move_zone, 4}, :none, :none, false, :custom, [non_effect_data: :move_zone_opts]},
    {{:myriad, 1}, :none, :none, false, :always_possible, []},
    {{:phase_out, 2}, :none, :none, false, :always_possible, []},
    {{:proliferate, 1}, :none, :none, false, :always_possible, []},
    {{:put_self_onto_bf_tapped_and_attacking, 1}, :none, :none, false, :always_possible, []},
    {{:regenerate, 2}, :none, :none, false, {:slot_object, 1}, []},
    {{:retarget, 3}, :none, :none, false, :always_possible, []},
    {{:sacrifice_by_controller, 2}, :none, :none, false, :always_possible, []},
    {{:skip_next_untap, 3}, :none, :none, false, {:slot_object, 1}, []},
    {{:skip_next_untap_mass, 3}, :none, :none, false, :always_possible, []},
    {{:station_add_charge_counters, 1}, :none, :none, false, :always_possible, []},
    {{:tap, 2}, :none, :none, false, {:slot_object, 1}, []},
    {{:unearth_return, 2}, :none, :none, false, :always_possible, []},
    {{:untap, 2}, :none, :none, false, {:slot_object, 1}, []},

    # --- Runtime-synthesized trigger leaves (not authored in templates / Validator) ---
    {{:madness_trigger, 4}, :none, :none, false, :always_possible, [origin: :runtime_only]},
    {{:suspend_cast_trigger, 2}, :none, :none, false, :always_possible, [origin: :runtime_only]}
  ]

  @structured_shape_keys [
    # Combinators
    {:seq, 2},
    {:let, 4},
    {:let_objects, 4},
    {:let_int, 4},
    {:if, 4},
    {:may, 3},
    # Action wrappers & separate-ability boundaries
    {:may_pay_cost, 4},
    {:remove_counter_if_you_do, 5},
    {:create_delayed_trigger, 2},
    {:queue_reflexive_trigger, 2},
    {:add_mana_tracked, 4},
    {:create_emblem, 3},
    {:register_effect, 3},
    {:create_token, 4},
    {:create_token, 5}
  ]

  @all_shapes (Enum.map(@structured_shape_keys, &%{key: &1, origin: :validated}) ++
                 Enum.map(@leaf_specs, fn {key, _, _, _, _, opts} ->
                   %{key: key, origin: Keyword.get(opts, :origin, :validated)}
                 end))
              |> Enum.sort_by(& &1.key)

  @leaf_map Map.new(@leaf_specs, fn {key, players_spec, policy, intro?, opt_legality, opts} ->
              {key,
               %{
                 children: :none,
                 players: players_spec,
                 costs_arg: Keyword.get(opts, :costs_arg),
                 descriptor: %{
                   key: key,
                   kind: :leaf,
                   counts_as_action?: true,
                   player_policy: policy,
                   propagates_player_binding?: false,
                   introduces_object?: intro?,
                   optional_legality: opt_legality,
                   origin: Keyword.get(opts, :origin, :validated),
                   non_effect_data: Keyword.get(opts, :non_effect_data)
                 }
               }}
            end)

  @doc """
  Lists every declared shape key (`{tag, arity}`) and its `:origin`
  (`:validated` or `:runtime_only`).
  """
  @spec all_shapes() :: [shape_entry()]
  def all_shapes, do: @all_shapes

  @doc """
  Returns `{:ok, descriptor}` for every recognized effect IR shape, or
  `:unknown` for unclassified terms.
  """
  @spec describe(term()) :: {:ok, descriptor()} | :unknown
  def describe(op) do
    case shape_spec(op) do
      {:ok, %{descriptor: desc}} -> {:ok, desc}
      :unknown -> :unknown
    end
  end

  @doc """
  Same as `describe/1`, raising `ArgumentError` when `op` is unclassified.
  """
  @spec describe!(term()) :: descriptor()
  def describe!(op) do
    case describe(op) do
      {:ok, desc} -> desc
      :unknown -> raise ArgumentError, "unclassified effect shape: #{inspect(op)}"
    end
  end

  @doc """
  Returns `true` when `op` has an explicit shape description.
  """
  @spec classified?(term()) :: boolean()
  def classified?(op), do: describe(op) != :unknown

  @doc """
  Returns the immediate child-flow structure of `op` within the enclosing ability:

    * `{:sequential, ops}` — ordered sequential children (`:seq`, `:let`,
      `:let_objects`, `:let_int`).
    * `{:branch, [left, right]}` — mutually exclusive branches in order
      (`:if`, `:may_pay_cost` with branch map). `nil` branches are preserved so
      dataflow analyses do not conflate an absent branch with a guaranteed one.
    * `{:optional, child}` — single conditionally-executed child (`:may`,
      `:remove_counter_if_you_do`).
    * `:none` — leaf or separate-ability boundary.

  Derived directly from each shape's single child-location specification.
  """
  @spec child_flow(term()) :: child_flow()
  def child_flow(op) do
    case shape_spec(op) do
      {:ok, %{children: :none}} ->
        :none

      {:ok, %{children: {:sequential_list, idx}}} ->
        {:sequential, elem(op, idx)}

      {:ok, %{children: {:sequential, indices}}} ->
        {:sequential, Enum.map(indices, &elem(op, &1))}

      {:ok, %{children: {:branch, indices}}} ->
        {:branch, Enum.map(indices, &elem(op, &1))}

      {:ok, %{children: {:branch_map, idx, keys}}} ->
        branch = elem(op, idx)
        {:branch, Enum.map(keys, &Map.get(branch, &1))}

      {:ok, %{children: {:optional, idx}}} ->
        {:optional, elem(op, idx)}

      :unknown ->
        :none
    end
  end

  @doc """
  Returns the ordered list of non-`nil` immediate child effects of `op` within
  the enclosing ability. Leaves and separate-ability boundaries return `[]`.
  """
  @spec immediate_children(term()) :: [term()]
  def immediate_children(op) do
    case child_flow(op) do
      {:sequential, ops} -> Enum.reject(ops, &is_nil/1)
      {:branch, branches} -> Enum.reject(branches, &is_nil/1)
      {:optional, nil} -> []
      {:optional, child} -> [child]
      :none -> []
    end
  end

  @doc """
  Applies `fun` to every immediate child effect of `op`, preserving all other
  arguments, option map keys, explicit `nil` branches, and absent keys.

  Derived directly from each shape's single child-location specification.
  """
  @spec map_immediate_children(term(), (term() -> term())) :: term()
  def map_immediate_children(op, fun) do
    case shape_spec(op) do
      {:ok, %{children: :none}} ->
        op

      {:ok, %{children: {:sequential_list, idx}}} ->
        put_elem(op, idx, Enum.map(elem(op, idx), &maybe_map_child(&1, fun)))

      {:ok, %{children: {flow, indices}}} when flow in [:sequential, :branch] ->
        Enum.reduce(indices, op, fn idx, acc ->
          put_elem(acc, idx, maybe_map_child(elem(acc, idx), fun))
        end)

      {:ok, %{children: {:branch_map, idx, keys}}} ->
        updated = Enum.reduce(keys, elem(op, idx), &maybe_map_branch_key(&2, &1, fun))
        put_elem(op, idx, updated)

      {:ok, %{children: {:optional, idx}}} ->
        put_elem(op, idx, maybe_map_child(elem(op, idx), fun))

      :unknown ->
        op
    end
  end

  defp maybe_map_child(nil, _fun), do: nil
  defp maybe_map_child(child, fun), do: fun.(child)

  defp maybe_map_branch_key(branch, key, fun) do
    case Map.fetch(branch, key) do
      {:ok, nil} -> branch
      {:ok, child} -> Map.put(branch, key, fun.(child))
      :error -> branch
    end
  end

  @doc """
  Returns `{:ok, first_child, replacer}` when `op` is a sequential combinator
  that executes a leading child immediately (`:seq` with at least one element,
  `:let`, `:let_objects`, `:let_int`), or `:none` otherwise.

  Calling `replacer.(new_child)` rebuilds `op` with only that leading child
  replaced, preserving all remaining arguments and trailing operations. Derived
  directly from each combinator's child-location specification.
  """
  @spec leading_child(term()) :: {:ok, term(), (term() -> term())} | :none
  def leading_child(op) do
    case shape_spec(op) do
      {:ok, %{descriptor: %{kind: :combinator}, children: {:sequential_list, idx}}} ->
        case elem(op, idx) do
          [first | rest] -> {:ok, first, fn child -> put_elem(op, idx, [child | rest]) end}
          [] -> :none
        end

      {:ok, %{descriptor: %{kind: :combinator}, children: {:sequential, [first_idx | _]}}} ->
        {:ok, elem(op, first_idx), fn child -> put_elem(op, first_idx, child) end}

      _ ->
        :none
    end
  end

  @doc """
  Returns the separate abilities embedded inside `op` (where the enclosing
  ability's own resolution scope ends).

  Each entry is tagged by its boundary kind:

    * `{:delayed_trigger, eff}` — delayed trigger effect body
    * `{:reflexive_trigger, eff}` — reflexive trigger effect body
    * `{:tracked_mana_trigger, eff}` — mana-spent delayed trigger effect body
    * `{:emblem_ability, ab}` — emblem ability map
    * `{:granted_ability, ab}` — continuous layer-6 granted ability map
    * `{:token_ability, ab}` — custom or copy-exception token ability map
  """
  @spec separate_abilities(term()) :: [separate_ability()]
  def separate_abilities({:may_pay_cost, _payer, _costs, {:reflexive_trigger, %{effect: eff}}}),
    do: [{:reflexive_trigger, eff}]

  def separate_abilities({:create_delayed_trigger, %{body: %{effect: eff}}}),
    do: [{:delayed_trigger, eff}]

  def separate_abilities({:queue_reflexive_trigger, %{effect: eff}}),
    do: [{:reflexive_trigger, eff}]

  def separate_abilities({:add_mana_tracked, _mana, _mult, %{body: %{effect: eff}}}),
    do: [{:tracked_mana_trigger, eff}]

  def separate_abilities({:register_effect, :continuous, %{modifications: mods}})
      when is_list(mods) do
    Enum.flat_map(mods, fn
      {:layer6, {:grant_ability, inner_ab}} when is_map(inner_ab) ->
        [{:granted_ability, inner_ab}]

      _ ->
        []
    end)
  end

  def separate_abilities({:create_token, _subj, spec, _amt}),
    do: token_spec_abilities(spec)

  def separate_abilities({:create_token, _subj, spec, _amt, opts}) when is_map(opts),
    do: token_spec_abilities(spec)

  def separate_abilities({:create_emblem, _subj, %{abilities: abs}}) when is_list(abs) do
    Enum.map(abs, &{:emblem_ability, &1})
  end

  def separate_abilities({:create_emblem, _subj, inner_ab}) when is_map(inner_ab) do
    [{:emblem_ability, inner_ab}]
  end

  def separate_abilities(_op), do: []

  defp token_spec_abilities({:custom, %{abilities: abs}, _kws}) when is_list(abs),
    do: Enum.map(abs, &{:token_ability, &1})

  defp token_spec_abilities({:copy_of, _obj, %{add_abilities: abs}}) when is_list(abs),
    do: Enum.map(abs, &{:token_ability, &1})

  defp token_spec_abilities(_), do: []

  @doc """
  Returns the non-effect payment cost list attached to `op` (`:may_pay_cost`,
  `:counter_unless_pays`, `:cumulative_upkeep`), extracted from the shape's
  declared `costs_arg` position, or `[]` when `op` has none.

  Note that `:unless_player_acts` alternatives are structured payment-choice
  maps (not a cost list) and return `[]`.
  """
  @spec payment_costs(term()) :: [term()]
  def payment_costs(op) do
    case shape_spec(op) do
      {:ok, %{costs_arg: nil}} ->
        []

      {:ok, %{costs_arg: idx}} when is_integer(idx) ->
        case elem(op, idx) do
          costs when is_list(costs) -> costs
          _ -> []
        end

      :unknown ->
        []
    end
  end

  @doc """
  Returns the ordered list of bindable player-subject arguments on `op` itself
  (not recursing into child effects), derived from the shape's declared
  `players` specification.
  """
  @spec players(term()) :: [term()]
  def players(op) do
    case shape_spec(op) do
      {:ok, %{players: :none}} ->
        []

      {:ok, %{players: {:arg, idx}}} ->
        [elem(op, idx)]

      {:ok, %{players: {:args, indices}}} ->
        Enum.map(indices, &elem(op, &1))

      {:ok, %{players: :damage_batch_pairs}} ->
        case elem(op, 1) do
          pairs when is_list(pairs) ->
            Enum.flat_map(pairs, fn
              {p, _amt} -> [p]
              _ -> []
            end)

          _ ->
            []
        end

      {:ok, %{players: :skip_untap_mass_player}} ->
        case elem(op, 1) do
          {_pred, p} -> [p]
          _ -> []
        end

      :unknown ->
        []
    end
  end

  @doc """
  Rewrites every bindable player-subject argument on `op` itself using `fun`,
  preserving all other arguments and option maps, derived from the shape's
  declared `players` specification. Does not recurse into child effects.
  """
  @spec map_players(term(), (term() -> term())) :: term()
  def map_players(op, fun) do
    case shape_spec(op) do
      {:ok, %{players: :none}} ->
        op

      {:ok, %{players: {:arg, idx}}} ->
        put_elem(op, idx, fun.(elem(op, idx)))

      {:ok, %{players: {:args, indices}}} ->
        Enum.reduce(indices, op, fn idx, acc ->
          put_elem(acc, idx, fun.(elem(acc, idx)))
        end)

      {:ok, %{players: :damage_batch_pairs}} ->
        case elem(op, 1) do
          pairs when is_list(pairs) ->
            rebound =
              Enum.map(pairs, fn
                {p, amt} -> {fun.(p), amt}
                other -> other
              end)

            put_elem(op, 1, rebound)

          _ ->
            op
        end

      {:ok, %{players: :skip_untap_mass_player}} ->
        case elem(op, 1) do
          {pred, p} -> put_elem(op, 1, {pred, fun.(p)})
          _ -> op
        end

      :unknown ->
        op
    end
  end

  # --- Single authoritative per-shape specification ---

  defp shape_spec({:seq, ops}) when is_list(ops) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:seq, 2}, :combinator,
           counts_as_action?: false,
           propagates_player_binding?: true,
           optional_legality: :unwrapped
         ),
       children: {:sequential_list, 1},
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:let, _var, _prod, _body}) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:let, 4}, :combinator,
           counts_as_action?: false,
           propagates_player_binding?: true,
           optional_legality: :unwrapped
         ),
       children: {:sequential, [2, 3]},
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({tag, _var, _arg, _body}) when tag in [:let_objects, :let_int] do
    {:ok,
     %{
       descriptor:
         build_descriptor({tag, 4}, :combinator,
           counts_as_action?: false,
           propagates_player_binding?: true,
           optional_legality: :unwrapped
         ),
       children: {:sequential, [3]},
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:if, _cond, _then_op, _else_op}) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:if, 4}, :combinator,
           counts_as_action?: false,
           propagates_player_binding?: true
         ),
       children: {:branch, [2, 3]},
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:may, _subj, _inner}) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:may, 3}, :combinator,
           counts_as_action?: false,
           player_policy: :standard
         ),
       children: {:optional, 2},
       players: {:arg, 1},
       costs_arg: nil
     }}
  end

  defp shape_spec({:may_pay_cost, _payer, _costs, branch}) when is_map(branch) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:may_pay_cost, 4}, :action_wrapper,
           player_policy: :standard,
           non_effect_data: :payment_costs
         ),
       children: {:branch_map, 3, [:if_paid, :if_not_paid]},
       players: {:arg, 1},
       costs_arg: 2
     }}
  end

  defp shape_spec({:may_pay_cost, _payer, _costs, {:reflexive_trigger, body}})
       when is_map(body) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:may_pay_cost, 4}, :ability_boundary,
           player_policy: :standard,
           non_effect_data: :payment_costs
         ),
       children: :none,
       players: {:arg, 1},
       costs_arg: 2
     }}
  end

  defp shape_spec({:remove_counter_if_you_do, _subj, _kind, _n, _body}) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:remove_counter_if_you_do, 5}, :action_wrapper,
           propagates_player_binding?: true
         ),
       children: {:optional, 4},
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:create_delayed_trigger, spec}) when is_map(spec) do
    {:ok,
     %{
       descriptor: build_descriptor({:create_delayed_trigger, 2}, :ability_boundary),
       children: :none,
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:queue_reflexive_trigger, body}) when is_map(body) do
    {:ok,
     %{
       descriptor: build_descriptor({:queue_reflexive_trigger, 2}, :ability_boundary),
       children: :none,
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:add_mana_tracked, _mana, _mult, spec}) when is_map(spec) do
    {:ok,
     %{
       descriptor: build_descriptor({:add_mana_tracked, 4}, :ability_boundary),
       children: :none,
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:create_emblem, _subj, inner}) when is_map(inner) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:create_emblem, 3}, :ability_boundary,
           player_policy: :standard,
           introduces_object?: true
         ),
       children: :none,
       players: {:arg, 1},
       costs_arg: nil
     }}
  end

  defp shape_spec({:register_effect, :continuous, spec}) when is_map(spec) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:register_effect, 3}, :ability_boundary,
           optional_legality: :custom,
           non_effect_data: :continuous_spec
         ),
       children: :none,
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:register_effect, kind, spec})
       when kind in [:replacement, :prevention] and is_map(spec) do
    {:ok,
     %{
       descriptor:
         build_descriptor({:register_effect, 3}, :leaf,
           non_effect_data:
             if(kind == :replacement, do: :replacement_spec, else: :prevention_spec)
         ),
       children: :none,
       players: :none,
       costs_arg: nil
     }}
  end

  defp shape_spec({:create_token, _subj, spec, _amt}) do
    create_token_spec({:create_token, 4}, spec)
  end

  defp shape_spec({:create_token, _subj, spec, _amt, opts}) when is_map(opts) do
    create_token_spec({:create_token, 5}, spec)
  end

  defp shape_spec(op), do: leaf_spec(op)

  defp create_token_spec(key, spec) do
    kind = if token_spec_abilities(spec) != [], do: :ability_boundary, else: :leaf

    {:ok,
     %{
       descriptor:
         build_descriptor(key, kind,
           player_policy: :standard,
           introduces_object?: true
         ),
       children: :none,
       players: {:arg, 1},
       costs_arg: nil
     }}
  end

  defp build_descriptor(key, kind, opts \\ []) do
    %{
      key: key,
      kind: kind,
      counts_as_action?: Keyword.get(opts, :counts_as_action?, true),
      player_policy: Keyword.get(opts, :player_policy, :none),
      propagates_player_binding?: Keyword.get(opts, :propagates_player_binding?, false),
      introduces_object?: Keyword.get(opts, :introduces_object?, false),
      optional_legality: Keyword.get(opts, :optional_legality, :always_possible),
      origin: Keyword.get(opts, :origin, :validated),
      non_effect_data: Keyword.get(opts, :non_effect_data)
    }
  end

  defp leaf_spec(op) when is_tuple(op) and tuple_size(op) >= 1 and is_atom(elem(op, 0)) do
    case Map.fetch(@leaf_map, {elem(op, 0), tuple_size(op)}) do
      {:ok, spec} -> {:ok, spec}
      :error -> :unknown
    end
  end

  defp leaf_spec(op) when is_atom(op) do
    case Map.fetch(@leaf_map, {op, :atom}) do
      {:ok, spec} -> {:ok, spec}
      :error -> :unknown
    end
  end

  defp leaf_spec(_), do: :unknown
end
