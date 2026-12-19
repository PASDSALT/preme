# Inspect prints small atom-keyed maps in VM atom allocation order. The old
# Loader interned these keys together. Give both checkouts that same starting
# order before loading any decoder so the Markdown comparison remains bytewise.
_ = [:event, :condition, :source_zones, :reveal?, :up_to?, :tapped?, :shuffle?]

alias Preme.{CardPool, Templates}
alias Preme.Templates.MeaningDump

File.cd!(Path.expand("../..", __DIR__))
library = Templates.load!()
{:ok, pool} = CardPool.load(:vintage)
{:ok, ids} = CardPool.foundations_oracle_ids()
{:ok, meta} = MeaningDump.load_pool_metadata()
opts = [foundations_ids: ids, pool_meta: meta]

names = [
  "Reassembling Skeleton",
  "Squee, Goblin Nabob",
  "Terramorphic Expanse",
  "Grinning Ignus",
  "Tundra",
  "Abrade",
  "Oblivion Ring",
  "Delver of Secrets // Insectile Aberration",
  "Unknown Fixture Card"
]

dir =
  Path.join(System.tmp_dir!(), "preme-reports-" <> Base.encode16(:crypto.strong_rand_bytes(12)))

File.mkdir!(dir)

try do
  for {mode, build, write} <- [
        {"template", &MeaningDump.build/4, &MeaningDump.write/2},
        {"ability", &MeaningDump.build_by_ability/4, &MeaningDump.write_by_ability/2}
      ] do
    path = Path.join(dir, mode)
    dump = build.(names, pool, library, opts)
    :ok = write.(dump, path)

    files =
      for file <- Path.wildcard(Path.join(path, "**/*")),
          File.regular?(file),
          do: {Path.relative_to(file, path), File.read!(file)}

    true = length(files) > 1

    for {kind, value} <- [dump: dump, files: Enum.sort(files)] do
      digest = :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      IO.puts("#{mode} #{kind} #{Base.encode16(digest)}")
    end
  end
after
  File.rm_rf!(dir)
end
