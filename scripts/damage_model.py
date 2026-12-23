#!/usr/bin/env python3
"""A small model of damage, written from the Comprehensive Rules (November 6, 2026) alone.

It was written without reading preme's damage code. Rule numbers are in the comments.
A prediction is the SET of legal outcomes, because the affected player or controller may choose
the order of replacement and prevention effects and how a shield is spread (616.1, 615.7).

Usage: python3 damage_model.py check            rules examples and rulings
       python3 damage_model.py faults           break the model on purpose; the checks must notice
       python3 damage_model.py triggers > test/fixtures/damage_triggers.json
       python3 damage_model.py grid OUT.jsonl   predictions for generated combinations
"""
import dataclasses, itertools, json, sys
from collections import defaultdict
from dataclasses import dataclass, field

FAULT = None  # name of a planted fault, used only by `faults`


@dataclass(frozen=True)
class Obj:
    """A permanent or spell. `types` empty means a spell or other nonpermanent source."""
    name: str
    ctrl: str
    types: frozenset = frozenset({"creature"})
    power: int = 0
    tough: int = 0
    loyalty: int = 0
    defense: int = 0
    kw: frozenset = frozenset()
    toxic: int = 0
    marked: int = 0
    tags: frozenset = frozenset()


@dataclass(frozen=True)
class Hit:
    """One source dealing one amount to one recipient. Simultaneous hits form a batch."""
    src: str
    to: str
    n: int
    combat: bool = False
    sure: bool = False             # can't be prevented (615.12)
    done: frozenset = frozenset()  # effects already applied to this event (614.5)


@dataclass(frozen=True)
class Effect:
    """A replacement or prevention effect. `src`, `to` and `combat` limit what it applies to."""
    name: str
    kind: str                      # double plus redirect instead | all each shield next whole | infect wither
    n: int = 0
    src: tuple = ()                # empty: any source
    to: tuple = ()                 # empty: any recipient
    combat: object = None          # True, False or None for either
    new: str = ""                  # redirect: the new recipient
    gain: str = ""                 # who gains life equal to the damage prevented (Awe Strike)

    def fits(self, h):
        return (h.n > 0 and self.kind not in AS_IF and self.name not in h.done and (not self.src or h.src in self.src)
                and (not self.to or h.to in self.to) and self.combat in (None, h.combat)
                and not (self.kind == "redirect" and h.to == self.new))


PREVENT = {"all", "each", "shield", "next", "whole"}
AS_IF = {"infect", "wither"}       # "as though its source had ...": changes the result, not the damage


@dataclass(frozen=True)
class Trigger:
    """The axes of a damage trigger. A group on one side means that side doesn't split occurrences."""
    name: str
    src: tuple = ()
    to: tuple = ()
    combat: object = None
    group_src: bool = False        # "one or more ...", or a passive "is dealt damage"
    group_to: bool = False         # "to one or more ...", or no recipient named
    least: int = 1

    def fire(self, hits):
        """Amounts of each occurrence, one entry per trigger (603.2c, 120.9)."""
        return tuple(sorted(n for _, _, n in self.observations(hits)))

    def observations(self, hits):
        got = defaultdict(int)
        for h in hits:
            if (not self.src or h.src in self.src) and (not self.to or h.to in self.to) and self.combat in (None, h.combat):
                gs = self.group_src and FAULT != "passive trigger counts sources"
                gt = self.group_to and FAULT != "source trigger counts recipients"
                got[(None if gs else h.src, None if gt else h.to)] += h.n
        return [(a, b, n) for (a, b), n in got.items() if n >= self.least]


@dataclass
class World:
    life: dict
    objs: dict
    poison: dict = field(default_factory=lambda: defaultdict(int))
    effects: list = field(default_factory=list)
    triggers: list = field(default_factory=list)
    worship: tuple = ()            # players whose life total damage can't take below 1
    gain_factor: dict = field(default_factory=dict)  # Boon Reflection


