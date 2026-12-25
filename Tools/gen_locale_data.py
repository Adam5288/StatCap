# -*- coding: utf-8 -*-
"""Write StatCap's per-language tooltip tables from Blizzard's own texts for each language.

    python Tools/gen_locale_data.py                    # write the Lua tables from the saved sources
    python Tools/gen_locale_data.py --harvest <dir>    # first cut the sources out of wago.tools CSVs

Three tables, each between "-- BEGIN gen_locale_data" and "-- END gen_locale_data" in its file:

  StatCapData.lua      D.ENCHANT_LINES[locale]  TBC gem and enchantment wordings. A socketed gem or an
                       enchant shows in the tooltip under the enchantment's own name, which other
                       languages do not build from the game's short stat names ("+30 Hit Rating" is
                       "+30 au score de toucher", "적중도 +30"). Read off SpellItemEnchantment: an
                       enchantment the English parser in StatCap.lua (with EN_WORDS) reads as exactly one
                       stat gives that stat's wording in each language, its number replaced by "#"; a
                       name with several stats gives one wording per piece between its joins.
  StatCapData_Era.lua  E.TIP_LINES[locale]      Classic Era and Forever "Equip:" lines in percent
                       ("Improves your chance to hit by 1%.") and the fallback lines. They are spell
                       texts, not GlobalStrings: read off Spell.Description_lang for every spell whose
                       English text the engine's English line reads, in each language.
  forever_talents/talent_spell-<date>.json   Forever talent spell id -> tree, for gen_forever_data.py
                       (TraitDefinition.SpellID by the English name it has in SpellName).

The English parser is the judge: every table is checked here against what it reads in English, and
the script stops on a disagreement. English gem and enchantment names are the exception: the parser is
blind to many of them, so a hand-made list (EN_WORDS) is both their table and their judge. Sources (wago.tools, the products' live builds, read 9 Dec 2026):
CoachProbe/locale_strings/2026-12-09. Classic clients have no Italian (itIT is English there).
"""
import csv
import glob
import io
import json
import locale
import os
import re
import sys

from lupa import lua51

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = "C:/Users/Adamr/CoachProbe/locale_strings/2026-12-09"
TALENTS = "C:/Users/Adamr/CoachProbe/forever_talents"
LOCALES = ["deDE", "frFR", "esES", "esMX", "ruRU", "koKR", "zhCN", "zhTW", "ptBR"]
ALL = ["enUS"] + LOCALES
csv.field_size_limit(10 ** 9)
sys.stdout.reconfigure(encoding="utf-8")
# Lua's string.lower follows the C library's locale; the game's is "C" (A-Z only), Python's on
# Windows is the user's code page, which would fold bytes above 127 the game never folds.
locale.setlocale(locale.LC_ALL, "C")

# The Era/Forever engine's English lines (StatCap.lua, LINES then FALLBACK), as spell texts
EN_LINES = [
    ("improves your chance to hit with spells by $s1%", "Spell Hit"),
    ("improves your chance to get a critical strike with spells by $s1%", "Spell Crit"),
    ("improves your chance to hit by $s1%", "Hit"),
    ("improves your chance to get a critical strike by $s1%", "Crit"),
    ("increases your chance to dodge an attack by $s1%", "Dodge"),
    ("increases your chance to parry an attack by $s1%", "Parry"),
    ("increases your chance to block attacks with a shield by $s1%", "Block"),
    ("reduces chance to be dodged or parried by $s1%", "Expertise"),
    ("increases your attack speed and casting speed by $s1%", "hastes"),
]
EN_FALLBACK = [
    ("increases damage and healing done by magical spells and effects by up to $s1", "both"),
    ("increases healing done by spells and effects by up to $s1", "Healing Power"),
    ("restores $s1 mana per 5 sec", "MP5"),
    ("increased defense +$s1", "Defense"),
    ("+$s1 ranged attack power", "Ranged Attack Power"),
    ("+$s1 attack power in cat, bear, and dire bear forms only", "Feral Attack Power"),
    ("decreases the magical resistances of your spell targets by $s1", "Spell Penetration"),
    ("your spells pierce $s1 magical resistance", "Spell Penetration"),
    ("increases damage done by fire spells and effects by up to $s1", "Fire Damage"),
    ("increases damage done by frost spells and effects by up to $s1", "Frost Damage"),
    ("increases damage done by arcane spells and effects by up to $s1", "Arcane Damage"),
    ("increases damage done by shadow spells and effects by up to $s1", "Shadow Damage"),
    ("increases damage done by nature spells and effects by up to $s1", "Nature Damage"),
    ("increases damage done by holy spells and effects by up to $s1", "Holy Damage"),
]
# ASCII only: "$s1點" (zhTW) is the value followed by a word, not one long token
TOKEN = re.compile(r"\$(?:\{[^}]*\}|l[^;]*;|[a-zA-Z<][A-Za-z0-9_>]*)")
VALUE = re.compile(r"\$[sSmMwW]1(?![0-9])")


def lower(s):
    """StatCap's ns.lower: ASCII, Latin-1 capitals (not U+00D7) and Cyrillic U+0400-042F only."""
    out = []
    for ch in s:
        o = ord(ch)
        if 65 <= o <= 90 or (0xC0 <= o <= 0xDE and o != 0xD7):
            out.append(chr(o + 32))
        elif 0x400 <= o <= 0x40F:
            out.append(chr(o + 80))
        elif 0x410 <= o <= 0x42F:
            out.append(chr(o + 32))
        else:
            out.append(ch)
    return "".join(out)


def lua_escape(s):
    return re.sub(r"([\^\$\(\)%\.\[\]\*\+\-\?])", r"%\1", s)


def lua_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def read_csv(path, key, val):
    with io.open(path, encoding="utf-8", newline="") as f:
        r = csv.reader(f)
        h = next(r)
        k, v = h.index(key), h.index(val)
        return {row[k]: row[v] for row in r if len(row) > max(k, v)}


# ------------------------------------------------------------------------------------------
# harvest: wago.tools CSVs (one folder per product_table_locale, file t.csv) -> small JSON
# ------------------------------------------------------------------------------------------
def gs_wanted(k):
    return (k.startswith("ITEM_MOD_") or k.startswith("EMPTY_SOCKET_") or k.startswith("STAT_") or k in (
        "ITEM_SOCKET_BONUS", "ITEM_SET_BONUS", "ARMOR_TEMPLATE", "SHIELD_BLOCK_TEMPLATE", "DPS_TEMPLATE",
        "RESISTANCE0_NAME", "ARMOR", "DEFENSE", "ITEM_SPELL_TRIGGER_ONEQUIP"))


