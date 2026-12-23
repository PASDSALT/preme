defmodule Preme.Tokens do
  @moduledoc """
  Constructs synthetic `%Preme.CardDefinition{}` records for custom tokens
  defined by the text of the spell or ability that creates them
  (CR 111.1–111.4).

  Supports both creature tokens (with integer power and toughness) and
  noncreature tokens (with `nil` power and toughness), optional explicit
  names, supertypes, printed keywords, and extra compiled abilities. Called by
  `Preme.Effects.VM` during token-creation instructions.

  Coexists with CR 111.10 predefined tokens (such as `:treasure`, `:food`,
  `:clue`, `:blood`, `:map`, `:powerstone`, and others) loaded via
  `Preme.CardStore` into `GameState.predefined_tokens`.
  """

  alias Preme.CardDefinition

  @doc """
  Builds a `%Preme.CardDefinition{}` from a custom token specification map and
  an optional list of printed keywords (CR 111.3, CR 111.4).

  ## Specification keys

  - `:colors` (required) — list of color atoms (`Preme.ManaTypes.colors/0`).
  - `:types` (required) — list of card-type atoms (e.g. `[:creature]`).
  - `:subtypes` (required) — list of subtype strings (e.g. `["Warrior"]`).
  - `:name` (optional) — explicit token name; when omitted, `nil`, or `""`,
    defaults to `Enum.join(subtypes, " ") <> " Token"` (or `"Token"` when
    `subtypes` is empty) per CR 111.4.
  - `:power` / `:toughness` (optional) — integer base power and toughness for
    creature tokens, or `nil` for noncreature tokens.
  - `:supertypes` (optional) — list of supertype atoms (defaults to `[]`).
  - `:abilities` (optional) — list of compiled ability maps granted to the
    token (defaults to `[]`).

  ## Ability IDs and defaults

  Non-empty `keywords` are wrapped into a single `:keyword` ability stamped
  with `id: {:line, 1}`. Any entries in `spec[:abilities]` are stamped
  sequentially after it (`{:line, idx}`, with `:static_group` children stamped
  `{:line, idx, sub_idx}`) so layer evaluation sees unique ability IDs.

  The returned `%Preme.CardDefinition{}` always has `layout: "token"`,
  `mana_cost: nil`, `mana_value: 0` (CR 111.3, CR 202.3a), `loyalty: nil`,
  empty text fields, `supported?: true`, and a deterministic synthetic
  `oracle_id` (`"token:..."`) incorporating a 12-hex-character SHA-256 hash
  when extra abilities are present.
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

  # Assign unique `{:line, idx}` IDs (and `{:line, idx, sub_idx}` for
  # `:static_group` children) so characteristics/layer evaluation can track
  # each ability on a custom token independently.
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

  # CR 111.4: Default token name is its subtype(s) plus the word "Token"
  # (or `"Token"` when created with no subtypes).
  defp default_token_name([]), do: "Token"
  defp default_token_name(subtypes), do: Enum.join(subtypes, " ") <> " Token"

  # Deterministic synthetic `oracle_id` keyed by token characteristics (plus a
  # truncated SHA-256 digest of stamped extra abilities when present).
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