def settle(hits, effects):
    """All results of applying replacement and prevention effects (120.4b, 614, 615, 616).

    Yields (hits, log) where log maps an effect to (times applied, damage prevented by it)."""
    seen, out = set(), set()

    def go(hits, pool, log):
        hits = tuple(sorted((h for h in hits if h.n > 0), key=repr))   # 120.8, 614.7a: no zero hits
        key = (hits, pool, log)
        if key in seen: return
        seen.add(key)
        left = dict(pool)
        # Recipients settle one after another (616.1); all orders inside one recipient are tried.
        for to in sorted({h.to for h in hits}):
            mine = [h for h in hits if h.to == to]
            can = [(e, [h for h in mine if e.fits(h)]) for e in effects if left.get(e.name, 1) > 0]
            can = [(e, hs) for e, hs in can if hs]
            if not can: continue
            if FAULT == "effects apply in list order": can = can[:1]
            for e, hs in can:
                # One instance is all the damage that source deals at that time (a reading of 615.8).
                if e.kind == "next" and FAULT != "next instance stops one recipient": hs = [h for h in hits if e.fits(h)]
                for new, used, cut, times in apply(e, hs, left):
                    p = tuple(sorted({**left, **used}.items()))
                    l = dict(log); t0, c0 = l.get(e.name, (0, 0)); l[e.name] = (t0 + times, c0 + cut)
                    go([h for h in hits if h not in hs] + new, p, tuple(sorted(l.items())))
            return
        out.add((hits, log))

    start = tuple(sorted((e.name, e.n if e.kind == "shield" else 1) for e in effects if e.kind in ("shield", "next")))
    go(tuple(hits), start, ())
    return out


def apply(e, hs, left):
    """Ways to apply effect e to the hits hs on one recipient: (new hits, pool changes, prevented, times)."""
    mark = lambda h, n, **k: dataclasses.replace(h, n=n, done=h.done | {e.name}, **k)
    cut = lambda h, k: 0 if h.sure and FAULT != "unpreventable damage is prevented" else min(k, h.n)
    if e.kind in ("double", "plus", "redirect", "instead"):            # one source's damage at a time, any order
        for i, h in enumerate(hs):
            rest = hs[:i] + hs[i + 1:]
            if e.kind == "double": yield rest + [mark(h, h.n * 2)], {}, 0, 1
            elif e.kind == "plus": yield rest + [mark(h, h.n + e.n)], {}, 0, 1
            elif e.kind == "redirect": yield rest + [mark(h, h.n, to=e.new)], {}, 0, 1  # 614.9: same source and kind
            elif e.kind == "instead": yield rest, {}, 0, 1             # not dealt and not prevented (Soul-Scar Mage)
    elif e.kind == "all": yield [mark(h, h.n - cut(h, h.n)) for h in hs], {}, sum(cut(h, h.n) for h in hs), 1
    elif e.kind == "each":                                             # 615.10: separately from each source
        if FAULT == "prevent 1 counts once per batch":
            yield [mark(h, h.n - (cut(h, e.n) if i == 0 else 0)) for i, h in enumerate(hs)], {}, 0, 1
        else: yield [mark(h, h.n - cut(h, e.n)) for h in hs], {}, sum(cut(h, e.n) for h in hs), 1
    elif e.kind == "whole":                                            # Phantom creatures, shield counters
        times = len(hs) if FAULT == "whole-hit prevention counts sources" else 1
        yield [mark(h, h.n - cut(h, h.n)) for h in hs], {}, sum(cut(h, h.n) for h in hs), times
    elif e.kind == "next":                                             # 615.8: one instance, any size
        yield [mark(h, h.n - cut(h, h.n)) for h in hs], ({} if any(h.sure for h in hs) else {e.name: 0}), sum(cut(h, h.n) for h in hs), 1
    elif e.kind == "shield":                                           # 615.7: the affected side spreads it
        pool = left[e.name]; real = [h for h in hs if not h.sure]
        total = min(pool, sum(h.n for h in real))
        for take in itertools.product(*(range(min(pool, h.n) + 1) for h in real)):
            if sum(take) == total:
                yield [mark(h, h.n - k) for h, k in zip(real, take)] + [mark(h, h.n) for h in hs if h.sure], {e.name: pool - total}, total, 1


def lethal(o, deathtouch=False):
    """Damage that would be lethal now (120.6, 702.2c)."""
    return min(1, max(0, o.tough - o.marked)) if deathtouch else max(0, o.tough - o.marked)


def excess(o, hits):
    """Excess damage dealt to o by all sources together (120.10)."""
    mine = [h for h in hits if h.to == o.name]; total = sum(h.n for h in mine); limits = []
    if "creature" in o.types: limits.append(lethal(o, any("deathtouch" in SRC(h).kw for h in mine)))
    if "planeswalker" in o.types: limits.append(o.loyalty)
    if "battle" in o.types: limits.append(o.defense)
    return max([0] + [total - k for k in limits]) if mine else 0


SRC = None  # set by deal(): looks up a hit's source


