defmodule Preme.Templates.Loader.Library do
  alias Preme.Templates.SubjectGrammar
  @moduledoc "Loaded, pre-compiled template library snapshot."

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
