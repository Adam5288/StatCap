# -*- coding: utf-8 -*-
"""Write D.LINES and D.PROC_WORDS into StatCapData.lua: the item effect lines StatCap reads in English, in
every other client language, for all four clients that read them (TBC, Mists, Classic Era, Forever).

    python Tools/gen_line_data.py            write the block and the report
    python Tools/gen_line_data.py --check    build and judge, write nothing

What is read in English, and by which reader (StatCap.lua): ns.fvWhile - a "Use:" line and a proc line that
give a stat for a while; ns.fvProcBuff - what a "Chance on hit:" line gives for a while, and extra attacks;
ns.fvProcDamage - a proc's damage (its words per language: gen_locale_data.py's proc tables, here built
from all four clients' texts).

The English reader is the judge, and the addon's own code does the reading here (cut out of StatCap.lua
and run in Lua 5.1). For every spell an item carries (ItemEffect: 0 Use, 1 Equip, 2 Chance on hit):
  1. the English text is written out as a tooltip line with a number of its own in every place a number
     goes, and read. If English reads nothing, the spell is no row.
  2. what each number is - how long, the chance, the proc's cooldown, the amount of which stat - is found
     by changing one number at a time and reading again.
  3. the same spell's text in each language is written out the same way, with that client's own words
     for "Use:", the cooldown and seconds, and the addon's ns.locKey gives its letters and its numbers.
     The numbers are told apart by their values, so each gets the letter found in 2. The text's letters,
     as a number (ns.locHash), are the row: D.LINES[locale][number] = the letters of its numbers.
  4. the line is read back with the row in place and must give exactly what English gave.
  5. every text an item of that client carries is then read in the language: a text English does not
     read must stay unread, and one it reads must give the same. A row that fails either is dropped.
A text is left out (and counted in the report) when it has a part that cannot be written out without the
game: a condition ($?...), another spell's text or name ($@...), or numbers that differ from English's.

Sources: Blizzard's own tables on wago.tools - Spell (texts), ItemEffect (which spells items carry) and
GlobalStrings (the game's words for "Use:", cooldowns and units), per client and language:
CoachProbe/locale_strings/raw-2026-12-19 (Classic Era, Forever) and raw-2026-12-24 (TBC, Mists, strings)."""
import collections
import csv
import io
import itertools
import os
import re
import sys

from lupa import lua51

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_locale_data as G      # noqa: E402  (its helpers and its proc tables; importing writes nothing)

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = "C:/Users/Adamr/CoachProbe/locale_strings"
CACHE = "C:/Users/Adamr/CoachProbe/unread_cache"
REPORT = os.path.join(ROOT, "2026-12-09", "line-report.txt")
PRODUCTS = [("era", "wow_classic_era", "raw-2026-12-19"), ("forever", "wowf", "raw-2026-12-19"),
            ("tbc", "wow_anniversary", "raw-2026-12-24"), ("mists", "wow_classic", "raw-2026-12-24")]
STRINGS = "raw-2026-12-24"
LOCALES = G.LOCALES
KINDS = {"0": "u", "1": "e", "2": "h"}
GLOBALS = ["ITEM_SPELL_TRIGGER_ONUSE", "ITEM_SPELL_TRIGGER_ONEQUIP", "ITEM_SPELL_TRIGGER_ONPROC",
           "ITEM_COOLDOWN_TOTAL", "ITEM_COOLDOWN_TOTAL_SEC", "ITEM_COOLDOWN_TOTAL_MIN", "ITEM_COOLDOWN_TOTAL_HOURS",
           "ITEM_COOLDOWN_TOTAL_DAYS", "SECONDS_ABBR", "MINUTES_ABBR", "HOURS_ABBR", "DAYS_ABBR", "D_SECONDS",
           "D_MINUTES", "D_HOURS", "D_DAYS", "INT_SPELL_DURATION_SEC", "INT_SPELL_DURATION_MIN",
           "INT_SPELL_DURATION_HOURS", "INT_SPELL_DURATION_DAYS"]
csv.field_size_limit(10 ** 9)

