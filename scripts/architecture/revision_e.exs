# In the isolated reference checkout only, expose the original private clauses.
defmodule RevisionEReplay do
  alias Preme.{CardDefinition, CardStore, EventPipeline, Events}
  alias Preme.Effects.VM
  alias Preme.IR.Validator
  alias Preme.Oracle.{ManaPlanning, Setup}
  alias Preme.Replacements.Plan

  def record(label, rows) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
    IO.puts("#{label} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
  end

  defp original(file, first, last) do
    source = File.read!("lib/preme/#{file}.ex")
    [_, tail] = String.split(source, "  defp #{first}(", parts: 2)
    "  defp #{first}(" <> hd(String.split(tail, "  defp #{last}(", parts: 2))
  end

  def reference do
    unless Code.ensure_loaded?(ManaPlanning) do
      search =
        original("oracle/step_executor", "multiset_combinations", "handle_mana_payment") <>
          original(
            "oracle/step_executor",
            "plan_all_explicit_pay_choices",
            "activate_explicit_pay_items"
          ) <>
          original("oracle/step_executor", "compute_deficit", "solver_cost_for_any_type")

      ledger =
        original("replacements", "record_consumed_shields", "collect_leaving_battlefield_oids")

      Code.compile_string("""
      defmodule ReferencePlans do
        alias Preme.{CostSolver, ManaPool, Events}
        #{String.replace(search, "defp plan_all_explicit_pay_choices(", "def plans(")}
        #{ledger}
        def complete(plan, idx, item, mode) do
          updated = record_consumed_shields(%{plan | items: Map.put(plan.items, idx, item)}, item)
          if mode == :departure, do: updated, else: record_item_reservations(updated, item)
        end
      end
      """)
    end
  end

  def payments do
    mod = if Code.ensure_loaded?(ManaPlanning), do: ManaPlanning, else: ReferencePlans

    for n <- 0..4,
        cost <- [
          %{},
          %{generic: 2},
          %{G: 1, S: 1},
          %{{:hybrid, :W, :U} => 2},
          %{{:hybrid_2, :G} => 1}
        ],
        pool <- [%{}, %{U: 1}],
        snow <- [true, false],
        opts <- [%{}, %{helpers: %{convoke: [], delve: [7], improvise: []}}] do
      candidates =
        for {effect, id} <-
              Enum.with_index([{:add_mana_choice, [:W, :U, :G], 1}, {:add_mana, :C, 2}]),
            do: %{ab_id: id, ability: %{effect: effect}}

      item = %{obj: %{supertypes: if(snow, do: [:snow], else: [])}, candidates: candidates}
      apply(mod, :plans, [List.duplicate(item, n), pool, cost, opts])
    end
  end

  def reservations do
    mod = if Code.ensure_loaded?(Plan), do: Plan, else: ReferencePlans

    for mode <- [:departure, :normal],
        amount <- [-2, 0, 1],
        dest <- [:battlefield, :exile],
        rem <- [0, 2] do
      plan = %{
        items: %{},
        consumed_shields: MapSet.new(),
        shield_remaining: %{},
        reserved_life_paid: %{alice: 1},
        reserved_return_oids: MapSet.new([3])
      }

      item = %{
        done: [
          struct(Events.RegeneratePermanent, shield_effect_id: 1),
          struct(Events.UpdatePreventionShield, effect_id: 2, remaining: rem)
        ],
        side_done: [
          struct(Events.LifeChange, player_id: :alice, delta: amount),
          struct(Events.MoveZone, object_id: 4, to: dest)
        ]
      }

      apply(mod, :complete, [plan, 0, item, mode])
    end
  end

  def optional do
    for op <- [
          {:mill, :controller, 2},
          {:sacrifice_by, :controller, :self},
          {:attach_self, :self},
          {:choose_and_move, :controller, :battlefield, :self, :hand, %{}},
          {:draw_cards, :may_player, 1}
        ],
        inner <- [op, {:let, :x, op, :noop}, {:let_objects, :x, :self, op}, {:let_int, :x, 1, op}],
        tree <- [inner, {:seq, [inner, :noop]}] do
      {VM.may_action_tag(tree), VM.effective_may_guard(tree)}
    end
  end

  def referents do
    for event <- [
          :dies,
          :cast_spell,
          :life_gained,
          :leaves_battlefield,
          {:any_of, [:dies, :cast_spell]}
        ],
        filter <- [:self, :controller, nil],
        grant <- [false, true],
        effect <- [
          {:draw_cards, :triggering_player, 1},
          {:destroy, :triggering_object},
          {:destroy, :grantor},
          {:draw_cards, :controller, :event_amount}
        ] do
      Validator.validate_ability(
        %{kind: :triggered, event: event, filter: filter, effect: effect},
        allow_grantor?: grant
      )
    end
  end

  def finish(state, :done, caller, batch), do: {state, caller, batch}

  def graveyards do
    card = %CardDefinition{
      oracle_id: "test",
      name: "Card",
      layout: "normal",
      types: [:artifact],
      supported?: true
    }

    for a <- 0..3, b <- 0..3 do
      side = fn n -> %{"hand" => List.duplicate("Card", n), "filler" => 0} end

      {:ok, state, _} =
        Setup.build(
          %{"setup" => %{"alice" => side.(a), "bob" => side.(b)}},
          CardStore.new([card])
        )

      moves =
        for pid <- [:alice, :bob],
            oid <- state.zones[{:hand, pid}],
            do: %Events.MoveZone{
              object_id: oid,
              to: {:graveyard, pid},
              controller_id: pid,
              reason: :effect,
              position: :top
            }

      EventPipeline.apply_all_with_batch_events(state, moves, {__MODULE__, :finish, :done}, [
        :prior
      ])
      |> walk()
    end
  end

  defp walk({:awaiting_input, _, prompt, state, _} = result) do
    {EventPipeline, :handle_graveyard_order, ctx} = prompt.continuation
    cards = prompt.options.cards

    {:error, :invalid_graveyard_order} =
      EventPipeline.handle_graveyard_order(state, prompt, [], ctx)

    next = EventPipeline.handle_graveyard_order(state, prompt, Enum.reverse(cards), ctx)
    {result, walk(next)}
  end

  defp walk({_, _, _} = result), do: result
end

alias RevisionEReplay, as: Replay
Replay.reference()

for name <- [:payments, :reservations, :optional, :referents, :graveyards],
    do: Replay.record(name, apply(Replay, name, []))
