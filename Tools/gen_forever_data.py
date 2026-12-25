# -*- coding: utf-8 -*-
"""Write StatCapData_Forever.lua: which talent tree every Forever talent sits in, in the tree
order Era's tabSpec uses, plus Forever's own level-60 stat lists for the trees whose launch
guides agree on one (SPECS below). Run it without arguments; it has no options.

The talents come from one JSON file, talentTree = { CLASS: { talent name: tree 1-3 } } with
_tree_order naming each class's trees. Since 8 Nov 2026 that is Forever's talents after the
2-4 Nov 2026 rework: Wowhead's Forever talent data file, identical in name and tree to Icy
Veins' calculator files (3 Nov) for eight classes; for Shaman Icy Veins' file predates the
4 Nov changes and Wowhead's is used. The 21 Sep 2026 harvest it replaced (Icy Veins'
calculator, one file per class) stays next to it. StatCap reads the points spent per tree off
the game's own tree headings first; this list decides only on a client that offers none.

The stat lists come from the guide harvests of 5 Nov 2026 (CoachProbe/forever_guides/2026-11-05,
one JSON per class + SUMMARY.md) and 9 Dec 2026 (forever_guides/2026-12-09/SUMMARY.md: the 16 trees
that had none, read again, with a fifth site added) and 24 Dec 2026 (forever_guides/2026-12-24/harvest.json
and SUMMARY.md: every page of all five sites read again). A tree gets a list here only when two or more
independent level-60 lists agree on its order; every other tree keeps Era's list as a stand-in,
which the addon labels as such. Importing this file writes nothing: the tests read SPECS from it."""
import io
import json
import os

SRC = "C:/Users/Adamr/CoachProbe/forever_talents"
MAP = os.path.join(SRC, "talent_tree-2026-11-08.json")
SPELLS = os.path.join(SRC, "talent_spell-2026-12-09.json")
# Next to this folder's parent, wherever the repo lives.
OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "StatCapData_Forever.lua")

CLASSES = ["WARRIOR", "PALADIN", "HUNTER", "ROGUE", "PRIEST", "SHAMAN", "MAGE", "WARLOCK", "DRUID"]
# The first word of each tree's name, in Era's tabSpec order (StatCapData_Era.lua): the file's
# tree numbers must mean the same trees.
ERA = {
    "WARRIOR": ["Arms", "Fury", "Protection"],
    "PALADIN": ["Holy", "Protection", "Retribution"],
    "HUNTER": ["Beast", "Marksmanship", "Survival"],
    "ROGUE": ["Assassination", "Combat", "Subtlety"],
    "PRIEST": ["Discipline", "Holy", "Shadow"],
    "SHAMAN": ["Elemental", "Enhancement", "Restoration"],
    "MAGE": ["Arcane", "Fire", "Frost"],
    "WARLOCK": ["Affliction", "Demonology", "Destruction"],
    "DRUID": ["Balance", "Feral", "Restoration"],
}
# The trees by the exact names the addon looks a list up under (Era's specOrder): a list
# filed under any other name would never be found, and the tree would quietly keep the stand-in.
TREES = {
    "WARRIOR": ["Arms", "Fury", "Protection"],
    "PALADIN": ["Holy", "Protection", "Retribution"],
    "HUNTER": ["Beast Mastery", "Marksmanship", "Survival"],
    "ROGUE": ["Assassination", "Combat", "Subtlety"],
    "PRIEST": ["Discipline", "Holy", "Shadow"],
    "SHAMAN": ["Elemental", "Enhancement", "Restoration"],
    "MAGE": ["Arcane", "Fire", "Frost"],
    "WARLOCK": ["Affliction", "Demonology", "Destruction"],
    "DRUID": ["Balance", "Feral (Cat)", "Feral (Bear)", "Restoration"],
}

