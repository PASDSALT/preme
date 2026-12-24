alias Preme.{CardDefinition, CardStore, Prompt}
alias Preme.Effects.{EachPlayer, VM}
alias Preme.Oracle.Setup

card = %CardDefinition{
  oracle_id: "sample",
  name: "Sample",
  types: [:creature],
  power: 1,
  toughness: 1,
  layout: "normal",
  supported?: true,
  abilities: []
}

empty = %{"filler" => 0}
store = CardStore.new([card])

rows =
  for count <- 0..3 do
    alice = Map.put(empty, "battlefield", List.duplicate("Sample", count))
    {:ok, state, _} = Setup.build(%{"setup" => %{"alice" => alice, "bob" => empty}}, store)
    oids = state.zones.battlefield
    ctx = %{controller_id: :alice}
    resume = %{frames: [], ctx: ctx, env: %{}, on_complete: nil}

    cases = [
      {EachPlayer, :handle_answer,
       %{
         question: EachPlayer.Sacrifice,
         current: {:alice, nil},
         waiting: [{:bob, nil}],
         answers: [],
         params: %{pred: :any, count: 2}
       }},
      {EachPlayer, :handle_answer,
       %{
         question: EachPlayer.Untap,
         current: {:alice, nil},
         waiting: [{:bob, nil}],
         answers: [],
         params: %{pred: :any, max: 2}
       }},
      {EachPlayer, :handle_answer,
       %{
         question: EachPlayer.KeepPerType,
         current: {:alice, nil},
         waiting: [{:bob, nil}],
         answers: [],
         params: %{allowed_types: [:artifact, :creature, :enchantment, :land, :planeswalker]}
       }},
      {VM, :handle_choose_objects_to_play,
       %{
         candidates: oids ++ [-1],
         opts: %{choose: 2},
         min: 1,
         max: 2
       }},
      {VM, :handle_choose_attach_host,
       %{src_oids: Enum.take(oids, 1), candidates: Enum.drop(oids, 1)}},
      {EachPlayer, :handle_answer,
       %{
         question: EachPlayer.ChooseAndMove,
         current: {:alice, nil},
         waiting: [{:bob, nil}],
         answers: [],
         params: %{
           from_zone: :battlefield,
           pred: :any,
           dest: :hand,
           opts: %{min: 1, max: 2}
         }
       }},
      {EachPlayer, :handle_answer,
       %{
         question: EachPlayer.Scry,
         current: {:alice, []},
         waiting: [],
         answers: [],
         params: %{}
       }},
      {VM, :handle_choose_mana, %{}}
    ]

    for {mod, fun, fields} <- cases, who <- [:self, :other] do
      meta = Map.merge(resume, fields)

      prompt = %Prompt{
        id: 1,
        kind: :choose_objects,
        player_id: :alice,
        options: %{},
        message: "Choose",
        continuation: {mod, fun, meta}
      }

      response =
        case who do
          :self ->
            mod.handle_player_departed(state, prompt, fun, meta, [])

          :other ->
            mod.handle_other_player_departed(
              %{state | pending_prompt: prompt},
              prompt,
              fun,
              {:bob, meta},
              []
            )
        end

      {mod, fun, who, response}
    end
  end

for {row, n} <- Enum.with_index(rows) do
  hash = :crypto.hash(:sha256, :erlang.term_to_binary(row, [:deterministic]))
  IO.puts("#{n} #{length(row)} #{Base.encode16(hash)}")
end
