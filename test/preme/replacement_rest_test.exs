defmodule Preme.ReplacementRestTest do
  use ExUnit.Case, async: true
  alias Preme.Oracle.ChoicePool

  test "only competitors from the initial ranking can remain" do
    pool = ChoicePool.new(nil)
    entry = %{rest: [{"second", 2}], listed_eids: MapSet.new([1])}
    pending = ChoicePool.put_replacement_rest(pool, :alice, entry)
    assert {:error, message} = ChoicePool.check_all_used(pending)
    assert message =~ "alice.replacement_order"
    assert message =~ "second"

    done =
      ChoicePool.put_replacement_rest(pool, :alice, %{entry | listed_eids: MapSet.new([1, 2])})

    assert :ok = ChoicePool.check_all_used(done)
  end
end
