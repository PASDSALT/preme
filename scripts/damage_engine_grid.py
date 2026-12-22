#!/usr/bin/env python3
"""Cells for the engine comparison: writes them, predicts them with damage_model.py, compares.

python3 damage_engine_grid.py write CELLS.jsonl [random-count] [seed]
python3 damage_engine_grid.py compare CELLS.jsonl ENGINE.jsonl
The engine side is damage_engine_probe.exs. The engine's set of outcomes must equal the model's.
"""
import dataclasses, itertools, json, random, sys
from collections import Counter, defaultdict
import damage_model as M
from damage_model import Effect, Hit, Obj, Trigger, World, lethal

DOUBLE = {"furnace": "any", "dictate": "any", "violence": "a", "tyrant": "yours"}
SHIELD = {"next1": 1, "next3": 3, "next4": 4}


def effects(cell):
    an = [o["name"] for o in cell["a"]]; bn = [o["name"] for o in cell["b"]]; col = {o["name"]: o["color"] for o in cell["a"] + cell["b"]}
    side_b = tuple(bn + ["B"] + (["w"] if cell["loyalty"] else [])); out = []
    red = tuple(n for n in col if col[n] == "red") or ("nobody",)
    for i, (k, *to) in enumerate(cell["changes"]):
        n = f"{k}{i}"
        if k in ("furnace", "dictate"): out.append(Effect(n, "double"))
        elif k == "violence": out.append(Effect(n, "double", src=tuple(an)))
        elif k == "tyrant": out.append(Effect(n, "double", src=tuple(an), to=side_b))
        elif k == "armor": out.append(Effect(n, "each", 1, to=("B",)))
        elif k == "hekma": out.append(Effect(n, "each", 1, src=tuple(an), to=("B",)))
        elif k == "sphere": out.append(Effect(n, "each", 2, src=red, to=("B",)))
        elif k == "defender": out.append(Effect(n, "each", 1, to=tuple(bn)))   # the bodies are Clerics
        elif k in SHIELD: out.append(Effect(n, "shield", SHIELD[k], to=(to[0],)))
        elif k == "split": out += [Effect(f"{n}{t}", "shield", 2, to=(t,)) for t in to]
        elif k == "aura": out.append(Effect(n, "all", to=(to[0],)))
        elif k == "fog": out.append(Effect(n, "all", combat=True))
        elif k == "chomanno": out.append(Effect(n, "all", to=("b1",)))
        elif k == "everdawn": out.append(Effect(n, "all", to=("b1",), combat=True))
        elif k == "fogbank": out += [Effect(n, "all", to=("b1",), combat=True), Effect(n + "by", "all", src=("b1",), combat=True)]
        else: raise ValueError(k)
    for o in cell["a"] + cell["b"]:
        src = tuple(n for n in col if o["pro"] and col[n] == o["pro"])
        if src: out.append(Effect("pro" + o["name"], "all", src=src, to=(o["name"],)))
    return out


def triggers(cell):
    an = tuple(o["name"] for o in cell["a"]); bn = tuple(o["name"] for o in cell["b"]); ts = []
    for n in an + bn:
        ts += [Trigger(f"{n}|deals", (n,), group_to=True), Trigger(f"{n}|combat", (n,), combat=True, group_to=True), Trigger(f"{n}|combat to player", (n,), ("A", "B"), True),
               Trigger(f"{n}|combat to creature", (n,), an + bn, True), Trigger(f"{n}|is dealt", (), (n,), group_src=True)]
    return ts + [Trigger("side|yours to player", an, ("A", "B"), True), Trigger("side|yours combat", an, combat=True, group_to=True), Trigger("side|noncombat to opponent", an, ("B",), False)]


def world(cell):
    objs = {o["name"]: Obj(o["name"], s, power=o["p"], tough=o["t"], kw=frozenset(o["kw"]), toxic=o["toxic"]) for s, side in (("A", "a"), ("B", "b")) for o in cell[side]}
    if cell["loyalty"]: objs["w"] = Obj("w", "B", types=frozenset({"planeswalker"}), loyalty=cell["loyalty"])
    return World(life={"A": 60, "B": 60}, objs=objs, effects=effects(cell), triggers=triggers(cell))


def step_hits(cell, w, gone, step):
    """Combat damage assigned in one step: the least that is lethal to each blocker in turn (510.1)."""
    hits = []
    for a, d, bs in cell["attacks"]:
        def acts(n):
            k = w.objs[n].kw
            return n not in gone and w.objs[n].power > 0 and ("double strike" in k or ("first strike" in k) == (step == 1))
        live = [b for b in bs if b not in gone]
        if acts(a) and not (d == "w" and "w" in gone and not bs):
            left = w.objs[a].power; tr = "trample" in w.objs[a].kw and not (d == "w" and "w" in gone)
            if not bs: hits.append(Hit(a, d, left, True))
            else:
                for i, b in enumerate(live):
                    k = left if i == len(live) - 1 and not tr else min(left, lethal(w.objs[b], "deathtouch" in w.objs[a].kw))
                    hits.append(Hit(a, b, k, True)); left -= k
                if tr and left: hits.append(Hit(a, d, left, True))
        hits += [Hit(b, a, w.objs[b].power, True) for b in live if acts(b) and a not in gone]
    return hits


