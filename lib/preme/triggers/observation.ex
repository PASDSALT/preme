defmodule Preme.Triggers.Observation do
  @moduledoc "CR 603.10a. Partition alternatives by the board on which they are observed."
  use Preme.Templates.ClauseRecorder, functions: [:look_back_matcher?]
  defp look_back_matcher?(:dies), do: true
  defp look_back_matcher?(:sacrificed), do: true
  defp look_back_matcher?(:sacrificed_batch), do: true
  defp look_back_matcher?(:leaves_battlefield), do: true
  defp look_back_matcher?(_), do: false

  def matcher_in_pass?({:any_of, matchers}, look_back?) when is_list(matchers) do
    Enum.any?(matchers, &(look_back_matcher?(&1) == look_back?))
  end

  def matcher_in_pass?(matcher, look_back?), do: look_back_matcher?(matcher) == look_back?

  def expand_matchers_for_pass({:any_of, matchers}, look_back?) when is_list(matchers) do
    Enum.filter(matchers, &(look_back_matcher?(&1) == look_back?))
  end

  def expand_matchers_for_pass(matcher, look_back?) do
    if look_back_matcher?(matcher) == look_back?, do: [matcher], else: []
  end
end
