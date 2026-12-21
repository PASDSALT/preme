defmodule CheckpointReplay do
  @moduledoc """
  Run only in a fresh process. Save old prompts under their original module
  names, restore the checkout's BEAM files, then answer those same prompts.
  """
  def compare(revision, modules, scenario) do
    Code.put_compiler_option(:ignore_module_conflict, true)

    compiled =
      for {mod, path} <- modules do
        {^mod, _, _} = current = :code.get_object_code(mod)
        {source, 0} = System.cmd("git", ["show", revision <> ":lib/preme/" <> path <> ".ex"])
        [{^mod, _}] = Code.compile_string(source)
        current
      end

    saved = scenario.checkpoints()
    expected = responses(saved, scenario)

    for {mod, beam, path} <- compiled do
      {:module, ^mod} = :code.load_binary(mod, path, beam)
    end

    unless scenario.checkpoints() == saved, do: raise("Checkpoints changed")
    actual = responses(saved, scenario)

    for {key, result} <- expected,
        Map.fetch!(actual, key) != result,
        do: raise("Mismatch at #{inspect(key)}")

    IO.puts("Matched #{length(saved)} checkpoints and #{map_size(expected)} responses")
  end

  defp responses(saved, scenario) do
    for {bin, index} <- Enum.with_index(saved),
        state = :erlang.binary_to_term(bin, [:safe]),
        {pid, action} <- scenario.actions(state),
        into: %{} do
      result = Preme.Engine.handle_action(state, pid, action)
      digest = :crypto.hash(:sha256, :erlang.term_to_binary(result, [:deterministic]))
      {{index, state.pending_prompt.kind, pid, action}, digest}
    end
  end
end
