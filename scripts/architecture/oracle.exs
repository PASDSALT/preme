# Run from PREME with MIX_ENV=test mix run scripts/architecture/oracle.exs
# Compare individual results, including reasons, independently of execution order.
{:ok, results} = Preme.Oracle.Runner.run()
rows = Enum.sort_by(results, &{&1.file, &1.kind, &1.id, &1.status, &1.reason})
bytes = :erlang.term_to_binary(rows, [:deterministic])
digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

IO.puts("oracle #{digest} #{length(rows)}")
IO.inspect(Enum.frequencies_by(rows, & &1.status))

case System.argv() do
  [path] -> File.write!(path, bytes, [:exclusive])
  [] -> :ok
end

if Enum.any?(rows, &(&1.status in [:fail, :blocked])), do: System.halt(1)
