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

  test "only the owning function may use the key, even in the same file" do
    code = ~S"""
    defp follow_effect_zone_moves(env) when is_map(env), do: env[:"$moved_objects"]
    defp other(env), do: Map.fetch!(env, :"$moved_objects")
    """

    assert [error] = Boundaries.source("lib/preme/ir/eval.ex", Code.string_to_quoted!(code))
    assert error =~ "other"
    assert error =~ "$moved_objects"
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
