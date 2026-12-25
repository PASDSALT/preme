# Adding a question for several players

Paths below start in `lib/preme/`. See also [Adding a filter](adding-a-filter.md),
[Adding an event](adding-an-event.md),
[Adding an effect shape](adding-an-effect-shape.md),
[Adding a condition](adding-a-condition.md), and
[Adding an amount](adding-an-amount.md).

Use `Preme.Effects.EachPlayer` (`effects/each_player.ex`) whenever an effect asks
one or more players in sequence, remembers their answers, and carries all results
out together (CR 101.4). You do not write a loop, departure handlers, or
determinization plumbing; `EachPlayer` owns APNAP ordering, all four departure
cases (CR 800.4a/f), prior and skip event ordering, `options.earlier_choices`
(CR 101.4b), and fail-closed determinization.

1. Create a question module under `effects/each_player/<name>.ex` with
   `@behaviour Preme.Effects.EachPlayer`. Implement all six required callbacks
   (there are no optional callbacks and no silent defaults; missing any callback
   fails compilation with `--warnings-as-errors`):
   - `ask/5` (`state, pid, subject, params, run_ctx`) — compute legal options
     from live `state` and return `:skip`, `{:skip, events}`, `{:auto, value}`,
     `{:replace, next_subject}`, or `{:ask, %{kind, message, options}}`. Do not
     populate `earlier_choices` manually; `EachPlayer` attaches it from earlier
     live public answers.
   - `accept/6` (`state, prompt, answer, subject, params, run_ctx`) — validate
     `answer` and return `{:ok, value}`, `{:more, next_subject}` (for two-step
     choices such as "unless"), or `{:error, reason}`. Keep public values plain
     JSON-friendly data (booleans, lists of object IDs, or maps).
   - `finish/4` (`state, live_answers, params, run_ctx`) — consume surviving live
     players' answers in asking order and return `:noop`, `{:events, batch}`,
     `{:effect, op}`, or `{:pipeline, pre_events, batch, {mod, fun, extra}}`.
   - `public?/2` (`value_or_pending, params`) — return `true` when an answer (or
     `:pending` for waiting seats) is public under CR 101.4b, and `false` when it
     chooses a card in a hidden zone or makes a secret choice under CR 101.4a.
     Hidden answers are omitted from `earlier_choices` and refuse
     `Preme.Determinize.sample/4` after being recorded.
   - `pinned_hidden_ids/2` (`state, each`) — return hidden-zone card IDs that
     were publicly revealed across earlier, waiting, or skipped seats before the
     loop started so `Preme.Determinize.sample/4` keeps them intact and in
     position before assigning exchangeable hidden slots. Return `[]` when no
     extra public reveals need pinning (do not pin private looks for other
     seats, such as scry or surveil).
   - `map_hidden_ids/4` (`state, prompt, each, swap_id`) — return `:none` when no
     hidden card IDs are stored in `each` or `prompt.options`. If you snapshot
     unobserved hidden IDs in `waiting`, validate them against `state` and remap
     them with `swap_id`, returning `{:ok, prompt, each}` or
     `{:error, :incompatible_checkpoint}`.
2. Start the loop from `effects/vm.ex` or `effects/library_actions.ex` with
   `EachPlayer.start/7` (for `[pid]`) or `EachPlayer.start_items/7` (for
   `[{pid, subject}]`). The default `order: :apnap` orders live seats starting
   with the active player; pass `order: :given` only when the rules require
   printed or caller order (CR 608.2c). Do not add a new handler to `prompt.ex`,
   `effects/departure.ex`, or `determinize_prompt/3`.
3. If your prompt uses a new `Prompt.kind()`, register it in `prompt.ex`,
   `projection/view.ex`, `projection/facts.ex`, `playtest/policy/heuristic.ex`,
   and the oracle runner (`oracle/preflight.ex`, `oracle/step_executor.ex`).
   Existing prompt kinds (`:choose_option`, `:choose_objects`, `:confirm_may`,
   etc.) work with `EachPlayer` immediately.
4. Run `mix test test/preme/each_player_grid_test.exs`. That test discovers every
   `@behaviour Preme.Effects.EachPlayer` module from `:application.get_key(:preme, :modules)`
   and will fail until you add a 3-player fixture covering nobody leaving, asked
   player leaving, waiting player leaving, earlier player leaving, illegal answer,
   binary save/load, `earlier_choices` visibility, and determinization before and
   after the first answer, and update `@expected_question_count` and
   `@expected_grid_cases`.
5. Run `scripts/architecture/check.sh` and `mix preme.mutate --check`.

Follow the [card and release checks](adding-an-event.md#card-and-release-checks)
after changing grammar, support or engine behavior.