# ---------------------------------------------------------------------------------------
# Forever's own level-60 stat lists.
#
# Rules: a row is a stat name the engine knows. SCORED are the names its item scorer counts
# on an item (priced in BUDGET in StatCap.lua and read off the item); SHOWN_ONLY are ranked by
# the guides but counted on no item - none since 19 Dec 2026, when expertise, haste and spell
# penetration were read off items too. Spell Piercing is Forever's name for spell penetration
# (its character sheet and item texts say so): the row weighs what an item's penetration counts.
# No cap number goes in here (the bars read the caps from the game's own text), no talent
# name and no site name: the notes are read by players.
#
# How each order was put together (per-source orders: forever_guides/2026-11-05/<class>.json, and
# for 9 Dec 2026 forever_guides/2026-12-09/SUMMARY.md, and for the lists marked "read": "24 Dec 2026"
# forever_guides/2026-12-24/harvest.json and SUMMARY.md):
# only level-60 ranked lists count; a stat is a row when at least two of them rank it; the
# order is the one most of them agree on, and where they split the note says so. Weapon
# damage is no row (the engine counts it for melee and hunters by itself). A stat one list
# alone ranks is left out, and so is Stamina trailing at the very end of a list that is no
# tank's (Spirit stays where two lists rank it). One build steps outside these rules, and says
# so at its entry: Arms (its last row). From 9 Dec: an adjacent swap with a majority behind it
# still makes a list; a row of the list that moves two places or more without a majority keeps
# the tree on the stand-in (Protection Warrior, Retribution, Holy Priest, Affliction, both Feral
# trees). A majority is more than one list ahead: three against two is a split (Holy Priest).
# A stat that two lists rank but place far apart, and that is no row yet, is left out and named
# in the note (Elemental's haste and spell piercing, Subtlety's attack power).
# 24 Dec: two authors each write for two sites now (count each once): Fury's Wowhead and Method
# pages, and as before Wowhead and Mobalytics for Enhancement and Feral, Wowhead and Warcraft
# Tavern for Warlock.
# ---------------------------------------------------------------------------------------
SCORED = {
    "Strength", "Agility", "Stamina", "Intellect", "Spirit", "Attack Power", "Hit", "Crit",
    "Spell Hit", "Spell Crit", "Spell Damage", "Healing Power", "MP5", "Armor", "Defense",
    "Dodge", "Parry", "Block", "Block Value",
    "Expertise", "Haste", "Spell Haste", "Spell Piercing",
}
SHOWN_ONLY = set()

SOURCE = "Stat priority: Forever's launch guides, read 5 Nov 2026."
# Every launch guide says this about its own level-60 list.
UNTESTED = " The guides themselves call this order untested at level 60."
# A list built or checked in a later harvest names that day and carries "read": the date in its
# entry. Since 9 Dec 2026 every list does (the 12 of 5 Nov were read again that day); SOURCE and
# UNTESTED stay for an entry without one.
SOURCE_READ = "Stat priority: Forever's guides, read %s."
# By the 9 Dec 2026 harvest the guides had dropped "untested" for sims and level-60 play,
# but still mark their orders as early and promise to revise them with raid gear.
REVISED = " The guides still revise this order as raid gear comes in."
# A tree with no list of its own shows Era's order; its source line names no Classic site
# and must not contain "Forever" (StatCap.lua tells an own list by that word in its source).
STANDIN_SOURCE = "Stat priority: the WoW Classic order."


def source_for(e):
    """The source line an own list ships with."""
    return SOURCE_READ % e["read"] if "read" in e else SOURCE


def note_for(e):
    """The note an own list ships with: its order, then what the guides say about it."""
    return e["notes"] + (REVISED if "read" in e else UNTESTED)
# What a tree fights with. "hybrid" (Forever's Survival): melee and ranged both - two hit bars,
# both weapons' damage counts, the melee weapon in full and the bow at half.
ATTACKS = {"melee", "ranged", "spell", "hybrid"}
HIT = "Hit first, up to the cap on the hit bar"
SPELL_HIT = "Spell hit first, up to the cap on the hit bar"

