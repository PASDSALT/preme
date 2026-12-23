defmodule Preme.Templates.Loader.Library do
  alias Preme.Templates.SubjectGrammar

  @moduledoc """
  Immutable snapshot of a loaded, pre-compiled YAML template library built by
  `Preme.Templates.Loader.load/1` and consumed by `Preme.Templates`,
  `Preme.Templates.Matcher`, and `Preme.Templates.Checker`.

  ## Fields

    * `:dir`, `:schema_version`, `:library_version`, `:digest` — source
      directory, schema and library version metadata, and deterministic
      content digest.
    * `:keywords`, `:keyword_list` — lowercased keyword lookup map and ordered
      keyword entries.
    * `:subjects`, `:subjects_by_domain`, `:subject_parts` — subject patterns
      (flat and grouped by slot domain) plus compiled
      `Preme.Templates.SubjectGrammar` fragments.
    * `:prefixes`, `:clauses`, `:abilities` — pre-compiled prefix, clause, and
      top-level ability template entries.
  """

  @typedoc "Loaded, pre-compiled template library snapshot struct."
  @type t :: %__MODULE__{
          dir: Path.t(),
          schema_version: pos_integer(),
          library_version: String.t(),
          digest: String.t(),
          keywords: %{optional(String.t()) => %{text: String.t(), atom: atom(), cr: String.t()}},
          keyword_list: [map()],
          subjects: [map()],
          subjects_by_domain: %{optional(atom()) => [map()]},
          subject_parts: SubjectGrammar.t() | nil,
          prefixes: [map()],
          clauses: [map()],
          abilities: [map()]
        }

  defstruct [
    :dir,
    :schema_version,
    :library_version,
    :digest,
    keywords: %{},
    keyword_list: [],
    subjects: [],
    subjects_by_domain: %{},
    subject_parts: nil,
    prefixes: [],
    clauses: [],
    abilities: []
  ]
end
