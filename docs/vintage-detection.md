# How often do routine tests catch real implementation errors?

Start with cycle 26. Follow every Vintage batch from its first complete
candidate through five further merged cycles. Measure two things among
**confirmed, naturally occurring defects present at that checkpoint**
and discovered within that window.

| Question | Numerator | Denominator |
| --- | --- | --- |
| Did routine tests find it first? | First signal came from the scheduled suite | All known eligible root causes |
| Could the frozen suite detect it? | Confirmed catches using the original tests and budget | Confirmed catches plus confirmed misses |

Always show counts, unknown results and the number of batches. With no
denominator report **unmeasured**. If there are unknowns, also report
the range from treating all as misses to treating all as catches.
Undiscovered defects are absent from both denominators. These measurements
describe the observed candidates and search effort. They cannot establish
the probability of detecting every error a developer makes.

## Before looking at results

1. In the cycle report, name the batch, its risk tier, intended behavior,
   parent revision, Oracle pin, snapshot, test paths, seeds and budgets.
   Use the existing full engine suite at seed 17 and pinned Oracle checks
   as the common run. List any additional routine commands separately
   and attribute the first failure to the exact command. Keep independent
   games, reviews and mutation runs outside this run.
2. Save the first compiling implementation with its planned ordinary
   tests **before running the candidate checks or soliciting feedback**.
   Keep the source and test revision recoverable in git, including a
   failing candidate. Preserve the original input versions and local
   logs. Do not publish imported data. Add a batch to the
   [register](vintage-detection.json) even if it yields no defects.
   If the first run already happened, retain its actual revision and
   results. Document missing evidence and avoid substituting a green
   revision. Log earlier development catches separately.
3. Run the declared commands unchanged. Save all failures before fixes.
   Continue through remaining checks where possible. If one failure
   masks another, mark the second result unknown unless it can be
   isolated with the original tests. Keep normal release checks on the
   corrected revision.
4. Give a fresh reviewer the scope, rules and public interface. Have
   them commit expected behaviors and cases before seeing ordinary
   tests, prior findings, fixes or mutation scores. Run those cases
   against the same original candidate, including areas where the
   suite passed. Record review time, attempted cases, seeds and blocked
   setups. Set the review budget by risk tier before seeing test
   results. Keep that budget for green candidates too. Record extra
   investigation prompted by failures separately. Preserve independent
   findings even when they duplicate a test failure. Use recorded discovery order for attribution.

## When a failure appears

Reproduce with a public action trace and confirm the expected outcome
from the rules. Check the parent and frozen candidate to establish
origin. Count one cause once, even across multiple cards, tests or
reviewers. Include regressions to older behavior introduced by the
candidate. Keep pre-existing bugs, defects introduced during fixes,
wrong expectations, bad fixtures, build problems, unresolved findings
and injected changes separately in the report. Record why each was
excluded. Track late escapes after the cutoff separately too.

For each eligible cause, identify an original assertion or explicit
Oracle failure that distinguishes the faulty implementation from the
same implementation with just that cause fixed. Replay both using the
same frozen tests, inputs and seed. A new reproducer demonstrates the
bug but cannot earn a catch. A clean completed original run that
allows the bug through is a miss, including when it never exercises the
path. Timeouts, unrelated failures, missing inputs and inconclusive
comparisons stay unknown. Preserve the first-discovery channel even
if replay changes the assessment. Add a permanent regression and cite
the fix, trace and failing/passing checks in the cycle report.

For example, the [cycle 25 phasing finding](vintage-review-03.md)
predates the reviewed changes. It belongs in maintenance history.
The three injected search edits belong in the mutation scorecard.
Neither supplies a prospective observation. We lack comparable first
candidates for the earlier cycles.

## Recording and reporting

Run `mix preme.detection` at release and at each retrospective. An
optional path allows checking a draft. Each batch needs a unique name,
cycle, frozen PREME commit, evidence reference and defects array.
Set `through_cycle` to the latest completed cycle. The next cycle may
already be registered. Advance the counter at release, including when
all arrays are empty. The command detects missing cycles. Reconcile
batch names with the scorecard to catch missing batches within a cycle.

Illustrative input only, with one root cause discovered during review.

```json
{
  "through_cycle": 26,
  "batches": [{
    "batch": "26-example",
    "cycle": 26,
    "frozen": "0123456",
    "evidence": "cycle report, first candidate",
    "defects": [{
      "id": "26-example-1",
      "seen": 26,
      "first": "review",
      "result": "missed",
      "evidence": "cycle report, reproduction and fix"
    }]
  }]
}
```

Use a stable unique ID. Record the cycle of observation in `seen`.
For a discovery between releases use the latest completed cycle, or
the candidate's own cycle before its release. Use `suite`, `review`,
`game`, `later` (post-merge report) or `other` for the first signal.
Use `caught`, `missed` or `unknown` for frozen-suite replay. For an
ambiguous first signal use `other` and explain the uncertainty.
Update the originating batch when a later review confirms an escape.
Keep closed and provisional results separate. Cycle 26 closes after
cycle 31. At each checkpoint break down misses by risk tier, mechanism
and discovery channel, and compare review effort alongside counts.

At each five-cycle review, use a fresh reviewer for a second pass on
the existing seeded older-card sample. Freeze their expectations before
disclosing first-review results. Report additional **real** root causes
per reviewed batch and review hours, including zero findings. Replay
each against the original and expanded tests on the same faulty source.
Record the paired results separately. This checks whether the first
review improved detection beyond the examples it supplied.

## Calibrating injected faults

Keep the author's checks and the reviewer's targeted probes. Report
their original and expanded scores separately. Add a third, held-out
sample at each five-cycle review when historical cases are available.

- Before reading the new tests or their results, list all distinct
  real fixes from earlier closed batches with a reproducible witness.
  Record exclusions. For each risk tier, order eligible IDs by SHA-256
  of the UTF-8 string `17:` followed by the ID. Take the first five
  per tier, or all if fewer. Retain the draw even for blocked cases.
- Have an independent author recreate the same kind of mistake on a
  different applicable path. Commit the mapping and expected observable
  difference before running either suite. Keep the original bug's own
  regression and the private validating witness out of the scored tests.
  Validate each change on a clean baseline with that witness. Report
  equivalent, unreachable and unbuildable edits separately.
- Score identical edits against the release candidate's original and
  expanded suites, with identical source and inputs for the pair.
  Hold back results until both test sets are frozen. Report the paired
  outcomes alongside observed real misses by mechanism. Investigate
  disagreements and update shared testing practice. Never pool this
  score with real defects or use a mutation percentage as a release gate.
