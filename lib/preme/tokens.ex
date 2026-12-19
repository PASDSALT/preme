defmodule Preme.Tokens do
  @moduledoc """
  Constructs `%Preme.CardDefinition{}` records for creature tokens defined by
  the text of the spell or ability that creates them (CR 111.1–111.4).

  Coexists with CR 111.10 predefined tokens (`:treasure`, `:food`) loaded from
  Scryfall data into `GameState.predefined_tokens`.
  """

  alias Preme.CardDefinition

  @doc """
  Builds a `%Preme.CardDefinition{}` from a validated custom token spec map and
  printed keyword list (CR 111.3, CR 111.4).

  When `spec[:name]` is omitted or `nil`, sets `name` to
  `Enum.join(subtypes, " ") <> " Token"` per CR 111.4.
  """
  @spec build_definition(map(), [term()]) :: CardDefinition.t()
  def build_definition(
        %{
          colors: colors,
          types: types,
          subtypes: subtypes
        } = spec,
        keywords \\ []
      )
      when is_list(colors) and is_list(types) and is_list(subtypes) and is_list(keywords) do
    power = Map.get(spec, :power)
    toughness = Map.get(spec, :toughness)
    supertypes = Map.get(spec, :supertypes, [])

    name =
      case Map.get(spec, :name) do
        n when is_binary(n) and n != "" -> n
        _ -> default_token_name(subtypes)
      end

    kw_abilities =
      case keywords do
        [] ->
          []

        kws ->
          [
            %{
              id: {:line, 1},
              line: 1,
              kind: :keyword,
              keywords: kws
            }
          ]
      end

    extra_abilities =
      spec
      |> Map.get(:abilities, [])
      |> Enum.with_index(length(kw_abilities) + 1)
      |> Enum.map(fn {ab, idx} -> stamp_token_ability(ab, idx) end)

    abilities = kw_abilities ++ extra_abilities

    %CardDefinition{
      oracle_id:
        synthetic_token_id(%{
          name: name,
          power: power,
          toughness: toughness,
          colors: colors,
          supertypes: supertypes,
          types: types,
          subtypes: subtypes,
          keywords: keywords,
          extra_abilities: extra_abilities
        }),
      name: name,
      layout: "token",
      mana_cost: nil,
      mana_value: 0,
      supertypes: supertypes,
      types: types,
      subtypes: subtypes,
      colors: colors,
      power: power,
      toughness: toughness,
      loyalty: nil,
      oracle_text: "",
      stripped_text: "",
      abilities: abilities,
      supported?: true
    }
  end

  # CR 111.4: Default token name is its subtype(s) plus the word "Token".
  defp stamp_token_ability(%{kind: :static_group, statics: subs} = ab, idx) when is_list(subs) do
    stamped_subs =
      subs
      |> Enum.with_index(1)
      |> Enum.map(fn {sub, sub_idx} ->
        sub
        |> Map.put(:id, {:line, idx, sub_idx})
        |> Map.put(:line, idx)
      end)

    ab
    |> Map.put(:id, {:line, idx})
    |> Map.put(:line, idx)
    |> Map.put(:statics, stamped_subs)
  end

  defp stamp_token_ability(ab, idx) do
    ab
    |> Map.put(:id, {:line, idx})
    |> Map.put(:line, idx)
  end

  defp default_token_name([]), do: "Token"
  defp default_token_name(subtypes), do: Enum.join(subtypes, " ") <> " Token"

  defp synthetic_token_id(%{
         name: name,
         power: power,
         toughness: toughness,
         colors: colors,
         supertypes: supertypes,
         types: types,
         subtypes: subtypes,
         keywords: keywords,
         extra_abilities: extra_abilities
       }) do
    color_str = Enum.map_join(colors, ",", &Atom.to_string/1)
    super_str = Enum.map_join(supertypes, ",", &Atom.to_string/1)
    type_str = Enum.map_join(types, ",", &Atom.to_string/1)
    sub_str = Enum.join(subtypes, "_")
    kw_str = Enum.map_join(keywords, ",", &format_keyword/1)

    pt_str =
      if is_integer(power) and is_integer(toughness), do: "#{power}/#{toughness}", else: "-"

    ab_suffix =
      if extra_abilities == [] do
        ""
      else
        hash =
          extra_abilities
          |> :erlang.term_to_binary()
          |> then(&:crypto.hash(:sha256, &1))
          |> Base.encode16(case: :lower)
          |> binary_part(0, 12)

        ":ab=" <> hash
      end

    "token:#{name}:#{pt_str}:#{color_str}:#{super_str}:#{type_str}:#{sub_str}:#{kw_str}#{ab_suffix}"
  end

  defp format_keyword(kw) when is_atom(kw), do: Atom.to_string(kw)
  defp format_keyword(kw), do: inspect(kw)
end
