"""Run with PYTHONPATH pointing to the independent damage_engine_grid and damage_model modules."""
import json
import random
from collections import defaultdict
from pathlib import Path

from damage_engine_grid import fixed, predict

groups = defaultdict(list)
for cell in fixed():
    shape, keyword, amount, changes = cell["id"].split("/")
    if amount in ("3", "5") and keyword not in ("infect", "infect+lifelink"):
        groups[shape, changes].append(cell)

rng = random.Random(616)
path = Path(__file__).resolve().parents[1] / "test/fixtures/damage.jsonl"
with path.open("w") as out:
    for key, choices in sorted(groups.items()):
        cell = rng.choice(choices)
        answers = [json.loads(row) for row in sorted(predict(cell))]
        print(json.dumps([cell, answers], separators=(",", ":")), file=out)
