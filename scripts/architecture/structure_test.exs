Code.require_file("structure.exs", __DIR__)
Code.require_file("boundaries.exs", __DIR__)
ExUnit.start(seed: 1701)

defmodule Architecture.StructureTest do
  use ExUnit.Case
  alias Architecture.{Boundaries, Structure}

  test "all edge kinds count, including a dependency never exercised by the local tests" do
    graph =
      Structure.parse("""
      lib/rule.ex
      |-- lib/other.ex
      |-- lib/state.ex (export)
      `-- lib/core.ex (compile)
      lib/other.ex
      `-- lib/rule.ex
      lib/state.ex
      lib/core.ex
      """)

    rules = MapSet.new(~w(lib/rule.ex lib/other.ex))
    errors = Boundaries.edges(graph, rules)
    assert length(errors) == 2
    assert Enum.any?(errors, &String.contains?(&1, "core.ex (compile)"))
    assert Enum.any?(errors, &String.contains?(&1, "state.ex (export)"))
    assert Structure.cycles(graph) == [~w(lib/other.ex lib/rule.ex)]
    assert_raise RuntimeError, fn -> Structure.parse("unexpected format") end
  end

  test "the policy may consume projections but cannot reach into the runtime" do
    graph = %{
      "lib/preme/playtest/policy/new.ex" => [
        {"lib/preme/projection.ex", :runtime},
        {"lib/preme/game_state.ex", :export}
      ]
    }

    assert [message] = Boundaries.edges(graph, MapSet.new())
    assert message =~ "game_state.ex"
  end

  test "runtime modules cannot depend back on projection or prompt choices" do
    graph = %{
      "lib/preme/prompt.ex" => [{"lib/preme/projection.ex", :runtime}],
      "lib/preme/projection.ex" => [{"lib/preme/prompt/choices.ex", :runtime}],
      "lib/preme/playtest/auto.ex" => [{"lib/preme/projection.ex", :runtime}]
    }

    assert [message] = Boundaries.edges(graph, MapSet.new())
    assert message =~ "prompt.ex -> lib/preme/projection.ex"
    assert message =~ "one-way view boundary"
  end

  test "template compiler modules cannot add new runtime coordinator dependencies" do
    graph = %{
      "lib/preme/templates/slots.ex" => [{"lib/preme/stack.ex", :runtime}],
      "lib/preme/templates/runtime_semantics.ex" => [{"lib/preme/stack.ex", :runtime}]
    }

    assert [message] = Boundaries.edges(graph, MapSet.new())
    assert message =~ "slots.ex -> lib/preme/stack.ex"
    assert message =~ "compiler-to-runtime"
  end

  test "only the owning function may use the key, even in the same file" do
    code = ~S"""
    defp follow_effect_zone_moves(env) when is_map(env), do: env[:"$moved_objects"]
    defp other(env), do: Map.fetch!(env, :"$moved_objects")
    """

    assert [error] = Boundaries.source("lib/preme/ir/eval.ex", Code.string_to_quoted!(code))
    assert error =~ "other"
    assert error =~ "$moved_objects"
  end

  test "oracle checks stay independent of ObjectInfo" do
    graph = %{"lib/preme/oracle/checks.ex" => [{"lib/preme/object_info.ex", :runtime}]}
    assert [error] = Boundaries.edges(graph, MapSet.new())
    assert error =~ "independently"
  end

  test "only layer caching and projection enumeration can read all records" do
    for code <- [
          "Preme.ObjectInfo.records(s)",
          "Map.get(ObjectInfo.records(s), id)",
          "&ObjectInfo.records/1"
        ] do
      ast = Code.string_to_quoted!(code)
      assert [_] = Boundaries.source("lib/preme/projection/details.ex", ast)

      for path <- ~w(layers projection/view projection/events) do
        assert [] = Boundaries.source("lib/preme/#{path}.ex", ast)
      end
    end
  end

  test "only record owners can read last known information" do
    for code <- ["s.lki", "s[:lki]", "Map.get(s, :lki)", "%{lki: values} = s"] do
      ast = Code.string_to_quoted!(code)
      assert [_] = Boundaries.source("lib/preme/ir/eval.ex", ast)
      assert [] = Boundaries.source("lib/preme/object_info.ex", ast)
    end
  end

  test "driver continuation reads include patterns, access syntax and dot access" do
    for code <- [
          "p.continuation",
          "p[:continuation]",
          "Map.get(p,:continuation)",
          "%{continuation: c} = p"
        ] do
      assert [_] = Boundaries.source("lib/preme/playtest/new.ex", Code.string_to_quoted!(code))
    end

    assert [] ==
             Boundaries.source(
               "lib/preme/playtest/new.ex",
               Code.string_to_quoted!("p.choice_spec # :continuation")
             )
  end
end

Code.require_file("metrics.exs", __DIR__)

defmodule Architecture.MetricsTest do
  use ExUnit.Case
  alias Architecture.Metrics

  test "coverage counts distinct declared signatures per module and ignores private functions" do
    source = """
    defmodule A do
      @spec choose(integer()) :: integer()
      def choose(i) when i > 1, do: i
      def choose(_), do: 0
      defp helper(a), do: if(a, do: 1, else: 2)
      defmodule Inner do
        def choose(i), do: i
      end
      defdelegate fetch(key), to: B
    end
    """

    assert %{modules: 2, clauses: 5, public: 3, specified: 1, branches: 1} =
             Metrics.source(source)
  end

  test "coupling counts a pair once per commit and excludes either edge direction and removed files" do
    graph = %{"a" => [{"b", :runtime}], "b" => [], "c" => [{"b", :export}]}
    log = Enum.map_join(1..3, "", fn i -> "@#{i}\nc\nb\na\na\nremoved\n" end)

    assert %{pairs: [{{"a", "c"}, 3}], widths: [3, 3, 3], touches: %{"b" => 3}} =
             Metrics.history(log, graph)
  end
end
