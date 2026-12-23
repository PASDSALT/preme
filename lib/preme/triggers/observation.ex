defmodule Preme.Triggers.Observation do
  @moduledoc """
  Partitions trigger event matchers between the CR 603.10a look-back pass
  (`before_state`) and the standard post-event pass (`after_state`, CR 603.10).

  Leaves-the-battlefield matchers (`:dies`, `:sacrificed`, `:sacrificed_batch`,
  `:leaves_battlefield`) look back in time at the board immediately before the
  event occurred; all other matchers observe the post-event board. Called by
  `Preme.Triggers.Source` to filter abilities per pass and by
  `Preme.Triggers.Subjects` to expand `{:any_of, matchers}` alternatives for the
  active pass.
  """
  use Preme.Templates.ClauseRecorder, functions: [:look_back_matcher?]
  defp look_back_matcher?(:dies), do: true
  defp look_back_matcher?(:sacrificed), do: true
  defp look_back_matcher?(:sacrificed_batch), do: true
  defp look_back_matcher?(:leaves_battlefield), do: true
  defp look_back_matcher?(_), do: false

  @doc """
  Returns `true` if `matcher` (or any arm of `{:any_of, matchers}`) is observed
  in the selected pass (`look_back? == true` for CR 603.10a pre-event scanning,
  `false` for post-event scanning).
  """
  def matcher_in_pass?({:any_of, matchers}, look_back?) when is_list(matchers) do
    Enum.any?(matchers, &(look_back_matcher?(&1) == look_back?))
  end

  def matcher_in_pass?(matcher, look_back?), do: look_back_matcher?(matcher) == look_back?

  @doc """
  Returns the flat list of matcher arms from `matcher` that belong to the
  selected observation pass (`look_back?`).
  """
  def expand_matchers_for_pass({:any_of, matchers}, look_back?) when is_list(matchers) do
    Enum.filter(matchers, &(look_back_matcher?(&1) == look_back?))
  end

  def expand_matchers_for_pass(matcher, look_back?) do
    if look_back_matcher?(matcher) == look_back?, do: [matcher], else: []
  end
end