def en_rule(desc, rules):
    low = desc.lower()
    for pat, stat in rules:
        if VALUE.sub("$s1", low).find(pat) >= 0:
            return stat
    return None


def harvest_spells(raw):
    """spells_<product>.json: every spell text the English lines read, in each language (also run alone with
    --spells <dir>: a folder of <product>_Spell_<locale>/t.csv only; re-read 19 Dec 2026 for the lines added then)"""
    f = lambda prod, tab, loc: os.path.join(raw, "%s_%s_%s" % (prod, tab, loc), "t.csv")
    report, kept, every = [], [], {}
    for prod in ("wow_classic_era", "wowf"):
        descs = {loc: read_csv(f(prod, "Spell", loc), "ID", "Description_lang") for loc in ALL}
        pos = {i for i, d in descs["enUS"].items() if en_rule(d, EN_LINES + EN_FALLBACK)}
        out = {loc: {i: d for i, d in descs[loc].items() if i in pos} for loc in ALL}
        json.dump(out, io.open(os.path.join(SRC, "spells_%s.json" % prod), "w", encoding="utf-8"),
                  ensure_ascii=False, indent=0, sort_keys=True)
        kept.append(out)
        every[prod] = (descs, pos)
    return report, kept, every


def harvest(raw):
    os.makedirs(SRC, exist_ok=True)
    f = lambda prod, tab, loc: os.path.join(raw, "%s_%s_%s" % (prod, tab, loc), "t.csv")
    for prod in ("wow_anniversary", "wow_classic_era", "wowf"):
        out = {}
        for loc in ALL:
            g = read_csv(f(prod, "GlobalStrings", loc), "BaseTag", "TagText_lang")
            out[loc] = {k: v for k, v in sorted(g.items()) if gs_wanted(k)}
        json.dump(out, io.open(os.path.join(SRC, "globalstrings_%s.json" % prod), "w", encoding="utf-8"),
                  ensure_ascii=False, indent=0, sort_keys=True)
    en = read_csv(f("wow_anniversary", "SpellItemEnchantment", "enUS"), "ID", "Name_lang")
    keep = {i for i, n in en.items() if re.search(r"\d", n)}
    out = {loc: {i: n for i, n in read_csv(f("wow_anniversary", "SpellItemEnchantment", loc), "ID",
                                           "Name_lang").items() if i in keep} for loc in ALL}
    json.dump(out, io.open(os.path.join(SRC, "enchants_wow_anniversary.json"), "w", encoding="utf-8"),
              ensure_ascii=False, indent=0, sort_keys=True)
    report, kept, every = harvest_spells(raw)
    # every other spell text of each product: what the generated lines read there that no English
    # line reads (a different English wording of the same effect, or a wrong reading)
    lines = tip_lines(kept)
    for prod, (descs, pos) in every.items():
        for loc in LOCALES:
            pats = [re.compile(lua_to_re(p)) for p, _ in lines[loc]["lines"] + lines[loc]["fallback"]]
            bad = [i for i, d in descs[loc].items() if i not in pos and d and
                   any(p.search(lower(render(d))) for p in pats)]
            report.append("%s %s: %d other spell texts read by the generated lines %s" % (
                prod, loc, len(bad), bad[:8]))
    # Forever talents: spell id -> tree, through the English name the talent map is keyed on
    tdir = os.path.join(raw, "wowf_trait")
    tdef = list(csv.DictReader(io.open(os.path.join(tdir, "TraitDefinition.csv"), encoding="utf-8")))
    entry = {r["ID"]: r["TraitDefinitionID"] for r in csv.DictReader(io.open(os.path.join(tdir, "TraitNodeEntry.csv"),
                                                                              encoding="utf-8"))}
    node_of = {r["TraitNodeEntryID"]: r["TraitNodeID"] for r in
               csv.DictReader(io.open(os.path.join(tdir, "TraitNodeXTraitNodeEntry.csv"), encoding="utf-8"))}
    tree_of = {r["ID"]: r["TraitTreeID"] for r in csv.DictReader(io.open(os.path.join(tdir, "TraitNode.csv"),
                                                                          encoding="utf-8"))}
    def_tree = {}
    for eid, did in entry.items():
        nid = node_of.get(eid)
        if nid and nid in tree_of:
            def_tree[did] = tree_of[nid]
    names = read_csv(f("wowf", "SpellName", "enUS"), "ID", "Name_lang")
    tmap = json.load(io.open(os.path.join(TALENTS, "talent_tree-2026-11-08.json"), encoding="utf-8"))["talentTree"]
    by_tree = {}
    for r in tdef:
        sid, did = r["SpellID"], r["ID"]
        name = (r["OverrideName_lang"] or names.get(sid, "")).strip()
        if sid != "0" and did in def_tree:
            by_tree.setdefault(def_tree[did], []).append((int(sid), name))
    spell = {}
    for tree, defs in sorted(by_tree.items()):
        score = {cls: sum(1 for _, n in defs if n in m) for cls, m in tmap.items()}
        cls = max(score, key=score.get)
        if score[cls] == 0:
            report.append("trait tree %s: no class (%d talents)" % (tree, len(defs)))
            continue
        miss = [n for _, n in defs if n not in tmap[cls]]
        report.append("trait tree %s = %s: %d talents, %d by name, unnamed %s" % (
            tree, cls, len(defs), score[cls], miss))
        for sid, n in defs:
            if n in tmap[cls]:
                spell.setdefault(cls, {})[str(sid)] = tmap[cls][n]
    json.dump({"_source": "wago.tools, product wowf (WoW Forever live), read 9 Dec 2026: TraitDefinition.SpellID "
                          "-> TraitNodeEntry -> TraitNode.TraitTreeID (one per class); the tree by the talent's "
                          "English SpellName in talent_tree-2026-11-08.json. Written by StatCap's "
                          "Tools/gen_locale_data.py --harvest.",
               "talentSpell": spell},
              io.open(os.path.join(TALENTS, "talent_spell-2026-12-09.json"), "w", encoding="utf-8"),
              ensure_ascii=False, indent=1, sort_keys=True)
    io.open(os.path.join(SRC, "harvest-report.txt"), "w", encoding="utf-8").write("\n".join(report) + "\n")
    print("\n".join(report))


# ------------------------------------------------------------------------------------------
# Era / Forever: spell texts -> Lua patterns
# ------------------------------------------------------------------------------------------
def render(desc):
    """The tooltip's wording of a spell text, numbers as 7 (only the shape matters here)."""
    d = VALUE.sub("7", desc)
    return TOKEN.sub("7", d)


