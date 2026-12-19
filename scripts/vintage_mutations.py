"""Run from PREME after MIX_ENV=test mix compile. Write each witness to OUT."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def mutations(plan):
    """Expand one edit at a time, independently of test cases or results."""
    labels = {"baseline"}
    for edit in plan["edits"]:
        if not isinstance(edit["find"], str) or not edit["find"]:
            raise ValueError("Expected a nonempty source fragment")
        replacements = edit["replace"]
        if not isinstance(replacements, dict) or not replacements:
            raise ValueError("Expected named replacements")
        for label, replacement in replacements.items():
            if not isinstance(replacement, str):
                raise ValueError(f"Expected replacement text for {label!r}")
            if label in labels or not re.fullmatch(r"[a-z0-9_]+", label):
                raise ValueError(f"Invalid or duplicate mutation label {label!r}")
            labels.add(label)
            yield label, edit["find"], replacement
    if len(labels) == 1:
        raise ValueError("Empty mutation plan")


def check_plans(paths):
    """Check every edit and test path without compiling or scoring mutations."""
    errors = []
    count = 0
    if not paths:
        sys.exit("No Vintage plans found")
    for path in paths:
        try:
            plan = json.loads(path.read_text())
            source = Path(plan["source"]).read_text()
            if not any(p.is_file() for p in Path().glob(plan["test"])):
                errors.append(f"{path}: no tests match {plan['test']}")
            for label, old, new in mutations(plan):
                count += 1
                matches = source.count(old)
                if matches != 1:
                    errors.append(f"{path}: {label} matches {matches} times")
                elif old == new:
                    errors.append(f"{path}: {label} makes no change")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            errors.append(f"{path}: {exc}")
    if errors:
        sys.exit("\n".join(errors))
    print(f"Verified {count} edits and test paths across {len(paths)} plans.")


def run(out, test, label, fault=None):
    args = ["elixir", "-pa", "_build/test/lib/*/ebin"]
    if fault is not None:
        path = out / f"{label}.exs"
        path.write_text("Code.put_compiler_option(:ignore_module_conflict, true)\n" + fault)
        args.extend(["-r", str(path)])
    args.extend(["-r", "test/test_helper.exs", "-r", test, "scripts/vintage_witness.exs"])
    log = out / f"{label}.log"
    report = out / f"{label}.txt"
    report.write_text("")
    try:
        with log.open("w") as stream:
            proc = subprocess.run(
                args, stdout=stream, stderr=subprocess.STDOUT, timeout=180,
                env={**os.environ, "ERL_FLAGS": "+S 3", "WITNESS_FILE": str(report)},
            )
    except subprocess.TimeoutExpired:
        return "timeout"
    lines = report.read_text().splitlines()
    witnesses = [s for s in lines if s.startswith("ASSERTION ")]
    if "COMPLETE" not in lines or "ERROR" in lines:
        return "error"
    if proc.returncode == 2 and witnesses:
        return "detected " + witnesses[0]
    if proc.returncode == 0 and not witnesses:
        return "passed"
    return "error"


def main(out, plan):
    out.mkdir(parents=True, exist_ok=True)
    test = plan["test"]
    source = Path(plan["source"]).read_text()
    edits = list(mutations(plan))
    baseline = run(out, test, "baseline")
    if baseline != "passed":
        sys.exit(f"Invalid baseline {baseline}, see {out}/baseline.log")
    failures = []
    for label, old, new in edits:
        if source.count(old) != 1:
            status = "stale"
        else:
            status = run(out, test, label, source.replace(old, new))
        print(label, status, flush=True)
        if not status.startswith("detected "):
            failures.append(label)
    if failures:
        sys.exit(f"Review {failures}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path, nargs="?")
    parser.add_argument("--plan", type=Path)
    parser.add_argument("--check-plans", action="store_true",
                        help="Check the source edits and test paths in all Vintage plans")
    args = parser.parse_args()
    if args.check_plans:
        if args.out or args.plan:
            parser.error("--check-plans takes no output directory or --plan")
        check_plans(sorted(Path("scripts").glob("vintage_*.json")))
    else:
        if not args.out:
            parser.error("specify an output directory or --check-plans")
        path = args.plan or Path("scripts/vintage_blocker_faults.json")
        main(args.out, json.loads(path.read_text()))
