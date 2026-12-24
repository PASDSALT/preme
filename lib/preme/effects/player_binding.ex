defmodule Preme.Effects.PlayerBinding do
  @moduledoc """
  Rewrites player-subject placeholders inside effect IR operations to the player(s) who
  consented to an optional action (`:may`) or paid/declined an optional cost branch
  (`:branch`), while preserving `:controller` as the spell or ability controller when an
  explicit payer reference is present (CR 109.5).

  Delegates shape traversal and player-argument rewriting to `Preme.IR.EffectShape`, keeping
  only the binding policy here (including the implicit `{:sacrifice, obj}` -> `{:sacrifice_by, ...}`
  conversion and the `:explicit_only` rule for two-player hand-inspection ops).

  Called by `Preme.Effects.OptionalAction` and `Preme.Effects.OptionalPayment`.
  """

  alias Preme.IR.EffectShape

  @doc """
  Rebinds player parameters in `op` to `subj` given the original player subject `orig` and
  binding `mode` (`:may` or `:branch`).

  Always rebinds `:may_player` and any player parameter equal to `orig`. Falls back to
  rebinding `:controller` only when `explicit_payer?(op, orig)` is `false`: through compound
  wrappers (`:seq`, `:let`, `:let_objects`, `:let_int`, `:if`, `:remove_counter_if_you_do`) in
  `:may` mode, and only at the top-level operation in `:branch` mode so multi-op cost branches
  keep `:controller` referring to the spell or ability controller (CR 109.5). Two-player
  hand-inspection ops never implicitly rebind `:controller`.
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

  defp do_bind_may_players(op, subj, orig, rebind_ctrl) do
    case EffectShape.describe(op) do
      {:ok, %{propagates_player_binding?: true}} ->
        next_ctrl = if rebind_ctrl == :seq, do: :seq, else: :none
        EffectShape.map_immediate_children(op, &do_bind_may_players(&1, subj, orig, next_ctrl))

      {:ok, %{player_policy: :implicit_sacrifice}} ->
        rebind_implicit_sacrifice(op, subj, rebind_ctrl)

      {:ok, %{player_policy: :explicit_only}} ->
        # Two-player ops never rebind `:controller` implicitly (could overwrite chooser and victim).
        EffectShape.map_players(op, &rebind_player_param(&1, subj, orig, :none))

      {:ok, %{player_policy: :standard}} ->
        EffectShape.map_players(op, &rebind_player_param(&1, subj, orig, rebind_ctrl))

      {:ok, %{player_policy: :none}} ->
        op

      :unknown ->
        op
    end
  end

  defp rebind_implicit_sacrifice({:sacrifice, obj_subj}, subj, rebind_ctrl)
       when rebind_ctrl != :none,
       do: {:sacrifice_by, subj, obj_subj}

  defp rebind_implicit_sacrifice(op, _subj, _rebind_ctrl), do: op

  defp rebind_player_param(:may_player, bound, _orig, _rebind_ctrl), do: bound

  defp rebind_player_param(p, bound, orig, _rebind_ctrl) when not is_nil(orig) and p == orig,
    do: bound

  defp rebind_player_param(:controller, bound, _orig, rebind_ctrl)
       when rebind_ctrl in [:top, :seq],
       do: bound

  defp rebind_player_param(p, _bound, _orig, _rebind_ctrl), do: p

  @doc """
  Returns `true` when `op` explicitly references `:may_player` or `orig` (when `orig` is
  non-`nil` and not `:controller`) in a player-parameter position, recursing through
  non-scoping compound wrappers (`:seq`, `:let`, `:let_objects`, `:let_int`, `:if`,
  `:remove_counter_if_you_do`).
  """
  def explicit_payer?(op, orig) do
    case EffectShape.describe(op) do
      {:ok, %{propagates_player_binding?: true}} ->
        op |> EffectShape.immediate_children() |> Enum.any?(&explicit_payer?(&1, orig))

      {:ok, _} ->
        op |> EffectShape.players() |> Enum.any?(&explicit_payer_param?(&1, orig))

      :unknown ->
        false
    end
  end

  defp explicit_payer_param?(:may_player, _orig), do: true

  defp explicit_payer_param?(p, orig) when not is_nil(orig) and orig != :controller and p == orig,
    do: true

  defp explicit_payer_param?(_, _orig), do: false
end