def lua_to_re(p):
    """The few Lua pattern items these tables use, as a Python regex."""
    out, i = [], 0
    while i < len(p):
        c = p[i]
        if c == "^" and i == 0:
            out.append("^")
            i += 1
        elif c == "%":
            n = p[i + 1]
            out.append(r"\d" if n == "d" else re.escape(n))
            i += 2
        elif c == ".":
            out.append(".")
            i += 1
        elif c in "()+-*?":
            out.append({"-": "*?"}.get(c, c))
            i += 1
        else:
            out.append(re.escape(c))
            i += 1
    return "".join(out)


def spell_pattern(desc):
    """'Verbessert Eure Trefferchance um $s1%.' -> 'verbessert eure trefferchance um (%d+)%%'"""
    d = VALUE.sub("\x01", desc, count=1)
    if "\x01" not in d:
        return None
    d = TOKEN.sub("\x02", d)
    head, tail = d.split("\x01", 1)
    # the value's own unit and the rest of its sentence; the next sentence is not needed. A
    # sentence ends at "。" or at a full stop before a capital - not at the abbreviations
    # "p." (esES/esMX) and "ед." (ruRU), which sit inside the sentence.
    # The full stop stays: "aumenta em 7% a chance de acerto." must not read the start of
    # "... a chance de acerto crítico com feitiços" (ptBR).
    cut = re.search(r"。|\.(?=\s+[A-ZÀ-ÞА-ЯЁ])", tail)
    if cut:
        tail = tail[:cut.end()]
    tail = tail.rstrip(" ")
    p = lua_escape(lower(head)) + "(%d+)" + lua_escape(lower(tail))
    p = p.replace("\x02", ".-")
    p = re.sub(r"(\s*\.-)+$", "", p)
    # Anchored at the start of the effect: the engine takes "Equip:" off first. Korean and
    # Chinese put a qualifier before the words ("한손 검의 무기 막기 확률이" = parry with one-handed
    # swords), which an unanchored line would read as plain parry.
    return "^" + p.rstrip()


def en_rule_start(desc, rules):
    """The English line that reads this spell text from its first word, with its own value"""
    low = desc.lower()
    for pat, stat in rules:
        if VALUE.sub("$s1", low).startswith(pat):
            return stat
    return None


def tip_lines(spell_sets):
    """{locale: {lines = [(pattern, stat)], fallback = [...]}} in the English tables' order, from
    the spell texts of every product given"""
    out = {}
    for loc in LOCALES:
        res = {}
        for key, rules in (("lines", EN_LINES), ("fallback", EN_FALLBACK)):
            found = []
            for _, stat in rules:
                pats = set()
                for spells in spell_sets:
                    for i, d in spells["enUS"].items():
                        if en_rule_start(d, rules) == stat:
                            p = spell_pattern(spells[loc].get(i, "") or "")
                            if p:
                                pats.add(p)
                # the longest first, so a wording that holds another one is tried before it
                found += [(p, stat) for p in sorted(pats, key=lambda p: (-len(p), p))]
            res[key] = found
        out[loc] = res
    return out


# Spell texts the English line reads that no language line may: the English line finds its words
# in the middle of the text, and the text is no item's "Equip:" line.
NOT_EQUIP = {
    "22755": "Elemental Sharpening Stone's weapon buff, 'A sharp edge improves your chance to get a "
             "critical strike by 2%.' - a temporary enchant, not an Equip line",
}


def check_tip_lines(spells, lines, prod):
    """Every spell the English line reads must read the same stat in each language"""
    en = spells["enUS"]
    bad = 0
    for loc in LOCALES:
        for i, d in en.items():
            if not spells[loc].get(i) or i in NOT_EQUIP:
                continue          # no text in this language (a few new Forever spells): nothing to read
            # as the engine reads a line: the first of LINES that fits, and the first of FALLBACK
            want = (en_rule(d, EN_LINES), en_rule(d, EN_FALLBACK))
            text = lower(render(spells[loc][i]))
            got = []
            for key in ("lines", "fallback"):
                g = None
                for p, stat in lines[loc][key]:
                    m = re.search(lua_to_re(p), text)
                    if m:
                        g = stat if m.group(1) == "7" else "value %s" % m.group(1)
                        break
                got.append(g)
            got = tuple(got)
            if got != want:
                bad += 1
                print("  %s %s spell %s: English reads %s, %s reads %s | %s" % (prod, loc, i, want, loc, got, text))
    return bad


# ------------------------------------------------------------------------------------------
# TBC: enchantment names -> wordings, judged by StatCap's own English parser and its list EN_WORDS
# ------------------------------------------------------------------------------------------
def parser_code():
    src = io.open(os.path.join(HERE, "StatCap.lua"), encoding="utf-8").read().replace("\r\n", "\n")

    def cut(a, b):
        i = src.index(a)
        return src[i:src.index(b, i)]
    code = (cut("-- string.lower only knows A-Z", "-- Retail spec name")
            + cut("local PARSE = {", "local function statTableFromTooltip"))
    return code.replace("local PARSE_LOCALE, LINES = {}, {}", "PARSE_LOCALE, LINES = {}, {}")


PARSE_LINE = r'''
function PARSE_LINE(low)
  return ns.ReadStatLine(low, PARSE_LOCALE, {})
end
'''


def parser(globals_, loc, enchant_lines=None):
    L = lua51.LuaRuntime(unpack_returned_tuples=True)
    g = L.globals()
    L.execute("ns = {}; D = {}")
    for k, v in globals_.items():
        g[k] = v
    g.LOC = loc
    L.execute("function GetLocale() return LOC end")
    if enchant_lines:
        L.execute("D.ENCHANT_LINES = { [LOC] = {} }")
        t = L.eval("D.ENCHANT_LINES[LOC]")
        for i, entry in enumerate(enchant_lines, 1):
            t[i] = L.table(*entry)
    L.execute(parser_code() + PARSE_LINE)
    fn = L.eval("PARSE_LINE")
    lo = L.eval("ns.lower")
    return lambda text: dict(fn(lo(text)).items())


def word_re(w):
    return r"([\d,]+)".join(re.escape(lower(x)) for x in w.split("#"))


def classify(p, truth, en, names):
    """Each enchantment English reads: the same, more (every English stat with its number, and more
    stats), other numbers (the name in this language carries other numbers), or wrong. Plus the
    ones English reads nothing on that this language reads."""
    same, more, other, wrong, extra = [], [], [], [], []
    for i in en:
        got, want = p(names.get(i) or ""), truth[i]
        if got == want:
            if want:
                same.append(i)
        elif not want:
            extra.append(i)
        elif all(got.get(k) == v for k, v in want.items()):
            more.append(i)
        elif sorted(re.findall(r"\d+", en[i])) != sorted(re.findall(r"\d+", names.get(i) or "")):
            other.append(i)
        else:
            wrong.append(i)
    return same, more, other, wrong, extra


