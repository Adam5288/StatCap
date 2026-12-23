# -*- coding: utf-8 -*-
"""Pull ONE version's notes out of CHANGELOG.md into RELEASE_NOTES.md.

The packager ships whatever RELEASE_NOTES.md contains. StatCap releases its
flavors on their own schedules - 1.1.17, 1.1.18 and 1.1.19 were TBC only, 1.1.11
and 1.1.13 were retail only - so the notes for a release are the section for that
version AND that flavor, never both.

An empty changelog is also the one thing Wago refuses outright (HTTP 422), and it
does so AFTER CurseForge has already accepted the file, which leaves a version
live on one store and missing on the other. So a missing section is a hard error
here, before anything is uploaded.

    python Tools/release_notes.py 1.1.21 tbc

A release that changes nothing a player sees still needs its section. There are
two ways to give it one, and the choice is free each time:

    python Tools/release_notes.py --silent 1.3.3

writes '# StatCap 1.3.3' at the head of CHANGELOG.md with today's date and one
plain line that points at the newest version with real news. Or write the section
by hand with the previous text under the new heading, and leave --silent out.
"""
import datetime
import io
import os
import re
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHANGELOG = os.path.join(HERE, "CHANGELOG.md")
OUT = os.path.join(HERE, "RELEASE_NOTES.md")

FLAVOR_LABEL = {"tbc": "TBC", "bcc": "TBC", "retail": "Retail", "mainline": "Retail",
                "forever": "Forever", "mists": "Mists", "era": "Classic Era"}


# The addon was called StatCoach until 1.2.0, and the history keeps the headings
# it shipped under. A section may also be written once for every flavor, with no
# flavor in its heading (StatCap 1.2.0, the rename, went to all five clients).
NAME = r"Stat(?:Cap|Coach)"

# A silent release's whole section: true of any release that changes nothing a
# player sees. NEWS_LINE follows it and names the newest version that has news.
SILENT_LINE = "Small fixes behind the scenes; nothing new to see in the game."
NEWS_LINE = "The latest news is in %s."
MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August",
          "September", "October", "November", "December"]


def write_silent(version):
    """Put a '# StatCap <version>' section with SILENT_LINE at the head of
    CHANGELOG.md. The version it points at is the newest section written for
    every flavor that is not itself a silent one."""
    raw = io.open(CHANGELOG, encoding="utf-8", newline="").read()
    nl = "\r\n" if "\r\n" in raw else "\n"
    text = raw.replace("\r\n", "\n")
    heads = list(re.finditer(r"^# %s (\d[\w.]*)( \([^)\n]+\))?[ \t]*$" % NAME, text, re.M))
    if not heads:
        sys.exit("CHANGELOG.md has no '# StatCap X.Y.Z' section to put the new one above.")
    if any(h.group(1) == version for h in heads):
        sys.exit("CHANGELOG.md already has a section for %s: --silent writes a new one only." % version)
    news = None
    for i, h in enumerate(heads):
        end = heads[i + 1].start() if i + 1 < len(heads) else len(text)
        if not h.group(2) and SILENT_LINE not in text[h.end():end]:
            news = h.group(1)
            break
    today = datetime.date.today()
    date = "%d %s %d" % (today.day, MONTHS[today.month - 1], today.year)
    line = SILENT_LINE + (" " + NEWS_LINE % news if news else "")
    new = "# StatCap %s\n\n*%s*\n\n%s\n\n\n---\n\n" % (version, date, line)
    at = heads[0].start()
    io.open(CHANGELOG, "w", encoding="utf-8", newline="").write(
        (text[:at] + new + text[at:]).replace("\n", nl))
    print("CHANGELOG.md: # StatCap %s, %s: %s" % (version, date, line))


def section(version, label):
    """The text under '# StatCap <version> (<label>)' - or, when that flavor has no
    section of its own, under '# StatCap <version>' - up to the next heading.
    Returns (body, shared): shared is True when the flavor-less section was used."""
    text = io.open(CHANGELOG, encoding="utf-8").read()
    m = None
    for tail in (r" \(%s\)" % re.escape(label), ""):
        heading = re.compile(r"^# %s %s%s\s*$" % (NAME, re.escape(version), tail), re.M)
        m = heading.search(text)
        if m:
            break
    if not m:
        return None, False
    rest = text[m.end():]
    nxt = re.search(r"^# %s " % NAME, rest, re.M)
    body = rest[: nxt.start()] if nxt else rest
    # The separator between entries belongs to the file, not to the entry.
    return body.strip().rstrip("-").strip(), tail == ""


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--silent":
        return write_silent(sys.argv[2].lstrip("vV"))
    if len(sys.argv) != 3:
        sys.exit("usage: release_notes.py <version> <tbc|retail|forever|mists|era>\n"
                 "       release_notes.py --silent <version>")
    version = sys.argv[1].lstrip("vV")
    flavor = sys.argv[2].lower()
    label = FLAVOR_LABEL.get(flavor)
    if not label:
        sys.exit("unknown flavor %r - expected tbc, retail, forever, mists or era" % sys.argv[2])

    body, shared = section(version, label)
    if not body:
        sys.exit(
            "CHANGELOG.md has no '# StatCap %s (%s)' or '# StatCap %s' section.\n"
            "Write the notes for this release before publishing - Wago rejects an\n"
            "empty changelog, and it does so after CurseForge has taken the file."
            % (version, label, version)
        )

    # Every section opens with its date in italics. The date is set only once it is
    # known - on release day - so a section written ahead of the release has none,
    # and that stops the release here until it is set.
    if not re.match(r"\*\d{1,2} [A-Z][a-z]+ \d{4}\*\s*\n", body + "\n"):
        sys.exit(
            "The '# StatCap %s' section has no date line yet ('*9 December 2026*' under\n"
            "the heading). Set the release day before publishing." % version
        )

    # Every release ends with the support line. It lives here, not in
    # CHANGELOG.md, so it cannot be forgotten, cannot be worded two ways, and
    # does not repeat down the file when someone reads the whole history.
    footer = ("StatCap is free and stays free. If you would like to support "
              "the work: https://ko-fi.com/adam5288")
    # A section shared by every flavor gets a heading without the flavor, so the
    # GitHub release - whose text the LAST publish run of a version writes - reads
    # the same whichever flavor ran last.
    heading = "# StatCap %s" % version if shared else "# StatCap %s (%s)" % (version, label)
    io.open(OUT, "w", encoding="utf-8", newline="\n").write(
        "%s\n\n%s\n\n---\n\n%s\n" % (heading, body, footer)
    )
    print("RELEASE_NOTES.md written for %s (%s), %d characters."
          % (version, label, len(body)))


if __name__ == "__main__":
    main()
