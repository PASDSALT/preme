# Check for lost compiler visibility when moving effect handlers.
alias Preme.Effects.{LibraryActions, VM}
alias Preme.Templates.{Manifest, ManifestGaps}

for {name, value} <- [
      manifest: Manifest.build(),
      gaps: ManifestGaps.compute(),
      vm: VM.__manifest_clauses__(),
      library_actions: LibraryActions.__manifest_clauses__()
    ] do
  digest = :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
  IO.puts("#{name} #{Base.encode16(digest, case: :lower)}")
end