# English needs a table too. Its parser is built from the game's GlobalStrings, and the short ones do
# not name a stat the way gem and enchantment names do: "Hit (Spell)", "Bonus Damage", "Critical
# Strike" against "+8 Spell Hit Rating", "+12 Spell Damage", "+28 Critical Rating". Since 1.1.14 those
# names read nothing on an English client (the hand-written English patterns step aside per stat as
# soon as a global covers it). The parser cannot judge its own blind spot, so these wordings are
# written by hand from the names in enchants_wow_anniversary.json, and the list is the judge: every
# wording must occur in a name, and the parser with them must read every name as the list says, with
# each number the parser read before kept. Stat "" = words that read nothing ("+60 Spell Damage vs
# Undead" is not spell damage). One number for damage and healing alike is spellPower: an item with
# the same effect is ITEM_MOD_SPELL_POWER, which StatCap counts as spellPower.
EN_WORDS = [
    ("+# Spell Hit Rating", "spellHit"),
    ("+# Spell Hit", "spellHit"),
    ("+# Spell Critical Strike Rating", "spellCrit"),
    ("+# Spell Critical Rating", "spellCrit"),
    ("+# Spell Crit Rating", "spellCrit"),
    ("+# Spell Critical", "spellCrit"),
    ("Spell Critical Rating +#", "spellCrit"),
    ("+# Critical Rating", "crit"),
    ("+# Crit Rating", "crit"),
    ("+# Spell Haste Rating", "spellHaste"),
    ("+# Spell Damage", "spellPower"),
    ("+# Spell Damage and Healing", "spellPower"),
    ("+# Healing and Spell Damage", "spellPower"),
    ("+# Damage and Healing Spells", "spellPower"),
    ("+# Damage Spells", "spellPower"),
    ("+# Spell Damage vs Undead", ""),
    ("+# Healing", "healing"),
    ("+# Healing Spells", "healing"),
    ("+# mana every 5 sec", "mp5"),
    ("# mana per 5 sec", "mp5"),
    ("+# Mana restored per 5 seconds", "mp5"),
    ("Mana Regen # per 5 sec", "mp5"),
    ("+# Mana Regen", "mp5"),
    # old abbreviated enchantments, a stat and fire resistance ("+10/14 STR/FR")
    ("+#/14 STR/FR", "strength"),
    ("+#/14 STA/FR", "stamina"),
    ("+#/14 AGI/FR", "agility"),
    ("+#/14 INT/FR", "intellect"),
    ("+#/14 SPI/FR", "spirit"),
    # ... and two stats in one run of text: a second stat for the second number
    ("+#/# STR/STA", "strength", "stamina"),
    ("+#/#/110/15 STR/STA/AC/FR", "strength", "stamina"),
    ("+#/#/100/15 INT/SPI/MANA/FR", "intellect", "spirit"),
]


def en_words_read(name):
    """What EN_WORDS reads in one name: the longest wording first, words read once (as ns.ReadStatLine)."""
    low, hits = lower(name), []
    for k, entry in enumerate(EN_WORDS):
        for m in re.finditer(word_re(entry[0]), low):
            got = [(st, int(m.group(j + 1).replace(",", ""))) for j, st in enumerate(entry[1:])]
            hits.append((m.start(), m.end(), got, k))
    hits.sort(key=lambda h: (-(h[1] - h[0]), h[3]))
    taken, out = [], {}
    for s, e, got, _ in hits:
        if all(e <= a or b <= s for a, b in taken):
            taken.append((s, e))
            for stat, n in got:
                if stat:
                    out[stat] = out.get(stat, 0) + n
    return out


def en_lines(gs, enchants):
    """D.ENCHANT_LINES.enUS: EN_WORDS, checked against every English name. Stops on a disagreement."""
    en = enchants["enUS"]
    plain = parser(gs["enUS"], "enUS")
    truth = {i: plain(n) for i, n in en.items()}
    p = parser(gs["enUS"], "enUS", EN_WORDS)
    lows = [lower(n) for n in en.values()]
    unused = [x[0] for x in EN_WORDS if not any(re.search(word_re(x[0]), y) for y in lows)]
    bad, gained = [], []
    for i, n in en.items():
        before, words, got = truth[i], en_words_read(n), p(n)
        want = dict(words)
        want.update(before)                 # a number read before stays as it was
        if got != want or any(k in words and words[k] != v for k, v in before.items()):
            bad.append("  enUS %s %r: before %s, the list %s, now %s" % (i, n, before, words, got))
        elif got != before:
            gained.append(i)
    report = ["enUS: %d wordings; %d of %d enchantment names read more than before, none read other "
              "numbers" % (len(EN_WORDS), len(gained), len(en))]
    if unused or bad:
        print("\n".join(["  enUS wording in no name: %r" % w for w in unused] + bad))
        raise SystemExit("the English wordings do not read the English names as the list says")
    return list(EN_WORDS), gained, report


def specific(w, stat):
    """A piece's wording may start with its number when its other words pin it down: a mana line
    that keeps its "5" ("# маны каждые 5 секунд"). Any other "# ..." would read a number anywhere."""
    return stat == "mp5" and re.search(r"(?<!\d)5(?!\d)", w) is not None


def nums(x):
    return sorted(re.findall(r"\d+", x or ""))


# what joins the parts of one enchantment name, in the nine languages ("/", "und", "и", "和", ...), and
# the space before a loose sign ("+4 sanación + 2 daño con hechizos")
JOINS = re.compile(r"\s*(?:/|,|，|、|&|和|及|\s(?:and|und|et|y|e|и)\s|\s(?=\+\s\d))\s*")


def name_pieces(name):
    """The name cut at its joins, each piece holding a number. A piece without one belongs to its
    neighbour: "+13 aux soins et dégâts des sorts/+15 Intelligence" is two pieces, not "+13 aux soins"
    and "dégâts des sorts" (one stat, spell power) - after the piece before it where the number comes
    first ("+13 aux soins"), else before the next ("Sanación y daño con hechizos +13")."""
    parts = re.split("(" + JOINS.pattern + ")", name)
    segs, seps = parts[0::2], parts[1::2]
    out, pending = [], None
    for k, seg in enumerate(segs):
        sep = seps[k - 1] if k else ""
        if re.search(r"\d", seg):
            out.append(seg if pending is None else pending + sep + seg)
            pending = None
        elif pending is None and out and re.match(r"\s*[+-]?\s*\d", out[-1]):
            out[-1] = out[-1] + sep + seg
        else:
            pending = seg if pending is None else pending + sep + seg
    if pending is not None and out:
        out[-1] = out[-1] + seps[-1] + pending
    return [x.strip() for x in out if x.strip()]


