defmodule Preme.ZoneEntryTest do
  use ExUnit.Case, async: true
  require Preme.ZoneEntry, as: ZoneEntry

  test "owner zones and redirect priority across ordinary and prohibited entries" do
    zones = [
      :stack,
      :battlefield,
      :exile,
      :command,
      {:hand, :b},
      {:graveyard, :b},
      {:library, :b}
    ]

    for owner <- [:a, :b],
        from <- zones,
        to <- zones,
        types <- [[], [:creature], [:instant], [:sorcery, :land]],
        lost <- [true, false] do
      normalized =
        case to do
          {kind, _} -> {kind, owner}
          shared -> shared
        end

      assert ZoneEntry.owner_zone(to, owner) == normalized
      assert ZoneEntry.departed_token(:token, from, to) == (from != :battlefield and from != to)
      refute ZoneEntry.departed_token(:card, from, to)
      prohibited = types in [[:instant], [:sorcery, :land]]

      expected =
        case {to, prohibited, from, lost} do
          {:battlefield, true, :stack, _} -> :graveyard
          {:battlefield, true, _, _} -> :drop
          {:battlefield, _, _, true} -> :drop
          {:stack, _, _, true} -> :drop
          _ -> :allow
        end

      assert ZoneEntry.decision(from, normalized, types, lost) == expected
    end
  end
end