# A spell text's parts. A slot is a place a number goes: (identity, is it a time).
DUR = re.compile(r"\$\d*[dD](?![0-9a-zA-Z])")
NUM = re.compile(r"\$\{[^}]*\}(?:\.\d)?|\$[/*]\d+;\d*[a-zA-Z]\d*|\$\d*[sSmMoOwWtTaAhHnNuUiIxXeEbBqQfF]\d*(?![0-9a-zA-Z])")
FORMS = re.compile(r"\$[lLgG]([^;]*);|\|4([^;]*);")
LIT = re.compile(r"\d+(?:[.,]\d+)*")
PART = re.compile("(%s)|(%s)|(%s)|(%s)" % (DUR.pattern, NUM.pattern, FORMS.pattern, LIT.pattern))
# values that tell the slots apart; a time stays short of every cooldown so a share never reaches 1
VALUES = [101, 211, 307, 401, 503, 601, 701, 809, 907, 1009, 1103, 1201]
TIMES = [20, 14, 26, 8]


def parse(desc):
    """-> [("t", text) | ("n", identity, is_time, literal or None) | ("f", [forms])] or None if a part cannot be
    written out here"""
    out, pos, seen = [], 0, collections.Counter()
    for m in PART.finditer(desc):
        if m.start() > pos:
            out.append(("t", desc[pos:m.start()]))
        pos = m.end()
        tok = m.group(0)
        if m.group(1):
            ident = tok.lower()
            out.append(("n", ident, True, None))
        elif m.group(2):
            out.append(("n", tok.lower(), False, None))
        elif m.group(3):
            out.append(("f", (m.group(4) if m.group(4) is not None else m.group(5)).split(":")))
        else:
            val = tok.replace(",", ".")
            seen[val] += 1
            out.append(("n", "L:%s:%d" % (val, seen[val]), False, tok))
    if pos < len(desc):
        out.append(("t", desc[pos:]))
    rest = "".join(p[1] for p in out if p[0] == "t")
    if "$" in rest or "|" in rest:
        return None
    return out


def slots(parts):
    return [p[1] for p in parts if p[0] == "n"]