def deal(w, hits):
    """Deal one batch of simultaneous damage and return the list of legal outcomes."""
    global SRC
    SRC = lambda h: w.objs[h.src]
    outs = {}
    for hits2, log in settle(tuple(hits), w.effects):
        life, poison, objs, gains = dict(w.life), dict(w.poison), dict(w.objs), defaultdict(int)
        loss = defaultdict(int); touched = set(); cut = dict(log)
        for h in hits2:
            s = w.objs[h.src]
            asif = {e.kind for e in w.effects if e.kind in AS_IF and (not e.to or h.to in e.to)}
            infect, wither = "infect" in s.kw or "infect" in asif, "wither" in s.kw or "wither" in asif
            if "lifelink" in s.kw: gains[(s.ctrl, s.name if FAULT != "lifelink counts recipients" else (s.name, h.to))] += h.n  # 120.3f, 702.15e
            if h.to in life:
                if infect: poison[h.to] = poison.get(h.to, 0) + h.n                       # 120.3b
                else: loss[h.to] += h.n                                                   # 120.3a
                if h.combat and s.toxic: poison[h.to] = poison.get(h.to, 0) + s.toxic     # 120.3g
                continue
            o = objs[h.to]
            if "creature" in o.types:
                if infect or wither: o = dataclasses.replace(o, power=o.power - h.n, tough=o.tough - h.n)  # 120.3d
                else: o = dataclasses.replace(o, marked=o.marked + h.n)                   # 120.3e
                if "deathtouch" in s.kw: touched.add(o.name)
            if "planeswalker" in o.types: o = dataclasses.replace(o, loyalty=max(0, o.loyalty - h.n))  # 120.3c
            if "battle" in o.types: o = dataclasses.replace(o, defense=max(0, o.defense - h.n))        # 120.3h
            objs[h.to] = o
        events = sorted((p, n * w.gain_factor.get(p, 1)) for (p, _), n in gains.items())
        for e in w.effects:
            if e.gain and cut.get(e.name, (0, 0))[1]: events.append((e.gain, cut[e.name][1]))
        for p in life:
            new = life[p] - loss[p] + sum(n for q, n in events if q == p)
            if FAULT == "Worship ignores simultaneous gains": floor = life[p] - loss[p] < 1
            else: floor = new < 1
            if p in w.worship and loss[p] and life[p] >= 1 and floor: new = 1 + (new - life[p] + loss[p] if FAULT == "Worship ignores simultaneous gains" else 0)  # 120.4c
            life[p] = new
        # State-based actions come after the triggers are recorded (120.4b, 704.3, 603.10a).
        dead = sorted(n for n, o in objs.items() if ("creature" in o.types and (o.tough <= 0 or (o.marked and o.marked >= o.tough) or n in touched))
                      or ("planeswalker" in o.types and o.loyalty == 0) or ("battle" in o.types and o.defense == 0 and w.objs[n].defense))
        fired = {t.name: t.fire(hits2) for t in w.triggers}
        rec = dict(life=life, poison={p: n for p, n in poison.items() if n},
                   dealt=sorted((h.src, h.to, h.n) for h in hits2), gains=sorted(events),
                   marked={n: o.marked for n, o in objs.items() if o.marked},
                   minus={n: w.objs[n].tough - o.tough for n, o in objs.items() if o.tough != w.objs[n].tough},
                   loyalty={n: o.loyalty for n, o in objs.items() if "planeswalker" in o.types},
                   excess={n: x for n, o in w.objs.items() if o.types and (x := excess(o, hits2))},
                   dead=dead, applied={k: v[0] for k, v in log}, prevented={k: v[1] for k, v in log if v[1]}, triggers=fired)
        outs[json.dumps(rec, sort_keys=True)] = (rec, objs)
    return [outs[k] for k in sorted(outs)]


def combat(w, attacks):
    """Combat damage with first and double strike (510.4, 702.4, 702.7).

    attacks: [(attacker, defender, [blockers])]. Trample assigns the least to blockers (702.19b).
    Returns the outcomes of each step for the first legal ordering; triggers add up over steps."""
    early = any({"first strike", "double strike"} & w.objs[n].kw for a, _, bs in attacks for n in [a] + bs)
    steps, gone = [], set()
    for step in ([1, 2] if early else [2]):
        hits = []
        for a, d, bs in attacks:
            acts = lambda n: n not in gone and max(0, w.objs[n].power) and (
                ("double strike" in w.objs[n].kw) or (("first strike" in w.objs[n].kw) == (step == 1)))
            live = [b for b in bs if b not in gone]
            if acts(a):
                left = w.objs[a].power
                if not bs: hits.append(Hit(a, d, left, True))
                else:
                    for i, b in enumerate(live):
                        k = min(left, lethal(w.objs[b], "deathtouch" in w.objs[a].kw))
                        if i == len(live) - 1 and "trample" not in w.objs[a].kw: k = left
                        hits.append(Hit(a, b, k, True)); left -= k
                    if "trample" in w.objs[a].kw and left: hits.append(Hit(a, d, left, True))  # also with no blocker left (702.19d)
            for b in live:
                if acts(b): hits.append(Hit(b, a, w.objs[b].power, True))
        if not hits: continue
        rec, objs = deal(w, hits)[0]
        steps.append(rec); gone |= set(rec["dead"])
        w = dataclasses.replace(w, life=rec["life"], poison=defaultdict(int, rec["poison"]), objs=objs)
    return steps