def enchant_lines(gs, enchants):
    # the judge: English with its own list, so the caster gems count in every language too
    en_parse = parser(gs["enUS"], "enUS", EN_WORDS)
    en = enchants["enUS"]
    truth = {i: en_parse(n) for i, n in en.items()}
    out, report = {}, []
    for loc in LOCALES:
        names = enchants[loc]
        fives = []

        def word_of(i, v, stat=None, ln=None, en_nums=None):
            """the name in this language (or the piece ln of it) with the one number v as "#", or None.
            Mana per 5 seconds keeps its "5" as words: "+1 mana every 5 sec." is "Alle 5 Sek. # Mana"."""
            ln = names.get(i) or "" if ln is None else ln
            if stat == "mp5" and v == 5:
                # "5 de maná cada 5 s": which 5 is the value is settled below, by the other mana names
                if re.findall(r"\d+", ln) == ["5", "5"]:
                    fives.append(ln)
                return None
            nums = re.findall(r"\d+", en[i]) if en_nums is None else en_nums
            if stat == "mp5" and v != 5:
                nums = [n for n in nums if n != "5"]
            if nums != [str(int(v))] or len(re.findall(r"(?<!\d)%d(?!\d)" % v, ln)) != 1:
                return None
            w = re.sub(r"(?<!\d)%d(?!\d)" % v, "#", ln)
            if stat == "mp5" and v != 5 and re.findall(r"\d+", w) not in ([], ["5"]):
                return None
            # a piece keeps no other number ("+# sanación +11 daño de hechizos" is two stats, not one)
            if en_nums is not None and re.findall(r"\d+", w) not in ([], ["5"] if stat == "mp5" else []):
                return None
            # "%" says percent, not rating - but a piece whose number English reads as the same stat is
            # that stat however it is written (ptBR "+14% Taxa de Acerto Crítico de Feitiço" is 14 rating)
            if not re.search(r"[^\s\d#+\-%.,/()]", w):
                return None        # no words at all ("+#")
            return None if ("%" in w and en_nums is None) else w

        words, signless, added = {}, [], set()
        for i, t in truth.items():
            w = None
            if len(t) == 1:
                stat, v = next(iter(t.items()))
                w = word_of(i, v, stat)
                if w:
                    words.setdefault(w, set()).add(stat)
            if not w and t and len(set(t.values())) == len(t):
                # Several stats in one name ("+20 Healing and +7 Spell Damage"), or one stat beside a
                # percentage ("+12 golpe crítico con hechizo y 3% daño crítico aumentado"): each piece
                # between the joins of the name in this language that holds one of the numbers is that
                # stat's wording ("+# к лечению"). Some words only ever appear this way.
                pieces = name_pieces(names.get(i) or "")
                for stat, v in t.items():
                    has = [x for x in pieces if re.search(r"(?<!\d)%d(?!\d)" % v, x)]
                    if len(has) > 1 and stat != "mp5" and t.get("mp5", v) != v:
                        # "... +5 y 2 maná cada 5 s": the 5 of the mana piece is its seconds
                        has = [x for x in has if not re.search(r"(?<!\d)%d(?!\d)" % t["mp5"], x)]
                    if len(has) == 1:
                        w = word_of(i, v, stat, has[0], [str(int(v))] + (["5"] if stat == "mp5" else []))
                        if w and (not w.startswith("#") or specific(w, stat)):
                            words.setdefault(w, set()).add(stat)
                            added.add(i)
                        elif w:
                            signless.append((w, stat))
            if len(t) == 1 and not w and i not in added and nums(names.get(i)) == nums(en[i]):
                # One stat and English's other numbers as words, where nothing above fits: "+10/14 FOR/RF"
                # is "+#/14 FOR/RF" (14 is the fire resistance, which is not counted)
                stat, v = next(iter(t.items()))
                ln = names.get(i) or ""
                if len(re.findall(r"(?<!\d)%d(?!\d)" % v, ln)) == 1:
                    w = re.sub(r"(?<!\d)%d(?!\d)" % v, "#", ln)
                    if not w.startswith("#") and "%" not in w:
                        words.setdefault(w, set()).add(stat)
        # 5 mana per 5 seconds: the value is the 5 standing where this language's other mana wordings
        # have their number - the same words before it and the same word after it, a leading "+" aside
        # ("5 de maná cada 5 s" is "+# de maná cada 5 s" without the sign; "5 ед. маны каждые 5 сек." is
        # "# ед. маны каждые 5 секунд" with the seconds shortened)
        def shape(x):
            x = re.sub(r"\s+", " ", x.replace("+", "")).strip()
            head, _, tail = x.partition("#")
            return head.strip(), (tail.split() or [""])[0]
        mana = {shape(x) for x, st in words.items() if st == {"mp5"}}
        for ln in fives:
            for m in re.finditer(r"(?<!\d)5(?!\d)", ln):
                c = ln[:m.start()] + "#" + ln[m.end():]
                if shape(c) in mana:
                    words.setdefault(c, set()).add("mp5")
        # Two stats with the same number ("+1 de agilidad / +1 de aguante"): the pieces this language
        # already reads (its game texts and the wordings so far) are theirs, and the one piece left is the
        # one stat left.
        p0 = parser(gs[loc], loc, [(x, next(iter(st))) for x, st in words.items() if len(st) == 1])
        for i, t in truth.items():
            if len(t) < 2 or len(set(t.values())) == len(t):
                continue
            left, rest = dict(t), []
            for x in name_pieces(names.get(i) or ""):
                r = p0(x)
                if len(r) == 1 and next(iter(r)) in left and left[next(iter(r))] == next(iter(r.values())):
                    left.pop(next(iter(r)))
                else:
                    rest.append(x)
            if len(left) == 1 and len(rest) == 1:
                stat, v = next(iter(left.items()))
                w = word_of(i, v, stat, rest[0], [str(int(v))] + (["5"] if stat == "mp5" else []))
                if w and (not w.startswith("#") or specific(w, stat)):
                    words.setdefault(w, set()).add(stat)
                elif w:
                    signless.append((w, stat))
        # A piece that starts with its number ("+18 Zaubermacht und 10 Kritische Zaubertrefferwertung"):
        # kept where this language has the same words with a sign for the same stat
        for w, stat in signless:
            if words.get("+" + w) == {stat}:
                words.setdefault(w, set()).add(stat)
        # a wording two stats share says nothing
        lines = sorted(((w, s.pop()) for w, s in words.items() if len(s) == 1), key=lambda x: (x[1], x[0]))
        # English's two-stat wordings ("+#/# STR/STA") in this language: the name with English's numbers,
        # the first read for the first stat and the next for the second ("KRA/AUS +#/#")
        for i, n in en.items():
            for e in EN_WORDS:
                m = len(e) == 3 and re.search(word_re(e[0]), lower(n))
                ln = names.get(i) or ""
                if not m or nums(ln) != nums(n):
                    continue
                w, at = ln, 0
                for v in (m.group(1), m.group(2)):
                    f = re.compile(r"(?<!\d)%s(?!\d)" % int(v.replace(",", ""))).search(w, at)
                    if not f:
                        break
                    w, at = w[:f.start()] + "#" + w[f.end():], f.start() + 1
                else:
                    if re.search(r"[^\s\d#+\-%.,/()]", w) and w not in {x[0] for x in lines}:
                        lines.append((w, e[1], e[2]))
        # Wordings of what English reads as nothing, where this language would read something: they
        # take their words, so a shorter wording inside them cannot ("원거리 전투력 +24" is ranged attack
        # power, which English does not count; "전투력 +#" alone is attack power). Stat "" = read nothing.
        p = parser(gs[loc], loc, lines)
        known = {x[0] for x in lines}
        for i, t in truth.items():
            en_n = re.findall(r"\d+", en[i])
            if not t and len(en_n) == 1 and p(names.get(i) or ""):
                w = word_of(i, int(en_n[0]))
                if w and w not in known:
                    known.add(w)
                    lines.append((w, ""))
            elif t and nums(names.get(i)) == nums(en[i]):
                # ... and a piece whose number English does not read, in a name that carries English's
                # numbers: "+24 à la puissance d'attaque à distance" (ranged), "지능 +2%" (percent)
                for x in name_pieces(names.get(i) or ""):
                    n = re.findall(r"\d+", x)
                    if len(n) == 1 and int(n[0]) not in t.values() and p(x):
                        w = re.sub(r"(?<!\d)%s(?!\d)" % n[0], "#", x)
                        if not w.startswith("#") and w not in known:
                            known.add(w)
                            lines.append((w, ""))
        lines.sort(key=lambda x: (x[1], x[0]))
        # drop the wordings that make this language read an enchantment wrong, worst first, while
        # a wording reads more enchantments wrong than right
        tried = list(lines)
        while True:
            p = parser(gs[loc], loc, lines)
            same, more, other, wrong, extra = classify(p, truth, en, names)
            bad = set(wrong) | set(extra)
            blame, good = {}, {}
            for i in en:
                low = lower(names.get(i) or "")
                for ws in lines:
                    if re.search(word_re(ws[0]), low):
                        d = blame if i in bad else good
                        d[ws] = d.get(ws, 0) + 1
            harm = [ws for ws, n in blame.items() if n > good.get(ws, 0)]
            if not harm:
                break
            worst = max(blame[ws] - good.get(ws, 0) for ws in harm)
            lines = [x for x in lines if not (x in blame and blame[x] - good.get(x, 0) == worst)]
        # The count above blames every wording in a name read wrong, also one that reads its own part
        # right ("+20 sanación" in "+20 sanación y +7 daño de hechizos" while the spell damage is
        # missing). Each dropped wording gets one more try: back in if more names read as English does
        # and none that did, or none that read nothing wrong, changes.
        changed = True
        while changed:
            changed = False
            for ws in [x for x in tried if x not in lines]:
                p2 = parser(gs[loc], loc, lines + [ws])
                s2, m2, o2, w2, e2 = classify(p2, truth, en, names)
                if len(s2) > len(same) and set(same) <= set(s2) and set(w2) | set(e2) <= bad:
                    lines = sorted(lines + [ws], key=lambda x: (x[1], x[0]))
                    same, more, other, wrong, extra = s2, m2, o2, w2, e2
                    bad = set(wrong) | set(extra)
                    changed = True
        report.append("%s: %d wordings (%d read nothing); of %d enchantments English reads: %d the same, %d more "
                      "than English, %d carry other numbers here, %d wrong; %d read where English reads nothing" % (
                          loc, len(lines), sum(1 for x in lines if x[1] == ""),
                          len(same) + len(more) + len(other) + len(wrong), len(same), len(more), len(other),
                          len(wrong), len(extra)))
        out[loc] = (lines, {"more": more, "other": other, "wrong": wrong, "extra": extra})
    return out, truth, report


