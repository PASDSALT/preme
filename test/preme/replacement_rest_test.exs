defmodule Preme.ReplacementRestTest do
  use ExUnit.Case, async: true
  alias Preme.Oracle.ChoicePool

  test "replacement order must consume the final answer" do
    pool = ChoicePool.new(nil)
    entry = %{rest: [{"second", 2}], listed_eids: [1, 2]}
    pending = ChoicePool.put_replacement_rest(pool, :alice, entry)
    assert {:error, message} = ChoicePool.check_all_used(pending)
    assert message =~ "alice.replacement_order"
    assert message =~ "second"
    done = ChoicePool.put_replacement_rest(pool, :alice, %{entry | rest: []})
    assert :ok = ChoicePool.check_all_used(done)
  end
end