# ---------------------------------------------------------------- checks against the rules and rulings
def C(name, ctrl="A", p=0, t=0, *kw, **k): return Obj(name, ctrl, power=p, tough=t, kw=frozenset(kw), **k)
def S(name, ctrl="A", *kw): return Obj(name, ctrl, types=frozenset(), kw=frozenset(kw))
def W(*objs, life=(20, 20), **k): return World(life=dict(zip("AB", life)), objs={o.name: o for o in objs}, **k)


def checks():
    """(name, source, got, expected). `got` is a list of values over all legal outcomes."""
    all_ = lambda w, hits, f: sorted({json.dumps(f(r), sort_keys=True) for r, _ in deal(w, hits)})
    one = lambda v: [json.dumps(v, sort_keys=True)]
    many = lambda *v: sorted(json.dumps(x, sort_keys=True) for x in v)
    c = []
    wit = W(C("wit", "A", 3, 3, "wither", "lifelink"), C("blk", "B", 2, 2), gain_factor={"A": 2}, effects=[Effect("p2", "shield", 2, to=("blk",))])
    c.append(("wither, lifelink, prevent 2, Boon Reflection", "120.4d example", all_(wit, [Hit("wit", "blk", 3, True), Hit("blk", "wit", 2, True)], lambda r: [r["minus"], r["life"]["A"], r["marked"]]), one([{"blk": 1}, 22, {"wit": 2}])))
    five = [C("x", "A", 5, 5), C("y", "A", 5, 5)]
    c.append(("Worship and Awe Strike at 2 life", "120.4d example", all_(W(*five, life=(20, 2), worship=("B",), effects=[Effect("awe", "next", src=("x",), gain="B")]), [Hit("x", "B", 5, True), Hit("y", "B", 5, True)], lambda r: r["life"]["B"]), one(2)))
    c.append(("Worship alone", "Worship ruling: damage is still dealt", all_(W(*five, life=(20, 2), worship=("B",)), [Hit("x", "B", 5, True)], lambda r: [r["life"]["B"], r["dealt"]]), one([1, [["x", "B", 5]]])))
    dbl = [Effect("d1", "double"), Effect("d2", "double")]
    c.append(("two doublers", "614.5 example", all_(W(C("x", "A", 2, 2), effects=dbl), [Hit("x", "B", 2)], lambda r: r["life"]["B"]), one(12)))
    cl = [C(n, "B", 1, 3) for n in ("c1", "c2")]
    c.append(("Daunting Defender and Pyroclasm", "615.10 example", all_(W(S("pyro"), *cl, effects=[Effect("dd", "each", 1, to=("c1", "c2"))]), [Hit("pyro", "c1", 2), Hit("pyro", "c2", 2)], lambda r: r["marked"]), one({"c1": 1, "c2": 1})))
    c.append(("prevent 1 from each of two sources", "615.10", all_(W(*five, effects=[Effect("e1", "each", 1, to=("B",))]), [Hit("x", "B", 5), Hit("y", "B", 5)], lambda r: r["life"]["B"]), one(12)))
    ph = Effect("phantom", "whole", to=("ph",))
    c.append(("Phantom creature hit by two sources", "Phantom creature rulings", all_(W(*five, C("ph", "B", 0, 1), effects=[ph]), [Hit("x", "ph", 5), Hit("y", "ph", 5)], lambda r: [r["applied"], r["dead"]]), one([{"phantom": 1}, []])))
    c.append(("shield counter, unpreventable damage", "shield counter rulings, 615.12", all_(W(S("s"), C("ph", "B", 0, 3), effects=[ph]), [Hit("s", "ph", 2, sure=True)], lambda r: [r["applied"], r["marked"]]), one([{"phantom": 1}, {"ph": 2}])))
    rec = Trigger("reck", to=("r",), group_src=True)
    c.append(("Boros Reckoner hit by two sources", "Boros Reckoner ruling", all_(W(*five, C("r", "B", 3, 3), triggers=[rec]), [Hit("x", "r", 5, True), Hit("y", "r", 5, True)], lambda r: [r["triggers"]["reck"], r["dead"]]), one([[10], ["r"]])))
    fm = Trigger("fm", to=("B",))
    c.append(("Farsight Mask, two sources at once", "Farsight Mask ruling", all_(W(*five, triggers=[fm]), [Hit("x", "B", 5, True), Hit("y", "B", 5, True)], lambda r: r["triggers"]["fm"]), one([5, 5])))
    ds = [C(f"d{i}", "A", 1, 1, "double strike") for i in range(3)]
    c.append(("Farsight Mask, three double strikers", "Farsight Mask ruling", [json.dumps(sum(len(r["triggers"]["fm"]) for r in combat(W(*ds, triggers=[fm]), [(d.name, "B", []) for d in ds])))], one(6)))
    ves = Trigger("ves", src=("x",), group_to=True)
    c.append(("Vessel hits a player and a creature", "Vessel of the All-Consuming ruling", all_(W(*five, C("b", "B", 1, 1), triggers=[ves]), [Hit("x", "B", 5), Hit("x", "b", 5)], lambda r: r["triggers"]["ves"]), one([10])))
    pl = Trigger("pl", src=("x",), to=("A", "B"), combat=True)
    c.append(("damage to two players", "Scythe Specter ruling", all_(W(*five, triggers=[pl]), [Hit("x", "A", 1, True), Hit("x", "B", 2, True)], lambda r: r["triggers"]["pl"]), one([1, 2])))
    al = Trigger("al", src=("x", "y"), to=("A", "B"), combat=True, group_src=True)
    c.append(("one or more creatures to a player", "Alela ruling", all_(W(*five, triggers=[al]), [Hit("x", "B", 5, True), Hit("y", "B", 5, True)], lambda r: r["triggers"]["al"]), one([10])))
    cp = Trigger("cp", src=("x", "y"), to=("B",), combat=True)
    c.append(("a creature you control to an opponent", "Coastal Piracy ruling", all_(W(*five, triggers=[cp]), [Hit("x", "B", 5, True), Hit("y", "B", 5, True)], lambda r: len(r["triggers"]["cp"])), one(2)))
    ll = C("l", "A", 3, 3, "lifelink"); l2 = C("l2", "A", 2, 2, "lifelink")
    c.append(("lifelink to a player and a creature at once", "Ajani's Pridemate ruling", all_(W(ll, C("b", "B", 1, 1)), [Hit("l", "B", 3), Hit("l", "b", 3)], lambda r: r["gains"]), one([["A", 6]])))
    c.append(("two lifelinkers at once", "702.15e example", all_(W(ll, l2), [Hit("l", "B", 3, True), Hit("l2", "B", 2, True)], lambda r: r["gains"]), one([["A", 2], ["A", 3]])))
    c.append(("+2 and a shield that stops it all, either order", "Torbran and Embermaw Hellion rulings", all_(W(S("s"), effects=[Effect("t", "plus", 2), Effect("sh", "shield", 1, to=("B",))]), [Hit("s", "B", 1)], lambda r: r["life"]["B"]), many(20, 18)))
    c.append(("doubler and prevent 1, either order", "616.1", all_(W(S("s"), effects=[Effect("d", "double"), Effect("e1", "each", 1, to=("B",))]), [Hit("s", "B", 3)], lambda r: r["life"]["B"]), many(16, 15)))
    c.append(("all damage prevented: no trigger, no lifelink", "603.2g, 120.8", all_(W(ll, triggers=[fm], effects=[Effect("fog", "all", combat=True)]), [Hit("l", "B", 3, True)], lambda r: [r["triggers"]["fm"], r["gains"], r["life"]]), one([[], [], {"A": 20, "B": 20}])))
    c.append(("Fog and a noncombat hit", "615.1", all_(W(ll, effects=[Effect("fog", "all", combat=True)]), [Hit("l", "B", 3)], lambda r: r["life"]["B"]), one(17)))
    c.append(("Pariah: damage to B goes to a creature, same source", "Pariah ruling, 614.9", all_(W(ll, C("p", "B", 0, 9), triggers=[pl], effects=[Effect("pa", "redirect", to=("B",), new="p")]), [Hit("l", "B", 3, True)], lambda r: [r["life"], r["marked"], r["gains"]]), one([{"A": 23, "B": 20}, {"p": 3}, [["A", 3]]])))
    c.append(("shield of 2 against two 2-damage sources", "615.7", all_(W(C("x", "A", 2, 2, "lifelink"), C("y", "A", 2, 2), effects=[Effect("sh", "shield", 2, to=("B",))]), [Hit("x", "B", 2, True), Hit("y", "B", 2, True)], lambda r: [r["life"]["B"], r["gains"]]), many([18, []], [18, [["A", 1]]], [18, [["A", 2]]])))
    c.append(("infect and toxic to a player", "120.3b, 120.3g", all_(W(C("i", "A", 2, 2, "infect", toxic=1)), [Hit("i", "B", 2, True)], lambda r: [r["life"]["B"], r["poison"]]), one([20, {"B": 3}])))
    c.append(("toxic does nothing outside combat", "702.164c", all_(W(C("i", "A", 2, 2, toxic=1)), [Hit("i", "B", 2)], lambda r: r["poison"]), one({})))
    cpw = Obj("g", "B", types=frozenset({"creature", "planeswalker"}), power=4, tough=4, loyalty=2)
    c.append(("creature planeswalker takes both results; excess uses the smaller", "120.3c, 120.3e, 120.10", all_(W(*five, cpw), [Hit("x", "g", 5)], lambda r: [r["marked"], r["loyalty"], r["excess"]]), one([{"g": 5}, {"g": 0}, {"g": 3}])))
    c.append(("excess from two sources, marked damage counted", "120.10", all_(W(*five, C("b", "B", 4, 4, marked=1)), [Hit("x", "b", 2), Hit("y", "b", 3)], lambda r: r["excess"]), one({"b": 2})))
    c.append(("deathtouch: anything above 1 is excess", "702.2c", all_(W(C("dt", "A", 3, 3, "deathtouch"), C("b", "B", 4, 4)), [Hit("dt", "b", 3)], lambda r: [r["excess"], r["dead"]]), one([{"b": 2}, ["b"]])))
    tr = combat(W(C("t", "A", 6, 6, "trample"), C("b", "B", 2, 2), effects=[Effect("pro", "all", to=("b",))]), [("t", "B", ["b"])])
    c.append(("trample over a protected 2/2", "702.19b example", [json.dumps([tr[0]["life"]["B"], tr[0]["marked"].get("b", 0)])], one([16, 0])))
    td = combat(W(C("t", "A", 3, 3, "trample", "double strike"), C("b", "B", 2, 2)), [("t", "B", ["b"])])
    c.append(("double strike trample kills the blocker first", "702.19d, 510.4", [json.dumps(td[-1]["life"]["B"])], one(16)))
    dc = Trigger("dc", to=("A", "B"), least=5)
    c.append(("5 or more damage needs one source at one time", "Dragonborn Champion ruling", all_(W(*five, triggers=[dc]), [Hit("x", "B", 3), Hit("y", "B", 3)], lambda r: r["triggers"]["dc"]), one([])))
    c.append(("as though the source had infect: no life lost, lifelink still counts", "Phyrexian Unlife text, 120.3b", all_(W(ll, life=(20, 0), effects=[Effect("pu", "infect", to=("B",))]), [Hit("l", "B", 3, True)], lambda r: [r["life"], r["poison"], r["marked"]]), one([{"A": 23, "B": 0}, {"B": 3}, {}])))
    c.append(("as though the source had wither: players still lose life", "Everlasting Torment text, 120.3a, 120.3d", all_(W(S("s"), C("b", "B", 2, 4), effects=[Effect("et", "wither")]), [Hit("s", "B", 2), Hit("s", "b", 2)], lambda r: [r["life"]["B"], r["minus"], r["marked"]]), one([18, {"b": 2}, {}])))
    c.append(("damage replaced by something else isn't dealt or prevented", "Soul-Scar Mage ruling", all_(W(ll, C("b", "B", 2, 4), triggers=[Trigger("t", to=("b",))], effects=[Effect("ss", "instead", to=("b",))]), [Hit("l", "b", 3, sure=True)], lambda r: [r["triggers"]["t"], r["gains"], r["prevented"], r["applied"]]), one([[], [], {}, {"ss": 1}])))
    c.append(("next time a source deals damage, several recipients", "reading of 615.8", all_(W(S("s"), C("b", "B", 2, 4), effects=[Effect("awe", "next", src=("s",), gain="B")]), [Hit("s", "B", 2), Hit("s", "b", 2)], lambda r: [r["life"]["B"], r["marked"]]), one([24, {}])))
    c.append(("trample to a blocker and the player: one lifelink gain, one 'deals damage'", "South Wind Avatar ruling", [json.dumps([x["gains"], x["triggers"]["l"]]) for x in combat(W(C("l", "A", 5, 5, "trample", "lifelink"), C("b", "B", 2, 2), triggers=[Trigger("l", src=("l",), group_to=True)]), [("l", "B", ["b"])])], one([[["A", 5]], [5]])))
    c.append(("deathtouch and trample: 1 to the blocker", "702.2c, 702.19b", [json.dumps(combat(W(C("l", "A", 5, 5, "trample", "deathtouch"), C("b", "B", 2, 4)), [("l", "B", ["b"])])[0]["life"]["B"])], one(16)))
    return c