_HUNTER_RANGED = {
    "stats": ["Hit", "Crit", "Agility", "Intellect", "Attack Power"], "read": "24 Dec 2026",
    "notes": HIT + ", then crit, then agility: two of the three guides place crit above agility, the third gives "
             "crit no place. Intellect ranks above attack power.",
}
_ROGUE = {
    "stats": ["Hit", "Expertise", "Agility", "Crit"], "read": "24 Dec 2026",
    "notes": HIT + ", then expertise - the guides differ on which of the two leads - then agility, then crit.",
}
_MAGE_STATS = ["Spell Hit", "Spell Damage", "Spell Crit", "Spell Haste", "Spell Piercing", "Intellect", "Spirit"]

SPECS = {
    "WARRIOR": {
        # Three lists: Hit > Expertise > Crit > Strength (two), Hit > Crit > Expertise > Strength (one).
        # 9 Dec: a fourth (Hit > Crit > Haste > Strength > Agility, no Expertise) makes Haste > Agility 2-1.
        # Attack
        # Power is ranked by one list only (last of these) and named under Strength in a second one's
        # stat table: kept as the last row, because it is what Strength gives and a stat that is no row
        # counts for next to nothing on an item.
        "Arms": {
            "stats": ["Hit", "Expertise", "Crit", "Strength", "Haste", "Agility", "Attack Power"], "read": "24 Dec 2026",
            "notes": HIT + ", then expertise and crit - the guides differ on which of the two leads, and one gives "
                     "expertise no place - then strength. Haste and agility follow; two of the three guides that rank "
                     "both put haste first. Attack power closes the list; one guide ranks it.",
        },
        # Four lists. Hit > Crit > Strength in three; Expertise second in two, low or absent in two (a
        # row no item is counted for); Haste between Crit and Strength in both that rank it.
        "Fury": {
            "stats": ["Hit", "Expertise", "Crit", "Haste", "Strength", "Agility"], "read": "24 Dec 2026",
            "notes": HIT + ", then expertise, then crit, then haste, then strength, then agility. Two of the guides "
                     "rank expertise low or not at all, two give haste no place, and one rates agility above strength.",
        },
    },
    "PALADIN": {
        # Three lists: Healing Power > Intellect > Crit in two (24 Dec: the third now has Intellect > Crit >
        # Healing Power - one more like it and the tree goes to the stand-in); Spirit and MP5 one each
        # way, one tie.
        "Holy": {
            "stats": ["Healing Power", "Intellect", "Spell Crit", "Spirit", "MP5"], "read": "24 Dec 2026",
            "notes": "Healing power first, then intellect, then crit, then spirit and MP5; the guides differ on which of "
                     "those last two leads, and one guide puts intellect and crit ahead of healing power.",
        },
        # 24 Dec, four lists and one short line (two of them revised since 9 Dec). Defense above Stamina
        # 3-1, Stamina above Hit 4-0, Hit above Spell Damage 4-1, Hit above Expertise 4-0, Expertise
        # above Spell Damage 3-1 - one older page is the dissenter each time. Intellect and Strength are
        # ranked by that page alone now and are no rows. Below the top five: Armor > Block > Parry >
        # Dodge where two or three rank them, Crit last (three rank it, below Spell Damage and Block).
        # Where Armor stands against the threat stats rests on one page. Eight rows fit the panel: Parry
        # and Dodge (two lists, after Block) are the ones left out, and the note says so.
        "Protection": {
            "stats": ["Defense", "Stamina", "Hit", "Expertise", "Spell Damage", "Armor", "Block", "Crit"],
            "read": "24 Dec 2026",
            "notes": "Most guides lead with Defense until bosses can no longer crit you, then stamina, then hit and "
                     "expertise, then spell damage; one older guide puts stamina and spell damage first. Armor, block "
                     "and crit follow where a guide ranks them; parry and dodge come after block and are not ranked here.",
        },
    },
    "HUNTER": {
        # Hit > Crit > Agility in two lists, Hit > Agility in the third (it places no crit); Intellect above
        # Attack Power. The same third list is why Survival's note carries the same sentence.
        "Beast Mastery": _HUNTER_RANGED,
        "Marksmanship": _HUNTER_RANGED,
        # Hit > Crit > Agility > Attack Power in two. 24 Dec: both lists that rank Intellect and Strength
        # now put Intellect first (one flipped by 8 Dec; the other's three build tabs read alike, checked
        # twice), and the one that ranks all three has Strength above Attack Power.
        "Survival": {
            "stats": ["Hit", "Crit", "Agility", "Intellect", "Strength", "Attack Power"], "read": "24 Dec 2026",
            "notes": HIT + ", then crit, then agility: two of the three guides place crit above agility, the third "
                     "gives crit no place. Intellect and strength follow in the two guides that rank them, intellect "
                     "first, then attack power. The guides play the tree in melee with the bow beside it, so both hit "
                     "bars show and both weapons count.",
            # Forever's guides fight Survival in melee (Icy Veins: "melee dps"); Era keeps "ranged".
            "attack": "hybrid",
        },
    },
    "ROGUE": {
        # Two level-60 lists (a third site's table names the same stats without ranking them): Hit and
        # Expertise swap at the top, then Agility > Crit in both.
        "Assassination": _ROGUE,
        "Combat": _ROGUE,
        # Both lists go on in the same order through Haste and Strength; Attack Power is placed 1-1.
        "Subtlety": {
            "stats": ["Hit", "Expertise", "Agility", "Crit", "Haste", "Strength"], "read": "24 Dec 2026",
            "notes": HIT + ", then expertise - the guides differ on which of the two leads - then agility, crit, haste "
                     "and strength. The guides place attack power differently, so it is not ranked here.",
        },
    },
    "PRIEST": {
        # Five lists (24 Dec: a fifth site has a page now, one old page is gone). Intellect above Spirit
        # 4-1, Crit last in four. Intellect against MP5 is 2-2 now (was 2-1 for MP5), Spirit against MP5
        # 2-2: the pairs give no order, so the place decides - Intellect is second in three of the five,
        # MP5 in one.
        "Discipline": {
            "stats": ["Healing Power", "Intellect", "MP5", "Spirit", "Spell Crit"], "read": "24 Dec 2026",
            "notes": "Healing power first in every guide, then intellect, which most of them place second. The guides "
                     "split evenly on intellect against MP5 and on spirit against MP5, and one gives MP5 no place. "
                     "Crit closes the list.",
        },
        # Six lists: Hit > Spell Damage > Crit in five (one swaps the last two); Intellect > Spirit in all
        # that rank both. 24 Dec: Spell Piercing ranked by three, in all three right after that pair.
        # (The new row moves Intellect and Spirit one place down, and with that the yardstick: Forever's
        # share within x2 went from 91.2% to 90.0%, eight Shadow swaps out and a net of two Fire swaps in.
        # The reference there has no spell piercing, so it keeps the two stats where they were.)
        "Shadow": {
            "stats": ["Spell Hit", "Spell Damage", "Spell Crit", "Spell Piercing", "Intellect", "Spirit"], "read": "24 Dec 2026",
            "notes": SPELL_HIT + ", then spell damage, then crit - one guide swaps those two - then spell piercing, "
                     "which three of the six guides rank, all right after that pair, then intellect, then spirit.",
        },
    },
    "SHAMAN": {
        # Five lists. Spell Damage above Crit 3-2 (24 Dec; was 3-1): the order stands, one list from a
        # split. Haste (first in one, third in another) and Spell Piercing (between Crit and Spell
        # Damage in the two that rank it, which reverse the majority's order) have no place both lists
        # could share, so neither is a row.
        "Elemental": {
            "stats": ["Spell Hit", "Spell Damage", "Spell Crit", "Intellect", "MP5", "Spirit"], "read": "24 Dec 2026",
            "notes": SPELL_HIT + ", then spell damage - one guide swaps those two - then crit, intellect, MP5 and "
                     "spirit. Three of the five guides keep spell damage ahead of crit; two put crit and spell piercing "
                     "ahead of it. Haste ranges from first to no place, so neither it nor spell piercing is ranked here.",
        },
        # Held back until the guides had followed the 10 Nov hotfixes; both independent lists revised
        # after them (6 and 7 Dec) match on the first five rows. A third, older, has Strength > Intellect.
        "Enhancement": {
            "stats": ["Hit", "Expertise", "Crit", "Intellect", "Strength", "Agility"], "read": "24 Dec 2026",
            "notes": HIT + ", then expertise, then crit, then intellect and strength, which the guides call close to "
                     "equal and order both ways, then agility. One guide puts strength and intellect ahead of crit.",
        },
        # Two lists, the same order; one of them adds Haste after Crit.
        "Restoration": {
            "stats": ["Healing Power", "Spell Crit", "Intellect", "Spirit", "MP5"], "read": "24 Dec 2026",
            "notes": "Healing power first, then crit, then intellect, then spirit, then MP5; one guide swaps the last two.",
        },
    },
    "MAGE": {
        # Fire and Arcane, five lists: Hit > Spell Damage > Crit in all; Haste above Intellect in the four
        # that rank both. 24 Dec: Spell Piercing ranked by two - for Fire both right after Haste, for
        # Arcane one before Haste and one after (an adjacent tie: the row stands where Fire's does).
        "Arcane": {
            "stats": list(_MAGE_STATS), "read": "24 Dec 2026",
            "notes": SPELL_HIT + ", then spell damage, then crit, then haste and spell piercing - the two guides "
                     "that rank spell piercing differ on which of those two leads - then intellect and spirit.",
        },
        "Fire": {
            "stats": list(_MAGE_STATS), "read": "24 Dec 2026",
            "notes": SPELL_HIT + ", then spell damage, then crit, then haste. Two guides rank spell piercing, both "
                     "right after haste; intellect and spirit close the list.",
        },
        # Frost: Hit > Spell Damage > Crit in three of four (one swaps the last two); Haste in three
        # lists (24 Dec), after Crit in two and before it in one. Spell Piercing in one list only.
        "Frost": {
            "stats": ["Spell Hit", "Spell Damage", "Spell Crit", "Spell Haste", "Intellect", "Spirit"], "read": "24 Dec 2026",
            "notes": SPELL_HIT + ", then spell damage, then crit - one guide swaps those two - then haste, intellect and "
                     "spirit. Three guides rank haste, one of them above crit.",
        },
    },
    "WARLOCK": {
        # Two lists identical to the last row; 9 Dec: two others move Hit to the front.
        "Demonology": {
            "stats": ["Spell Damage", "Spell Hit", "Spell Crit", "Spell Haste", "Spell Piercing", "Intellect", "Spirit"], "read": "24 Dec 2026",
            "notes": "Spell damage first, then spell hit, then crit, then haste, then spell piercing, intellect and "
                     "spirit. Two of the guides put hit ahead of spell damage until the hit bar is full.",
        },
        # 9 Dec: Hit above Crit in three of four lists (one author's own page moved it up); Hit first in two;
        # Crit against Haste 2-2.
        "Destruction": {
            "stats": ["Spell Damage", "Spell Hit", "Spell Crit", "Spell Haste", "Spell Piercing", "Intellect", "Spirit"], "read": "24 Dec 2026",
            "notes": "Spell damage first, then spell hit, then crit, then haste, then spell piercing, intellect and "
                     "spirit. Two guides put hit first, two put haste ahead of crit, and one ranks crit above hit.",
        },
    },
    "DRUID": {
        # Three lists: Crit above Spell Damage 3-1; Spell Piercing first and Haste above Spell Damage in the
        # two that rank them.
        "Balance": {
            "stats": ["Spell Piercing", "Spell Hit", "Spell Crit", "Spell Haste", "Spell Damage", "Intellect", "Spirit"],
            "read": "24 Dec 2026",
            "notes": "Spell piercing leads the guides that rank it, then spell hit up to the cap on the hit bar, then "
                     "crit, haste, spell damage, intellect and spirit. One guide places crit below spell damage, and "
                     "two give spell piercing and haste no place.",
        },
        # Four lists: two identical, a third fits; the fourth (revised 13 Dec) now leads with Spirit.
        # Healing Power first 3-1, Intellect second in three, Crit last in two of three. Haste is ranked
        # by two, both right after Crit (so it was on 9 Dec too; added 24 Dec).
        "Restoration": {
            "stats": ["Healing Power", "Intellect", "Spirit", "MP5", "Spell Crit", "Spell Haste"], "read": "24 Dec 2026",
            "notes": "Healing power first, then intellect, then spirit, then MP5, then crit, then haste, which two guides "
                     "rank, both right after crit. One guide puts spirit first, ahead of healing power, and rates crit "
                     "and haste above MP5 and intellect.",
        },
    },
}

