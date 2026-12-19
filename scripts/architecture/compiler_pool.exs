# Hash complete card reports in input order, including unmatched lines and trace data.
alias Preme.{CardPool, Templates}
alias Preme.Templates.PoolCoverage

File.cd!(Path.expand("../..", __DIR__))
library = Templates.load!()
{:ok, pool} = CardPool.load(:vintage)
{:ok, ids} = CardPool.foundations_oracle_ids()

pool.cards
|> Enum.chunk_every(250)
|> Task.async_stream(
  fn chunk ->
    rows = Enum.map(chunk, &PoolCoverage.analyze_card(&1, library, ids, true))
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))

    {length(rows), Enum.count(rows, & &1.compiles?), Enum.sum_by(rows, & &1.abilities_total),
     Base.encode16(digest, case: :lower)}
  end,
  ordered: true,
  timeout: :infinity
)
|> Enum.with_index()
|> Enum.each(fn {{:ok, {size, compiled, abilities, hash}}, i} ->
  IO.puts("#{i} #{size} #{compiled} #{abilities} #{hash}")
end)