FAULTS = ["next instance stops one recipient", "passive trigger counts sources", "source trigger counts recipients", "effects apply in list order", "unpreventable damage is prevented",
          "prevent 1 counts once per batch", "whole-hit prevention counts sources", "lifelink counts recipients", "Worship ignores simultaneous gains"]


# ---------------------------------------------------------------- generated combinations
def grid():
    """Two sources of A; recipients player B, creature b (B), planeswalker w (B), and A itself."""
    shapes = {
        "x to player": [("x", "B")], "x to creature": [("x", "b")], "x to planeswalker": [("x", "w")],
        "x to its own controller": [("x", "A")], "x to player and creature": [("x", "B"), ("x", "b")],
        "x and y to player": [("x", "B"), ("y", "B")], "x and y to creature": [("x", "b"), ("y", "b")],
        "x to player, y to creature": [("x", "B"), ("y", "b")], "x to creature, planeswalker and player": [("x", "b"), ("x", "w"), ("x", "B")],
        "x to both players": [("x", "A"), ("x", "B")], "x and y each to player and creature": [("x", "B"), ("x", "b"), ("y", "B"), ("y", "b")],
    }
    kws = [(), ("lifelink",), ("deathtouch",), ("infect",), ("wither",), ("infect", "lifelink"), ("deathtouch", "lifelink")]
    mods = {
        "none": [], "double": [Effect("double", "double", src=("x", "y"))], "plus 1 from x": [Effect("plus", "plus", 1, src=("x",))],
        "prevent all to player": [Effect("all", "all", to=("B",))], "prevent all combat": [Effect("fog", "all", combat=True)],
        "prevent 1 from each source to player": [Effect("each", "each", 1, to=("B",))], "prevent 1 to creature": [Effect("each", "each", 1, to=("b",))],
        "next 2 to player": [Effect("shield", "shield", 2, to=("B",))], "next 2 to creature": [Effect("shield", "shield", 2, to=("b",))],
        "next hit from x to player": [Effect("next", "next", src=("x",), to=("B",))], "next hit from x to anything": [Effect("next", "next", src=("x",))],
        "damage to creature becomes something else": [Effect("instead", "instead", to=("b",))], "as though it had infect": [Effect("asif", "infect")], "whole hit to creature, one counter": [Effect("whole", "whole", to=("b",))],
        "player's damage goes to creature": [Effect("move", "redirect", to=("B",), new="b")],
        "double and prevent 1": [Effect("double", "double", src=("x", "y")), Effect("each", "each", 1, to=("B", "b"))],
        "double and next 2": [Effect("double", "double", src=("x", "y")), Effect("shield", "shield", 2, to=("B", "b"))],
        "move and prevent 1 to creature": [Effect("move", "redirect", to=("B",), new="b"), Effect("each", "each", 1, to=("b",))],
    }
    ts = [Trigger("this deals", ("x",), group_to=True), Trigger("this deals combat to a player", ("x",), ("A", "B"), True),
          Trigger("this deals to an opponent", ("x",), ("B",)), Trigger("this deals combat to a creature", ("x",), ("b",), True),
          Trigger("a creature you control deals combat to a player", ("x", "y"), ("A", "B"), True),
          Trigger("one or more you control deal combat to a player", ("x", "y"), ("A", "B"), True, group_src=True),
          Trigger("source you control deals noncombat to an opponent", ("x", "y"), ("B",), False),
          Trigger("creature is dealt damage", (), ("b",), None, group_src=True), Trigger("opponent is dealt damage", (), ("B",), None, group_src=True)]
    for (sn, shape), kw, amt, com, sure, (mn, eff) in itertools.product(shapes.items(), kws, (0, 1, 3), (False, True), (False, True), mods.items()):
        if com and sn in ("x to its own controller", "x to both players", "x to creature, planeswalker and player"): continue  # can't happen in one combat step
        if sure and not any(e.kind in PREVENT for e in eff): continue
        w = W(C("x", "A", amt, 5, *kw), C("y", "A", 2, 5), C("b", "B", 2, 4), Obj("w", "B", types=frozenset({"planeswalker"}), loyalty=4), effects=eff, triggers=ts)
        hits = [Hit(s, t, amt if s == "x" else 2, com, sure) for s, t in shape]
        outs = [r for r, _ in deal(w, hits)]
        yield dict(shape=sn, keywords=list(kw), amount=amt, combat=com, unpreventable=sure, change=mn, outcomes=outs)


