defmodule Preme.Effects.PlayerBinding do
  @moduledoc """
  Rewrites player-subject placeholders inside effect IR operations to the player(s) who
  consented to an optional action (`:may`) or paid/declined an optional cost branch
  (`:branch`), while preserving `:controller` as the spell or ability controller when an
  explicit payer reference is present (CR 109.5).

  Called by `Preme.Effects.OptionalAction` and `Preme.Effects.OptionalPayment`.
  """

  @doc """
  Rebinds player parameters in `op` to `subj` given the original player subject `orig` and
  binding `mode` (`:may` or `:branch`).

  Always rebinds `:may_player` and any player parameter equal to `orig`. Falls back to
  rebinding `:controller` only when `explicit_payer?(op, orig)` is `false`: through compound
  wrappers (`:seq`, `:let`, `:let_objects`, `:let_int`, `:if`) in `:may` mode, and only at
  the top-level operation in `:branch` mode so multi-op cost branches keep `:controller`
  referring to the spell or ability controller (CR 109.5). Two-player hand-inspection ops
  never implicitly rebind `:controller`.
  """
  def bind(op, subj, orig, mode) when mode in [:may, :branch] do
    # Only fall back to rebinding `:controller` when the op doesn't already
    # explicitly reference `orig` or `:may_player`. For `:may`, preserve that
    # through `:seq` (`{:may, :each_player, {:seq, [{:draw_cards, :controller, 1}, ...]}}`);
    # for `:may_pay_cost` branches, only rebind top-level single-player ops so
    # multi-op `:seq` branches preserve `:controller` as the spell/ability controller (CR 109.5).
    explicit_payer? = explicit_payer?(op, orig)

    rebind_ctrl =
      cond do
        explicit_payer? -> :none
        mode == :may -> :seq
        true -> :top
      end

    do_bind_may_players(op, subj, orig, rebind_ctrl)
  end

  defp do_bind_may_players({:seq, ops}, subj, orig, rebind_ctrl) when is_list(ops) do
    next_ctrl = if rebind_ctrl == :seq, do: :seq, else: :none
    {:seq, Enum.map(ops, &do_bind_may_players(&1, subj, orig, next_ctrl))}
  end

  defp do_bind_may_players({:let, var, prod, body}, subj, orig, rebind_ctrl) do
    next_ctrl = if rebind_ctrl == :seq, do: :seq, else: :none

    {:let, var, do_bind_may_players(prod, subj, orig, next_ctrl),
     do_bind_may_players(body, subj, orig, next_ctrl)}
  end

  defp do_bind_may_players({:let_objects, var, target, body}, subj, orig, rebind_ctrl) do
    next_ctrl = if rebind_ctrl == :seq, do: :seq, else: :none
    {:let_objects, var, target, do_bind_may_players(body, subj, orig, next_ctrl)}
  end

  defp do_bind_may_players({:let_int, var, expr, body}, subj, orig, rebind_ctrl) do
    next_ctrl = if rebind_ctrl == :seq, do: :seq, else: :none
    {:let_int, var, expr, do_bind_may_players(body, subj, orig, next_ctrl)}
  end

  defp do_bind_may_players({:if, cond_e, t_op, e_op}, subj, orig, rebind_ctrl) do
    next_ctrl = if rebind_ctrl == :seq, do: :seq, else: :none

    {:if, cond_e, do_bind_may_players(t_op, subj, orig, next_ctrl),
     do_bind_may_players(e_op, subj, orig, next_ctrl)}
  end

  defp do_bind_may_players({:sacrifice, obj_subj}, subj, _orig, rebind_ctrl)
       when rebind_ctrl != :none,
       do: {:sacrifice_by, subj, obj_subj}

  defp do_bind_may_players({:sacrifice, obj_subj}, _subj, _orig, :none),
    do: {:sacrifice, obj_subj}

  defp do_bind_may_players({:sacrifice_by, p, obj_subj}, subj, orig, rebind_ctrl),
    do: {:sacrifice_by, rebind_player_param(p, subj, orig, rebind_ctrl), obj_subj}

  defp do_bind_may_players({:deal_damage, p, amt}, subj, orig, rebind_ctrl),
    do: {:deal_damage, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:change_life, dir, p, amt}, subj, orig, rebind_ctrl),
    do: {:change_life, dir, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:draw_cards, p, amt}, subj, orig, rebind_ctrl),
    do: {:draw_cards, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:discard_cards_random, p, amt}, subj, orig, rebind_ctrl),
    do: {:discard_cards_random, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:discard_cards, p, amt}, subj, orig, rebind_ctrl),
    do: {:discard_cards, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:discard_hand, p}, subj, orig, rebind_ctrl),
    do: {:discard_hand, rebind_player_param(p, subj, orig, rebind_ctrl)}

  defp do_bind_may_players({:manifest, p, src, opts}, subj, orig, rebind_ctrl),
    do: {:manifest, rebind_player_param(p, subj, orig, rebind_ctrl), src, opts}

  defp do_bind_may_players({:manifest_dread, p, opts}, subj, orig, rebind_ctrl),
    do: {:manifest_dread, rebind_player_param(p, subj, orig, rebind_ctrl), opts}

  defp do_bind_may_players({:cloak, p, src}, subj, orig, rebind_ctrl),
    do: {:cloak, rebind_player_param(p, subj, orig, rebind_ctrl), src}

  defp do_bind_may_players({:reveal_hand, p}, subj, orig, rebind_ctrl),
    do: {:reveal_hand, rebind_player_param(p, subj, orig, rebind_ctrl)}

  defp do_bind_may_players(
         {:choose_exile_from_hand_and_plot, p, filter, opts},
         subj,
         orig,
         rebind_ctrl
       ),
       do:
         {:choose_exile_from_hand_and_plot, rebind_player_param(p, subj, orig, rebind_ctrl),
          filter, opts}

  defp do_bind_may_players(
         {:look_top_and_pile_split, p, opp, cnt, opts},
         subj,
         orig,
         rebind_ctrl
       ),
       do:
         {:look_top_and_pile_split, rebind_player_param(p, subj, orig, rebind_ctrl), opp, cnt,
          opts}

  defp do_bind_may_players({:mill, p, amt}, subj, orig, rebind_ctrl),
    do: {:mill, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:scry, p, amt}, subj, orig, rebind_ctrl),
    do: {:scry, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:surveil, p, amt}, subj, orig, rebind_ctrl),
    do: {:surveil, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:search_library, p, pred, opts}, subj, orig, rebind_ctrl),
    do: {:search_library, rebind_player_param(p, subj, orig, rebind_ctrl), pred, opts}

  defp do_bind_may_players({:look_top_and_pick, p, cnt, pred, opts}, subj, orig, rebind_ctrl),
    do: {:look_top_and_pick, rebind_player_param(p, subj, orig, rebind_ctrl), cnt, pred, opts}

  defp do_bind_may_players({:reveal_until_and_move, p, pred, dest}, subj, orig, rebind_ctrl),
    do: {:reveal_until_and_move, rebind_player_param(p, subj, orig, rebind_ctrl), pred, dest}

  defp do_bind_may_players({:shuffle_zone_into_library, p, zone}, subj, orig, rebind_ctrl),
    do: {:shuffle_zone_into_library, rebind_player_param(p, subj, orig, rebind_ctrl), zone}

  defp do_bind_may_players({:choose_and_untap, p, pred, lim}, subj, orig, rebind_ctrl),
    do: {:choose_and_untap, rebind_player_param(p, subj, orig, rebind_ctrl), pred, lim}

  defp do_bind_may_players({op, p}, subj, orig, rebind_ctrl)
       when op in [:tap_mana_lands, :lose_unspent_mana],
       do: {op, rebind_player_param(p, subj, orig, rebind_ctrl)}

  defp do_bind_may_players({:choose_keep_per_type_and_sacrifice, p}, subj, orig, rebind_ctrl),
    do: {:choose_keep_per_type_and_sacrifice, rebind_player_param(p, subj, orig, rebind_ctrl)}

  defp do_bind_may_players({:create_emblem, p, inner}, subj, orig, rebind_ctrl),
    do: {:create_emblem, rebind_player_param(p, subj, orig, rebind_ctrl), inner}

  defp do_bind_may_players({:create_token, p, spec, amt}, subj, orig, rebind_ctrl),
    do: {:create_token, rebind_player_param(p, subj, orig, rebind_ctrl), spec, amt}

  defp do_bind_may_players({:create_token, p, spec, amt, opts}, subj, orig, rebind_ctrl),
    do: {:create_token, rebind_player_param(p, subj, orig, rebind_ctrl), spec, amt, opts}

  defp do_bind_may_players({:investigate, p, amt}, subj, orig, rebind_ctrl),
    do: {:investigate, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players({:unearth_return, :self} = op, _subj, _orig, _rebind_ctrl), do: op

  defp do_bind_may_players({:proliferate} = op, _subj, _orig, _rebind_ctrl),
    do: op

  defp do_bind_may_players({:station_add_charge_counters} = op, _subj, _orig, _rebind_ctrl),
    do: op

  defp do_bind_may_players({:backup_resolve, _, _} = op, _subj, _orig, _rebind_ctrl), do: op

  defp do_bind_may_players({:destroy, s, opts}, _subj, _orig, _rebind_ctrl),
    do: {:destroy, s, opts}

  defp do_bind_may_players({:regenerate, s}, _subj, _orig, _rebind_ctrl), do: {:regenerate, s}

  defp do_bind_may_players({:modify_player_counters, dir, p, k, amt}, subj, orig, rebind_ctrl),
    do: {:modify_player_counters, dir, rebind_player_param(p, subj, orig, rebind_ctrl), k, amt}

  defp do_bind_may_players({:choose_and_sacrifice, p, pred, cnt}, subj, orig, rebind_ctrl),
    do: {:choose_and_sacrifice, rebind_player_param(p, subj, orig, rebind_ctrl), pred, cnt}

  defp do_bind_may_players(
         {:choose_and_move, p, from_z, pred, dest, opts},
         subj,
         orig,
         rebind_ctrl
       ),
       do:
         {:choose_and_move, rebind_player_param(p, subj, orig, rebind_ctrl), from_z, pred, dest,
          opts}

  defp do_bind_may_players({:exile_top, p, cnt}, subj, orig, rebind_ctrl),
    do: {:exile_top, rebind_player_param(p, subj, orig, rebind_ctrl), cnt}

  defp do_bind_may_players({:cast_from_objects, p, obj_s, opts}, subj, orig, rebind_ctrl),
    do: {:cast_from_objects, rebind_player_param(p, subj, orig, rebind_ctrl), obj_s, opts}

  defp do_bind_may_players({:grant_play_permission, p, obj_s, opts}, subj, orig, rebind_ctrl),
    do: {:grant_play_permission, rebind_player_param(p, subj, orig, rebind_ctrl), obj_s, opts}

  defp do_bind_may_players({:win_game, p}, subj, orig, rebind_ctrl),
    do: {:win_game, rebind_player_param(p, subj, orig, rebind_ctrl)}

  defp do_bind_may_players({:lose_game, p}, subj, orig, rebind_ctrl),
    do: {:lose_game, rebind_player_param(p, subj, orig, rebind_ctrl)}

  defp do_bind_may_players(
         {:unless_player_acts, p, default_action, alts},
         subj,
         orig,
         rebind_ctrl
       ),
       do:
         {:unless_player_acts, rebind_player_param(p, subj, orig, rebind_ctrl), default_action,
          alts}

  defp do_bind_may_players({:may_pay_cost, p, costs, spec}, subj, orig, rebind_ctrl),
    do: {:may_pay_cost, rebind_player_param(p, subj, orig, rebind_ctrl), costs, spec}

  defp do_bind_may_players({:may, p, inner}, subj, orig, rebind_ctrl),
    do: {:may, rebind_player_param(p, subj, orig, rebind_ctrl), inner}

  # Two-player op: never rebind `:controller` implicitly (could overwrite chooser and victim).
  defp do_bind_may_players(
         {op, chooser, victim, pred},
         subj,
         orig,
         _rebind_ctrl
       )
       when op in [:reveal_hand_and_choose_discard, :reveal_hand_and_choose_exile] do
    {op, rebind_player_param(chooser, subj, orig, :none),
     rebind_player_param(victim, subj, orig, :none), pred}
  end

  defp do_bind_may_players(
         {:counter_unless_pays, payer, costs, stack_subj},
         subj,
         orig,
         rebind_ctrl
       ),
       do:
         {:counter_unless_pays, rebind_player_param(payer, subj, orig, rebind_ctrl), costs,
          stack_subj}

  defp do_bind_may_players({:deal_damage_batch, pairs}, subj, orig, rebind_ctrl)
       when is_list(pairs) do
    rebound =
      Enum.map(pairs, fn {p, amt} -> {rebind_player_param(p, subj, orig, rebind_ctrl), amt} end)

    {:deal_damage_batch, rebound}
  end

  defp do_bind_may_players({:deal_damage_from, src_subj, p, amt}, subj, orig, rebind_ctrl),
    do: {:deal_damage_from, src_subj, rebind_player_param(p, subj, orig, rebind_ctrl), amt}

  defp do_bind_may_players(
         {:skip_next_untap_mass_player, {type_pred, p}},
         subj,
         orig,
         rebind_ctrl
       ),
       do:
         {:skip_next_untap_mass_player,
          {type_pred, rebind_player_param(p, subj, orig, rebind_ctrl)}}

  defp do_bind_may_players(other, _subj, _orig, _rebind_ctrl), do: other

  defp rebind_player_param(:may_player, bound, _orig, _rebind_ctrl), do: bound

  defp rebind_player_param(p, bound, orig, _rebind_ctrl) when not is_nil(orig) and p == orig,
    do: bound

  defp rebind_player_param(:controller, bound, _orig, rebind_ctrl)
       when rebind_ctrl in [:top, :seq],
       do: bound

  defp rebind_player_param(p, _bound, _orig, _rebind_ctrl), do: p

  @doc """
  Returns `true` when `op` explicitly references `:may_player` or `orig` (when `orig` is
  non-`nil` and not `:controller`) in a player-parameter position, recursing through `:seq`,
  `:let`, `:let_objects`, `:let_int`, and `:if`.
  """
  def explicit_payer?({:seq, ops}, orig) when is_list(ops),
    do: Enum.any?(ops, &explicit_payer?(&1, orig))

  def explicit_payer?({:let, _v, prod, body}, orig),
    do: explicit_payer?(prod, orig) or explicit_payer?(body, orig)

  def explicit_payer?({:let_objects, _v, _t, body}, orig),
    do: explicit_payer?(body, orig)

  def explicit_payer?({:let_int, _v, _e, body}, orig),
    do: explicit_payer?(body, orig)

  def explicit_payer?({:if, _c, t_op, e_op}, orig),
    do: explicit_payer?(t_op, orig) or explicit_payer?(e_op, orig)

  def explicit_payer?({op, c, v, _pred}, orig)
      when op in [:reveal_hand_and_choose_discard, :reveal_hand_and_choose_exile],
      do: explicit_payer_param?(c, orig) or explicit_payer_param?(v, orig)

  def explicit_payer?({:deal_damage_batch, pairs}, orig) when is_list(pairs),
    do: Enum.any?(pairs, fn {p, _} -> explicit_payer_param?(p, orig) end)

  def explicit_payer?({:deal_damage_from, _src, p, _amt}, orig),
    do: explicit_payer_param?(p, orig)

  def explicit_payer?({op, _dir, p, _amt}, orig) when op == :change_life,
    do: explicit_payer_param?(p, orig)

  def explicit_payer?({:modify_player_counters, _dir, p, _k, _amt}, orig),
    do: explicit_payer_param?(p, orig)

  def explicit_payer?(tuple, orig)
      when is_tuple(tuple) and tuple_size(tuple) >= 2 do
    explicit_payer_param?(elem(tuple, 1), orig)
  end

  def explicit_payer?(_, _orig), do: false

  defp explicit_payer_param?(:may_player, _orig), do: true

  defp explicit_payer_param?(p, orig) when not is_nil(orig) and orig != :controller and p == orig,
    do: true

  defp explicit_payer_param?(_, _orig), do: false
end
