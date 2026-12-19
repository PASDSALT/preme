defmodule Preme.Templates.Fingerprint do
  @moduledoc """
  Deterministic cryptographic fingerprinting for compiled ability and card IR
  terms using OTP's canonical `:deterministic` external term format.
  """

  @hex_chars 32

  @doc """
  Computes a deterministic `"sha256:<32 hex>"` fingerprint of any Elixir IR term.
  """
  @spec ir_hash(term()) :: String.t()
  def ir_hash(term) do
    bin = :erlang.term_to_binary(term, [:deterministic])

    hex =
      :crypto.hash(:sha256, bin)
      |> Base.encode16(case: :lower)
      |> binary_part(0, @hex_chars)

    "sha256:" <> hex
  end
end