def invariants(cell):
    bad = []
    for r in cell["outcomes"]:
        dealt = r["dealt"]; tot = lambda f: sum(n for s, t, n in dealt if f(s, t))
        if any(n <= 0 for *_, n in dealt): bad.append("a zero hit was dealt")
        if "lifelink" in cell["keywords"] and sum(n for _, n in r["gains"]) != tot(lambda s, t: s == "x"): bad.append("lifelink total")
        if len(r["gains"]) > 1: bad.append("one lifelink source, one gain")
        t = r["triggers"]
        if sum(t["creature is dealt damage"]) != tot(lambda s, t: t == "b"): bad.append("recipient total")
        if len(t["creature is dealt damage"]) > 1 or len(t["this deals"]) > 1: bad.append("batch trigger fired twice")
        if cell["combat"] and t["source you control deals noncombat to an opponent"]: bad.append("combat kind")
        if cell["change"] == "none" and tot(lambda s, t: True) != sum(cell["amount"] if p[0] == "x" else 2 for p in dealt): bad.append("amount changed")
        if cell["unpreventable"] and r["prevented"]: bad.append("prevented the unpreventable")
    return bad


def trigger_grid():
    """Independent observations after prevention. x is the observer, y an ally,
    z an opposing creature and w a planeswalker. C has left on alternate boards.
    The engine test compares both endpoints, including absent grouped endpoints.
    """
    settings = []
    for src, to, status in itertools.product(("self", "predicate", "controller", "any", "opponent"),
                                              ("any", "player", "opponent", "creature", "self"),
                                              ("either", "combat", "noncombat")):
        passive = to == "self"
        allowed = (src == "self" and status == "either" if passive else
                   src in ("self", "predicate") or (src == "controller" and to == "opponent"))
        settings.append([src, to, status, allowed])

    boards = []
    for combat, left, change, pairs in itertools.product(
            (True, False), (False, True),
            (None, Effect("prevent", "each", 1), Effect("fog", "all"), Effect("twice", "double")),
            ([("x", "B", 2)], [("x", "B", 2), ("x", "C", 3)],
             [("y", "x", 1), ("z", "x", 4), ("x", "z", 3), ("y", "w", 2)],
             [("x", "A", 1), ("y", "B", 4), ("z", "B", 2), ("x", "B", 3)])):
        hits = [Hit(a, b, n, combat) for a, b, n in pairs if not (left and b == "C")]
        [(dealt, _)] = settle(hits, [change] if change else [])
        expected = []
        for src, to, status, allowed in settings:
            if not allowed:
                continue
            sources = () if to == "self" else ("x",) if src == "self" else ("x", "y")
            targets = dict(any=(), player=("A", "B", "C"), opponent=("B", "C"),
                           creature=("x", "y", "z"), self=("x",))[to]
            trigger = Trigger("watch", sources, targets, dict(combat=True, noncombat=False).get(status),
                              group_src=to == "self", group_to=to == "any")
            expected.append(trigger.observations(dealt))
        # Leaving as a cost changes where we find the source characteristics,
        # not which hits or triggers the ability produces (113.7a, 608.2h).
        departed = [None]
        if not combat:
            departed += sorted({h.src for h in hits if h.src != "x"} - {h.to for h in hits})
        for source in departed:
            boards.append([left, combat, source, [[h.src, h.to, h.n] for h in dealt], expected])
    return [settings, boards]


