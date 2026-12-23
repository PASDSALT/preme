defmodule Preme.ClauseRecorderContractTest do
  use ExUnit.Case

  test "stale names, arities and prefixes fail during compilation" do
    for opts <- [[functions: [:gone]], [functions: [present: 2]], [prefixes: ["gone_"]]] do
      assert_raise CompileError, ~r/ClauseRecorder.*matched no function/, fn ->
        Code.compile_string("""
        defmodule RecorderProbe do
          use Preme.Templates.ClauseRecorder, #{inspect(opts)}
          def present(x), do: x
        end
        """)
      end
    end
  end
end
