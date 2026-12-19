"""Rank candidate Vintage batches from mix preme.coverage --jsonl output."""

import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re


def family(text):
    # Group printed keyword quantities, keeping costs and separate clauses distinct.
    match = re.fullmatch(r"([A-Za-z][A-Za-z' -]*) [1-9][0-9]*", text)
    return f"{match[1]} N" if match else text


def candidates(records):
    missing = defaultdict(set)
    cards = {}
    for row in records:
        oid = row["oracle_id"]
        if row["record"] == "card":
            cards[oid] = row
        elif row["record"] == "ability" and not row["matched"]:
            missing[oid].add(family(row["normalized"]))

    ready = Counter()
    total = Counter()
    for oid, groups in missing.items():
        total.update(groups)
        if len(groups) == 1 and not cards[oid]["blockers"]:
            ready.update(groups)

    # Include families whose other blockers make the immediate return zero.
    for group in sorted(total, key=lambda k: (-ready[k], -total[k], k)):
        yield ready[group], total[group], group


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path)
    parser.add_argument("--top", type=int, default=25, help="0 lists every family")
    args = parser.parse_args()
    if args.top < 0:
        parser.error("--top must be nonnegative")
    print("potential_cards\taffected_cards\tunmatched_family")
    with args.report.open(encoding="utf-8") as stream:
        for index, (ready, total, name) in enumerate(candidates(map(json.loads, stream))):
            if args.top and index == args.top:
                break
            print(ready, total, name.replace("\n", " ").replace("\t", " "), sep="\t")