# ------------------------------------------------------------------------------------------
# ------------------------------------------------------------------------------------------
# "Chance on hit:" damage and weapon-skill lines per language (24 Dec 2026)
# ------------------------------------------------------------------------------------------
UNREAD = "C:/Users/Adamr/CoachProbe/unread_cache"          # ItemEffect.csv per product (CoachProbe/unread_lines.py)
PROC_RAW = "C:/Users/Adamr/CoachProbe/locale_strings/raw-2026-12-19"
# the engine's weapon skills (ns.fvSkills): the English name -> the weapon subclass
SKILLS = {"two-handed swords": 8, "two-handed axes": 1, "two-handed maces": 5, "swords": 7, "axes": 0, "maces": 4,
          "daggers": 15, "fist weapons": 13, "polearms": 6, "staves": 10, "bows": 2, "guns": 3, "crossbows": 18}
# each language's word for damage, as its spell texts write it after the number ("7 Punkt(e) Naturschaden",
# "7 points de dégâts", "7 p. de daño", "7 ед. урона", "7의 자연 피해", "7点自然伤害", "7 de dano")
DAMAGE_WORDS = {"deDE": ["schaden"], "frFR": ["dégâts"], "esES": ["daño"], "esMX": ["daño"], "ruRU": ["урона"],
                "koKR": ["피해"], "zhCN": ["伤害"], "zhTW": ["傷害"], "ptBR": ["dano"]}
# its words for a heal and for damage taken up by a shield: such a line is no damage (English: "heal", "absorb").
# Lua patterns, tried on the text with a space in front (ns.fvProcDamage), so a word can ask for its own start.
# 25 Dec 2026, read against every chance-on-hit text of the four clients: "heil" was also "Heiligschaden" (18
# texts read as no damage), "cura" also "oscura" (19), and "rend " also "rend la cible ..." (17 of its 30).
NEVER_WORDS = {"deDE": ["heil[^i]", "absorbier"], "frFR": ["soign", "rend %d", "absorb"], "esES": ["sana", "[^%a]cura", "absorbe"],
               "esMX": ["sana", "[^%a]cura", "absorbe"], "ruRU": ["исцел", "восстанавл", "поглощ"], "koKR": ["치유", "회복", "피해를 흡수"],
               "zhCN": ["治疗", "恢复", "吸收"], "zhTW": ["治療", "恢復", "吸收"], "ptBR": ["[^%a]cura", "absorve"]}
