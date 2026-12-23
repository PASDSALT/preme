defmodule Preme.Templates.ClauseRecorder do
  @moduledoc """
  Compile-time `@on_definition` / `@before_compile` hook that records normalized
  function-clause signatures directly from the Elixir AST into a module's
  `__manifest_clauses__/0` function.

  Each recorded clause captures normalized parameter heads, guards, and (when
  `:record_body?` is enabled) body-level dispatch signals: regex literals and
  `Regex.compile*` calls, map key allowlists, literal `Map.*`/`Access.get` key
  reads, and discriminating `case`/`cond`/`fn`/`if` patterns.

  Because clauses are extracted at compile time with zero runtime source-file
  reads and no hand-maintained parallel lists, adding or changing a decoder,
  slot parser, validator, or runtime handler automatically updates the manifest
  consumed by `Preme.Templates.Manifest` and `Preme.Templates.Checker`.
  """

  @typedoc """
  Normalized compile-time signature captured for a single `def` or `defp` clause.

    * `:head` — formatted argument patterns from the clause head.
    * `:guards` — formatted guard expressions.
    * `:regexes` — unique regex literals and `Regex.compile`/`Regex.compile!` calls.
    * `:allowed_keys` — unique literal or module-attribute key allowlists checked
      in the clause body.
    * `:opt_reads` — sorted unique literal map keys read via `Map.get/2`,
      `Map.fetch/2`, `Map.fetch!/2`, `Map.has_key?/2`, or `Access.get/2`.
    * `:body_patterns` — unique discriminating patterns from `case`, `cond`,
      anonymous `fn`, and `if` expressions in the body.
  """
  @type clause_record :: %{
          head: [String.t()],
          guards: [String.t()],
          regexes: [String.t()],
          allowed_keys: [[String.t()]],
          opt_reads: [String.t()],
          body_patterns: [String.t()]
        }

  @doc """
  Installs compile-time clause recording on the calling module and defines a
  `__manifest_clauses__/0` callback via `@before_compile`.

  ## Options

    * `:functions` — list of function names (`atom`) or `{name, arity}` tuples to
      record. Defaults to `[]`.
    * `:prefixes` — list of function-name string prefixes to record. Defaults to `[]`.
    * `:record_body?` — whether to walk each matching clause body for regexes,
      key allowlists, option reads, and branch patterns. Defaults to `true`.
    * `:include` — list of other modules using `ClauseRecorder` whose
      `__manifest_clauses__/0` maps are merged into the calling module's output
      (raising on duplicate `"name/arity"` keys). Defaults to `[]`.
  """
  defmacro __using__(opts) do
    functions = Keyword.get(opts, :functions, [])
    prefixes = Keyword.get(opts, :prefixes, [])
    record_body? = Keyword.get(opts, :record_body?, true)
    include = Keyword.get(opts, :include, [])

    quote do
      Module.register_attribute(__MODULE__, :__cr_clauses__, accumulate: true)
      @__cr_include__ unquote(include)

      @__cr_config__ %{
        functions: unquote(functions),
        prefixes: unquote(prefixes),
        record_body?: unquote(record_body?)
      }
      @on_definition Preme.Templates.ClauseRecorder
      @before_compile Preme.Templates.ClauseRecorder
    end
  end

  # Elixir `@on_definition` callback; records matching `def`/`defp` clauses into `@__cr_clauses__`.
  @doc false
  def __on_definition__(env, kind, name, args, guards, body) when kind in [:def, :defp] do
    cfg = Module.get_attribute(env.module, :__cr_config__)

    if match_function?(name, length(args), cfg) do
      record = build_record(args, guards, body, cfg.record_body?)

      if keep_record?(args, guards, record) do
        key = "#{name}/#{length(args)}"
        Module.put_attribute(env.module, :__cr_clauses__, {key, record})
      end
    end
  end

  def __on_definition__(_env, _kind, _name, _args, _guards, _body), do: :ok

  # Elixir `@before_compile` callback; emits `__manifest_clauses__/0` for manifest introspection.
  @doc false
  defmacro __before_compile__(env) do
    cfg = Module.get_attribute(env.module, :__cr_config__)
    definitions = Module.definitions_in(env.module)

    for selector <- cfg.functions ++ cfg.prefixes do
      config =
        if is_binary(selector),
          do: %{functions: [], prefixes: [selector]},
          else: %{functions: [selector], prefixes: []}

      unless Enum.any?(definitions, fn {name, arity} -> match_function?(name, arity, config) end) do
        raise CompileError,
          file: env.file,
          description:
            "ClauseRecorder in #{inspect(env.module)} matched no function for #{inspect(selector)}"
      end
    end

    grouped =
      env.module
      |> Module.get_attribute(:__cr_clauses__)
      |> Enum.reverse()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    included = Module.get_attribute(env.module, :__cr_include__)

    quote do
      @doc false
      @spec __manifest_clauses__() :: %{optional(String.t()) => [map()]}
      def __manifest_clauses__ do
        Enum.reduce(unquote(included), unquote(Macro.escape(grouped)), fn decoder, acc ->
          Map.merge(acc, decoder.__manifest_clauses__(), fn key, _, _ ->
            raise "duplicate manifest clause group #{key}"
          end)
        end)
      end
    end
  end

  # --- Matching & Filtering ---

  defp match_function?(name, arity, %{functions: funs, prefixes: prefixes}) do
    name_str = Atom.to_string(name)

    name in funs or
      {name, arity} in funs or
      Enum.any?(prefixes, &String.starts_with?(name_str, &1))
  end

  # Drop catch-all clauses whose heads are plain variables with no guards or
  # body-level dispatch signals; they carry no structural signature.
  defp keep_record?(args, guards, record) do
    not all_plain_vars?(args) or
      guards != [] or
      record.regexes != [] or
      record.allowed_keys != [] or
      record.opt_reads != [] or
      record.body_patterns != []
  end

  defp all_plain_vars?(args) do
    Enum.all?(args, fn
      {var, _meta, ctx} when is_atom(var) and is_atom(ctx) -> true
      _ -> false
    end)
  end

  # --- AST Extraction ---

  defp build_record(args, guards, body, record_body?) do
    head_strs = Enum.map(args, &format_ast/1)
    guard_strs = Enum.map(guards, &format_ast/1)

    if record_body? do
      info = inspect_body(body)

      %{
        head: head_strs,
        guards: guard_strs,
        regexes: Enum.uniq(info.regexes),
        allowed_keys: Enum.uniq(info.allowed_keys),
        opt_reads: info.opt_reads |> Enum.uniq() |> Enum.sort(),
        body_patterns: Enum.uniq(info.body_patterns)
      }
    else
      %{
        head: head_strs,
        guards: guard_strs,
        regexes: [],
        allowed_keys: [],
        opt_reads: [],
        body_patterns: []
      }
    end
  end

  defp format_ast(ast), do: ast |> Macro.to_string() |> collapse_ws()

  defp collapse_ws(str), do: str |> String.replace(~r/\s+/, " ") |> String.trim()

  # Bodyless function heads (e.g. default-argument declarations) have a `nil` AST body.
  defp inspect_body(nil) do
    %{regexes: [], allowed_keys: [], opt_reads: [], body_patterns: []}
  end

  defp inspect_body(body) do
    local_lists = collect_local_literal_lists(body)

    init = %{
      regexes: [],
      allowed_keys: [],
      opt_reads: [],
      body_patterns: [],
      local_lists: local_lists
    }

    {_ast, acc} = Macro.prewalk(body, init, &walk_body_node/2)
    Map.delete(acc, :local_lists)
  end

  # Pre-collect local `var = [...]` literal key lists so subsequent allowlist
  # checks (`Map.keys(map) -- var`, `check_allowed_keys/3`, etc.) resolve their keys.
  defp collect_local_literal_lists(body) do
    {_ast, acc} =
      Macro.prewalk(body, %{}, fn
        {:=, _, [{var, _, ctx}, list]} = node, map
        when is_atom(var) and is_atom(ctx) and is_list(list) ->
          case extract_literal_key_list(list) do
            {:ok, keys} -> {node, Map.put(map, var, keys)}
            :error -> {node, map}
          end

        node, map ->
          {node, map}
      end)

    acc
  end

  defp walk_body_node({:sigil_r, _, [{:<<>>, _, parts}, mods]} = node, acc) do
    raw =
      Enum.map_join(parts, "", fn
        bin when is_binary(bin) -> bin
        other -> "\#{" <> format_ast(other) <> "}"
      end)

    mod_str = List.to_string(mods)
    {node, %{acc | regexes: acc.regexes ++ ["~r/#{raw}/#{mod_str}"]}}
  end

  defp walk_body_node({{:., _, [{:__aliases__, _, [:Regex]}, fun]}, _, [arg | _]} = node, acc)
       when fun in [:compile!, :compile] do
    {node, %{acc | regexes: acc.regexes ++ ["Regex.#{fun}(#{format_ast(arg)})"]}}
  end

  defp walk_body_node(
         {:--, _, [{{:., _, [{:__aliases__, _, [:Map]}, :keys]}, _, [_]}, rhs]} = node,
         acc
       ) do
    case resolve_key_list(rhs, acc.local_lists) do
      {:ok, keys} -> {node, %{acc | allowed_keys: acc.allowed_keys ++ [keys]}}
      :error -> {node, acc}
    end
  end

  defp walk_body_node({:check_allowed_keys, _, [_map, rhs, _err]} = node, acc) do
    case resolve_key_list(rhs, acc.local_lists) do
      {:ok, keys} -> {node, %{acc | allowed_keys: acc.allowed_keys ++ [keys]}}
      :error -> {node, acc}
    end
  end

  defp walk_body_node({:check_add_mana_opts_keys, _, [_map, rhs]} = node, acc) do
    case resolve_key_list(rhs, acc.local_lists) do
      {:ok, keys} -> {node, %{acc | allowed_keys: acc.allowed_keys ++ [keys]}}
      :error -> {node, acc}
    end
  end

  defp walk_body_node(
         {{:., _, [{:__aliases__, _, [:Map]}, fun]}, _, [_target, key | _]} = node,
         acc
       )
       when fun in [:get, :fetch, :fetch!, :has_key?] do
    case literal_key_str(key) do
      {:ok, k_str} -> {node, %{acc | opt_reads: acc.opt_reads ++ [k_str]}}
      :error -> {node, acc}
    end
  end

  defp walk_body_node(
         {{:., _, [Access, :get]}, _, [_target, key]} = node,
         acc
       ) do
    case literal_key_str(key) do
      {:ok, k_str} -> {node, %{acc | opt_reads: acc.opt_reads ++ [k_str]}}
      :error -> {node, acc}
    end
  end

  defp walk_body_node({:case, _, [_expr, [do: clauses]]} = node, acc) when is_list(clauses) do
    pats =
      clauses
      |> Enum.flat_map(&extract_case_pattern/1)

    {node, %{acc | body_patterns: acc.body_patterns ++ pats}}
  end

  defp walk_body_node({:cond, _, [[do: clauses]]} = node, acc) when is_list(clauses) do
    pats =
      clauses
      |> Enum.flat_map(&extract_cond_pattern/1)

    {node, %{acc | body_patterns: acc.body_patterns ++ pats}}
  end

  defp walk_body_node({:fn, _, clauses} = node, acc) when is_list(clauses) do
    pats = Enum.flat_map(clauses, &extract_fn_clause_patterns/1)
    {node, %{acc | body_patterns: acc.body_patterns ++ pats}}
  end

  defp walk_body_node({:if, _, [cond_ast, _blocks]} = node, acc) do
    if interesting_cond?(cond_ast) do
      {node, %{acc | body_patterns: acc.body_patterns ++ [format_ast(cond_ast)]}}
    else
      {node, acc}
    end
  end

  defp walk_body_node(node, acc), do: {node, acc}

  defp extract_fn_clause_patterns({:->, _, [[{:when, _, args_and_guard}], _body]})
       when is_list(args_and_guard) do
    args_and_guard
    |> Enum.drop(-1)
    |> Enum.flat_map(&if(interesting_pattern?(&1), do: [format_ast(&1)], else: []))
  end

  defp extract_fn_clause_patterns({:->, _, [args, _body]}) when is_list(args) do
    Enum.flat_map(args, &if(interesting_pattern?(&1), do: [format_ast(&1)], else: []))
  end

  defp extract_fn_clause_patterns(_), do: []

  defp extract_case_pattern({:->, _, [[pat], _body]}) do
    if interesting_pattern?(pat), do: [format_ast(pat)], else: []
  end

  defp extract_case_pattern(_), do: []

  defp extract_cond_pattern({:->, _, [[true], _body]}), do: []

  defp extract_cond_pattern({:->, _, [[cond_ast], _body]}) do
    if interesting_cond?(cond_ast), do: [format_ast(cond_ast)], else: []
  end

  defp extract_cond_pattern(_), do: []

  defp interesting_pattern?(lit) when is_binary(lit), do: true
  defp interesting_pattern?({:ok, _}), do: false
  defp interesting_pattern?({:error, _}), do: false
  defp interesting_pattern?(:error), do: false
  defp interesting_pattern?(:ok), do: false
  defp interesting_pattern?(true), do: false
  defp interesting_pattern?(false), do: false
  defp interesting_pattern?(nil), do: false
  defp interesting_pattern?({var, _, ctx}) when is_atom(var) and is_atom(ctx), do: false
  defp interesting_pattern?({:when, _, [pat, _]}), do: interesting_pattern?(pat)
  defp interesting_pattern?(atom) when is_atom(atom), do: true
  defp interesting_pattern?({:%{}, _, pairs}) when pairs != [], do: true
  defp interesting_pattern?({tag, _}) when is_atom(tag) or is_binary(tag), do: true
  defp interesting_pattern?({:{}, _, [tag | _]}) when is_atom(tag) or is_binary(tag), do: true
  defp interesting_pattern?(list) when is_list(list) and list != [], do: true
  defp interesting_pattern?(_), do: false

  defp interesting_cond?({:=, _, [_, rhs]}), do: interesting_cond?(rhs)
  defp interesting_cond?({{:., _, [{:__aliases__, _, [:Regex]}, _]}, _, _}), do: true
  defp interesting_cond?({{:., _, [{:__aliases__, _, [:String]}, _]}, _, _}), do: true
  defp interesting_cond?({:==, _, [_, rhs]}) when is_binary(rhs) or is_atom(rhs), do: true
  defp interesting_cond?({:in, _, [_, list]}) when is_list(list), do: true
  defp interesting_cond?(_), do: false

  defp resolve_key_list(list, _local_lists) when is_list(list),
    do: extract_literal_key_list(list)

  defp resolve_key_list({var, _, ctx}, local_lists) when is_atom(var) and is_atom(ctx) do
    Map.fetch(local_lists, var)
  end

  defp resolve_key_list({:@, _, [{attr, _, _}]}, _local_lists) when is_atom(attr) do
    {:ok, ["@#{attr}"]}
  end

  defp resolve_key_list(_, _local_lists), do: :error

  defp extract_literal_key_list(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, []}, fn elem, {:ok, acc} ->
      case literal_key_str(elem) do
        {:ok, s} -> {:cont, {:ok, acc ++ [s]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp extract_literal_key_list(_), do: :error

  defp literal_key_str(bin) when is_binary(bin), do: {:ok, bin}
  defp literal_key_str(atom) when is_atom(atom) and not is_nil(atom), do: {:ok, ":#{atom}"}
  defp literal_key_str(_), do: :error
end