def predict(cell):
    outs = {}
    def go(w, gone, steps, rest):
        if not rest:
            alive = {n: o for n, o in w.objs.items() if n not in gone}; pos = lambda f: {n: f(n, o) for n, o in alive.items() if f(n, o)}
            rec = dict(steps=steps, life=w.life, poison={p: n for p, n in w.poison.items() if n}, dead=sorted(gone), marked=pos(lambda n, o: o.marked),
                       minus=pos(lambda n, o: start[n].tough - o.tough), loyalty=pos(lambda n, o: o.loyalty))
            outs[json.dumps(rec, sort_keys=True)] = 1; return
        hits = cell["hits"] if rest[0] == 0 else step_hits(cell, w, gone, rest[0])
        hits = [Hit(*h) if isinstance(h, (list, tuple)) else h for h in hits]
        if not [h for h in hits if h.n > 0]: return go(w, gone, steps, rest[1:])
        for r, objs in M.deal(w, hits):
            left = [dataclasses.replace(e, n=e.n - r["prevented"].get(e.name, 0)) if e.kind == "shield" else e for e in w.effects]
            left = [e for e in left if not (e.kind == "shield" and e.n <= 0)]
            trig = sorted([*t.split("|"), n] for t, ns in r["triggers"].items() for n in ns)
            st = [dict(dealt=[list(x) for x in r["dealt"]], gains=[list(g) for g in r["gains"]], triggers=trig, excess=r["excess"])] if r["dealt"] else []
            go(dataclasses.replace(w, life=r["life"], poison=defaultdict(int, r["poison"]), objs=objs, effects=left), gone | set(r["dead"]), steps + st, rest[1:])
    w = world(cell); start = dict(w.objs)
    if cell["attacks"]:
        inv = [n for a, _, bs in cell["attacks"] for n in [a] + bs]
        go(w, frozenset(), [], [1, 2] if any({"first strike", "double strike"} & w.objs[n].kw for n in inv) else [2])
    else: go(w, frozenset(), [], [0])
    return set(outs)


def O(name, p, t, *kw, toxic=0, color=None, pro=None): return dict(name=name, p=p, t=t, kw=list(kw), toxic=toxic, color=color, pro=pro)


def cell(id, a, b, attacks=None, shot=None, fight=False, changes=(), loyalty=0):
    hits = [["a1", to, n] for to, n in shot] if shot else [["a1", "b1", a[0]["p"]], ["b1", "a1", b[0]["p"]]] if fight else None
    return dict(id=id, a=a, b=b, attacks=attacks, shot=shot, fight=fight, hits=hits, changes=[list(c) for c in changes], loyalty=loyalty)


CHANGES = [(), ("furnace",), ("violence",), ("tyrant",), ("armor",), ("hekma",), ("sphere",), ("defender",), ("fog",), ("next1", "B"), ("next3", "B"), ("next3", "b1"), ("next4", "B"),
           ("next3", "a1"), ("split", "B", "b1"), ("aura", "b1"), ("chomanno",), ("everdawn",), ("fogbank",)]
PAIRS = [("furnace", "dictate"), ("furnace", "armor"), ("furnace", ("next3", "B")), ("furnace", ("next3", "b1")), ("violence", ("split", "B", "b1")), ("tyrant", "armor"), ("furnace", "defender"),
         ("armor", ("next3", "B")), ("defender", ("next3", "b1")), ("armor", "sphere"), (("next1", "B"), ("next3", "B")), (("next1", "b1"), ("next3", "b1")), ("fog", ("next3", "B")), ("furnace", "fog")]
KWS = [(), ("lifelink",), ("deathtouch",), ("infect",), ("wither",), ("infect", "lifelink"), ("deathtouch", "lifelink"), ("trample",), ("first strike",), ("double strike",)]
lst = lambda c: [c] if isinstance(c, str) else list(c)