PLURAL = re.compile(r"\$l[^:;]*:([^;]*);")            # "$lpoint:points;" -> the plural, as a tooltip mostly writes it
EN_DOT = re.compile(r"\$s1 \w* ?damage every \$t1 sec")
EN_ONE = re.compile(r"\$s1 \w* ?damage")
EN_STEAL = re.compile(r"steals \$s1 life")
EN_SKILL = re.compile(r"^increased ([a-z -]+) \+\$s1\.?$")


def harvest_procs(raw=PROC_RAW):
    """procs_<product>.json: the chance-on-hit spell texts (ItemEffect, TriggerType 2) and the weapon-skill spell
    texts of each product, in each language"""
    f = lambda prod, loc: os.path.join(raw, "%s_Spell_%s" % (prod, loc), "t.csv")
    for prod in ("wow_classic_era", "wowf"):
        descs = {loc: read_csv(f(prod, loc), "ID", "Description_lang") for loc in ALL}
        with io.open(os.path.join(UNREAD, "%s_ItemEffect.csv" % prod), encoding="utf-8", newline="") as fh:
            ids = {r["SpellID"] for r in csv.DictReader(fh) if r.get("TriggerType") == "2"}
        skills = {i for i, d in descs["enUS"].items() if EN_SKILL.match(d.lower()) and EN_SKILL.match(d.lower()).group(1) in SKILLS}
        out = {"procs": {loc: {i: descs[loc].get(i, "") for i in sorted(ids) if descs["enUS"].get(i)} for loc in ALL},
               "skills": {loc: {i: descs[loc].get(i, "") for i in sorted(skills)} for loc in ALL}}
        json.dump(out, io.open(os.path.join(SRC, "procs_%s.json" % prod), "w", encoding="utf-8"),
                  ensure_ascii=False, indent=0, sort_keys=True)


def render_proc(desc, unit):
    """a proc's text as a tooltip writes it, with numbers that tell its parts apart: 40 damage, every 3, for 30"""
    d = PLURAL.sub(r"\1", desc)
    d = re.sub(r"\$[sSmMoO]1(?![0-9])", "40", d)
    d = re.sub(r"\$[sSmMoO]2(?![0-9])", "52", d)
    d = re.sub(r"\$[tT]1(?![0-9])", "3", d)
    d = re.sub(r"\$[dD](?![0-9a-zA-Z])", "30 " + unit, d)
    return TOKEN.sub("8", d)


def proc_tables(sets):
    """{locale: {damage = [...], every = [...], steal = [...], skills = [(pattern, subclass)]}} from the saved texts"""
    out = {}
    for loc in LOCALES:
        every, steal, skills, damage = set(), set(), {}, set()
        for data in sets:
            for i, en in data["procs"]["enUS"].items():
                d = PLURAL.sub(r"\1", data["procs"][loc].get(i) or "")
                low_en = en.lower()
                if EN_DOT.search(low_en):
                    m = re.search(r"([^\s$\d.,，。、]{0,8}\s*)\$[tT]1(\s*[^\s\d$.,，。、]{0,10})", d)
                    if m and (m.group(1).strip() or m.group(2).strip()):
                        every.add(lua_escape(lower(m.group(1))) + "(%d+)" + lua_escape(lower(m.group(2))))
                # the wording between the damage's number and the language's word for damage, as this text has it
                m_en = re.search(r"\$([sSmMoO]\d) (?:\w+ )?damage", en)
                if m_en:
                    for word in DAMAGE_WORDS[loc]:
                        m = re.search(r"\$%s([^$\d,，。、;]{0,24}?)%s" % (m_en.group(1).lower(), re.escape(word)), lower(d))
                        if m:
                            # a school written into the word itself ("naturschaden", "arkanschaden") is any school:
                            # the texts do not show every school with every unit ("punkt(e)", "punkt(en)")
                            gap = re.sub(r"[a-z]+$", "\x00", m.group(1))
                            damage.add("(%d+)" + lua_escape(gap).replace("\x00", "%a*") + lua_escape(word))
                            break
                if EN_STEAL.search(low_en):
                    m = re.search(r"([^\s$\d.,，。、]{0,8}\s*)\$[sS]1(\s*[^$\d,，。、]{0,16})", d)
                    if m and m.group(2).strip():
                        steal.add(lua_escape(lower(m.group(1))) + "(%d+)" + lua_escape(lower(m.group(2).rstrip())))
            for i, en in data["skills"]["enUS"].items():
                d = data["skills"][loc].get(i) or ""
                pat = spell_pattern(d)
                if pat:
                    skills[pat] = SKILLS[EN_SKILL.match(en.lower()).group(1)]
        out[loc] = {"damage": sorted(damage, key=lambda p: (-len(p), p)), "never": list(NEVER_WORDS[loc]), "every": sorted(every, key=lambda p: (-len(p), p)),
                    "steal": sorted(steal, key=lambda p: (-len(p), p)),
                    "skills": sorted(skills.items(), key=lambda kv: (-len(kv[0]), kv[0]))}
    return out


def check_proc_tables(sets, tables):
    """The English reader is the judge: the engine's own ns.fvProcDamage (cut out of StatCap.lua) reads every
    chance-on-hit text in English and in each language, and the sums must agree. -> (texts read, [disagreements])"""
    src = io.open(os.path.join(HERE, "StatCap.lua"), encoding="utf-8").read().replace("\r\n", "\n")
    code = src[src.index("  ns.FV_RANGE = {"):src.index("  -- A weapon fires such a line about once a minute")]
    L = lua51.LuaRuntime(unpack_returned_tuples=True)
    L.execute("ns = {}")
    L.execute(code)
    g = L.globals()
    read, bad = 0, []
    for name, data in sets:
        en = data["procs"]["enUS"]
        for loc in LOCALES:
            t = tables[loc]
            words = L.table_from({"damage": L.table_from(t["damage"]), "every": L.table_from(t["every"]),
                                  "steal": L.table_from(t["steal"]), "never": L.table_from(t["never"])})
            for i, d in en.items():
                if "$s1 to $s2" in d.lower() or re.search(r"\$s1 \w+ \$s2", d.lower()):
                    continue                                   # a range: read in every language by its middle word
                if "increased damage to targets below" in d.lower():
                    continue                                   # the condition is read in English only
                g.ns.fvProcWords = None
                want = g.ns.fvProcDamage(lower(render_proc(d, "sec")))
                ld = data["procs"][loc].get(i) or ""
                if not ld or ld == d:
                    continue                                   # no text of its own in this language
                g.ns.fvProcWords = words
                got = g.ns.fvProcDamage(lower(render_proc(ld, "u")))
                read += 1
                if abs(want - got) > 1e-9:
                    bad.append((name, loc, i, want, got, d, ld))
    return read, bad


