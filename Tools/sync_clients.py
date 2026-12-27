# -*- coding: utf-8 -*-
"""Build StatCap's one package exactly as the release workflow does, and install it
into a game client - or build it and install nothing.

    python Tools/sync_clients.py forever             # build, install into _forever_
    python Tools/sync_clients.py forever retail tbc  # the same package into several
    python Tools/sync_clients.py --check             # build, install nothing

The package is made the way the BigWigs packager makes it, not written down a
second time:
  1. only files git tracks (the packager leaves out everything untracked, so an
     uncommitted new file is reported and left out here too);
  2. .pkgmeta's ignore list, and its move-folders, which puts the settings-only
     StatCoach folder next to StatCap (StatCap was called StatCoach until 1.2.0).
Installing replaces exactly the folders the package holds - StatCap and StatCoach -
and nothing else. Replacing StatCoach is what an addon app does on update: the old
full StatCoach folder goes, the settings-only one comes.
"""
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NAME = "StatCap"
STUB = "StatCoach"
WOW = r"C:\Program Files (x86)\World of Warcraft"
CLIENT = {"forever": "_forever_", "retail": "_retail_", "tbc": "_anniversary_",
          "era": "_classic_era_", "mists": "_classic_"}


def pkgmeta():
    return yaml.safe_load(io.open(os.path.join(HERE, ".pkgmeta"), encoding="utf-8")) or {}


def git_files(*args):
    out = subprocess.run(["git", "-C", HERE, "ls-files", "-z"] + list(args), capture_output=True, check=True).stdout
    return [p for p in out.decode("utf-8").split("\0") if p]


def toc_line(text, key):
    m = re.search(r"^## %s:\s*(.+?)\s*$" % key, text, re.M)
    return m.group(1) if m else None


def build(into):
    """Make the package under <into>; return {folder name: path} for the zip's top folders."""
    pkg = os.path.join(into, NAME)
    for rel in git_files():                                   # 1. tracked files only
        src = os.path.join(HERE, rel)
        if os.path.isfile(src):
            dst = os.path.join(pkg, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
    untracked = git_files("--others", "--exclude-standard")
    # Say what was packaged: a release builds from its tag, not from this tree.
    git = lambda *a: subprocess.run(["git", "-C", HERE] + list(a), capture_output=True, text=True).stdout.strip()
    head, tags = git("rev-parse", "--short", "HEAD"), git("tag", "--points-at", "HEAD").split()
    print("packaged the working tree at %s (%s)" % (head, ", ".join(tags) if tags else "HEAD is not tagged"))
    status = subprocess.run(["git", "-C", HERE, "status", "--porcelain", "--untracked-files=no"],
                            capture_output=True, text=True).stdout     # not stripped: "XY path"
    changed = [l[3:] for l in status.splitlines() if l.strip()]
    if changed:
        print("note: changed since %s - a release ships the committed version of: %s" % (head, ", ".join(changed)))
    if untracked:
        print("note: untracked, so the packager would leave these out: %s" % ", ".join(untracked))

    meta = pkgmeta()                                          # 2. ignore + move-folders
    for name in os.listdir(pkg):
        if name.startswith(".") or name in set(meta.get("ignore") or []):
            path = os.path.join(pkg, name)
            shutil.rmtree(path) if os.path.isdir(path) else os.remove(path)
    folders = {NAME: pkg}
    for src, dest in (meta.get("move-folders") or {}).items():
        if not src.startswith(NAME + "/"):
            sys.exit("move-folders entry %r does not start with %s/" % (src, NAME))
        moved = os.path.join(pkg, *src.split("/")[1:])
        if not os.path.isdir(moved):
            sys.exit("the package: move-folders source %s is missing" % src)
        shutil.move(moved, os.path.join(into, dest))
        folders[dest] = os.path.join(into, dest)

    # the StatCap folder
    tocs = sorted(f for f in os.listdir(pkg) if f.endswith(".toc"))
    if tocs != [NAME + ".toc"]:
        sys.exit("the package should carry %s.toc alone, has %s" % (NAME, tocs))
    toc = io.open(os.path.join(pkg, tocs[0]), encoding="utf-8-sig").read()
    version, interface = toc_line(toc, "Version"), toc_line(toc, "Interface")
    listed = [l.strip() for l in toc.splitlines() if l.strip() and not l.startswith("#")]
    missing = [l for l in listed if not os.path.isfile(os.path.join(pkg, l.replace("\\", os.sep)))]
    if missing:
        sys.exit("the package: the TOC lists files it does not carry: %s" % missing)
    lua = sorted(f for f in os.listdir(pkg) if f.endswith(".lua"))
    unlisted = [f for f in lua if f not in listed]
    if unlisted:
        sys.exit("the package carries Lua the TOC never loads: %s" % unlisted)
    old = [f for f in os.listdir(pkg) if "StatCoach" in f]
    if old:
        sys.exit("the package: the StatCap folder still has old-name files: %s" % old)

    # the settings-only StatCoach folder
    stub = folders.get(STUB)
    if not stub:
        sys.exit("the package has no %s folder - .pkgmeta move-folders?" % STUB)
    stub_files = sorted(os.listdir(stub))
    expect = STUB + ".toc"
    if stub_files != [expect]:
        sys.exit("the package: %s should hold only %s, holds %s" % (STUB, expect, stub_files))
    s = io.open(os.path.join(stub, expect), encoding="utf-8-sig").read()
    for key, want in (("Interface", interface), ("Version", version),
                      ("LoadOnDemand", "1"), ("SavedVariables", "StatCoachDB")):
        if toc_line(s, key) != want:
            sys.exit("the package: %s/%s has %s %r, expected %r" % (STUB, expect, key, toc_line(s, key), want))
    if [l for l in s.splitlines() if l.strip() and not l.startswith("#")]:
        sys.exit("the package: %s/%s must list no files" % (STUB, expect))

    print("%s  v%s  interface %s  |  %s  |  %s/%s" % (tocs[0], version, interface, " ".join(lua), STUB, expect))
    return folders


def install(folders, client):
    addons = os.path.join(WOW, client, "Interface", "AddOns")
    if not os.path.isdir(addons):
        sys.exit("no AddOns folder for %s - is that client installed?" % client)
    for name, src in folders.items():
        if name not in (NAME, STUB):            # never anything but our own folders
            sys.exit("refusing to install %s" % name)
        dest = os.path.join(addons, name)
        if os.path.isdir(dest):
            shutil.rmtree(dest)
        shutil.copytree(src, dest)
        print("installed -> %s" % dest)


def main():
    args = sys.argv[1:]
    if not args or args[0] in ("-h", "--help"):
        sys.exit(__doc__)
    flavors = [] if args == ["--check"] else [a.lower() for a in args]
    wrong = [f for f in flavors if f not in CLIENT]
    if wrong:
        sys.exit("unknown client %s - expected %s" % (", ".join(wrong), ", ".join(CLIENT)))
    with tempfile.TemporaryDirectory() as tmp:
        folders = build(tmp)
        for f in flavors:
            install(folders, CLIENT[f])


if __name__ == "__main__":
    main()