def fixed():
    """Every shape by keyword set, amount and change (single changes and fourteen pairs)."""
    mods = [[lst(c)] if c else [] for c in CHANGES] + [[lst(x) for x in p] for p in PAIRS]
    combat = {"player": [["a1", "B", []]], "creature": [["a1", "B", ["b1"]]], "planeswalker": [["a1", "w", []]], "two to player": [["a1", "B", []], ["a2", "B", []]],
              "player and creature": [["a1", "B", []], ["a2", "B", ["b1"]]], "two blockers": [["a1", "B", ["b1", "b2"]]], "trampler and another": [["a1", "B", ["b1"]], ["a2", "B", []]]}
    shots = {"player": ["B"], "creature": ["b1"], "planeswalker": ["w"], "own controller": ["A"], "player and creature": ["B", "b1"], "three kinds": ["b1", "w", "B"], "both players": ["A", "B"], "two creatures": ["b1", "b2"]}
    for kw, amt, m in itertools.product(KWS, (0, 1, 3, 5), mods):
        tag = f"{'+'.join(kw) or 'plain'}/{amt}/{'&'.join('-'.join(c) for c in m) or 'none'}"
        a = [O("a1", amt, 5, *kw, color="red"), O("a2", 2, 5)]; b = [O("b1", 2, 4), O("b2", 1, 2)]
        for n, at in combat.items():
            at2 = json.loads(json.dumps(at)); aa = a
            if n in ("trampler and another", "two blockers") and "trample" not in kw: aa = [O("a1", amt, 5, *kw, "trample", color="red"), a[1]]
            yield cell(f"combat {n}/{tag}", aa, b, attacks=at2, changes=m, loyalty=4)
        if not {"trample", "first strike", "double strike"} & set(kw) and amt:
            for n, to in shots.items(): yield cell(f"shot {n}/{tag}", a, b, shot=[[t, amt] for t in to], changes=m, loyalty=4)
            yield cell(f"fight/{tag}", a, b, fight=True, changes=m, loyalty=4)


def rand(n, seed):
    r = random.Random(seed); kws = ["lifelink", "deathtouch", "infect", "wither", "trample", "first strike", "double strike"]
    for i in range(n):
        def body(nm, side): return O(nm, r.choice([0, 1, 1, 2, 2, 3, 4]), r.randint(1, 6), *[k for k in kws if r.random() < .22], toxic=r.choice([0, 0, 0, 0, 1, 2]), color=r.choice([None, "red", "black"]), pro=r.choice(["red", "black"]) if side == "b" and r.random() < .12 else None)
        a = [body(f"a{j + 1}", "a") for j in range(r.randint(1, 3))]; b = [body(f"b{j + 1}", "b") for j in range(r.randint(1, 3))]
        at = [[o["name"], "w" if r.random() < .2 else "B", []] for o in a]
        for o in b:
            if r.random() < .7: r.choice(at)[2].append(o["name"])
        c = r.sample(CHANGES + [("next1", "a1"), ("next3", "w"), ("next4", "b1"), ("dictate",)], r.choice([0, 1, 1, 2, 2]))
        yield cell(f"random {seed}/{i}", a, b, attacks=at, changes=[x for x in c if x], loyalty=r.choice([3, 5]))


def compare(cells, engine):
    n = Counter(); bad = defaultdict(list)
    for lc, le in zip(open(cells), open(engine)):
        c, e = json.loads(lc), json.loads(le); assert c["id"] == e["id"]; n["cells"] += 1
        want = {k: json.loads(k) for k in predict(c)}
        if any(p >= 10 for w in want.values() for p in w["poison"].values()): n["skipped, ten poison ends the game"] += 1; continue
        if "error" in e: n["error"] += 1; bad["error " + e["error"][:90]].append(c["id"]); continue
        got = {json.dumps(x, sort_keys=True): x for x in e["outcomes"]}
        n["several legal results"] += len(want) > 1
        if set(want) == set(got): n["same"] += 1; continue
        drop = lambda s: {json.dumps({**x, "steps": [{k: v for k, v in t.items() if k != "excess"} for t in x["steps"]]}, sort_keys=True) for x in s.values()}
        dw, dg = drop(want), drop(got)
        kind = "only excess differs" if dw == dg else "illegal result" if dg - dw else "legal result not offered"
        n[kind] += 1; bad[kind].append(c["id"])
    print(dict(n))
    for k, ids in sorted(bad.items()): print(f"{len(ids):6} {k}: {ids[:6]}")
    json.dump(bad, open(engine + ".bad.json", "w"))


def show(cells, engine, id):
    for lc, le in zip(open(cells), open(engine)):
        c = json.loads(lc)
        if c["id"] == id:
            print(json.dumps(c)); e = json.loads(le); g = {json.dumps(x, sort_keys=True) for x in e.get("outcomes", [])}; w = predict(c)
            for t, s in (("engine only", g - w), ("model only", w - g), ("both", g & w)): print(t, len(s)); [print("   ", x) for x in sorted(s)[:4]]
            print(e.get("error", ""))


if __name__ == "__main__":
    cmd, f, *rest = sys.argv[1:]
    if cmd == "write":
        cs = list(fixed()) + list(rand(int(rest[0]) if rest else 4000, int(rest[1]) if len(rest) > 1 else 1))
        with open(f, "w") as fh: [fh.write(json.dumps(c) + "\n") for c in cs]
        print(len(cs), "cells")
    elif cmd == "compare": compare(f, rest[0])
    elif cmd == "show": show(f, rest[0], rest[1])