def put_block(path, block):
    s = io.open(path, encoding="utf-8", newline="").read()
    nl = "\r\n" if "\r\n" in s else "\n"
    block = block.replace("\n", nl)
    a, b = "-- BEGIN gen_locale_data", "-- END gen_locale_data"
    if a in s:
        i, j = s.index(a), s.index(b) + len(b)
        s = s[:i] + block + s[j:]
    else:
        s = s.rstrip() + nl + nl + block + nl
    io.open(path, "w", encoding="utf-8", newline="").write(s)


def main():
    if len(sys.argv) > 2 and sys.argv[1] == "--harvest":
        harvest(sys.argv[2])
    if len(sys.argv) > 2 and sys.argv[1] == "--spells":
        harvest_spells(sys.argv[2])
        harvest_procs(sys.argv[2])
    if len(sys.argv) > 1 and sys.argv[1] == "--procs":
        harvest_procs(sys.argv[2] if len(sys.argv) > 2 else PROC_RAW)
    load = lambda n: json.load(io.open(os.path.join(SRC, n), encoding="utf-8"))
    gs = load("globalstrings_wow_anniversary.json")
    enchants = load("enchants_wow_anniversary.json")
    en_words, _, en_report = en_lines(gs, enchants)
    ench, truth, report = enchant_lines(gs, enchants)
    report = en_report + report
    print("\n".join(report))
    io.open(os.path.join(SRC, "enchant-report.txt"), "w", encoding="utf-8", newline="\n").write(
        "\n".join(report) + "\n")

    b = ["-- BEGIN gen_locale_data (Tools/gen_locale_data.py writes this block - edit the generator)",
         "-- Gem and enchantment wordings per client language, \"#\" for the number. Read off Blizzard's",
         "-- SpellItemEnchantment names (TBC Anniversary 2.5.6, wago.tools, 9 Dec 2026): an enchantment",
         "-- the English parser reads gives each stat's wording in each language (a name with several",
         "-- stats one per piece). English's own are written by hand (EN_WORDS): its short stat names",
         "-- are not the names' words, and they judge the other languages too.",
         "D.ENCHANT_LINES = {"]
    b.append("  enUS = {")
    for e in en_words:
        b.append("    { %s }," % ", ".join(lua_str(x) for x in e))
    b.append("  },")
    for loc in LOCALES:
        b.append("  %s = {" % loc)
        for e in ench[loc][0]:
            b.append("    { %s }," % ", ".join(lua_str(x) for x in e))
        b.append("  },")
    b += ["}", "-- END gen_locale_data"]
    put_block(os.path.join(HERE, "StatCapData.lua"), "\n".join(b))

    era = load("spells_wow_classic_era.json")
    fv = load("spells_wowf.json")
    lines = tip_lines([era, fv])
    bad = check_tip_lines(era, lines, "era") + check_tip_lines(fv, lines, "forever")
    psets = [("era", load("procs_wow_classic_era.json")), ("forever", load("procs_wowf.json"))]
    procs = proc_tables([d for _, d in psets])
    pread, pbad = check_proc_tables(psets, procs)
    io.open(os.path.join(SRC, "proc-report.txt"), "w", encoding="utf-8", newline="\n").write(
        "%d chance-on-hit texts read in %d languages, %d read differently from English\n" % (pread, len(LOCALES), len(pbad))
        + "".join("%s %s spell %s: English %s, %s %s\n   %s\n   %s\n" % (n, loc, i, w, loc, g_, d, ld)
                  for n, loc, i, w, g_, d, ld in pbad))
    b = ["-- BEGIN gen_locale_data (Tools/gen_locale_data.py writes this block - edit the generator)",
         "-- The engine's \"Equip:\" lines in percent and its fallback lines, per client language. They",
         "-- are spell texts, not GlobalStrings: read off Spell.Description_lang (Classic Era 1.15.9 and",
         "-- Forever 1.60.1, wago.tools, 9 Dec 2026) for every spell whose English text the English",
         "-- line reads. Tried before the English lines; the stat names are the engine's.",
         "-- proc: the language's words in a \"Chance on hit:\" line - for damage after its number, for",
         "-- \"every N sec\" and for stealing life; skills: its weapon-skill lines with the weapon's",
         "-- subclass (the same texts, 19 Dec 2026; the English reader judges them in the generator).",
         "E.TIP_LINES = {"]
    for loc in LOCALES:
        b.append("  %s = {" % loc)
        for key in ("lines", "fallback"):
            b.append("    %s = {" % key)
            for p, s in lines[loc][key]:
                b.append("      { %s, %s }," % (lua_str(p), lua_str(s)))
            b.append("    },")
        t = procs[loc]
        b.append("    proc = {")
        for key in ("damage", "never", "every", "steal"):
            b.append("      %s = { %s }," % (key, ", ".join(lua_str(x) for x in t[key])))
        b.append("    },")
        b.append("    skills = {")
        for p, sub in t["skills"]:
            b.append("      { %s, %d }," % (lua_str(p), sub))
        b.append("    },")
        b.append("  },")
    b += ["}", "-- END gen_locale_data"]
    put_block(os.path.join(HERE, "StatCapData_Era.lua"), "\n".join(b))
    n = sum(len(lines[l]["lines"]) + len(lines[l]["fallback"]) for l in LOCALES)
    print("Era/Forever: %d lines in %d languages, %d spells read differently from English" % (n, len(LOCALES), bad))
    print("Chance on hit: %d texts read in %d languages, %d read differently from English (proc-report.txt); "
          "%d weapon-skill lines" % (pread, len(LOCALES), len(pbad), sum(len(procs[l]["skills"]) for l in LOCALES)))
    if bad:
        raise SystemExit("a language reads a spell text differently from English")
    # The proc reader is held to what it reached on 24 Dec 2026, not to zero: 254 of 5202 differ - 194 where the
    # language reads less (a text in two parts, "loses N health" for a bleed), 38 where it counts the ticks of a
    # damage over time that English's wording misses, 22 where English reads nothing and the language something.
    more = sum(1 for _, _, _, w, g_, _, _ in pbad if w == 0 and g_ > 0)
    if len(pbad) > 0.06 * pread or more > 30:
        raise SystemExit("the languages' proc lines drifted: %d of %d differ from English (%d read where English reads "
                         "nothing); see proc-report.txt" % (len(pbad), pread, more))


if __name__ == "__main__":
    main()