def values_for(parts):
    """{identity: number} - a value of its own for every slot that is no literal"""
    lits = {p[3].replace(",", ".") for p in parts if p[0] == "n" and p[3]}
    vals, vi, ti = {}, 0, 0
    for p in parts:
        if p[0] != "n" or p[3] or p[1] in vals:
            continue
        pool, i = (TIMES, ti) if p[2] else (VALUES, vi)
        while str(pool[i % len(pool)] + 1000 * (i // len(pool))) in lits:
            i += 1
        vals[p[1]] = pool[i % len(pool)] + 1000 * (i // len(pool))
        if p[2]:
            ti = i + 1
        else:
            vi = i + 1
    return vals


def render(parts, vals, sec, pick=None, change=None):
    """the text with its numbers in; sec: the client's "%d sec"; pick: which form of each $l/$g; change:
    (identity, value) writes one slot with another number"""
    out, fi = [], 0
    for p in parts:
        if p[0] == "t":
            out.append(p[1])
        elif p[0] == "f":
            out.append(p[1][(pick[fi] if pick else len(p[1]) - 1) % len(p[1])])
            fi += 1
        else:
            v = p[3] if p[3] else str(vals[p[1]])
            if change and change[0] == p[1]:
                v = str(change[1])
            out.append(sec.replace("%d", v) if p[2] else v)
    return "".join(out)


def picks(parts):
    n = [len(p[1]) for p in parts if p[0] == "f"]
    if not n:
        return [None]
    return list(itertools.islice(itertools.product(*[range(k) for k in n]), 12))


class Game(object):
    """the addon's readers, in one client language"""

    def __init__(self):
        src = io.open(os.path.join(HERE, "StatCap.lua"), encoding="utf-8").read().replace("\r\n", "\n")
        L = lua51.LuaRuntime(unpack_returned_tuples=True, encoding=None)
        L.execute(b"ns = { Data = {} }; function GetLocale() return LOC end")
        cut = lambda a, b: src[src.index(a):src.index(b)].encode("utf-8")
        L.execute(cut("ns.lower = function(s)", "-- Retail spec name -> the English key D.retail.classes is written in."))
        L.execute(cut("ns.FV_HIT_GAP = 0.6", "-- The same for a whole item (Mists, whose stats"))
        L.execute(b"ns.FV_PROCS_PER_MIN = 1\n" + cut("  ns.FV_PROC_STAT = {", "  -- Weapon speed. A strike that hits for the weapon's damage"))
        L.execute(b"""
          function READ(kind, line)
            if kind == "h" then
              local out, extra = ns.fvProcBuff(line)
              return out, extra
            end
            return ns.fvWhile(line), nil
          end
          function KEY(line) local k, n = ns.locKey(line); return k, n end
          function RESET() ns.locLines = nil; ns.locSetup() end
        """)
        self.L, self.g = L, L.globals()

    def language(self, loc, strings, lines=None, stats=None):
        g = self.g
        g.LOC = loc.encode()
        for k in GLOBALS:
            g[k.encode()] = strings[k].encode("utf-8") if strings.get(k) is not None else None
        data = self.L.eval(b"ns.Data")
        if loc == "enUS":
            data[b"LINES"] = None
        else:
            lines, stats = lines or {}, stats or []
            t = self.L.table_from({b"stats": self.L.table_from([s.encode() for s in stats])})
            t[loc.encode()] = self.L.table_from({float(k): v.encode() for k, v in lines.items()})
            data[b"LINES"] = t
        g.RESET()

    def lower(self, s):
        return self.g.ns.lower(s.encode("utf-8")).decode("utf-8")

    def read(self, kind, line):
        out, extra = self.g.READ(kind.encode(), line.encode("utf-8"))
        res = {}
        if out is not None:
            for k, v in out.items():
                res[k.decode()] = round(float(v), 9)
        if extra is not None:
            res["!extra"] = float(extra)
        return res or None

    def key(self, line):
        k, nums = self.g.KEY(line.encode("utf-8"))
        return k.decode("utf-8"), [nums[i].decode("utf-8") for i in range(1, len(nums) + 1)]

    def hash(self, s):
        return int(self.g.ns.locHash(s.encode("utf-8")))


def strings_of(prod, loc):
    out = {}
    with io.open("%s/%s/%s_GlobalStrings_%s/t.csv" % (ROOT, STRINGS, prod, loc), encoding="utf-8", newline="") as fh:
        for r in csv.DictReader(fh):
            if r["BaseTag"] in GLOBALS:
                out[r["BaseTag"]] = r["TagText_lang"]
    return out


def line_of(game, kind, body, strings, lang_form=0):
    """the tooltip line of an effect: the game's word in front, and for a Use line a two-minute cooldown behind"""
    if kind == "u":
        cd = strings["ITEM_COOLDOWN_TOTAL_MIN"]
        forms = re.search(r"\|4([^;]*);", cd)
        if forms:
            cd = cd.replace(forms.group(0), forms.group(1).split(":")[-1])
        return game.lower("%s %s %s" % (strings["ITEM_SPELL_TRIGGER_ONUSE"], body, cd.replace("%d", "2")))
    if kind == "e":
        return game.lower("%s %s" % (strings["ITEM_SPELL_TRIGGER_ONEQUIP"], body))
    return game.lower(body)


MARK_D = re.compile(r"(?:for|lasts) <(\d+)> sec")
MARK_PC = re.compile(r"\(<(\d+)>% chance, <(\d+)> sec cooldown\)")
MARK_R = re.compile(r"approximately <(\d+)> procs per minute")
MARK_E = re.compile(r"grants <(\d+)> extra attack")


def english_roles(game, kind, parts, strings):
    """{identity: letter or frozenset of stats}, what English reads, or None"""
    vals = values_for(parts)
    sec = strings["INT_SPELL_DURATION_SEC"]
    base = game.read(kind, line_of(game, kind, render(parts, vals, sec), strings))
    if not base:
        return None, None
    ids = slots(parts)
    # the same text with each slot named, to see where it stands
    k, named = 0, []
    for p in parts:
        if p[0] == "t":
            named.append(p[1])
        elif p[0] == "f":
            named.append(p[1][-1])
        else:
            named.append("<%d>%s" % (k, " sec" if p[2] else ""))
            k += 1
    named = "".join(named).lower()
    place = {}
    m = MARK_D.search(named)
    if m:
        place[int(m.group(1))] = "d"
    m = MARK_PC.search(named)
    if m:
        place[int(m.group(1))], place[int(m.group(2))] = "p", "c"
    m = MARK_R.search(named)
    if m:
        place[int(m.group(1))] = "r"
    m = MARK_E.search(named)
    if m:
        place[int(m.group(1))] = "e"
    roles = {}
    for n, ident in enumerate(ids):
        p = [q for q in parts if q[0] == "n" and q[1] == ident][0]
        if p[3]:
            other = str(int(float(p[3].replace(",", "."))) + 7) if "." not in p[3].replace(",", ".") else "%.2f" % (float(p[3].replace(",", ".")) + 0.25)
        else:
            other = vals[ident] + (9 if p[2] else 1000)
        got = game.read(kind, line_of(game, kind, render(parts, vals, sec, change=(ident, other)), strings))
        if got == base:
            role = "x"
        elif n in place:
            role = place[n]
        else:
            moved = frozenset(s for s in set(base) | set(got or {}) if (got or {}).get(s) != base.get(s))
            if "!extra" in moved or not got or set(got) != set(base):
                return None, None                      # a number that changes what is read, not how much
            role = moved
        if ident in roles and roles[ident] != role:
            return None, None
        roles[ident] = role
    if base.get("!extra") == 1 and "e" not in roles.values():
        roles["!"] = True
    return roles, base


def build(check_only=False):
    game = Game()
    report, rows, stats = [], {loc: {} for loc in LOCALES}, []
    dropped = collections.Counter()
    todo = []          # (product, kind, spell, english parts, roles) for every spell English reads
    texts = {}         # (product, locale) -> {spell: text}
    effects = {}       # product -> {kind: set of spells}
    for name, prod, raw in PRODUCTS:
        for loc in ["enUS"] + LOCALES:
            texts[name, loc] = G.read_csv("%s/%s/%s_Spell_%s/t.csv" % (ROOT, raw, prod, loc), "ID", "Description_lang")
        eff = collections.defaultdict(set)
        with io.open("%s/%s_ItemEffect.csv" % (CACHE, prod), encoding="utf-8", newline="") as fh:
            for r in csv.DictReader(fh):
                if r["TriggerType"] in KINDS:
                    eff[KINDS[r["TriggerType"]]].add(r["SpellID"])
        effects[name] = eff
        en_strings = strings_of(prod, "enUS")
        game.language("enUS", en_strings)
        read = 0
        for kind in "ueh":
            for i in sorted(eff[kind], key=int):
                d = texts[name, "enUS"].get(i)
                parts = d and parse(d)
                if not parts:
                    continue
                roles, base = english_roles(game, kind, parts, en_strings)
                if roles:
                    todo.append((name, kind, i, parts, roles))
                    read += 1
        report.append("%s: English reads %d of %d item effect texts" % (name, read, sum(len(v) for v in eff.values())))

    def code(role):
        if isinstance(role, frozenset):
            s = "+".join(sorted(role))
            if s not in stats:
                stats.append(s)
            return chr(65 + stats.index(s))
        return role

    # 3: the rows
    made = collections.Counter()
    for loc in LOCALES:
        for name, prod, raw in PRODUCTS:
            strings = strings_of(prod, loc)
            game.language(loc, strings)
            sec = strings["INT_SPELL_DURATION_SEC"]
            for pname, kind, i, en_parts, roles in todo:
                if pname != name:
                    continue
                d = texts[name, loc].get(i)
                if not d or d == texts[name, "enUS"].get(i):
                    dropped[loc, "no text of its own"] += 1
                    continue
                parts = parse(d)
                if not parts or sorted(slots(parts)) != sorted(slots(en_parts)):
                    dropped[loc, "numbers or parts differ from English"] += 1
                    continue
                vals = values_for(parts)
                by_value = {}
                for p in parts:
                    if p[0] == "n":
                        by_value[(p[3] or str(vals[p[1]])).replace(",", ".")] = p[1]
                for pick in picks(parts):
                    line = line_of(game, kind, render(parts, vals, sec, pick=pick), strings)
                    key, nums = body_key(game, kind, line, strings)
                    if key is None:
                        dropped[loc, "the cooldown is not read"] += 1
                        continue
                    letters = []
                    for n in nums:
                        ident = by_value.get(n.replace(",", "."))
                        if ident is None:
                            letters = None
                            break
                        letters.append(code(roles[ident]))
                    if letters is None or len(by_value) != len(set(slots(parts))):
                        dropped[loc, "a number cannot be told from another"] += 1
                        continue
                    val = ("!" if roles.get("!") else "") + "".join(letters)
                    h = game.hash(kind + key)
                    if rows[loc].get(h, val) != val:
                        rows[loc][h] = None                       # two texts, one number, two meanings: neither
                        dropped[loc, "two texts under one number"] += 1
                    elif h not in rows[loc]:
                        rows[loc][h] = val
                        made[loc] += 1
        rows[loc] = {h: v for h, v in rows[loc].items() if v}

    # 4 and 5: read everything back
    read_n, bad, wants = 0, [], {}
    for name, prod, raw in PRODUCTS:
        en_strings = strings_of(prod, "enUS")
        game.language("enUS", en_strings)
        wants[name] = {}
        for kind in "ueh":
            for i in effects[name][kind]:
                d = texts[name, "enUS"].get(i)
                parts = d and parse(d)
                if parts:
                    wants[name][kind, i] = game.read(kind, line_of(game, kind, render(parts, values_for(parts), "%d sec"), en_strings))
    for loc in LOCALES:
        for name, prod, raw in PRODUCTS:
            strings, want = strings_of(prod, loc), wants[name]
            game.language(loc, strings, rows[loc], stats)
            sec = strings["INT_SPELL_DURATION_SEC"]
            for kind in "ueh":
                for i in sorted(effects[name][kind], key=int):
                    d = texts[name, loc].get(i)
                    en = texts[name, "enUS"].get(i)
                    if not d or not en or d == en:
                        continue
                    parts, en_parts = parse(d), parse(en)
                    if not parts:
                        continue
                    same = en_parts is not None and sorted(slots(parts)) == sorted(slots(en_parts))
                    for pick in picks(parts):
                        line = line_of(game, kind, render(parts, values_for(en_parts) if same else values_for(parts), sec, pick=pick), strings)
                        got = game.read(kind, line)
                        read_n += 1
                        if got is None:
                            continue
                        if not same or got != want.get((kind, i)):
                            key, _ = body_key(game, kind, line, strings)
                            bad.append((loc, name, kind, i, game.hash(kind + (key or "")), want.get((kind, i)), got, en, d))
    for loc, name, kind, i, h, w, g_, en, d in bad:
        rows[loc].pop(h, None)
    report.append("%d texts read back in %d languages; %d read differently from English and dropped" % (read_n, len(LOCALES), len(bad)))
    for loc in LOCALES:
        report.append("%s: %d rows; left out: %s" % (loc, len(rows[loc]), "; ".join(
            "%d %s" % (n, why) for (l, why), n in sorted(dropped.items()) if l == loc) or "none"))
    for loc, name, kind, i, h, w, g_, en, d in bad[:60]:
        report.append("DROPPED %s %s %s spell %s: English %s, %s %s\n   %s\n   %s" % (loc, name, kind, i, w, loc, g_, en, d))
    return rows, stats, report, bad


def body_key(game, kind, line, strings):
    """the letters and numbers the addon makes of a line (ns.locKey), after it has taken the game's word in
    front and a Use line's cooldown off, as ns.locWhile does"""
    if kind == "h":
        return game.key(line)
    word = game.lower(strings["ITEM_SPELL_TRIGGER_ONUSE" if kind == "u" else "ITEM_SPELL_TRIGGER_ONEQUIP"])
    if not line.startswith(word):
        return None, None
    body = line[len(word):]
    if kind == "u":
        rest, cd = game.g.ns.locCooldown(body.encode("utf-8"))
        if cd is None or abs(float(cd) - 120) > 1e-9:
            return None, None
        body = rest.decode("utf-8")
    return game.key(body)


def proc_words():
    """gen_locale_data's proc words, from all four clients' chance-on-hit texts, judged the same way"""
    sets = []
    for name, prod, raw in PRODUCTS:
        descs = {loc: G.read_csv("%s/%s/%s_Spell_%s/t.csv" % (ROOT, raw, prod, loc), "ID", "Description_lang") for loc in G.ALL}
        with io.open("%s/%s_ItemEffect.csv" % (CACHE, prod), encoding="utf-8", newline="") as fh:
            ids = {r["SpellID"] for r in csv.DictReader(fh) if r.get("TriggerType") == "2"}
        sets.append((name, {"procs": {loc: {i: descs[loc].get(i, "") for i in sorted(ids) if descs["enUS"].get(i)} for loc in G.ALL},
                            "skills": {loc: {} for loc in G.ALL}}))
    tables = G.proc_tables([d for _, d in sets])
    # a wording that opens with a letter left over from a "$d" or "$x1" in front of it ("d内每(%d+)秒") is in
    # no tooltip: the game writes a number there
    stray = re.compile(r"^[a-z][^\x00-\x7f]")
    for t in tables.values():
        for key in ("every", "steal"):
            t[key] = [p for p in t[key] if not stray.match(p)]
    read, bad = G.check_proc_tables(sets, tables)
    return tables, read, bad


def make():
    """-> the block for StatCapData.lua, the report's lines and the proc texts that differ"""
    rows, stats, report, bad = build()
    words, pread, pbad = proc_words()
    more = sum(1 for _, _, _, w, g_, _, _ in pbad if w == 0 and g_ > 0)
    report.append("Chance on hit, damage: %d texts read in %d languages, %d read differently from English "
                  "(%d where English reads nothing)" % (pread, len(LOCALES), len(pbad), more))
    by = collections.Counter((n, loc) for n, loc, *_ in pbad)
    report.append("   by client: " + ", ".join("%s %d" % (n, sum(v for (m, _), v in by.items() if m == n)) for n, _, _ in PRODUCTS))
    if len(pbad) > 0.06 * pread or more > 60:
        raise SystemExit("the languages' proc words drifted; see the report")
    if len(stats) > 26:
        raise SystemExit("more than 26 kinds of amount: the letters run out")
    b = ["-- BEGIN gen_line_data (Tools/gen_line_data.py writes this block - edit the generator)",
         "-- Item effect lines in the client's own language, for the readers in StatCap.lua (ns.locRead):",
         "-- a \"Use:\" or proc line that gives a stat for a while, and what a \"Chance on hit:\" line gives.",
         "-- A row is one text of Blizzard's own (Spell.Description_lang of TBC 2.5.6, Mists 5.5.4, Classic Era",
         "-- 1.15.9 and Forever 1.60.1, wago.tools, 24 Dec 2026) that the English reader reads: the text's",
         "-- letters as a number, and a letter for each of its numbers (d how long, p chance, c cooldown, r procs",
         "-- a minute, e extra attacks, x nothing, a capital the amount of stats[n]). The generator read every",
         "-- row back with the addon's own code and kept it only where it gave what English gives.",
         "D.LINES = {",
         "  stats = { %s }," % ", ".join(G.lua_str(s) for s in stats)]
    for loc in LOCALES:
        b.append("  %s = {" % loc)
        items = sorted(rows[loc].items())
        for k in range(0, len(items), 6):
            b.append("    " + " ".join("[%d]=%s," % (h, G.lua_str(v)) for h, v in items[k:k + 6]))
        b.append("  },")
    b += ["}",
          "-- The words of a \"Chance on hit:\" line's damage per language (ns.fvProcDamage), from the same four",
          "-- clients' texts: after its number, for \"every N sec\", for stealing life, and for a heal or a shield",
          "-- (never: Lua patterns, tried with a space in front of the text).",
          "D.PROC_WORDS = {"]
    for loc in LOCALES:
        t = words[loc]
        b.append("  %s = {" % loc)
        for key in ("damage", "never", "every", "steal"):
            b.append("    %s = { %s }," % (key, ", ".join(G.lua_str(x) for x in t[key])))
        b.append("  },")
    b += ["}", "-- END gen_line_data"]
    block = "\n".join(b)
    report.append("%d rows, %d kinds of amount, block of %.1f KB" % (sum(len(v) for v in rows.values()), len(stats), len(block.encode("utf-8")) / 1024.0))
    return block, report, pbad


def main():
    block, report, pbad = make()
    print("\n".join(r for r in report if not r.startswith("DROPPED")))
    if "--check" in sys.argv:
        return
    io.open(REPORT, "w", encoding="utf-8", newline="\n").write("\n".join(report) + "\n" + "".join(
        "PROC %s %s spell %s: English %s, %s %s\n   %s\n   %s\n" % (n, loc, i, w, loc, g_, d, ld) for n, loc, i, w, g_, d, ld in pbad))
    path = os.path.join(HERE, "StatCapData.lua")
    s = io.open(path, encoding="utf-8", newline="").read()
    nl = "\r\n" if "\r\n" in s else "\n"
    a, z = "-- BEGIN gen_line_data", "-- END gen_line_data"
    if a in s:
        s = s[:s.index(a)] + block.replace("\n", nl) + s[s.index(z) + len(z):]
    else:
        s = s.rstrip() + nl + nl + block.replace("\n", nl) + nl
    io.open(path, "w", encoding="utf-8", newline="").write(s)


if __name__ == "__main__":
    main()