# Agreed in a harvest, but not shipped: the reason, so nobody builds it from the same data.
# (Enhancement was held here from 11 Nov to 9 Dec 2026, waiting for the guides to follow the
# 10 Nov hotfixes; they did, see its entry.)
HELD_BACK = {}


def lua_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def lua_key(s):
    return s if s.replace("_", "a").isalnum() and not s[0].isdigit() else "[" + lua_str(s) + "]"


def no_twice(pairs):
    """A JSON object whose key comes twice is an error, not 'the last one wins'."""
    seen = {}
    for k, v in pairs:
        if k in seen:
            raise SystemExit("%s: %r appears twice" % (MAP, k))
        seen[k] = v
    return seen


def spec_lines():
    """The F.specs block. Classes in CLASSES order, trees by name; every list is checked."""
    for cls in SPECS:
        if cls not in CLASSES:
            raise SystemExit("SPECS: no class %r" % cls)
    if "Forever" in STANDIN_SOURCE:
        raise SystemExit("the stand-in source line would read as an own list")
    out = ["F.specs = {"]
    for cls in CLASSES:
        own = SPECS.get(cls, {})
        out.append("  %s = {" % cls)
        for name in sorted(own):
            if (cls, name) in HELD_BACK:
                raise SystemExit("%s %s is held back and has a list" % (cls, name))
            if name not in TREES[cls]:
                raise SystemExit("%s: no tree %r" % (cls, name))
            e = own[name]
            stats = e["stats"]
            for st in stats:
                if st not in SCORED and st not in SHOWN_ONLY:
                    raise SystemExit("%s %s: the engine has no stat %r" % (cls, name, st))
            if len(set(stats)) != len(stats) or not 1 <= len(stats) <= 8:   # 8 rows fit the panel
                raise SystemExit("%s %s: %d rows, or one twice" % (cls, name, len(stats)))
            out.append("    %s = {" % lua_key(name))
            out.append("      stats = { %s }," % ", ".join(lua_str(st) for st in stats))
            # attack: only where Forever plays a tree differently from Era (ForeverSpec lays it over Era's)
            if "attack" in e:
                if e["attack"] not in ATTACKS:
                    raise SystemExit("%s %s: attack %r is not one of %s" % (cls, name, e["attack"], sorted(ATTACKS)))
                out.append("      attack = %s," % lua_str(e["attack"]))
            out.append("      notes = %s," % lua_str(note_for(e)))
            out.append("      source = %s," % lua_str(source_for(e)))
            out.append("    },")
        # every other tree: Era's list stands in, under a source line that names no Classic site
        for name in TREES[cls]:
            if name not in own:
                out.append("    %s = { source = %s }," % (lua_key(name), lua_str(STANDIN_SOURCE)))
        out.append("  },")
    out.append("}")
    return out