def main():
    global FAULT
    cmd = sys.argv[1] if len(sys.argv) > 1 else "check"
    if cmd == "check":
        bad = 0
        for n, src, got, want in checks():
            ok = got == want; bad += not ok; print("ok  " if ok else "FAIL", n, "--", src, "" if ok else f"\n     got {got}\n     want {want}")
        print(f"{len(checks()) - bad} of {len(checks())} hold"); sys.exit(bool(bad))
    if cmd == "faults":
        for f in FAULTS:
            FAULT = f; hit = [n for n, _, g, w in checks() if g != w]; print(("caught" if hit else "MISSED"), f, "->", "; ".join(hit))
        FAULT = None
    if cmd == "triggers":
        print(json.dumps(trigger_grid(), separators=(",", ":")))
    if cmd == "grid":
        n = multi = bad = 0; kinds = defaultdict(int)
        with open(sys.argv[2], "w") as fh:
            for cell in grid():
                n += 1; b = invariants(cell); bad += bool(b)
                if b: print("INVARIANT", b, {k: v for k, v in cell.items() if k != "outcomes"})
                if len(cell["outcomes"]) > 1: multi += 1; kinds[cell["change"]] += 1
                fh.write(json.dumps(cell) + "\n")
        print(f"{n} cells, {bad} break an invariant, {multi} have more than one legal outcome"); print(dict(kinds))


if __name__ == "__main__":
    main()