def main():
    data = json.load(io.open(MAP, encoding="utf-8"), object_pairs_hook=no_twice)
    order = data.get("_tree_order", {})
    trees = data["talentTree"]
    if sorted(trees) != sorted(CLASSES):
        raise SystemExit("classes in %s: %s" % (MAP, sorted(trees)))

    out = []
    out.append('''--[[ StatCapData_Forever.lua
     WORLD OF WARCRAFT: FOREVER data. Loaded only by the Forever TOC. Pure tables.

     Forever has one specialization per class (all named after the class, read off the beta,
     build 69977) and its three classic talent trees live inside ONE trait tree, so the game
     cannot be asked which tree you play. StatCap reads the points spent in each tree off the
     game's own tree headings (the talent window's three trait groups) and counts by talent
     (spell id, then English name) only on a client that offers no such counts. Which tree a talent sits in: Forever's
     talents after the 2-4 Nov 2026 rework, from Wowhead's Forever talent data and Icy Veins'
     calculator (read 8 Nov 2026; for Shaman Wowhead's alone, Icy Veins' file predating the
     4 Nov changes). The order of the trees is Era's (StatCapData_Era.lua tabSpec), so tree 1
     of a paladin is Holy everywhere.

     Generated by gen_forever_data.py - edit the generator, not this file.
]]--

local ADDON, ns = ...
ns.Data = ns.Data or {}
local D = ns.Data

D.forever = D.forever or {}
local F = D.forever

-- [CLASS] = { [talent name] = tree (1, 2 or 3) }
F.talentTree = {''')

    total = 0
    for cls in CLASSES:
        named = [n.split()[0] for n in order.get(cls, [])]
        if named != ERA[cls]:
            raise SystemExit("%s: the file's trees %s are not Era's %s" % (cls, order.get(cls), ERA[cls]))
        seen = {}
        for name, tree in trees[cls].items():
            name = name.strip()
            if tree not in (1, 2, 3):
                raise SystemExit("%s %s: tree %r" % (cls, name, tree))
            if name in seen and seen[name] != tree:
                raise SystemExit("talent in two trees: %s %s" % (cls, name))
            seen[name] = tree
        total += len(seen)
        out.append("  %s = {" % cls)
        for name in sorted(seen):
            out.append("    [%s] = %d," % (lua_str(name), seen[name]))
        out.append("  },")
    out.append("}")

    # The same trees by the talent's spell id, which reads the same in every client language
    # (the names above are English): written by gen_locale_data.py --harvest from Forever's own
    # trait data. A spell id whose tree is not the one its name has above stops the run.
    spell = json.load(io.open(SPELLS, encoding="utf-8"))["talentSpell"]
    out.append('''
-- [CLASS] = { [talent spell id] = tree }: the same trees by spell id, which every client
-- language shares (Forever's trait data on wago.tools, read 9 Dec 2026). Tried before the names.
F.talentSpell = {''')
    for cls in CLASSES:
        out.append("  %s = {" % cls)
        for sid, tree in sorted(spell.get(cls, {}).items(), key=lambda x: int(x[0])):
            if tree not in set(trees[cls].values()) or tree not in (1, 2, 3):
                raise SystemExit("%s spell %s: tree %r" % (cls, sid, tree))
            out.append("    [%d] = %d," % (int(sid), tree))
        out.append("  },")
    out.append("}")

    out.append('''
-- Forever's own level-60 stat lists, for the trees whose guides agree on an order (read
-- 5 Nov 2026, and 9 Dec 2026 where the source line says so). Same shape as Era's spec
-- entries; only the fields given here replace Era's. A tree with nothing but a source line
-- keeps Era's list as a stand-in, and the panel says so.
-- Every row is a stat an item is counted for (Expertise, Haste, Spell Haste and Spell Piercing
-- since 19 Dec 2026).''')
    out.extend(spec_lines())
    out.append("")

    lists = sum(len(v) for v in SPECS.values())
    io.open(OUT, "w", encoding="utf-8", newline="\n").write("\n".join(out))
    print("wrote %s: %d talents, %d stat lists" % (OUT, total, lists))


if __name__ == "__main__":
    main()
