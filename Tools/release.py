# -*- coding: utf-8 -*-
"""StatCap's whole release as one command: version, changelog, controls, commit, tag, dry runs, publish, verify, archive.

    python Tools/release.py 1.3.4 --dry              steps 1-4 only: nothing committed, nothing leaves this machine
    python Tools/release.py 1.3.4 [-m msg.txt]       the release; the message file lies outside the repo
    python Tools/release.py 1.3.4 --silent           the same, and writes the one-line section of a silent release
    python Tools/release.py 1.3.4 --resume           go on after a --dry, or after a run that stopped
    python Tools/release.py --check                  step 4 on the tree as it is; changes nothing

Steps, each stopping the run at the first failure (and saying what is already done):
  1. X.Y.Z is newer than the TOCs' version and has no tag. A real run also needs branch main, no untracked files, and
     an origin that is not ahead.
  2. "# StatCap X.Y.Z" with its date line heads CHANGELOG.md (--silent: release_notes.py writes it)
  3. the version in the five StatCap TOCs, the StatCoach TOCs (make_stub.py) and CoachProbe/test_statcap_rename.py
  4. the controls: Lua syntax, TOC versions, make_stub.py --check, sync_clients.py --check, the notes for five flavors,
     the eight test suites
  5. commit every tracked change, tag vX.Y.Z, push main and the tag
  6. five dry runs of the Release workflow; every zip must equal the tag (statcap_zipcmp.py)
  7. publish the five flavors, one at a time
  8. the GitHub release holds five zips, equal to the tag, and release.json; the store pages are for a person to check
  9. archive the zips and the changelog section; install the tag into the game clients that have StatCap

--resume with the tag already made goes straight to step 5 and works from the tag, not from the tree. What was
published is kept in .git/statcap-release-X.Y.Z.json. A publish run that failed is never started again by itself:
CurseForge may already hold the file. Finish that flavor by hand, then: --resume --published <flavor>[,<flavor>].

If origin is not StatCap's GitHub repo (a rehearsal in a clone), the run stops after step 5. The test suites and the
archive are found from the repo's place: <Addons>/StatCap/Kode, next to <Addons>/00 ...
"""
import argparse
import concurrent.futures
import datetime
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
TOOLS = os.path.dirname(os.path.realpath(__file__))
ROOT = os.path.dirname(TOOLS)
ADDONS = os.path.dirname(os.path.dirname(ROOT))
PROBE = os.path.join(ADDONS, "00 Forskning og værktøj", "CoachProbe")
ARCHIVE = os.path.join(ADDONS, "00 Udgivet (alle addons)", "StatCap", "Releases")
RENAME_TEST = os.path.join(PROBE, "test_statcap_rename.py")
CHANGELOG = os.path.join(ROOT, "CHANGELOG.md")
NOTES = os.path.join(ROOT, "RELEASE_NOTES.md")
REPO = "Adam5288/StatCap"
WOW = r"C:\Program Files (x86)\World of Warcraft"

# in publishing order; the label is the one in the zip's name
FLAVORS = [("retail", "Retail"), ("forever", "Forever"), ("tbc", "TBC"), ("era", "Era"), ("mists", "Mists")]
CLIENTS = [("retail", "_retail_"), ("tbc", "_anniversary_"), ("era", "_classic_era_"), ("forever", "_forever_")]
SUITES = ["test_forever.py", "test_era.py", "test_locale.py", "test_badges.py", "test_mists.py",
          "test_statcap_rename.py", "test_whole.py", "test_calib.py"]
STORES = ("Wago https://addons.wago.io/addons/statcoach/versions",
          "CurseForge https://authors.curseforge.com/#/projects/1629267/files")
RUN_LIMIT = 30 * 60        # seconds one workflow run may take

DONE = []                  # what this run has changed so far, said when it stops


# ------------------------------------------------------------------ output and commands
def step(n, text):
    print("%d. %s" % (n, text), flush=True)


def fail(text):
    print("STOPPED: " + text, flush=True)
    print("Already done by this run: " + ("; ".join(DONE) or "nothing"), flush=True)
    sys.exit(1)


def call(cmd, timeout=600, cwd=ROOT):
    """Run a command and return the finished process; one that hangs or is not installed stops the release."""
    env = dict(os.environ, STATCAP_KODE=ROOT, PYTHONIOENCODING="utf-8", PYTHONDONTWRITEBYTECODE="1")
    try:
        return subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, encoding="utf-8",
                              errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        fail("%s took longer than %d s" % (" ".join(cmd[:4]), timeout))
    except FileNotFoundError:
        fail("%s is not installed" % cmd[0])


def tail(p, n=15):
    return "\n  ".join((p.stdout + p.stderr).strip().splitlines()[-n:])


def run(cmd, what, **kw):
    p = call(cmd, **kw)
    if p.returncode != 0:
        fail("%s failed:\n  %s" % (what, tail(p)))
    return p.stdout


def git(*args):
    return run(["git"] + list(args), "git " + args[0])


def tool(name, *args):
    return run([sys.executable, os.path.join(TOOLS, name)] + list(args), " ".join((name,) + args))


def read(path):
    with open(path, "rb") as f:
        return f.read()


def write(path, data):
    with open(path, "wb") as f:
        f.write(data)


# ------------------------------------------------------------------ the tree
def vtuple(v):
    return tuple(int(x) for x in v.split("."))


def toc_versions():
    """{TOC name: version} of the five StatCap TOCs."""
    out = {}
    for path in sorted(glob.glob(os.path.join(glob.escape(ROOT), "StatCap*.toc"))):
        m = re.search(rb"^## Version:[ \t]*(\d+\.\d+\.\d+)[ \t]*\r?$", read(path), re.M)
        if not m:
            fail("%s has no '## Version: X.Y.Z' line" % os.path.basename(path))
        out[os.path.basename(path)] = m.group(1).decode()
    if len(out) != 5:
        fail("expected five StatCap TOCs, found %d" % len(out))
    return out


def untracked():
    return git("ls-files", "--others", "--exclude-standard").split("\n")[:-1]


def tree_state():
    """A fingerprint of HEAD and every tracked change, to see that nobody edits the code under the controls."""
    p = subprocess.run(["git", "diff", "HEAD", "--binary"], cwd=ROOT, capture_output=True)
    if p.returncode != 0:
        fail("git diff failed")
    return git("rev-parse", "HEAD") + hashlib.sha256(p.stdout).hexdigest()


def tag_exists(v):
    return bool(git("tag", "-l", "v" + v).strip())


def is_ancestor(a, b):
    return call(["git", "merge-base", "--is-ancestor", a, b]).returncode == 0


def on_github():
    return bool(re.search(r"github\.com[:/]%s(\.git)?/?$" % re.escape(REPO), git("remote", "get-url", "origin").strip()))


# ------------------------------------------------------------------ steps 1-5
def check_version(v, a, tagged):
    old = max(toc_versions().values(), key=vtuple)
    if vtuple(v) < vtuple(old):
        fail("%s is older than the TOCs' %s" % (v, old))
    if tagged:
        if not a.resume:
            fail("tag v%s exists already (go on after a stopped release with --resume)" % v)
        for name in toc_versions():
            if not re.search(r"^## Version: %s\s*$" % re.escape(v), git("show", "v%s:%s" % (v, name)), re.M):
                fail("the tag v%s holds a %s with another version" % (v, name))
    elif v == old and not a.resume:
        fail("the TOCs say %s already (go on after a --dry or a stopped run with --resume)" % v)
    if not os.path.isfile(RENAME_TEST):
        fail("no test suites at %s" % PROBE)
    loose = untracked()
    if a.dry:
        if loose:
            print("note: untracked, a real run stops on it: " + ", ".join(loose), flush=True)
    else:
        if a.message_file and not os.path.isfile(a.message_file):
            fail("no commit message file at %s" % a.message_file)
        if loose and not tagged:
            fail("untracked files, which no package would carry: commit or remove %s" % ", ".join(loose))
        # The release commit carries the version and the changelog, nothing else: 1.3.2 swept up
        # another session's half-made edit because everything tracked went along.
        stray = [c for c in git("diff", "HEAD", "--name-only").split() if not release_file(c)]
        if stray and not tagged:
            fail("uncommitted changes besides the version and the changelog: commit them first (%s)" % ", ".join(stray))
        if not tagged and git("branch", "--show-current").strip() != "main":
            fail("not on branch main")
        if not os.path.isdir(ARCHIVE):
            fail("no archive folder at %s" % ARCHIVE)
        if on_github():
            run(["gh", "auth", "status"], "gh auth status")
        git("fetch", "-q", "origin", "main")
        if not tagged:
            if not is_ancestor("origin/main", "HEAD"):
                fail("origin/main has commits this tree does not: pull first")
            if git("ls-remote", "--tags", "origin", "refs/tags/v" + v).strip():
                fail("tag v%s exists on origin but not here: git fetch --tags" % v)
    step(1, "version %s (the TOCs say %s)%s" % (v, old, ", the tag is there" if tagged else ""))


def check_changelog(v, silent):
    def first():
        text = read(CHANGELOG).decode("utf-8").replace("\r\n", "\n")
        m = re.search(r"^# Stat(?:Cap|Coach) (\d\S*)(.*)$", text, re.M)
        return (m.group(1) + m.group(2).rstrip(), text[m.end():]) if m else ("nothing", "")
    head, body = first()
    if silent and head != v:
        tool("release_notes.py", "--silent", v)
        DONE.append("CHANGELOG.md has a %s section" % v)
        head, body = first()
    if head != v:
        fail("CHANGELOG.md opens with %s, not %s: write the section first, or pass --silent" % (head, v))
    m = re.match(r"\n\n\*(\d{1,2} [A-Z][a-z]+ \d{4})\*\n", body)
    if not m:
        fail("the %s section has no date line (*9 December 2026*) under its heading" % v)
    now = datetime.date.today()
    months = "January February March April May June July August September October November December".split()
    today = "%d %s %d" % (now.day, months[now.month - 1], now.year)
    step(2, "changelog: %s, %s%s" % (v, m.group(1), "" if m.group(1) == today else " - NOTE: today is " + today))


def set_version(v):
    test = read(RENAME_TEST)
    new_test, n = re.subn(rb'^VERSION = "[^"\r\n]*"', b'VERSION = "%s"' % v.encode(), test, flags=re.M)
    if n != 1:
        fail("test_statcap_rename.py has no single VERSION line")
    changed = [name for name, have in toc_versions().items() if have != v]
    for name in changed:
        path = os.path.join(ROOT, name)
        write(path, re.sub(rb"^(## Version:[ \t]*)[\d.]+", lambda m: m.group(1) + v.encode(), read(path),
                           count=1, flags=re.M))
    if changed:
        DONE.append("%d TOCs say %s" % (len(changed), v))
        tool("make_stub.py")
        DONE.append("the StatCoach TOCs were rewritten")
    if new_test != test:
        write(RENAME_TEST, new_test)
        DONE.append("test_statcap_rename.py says %s" % v)
    step(3, "%s in %s" % (v, "5 TOCs, the StatCoach TOCs and test_statcap_rename.py" if changed else
                          "the TOCs already"))


def lua_syntax():
    from lupa import lua51
    # latin-1 both ways hands Lua the file's own bytes
    lua = lua51.LuaRuntime(unpack_returned_tuples=True, encoding="latin-1")
    load = lua.eval("function(s, name) local f, err = loadstring(s, name) return f ~= nil, err end")
    files = sorted(glob.glob(os.path.join(glob.escape(ROOT), "**", "*.lua"), recursive=True))
    bad = []
    for path in files:
        data = read(path)
        ok, err = load((data[3:] if data.startswith(b"\xef\xbb\xbf") else data).decode("latin-1"),
                       "@" + os.path.basename(path))
        if not ok:
            bad.append(err)
    if bad or not files:
        fail("Lua syntax:\n  " + ("\n  ".join(bad) or "no Lua files found"))
    return len(files)


def run_suite(name):
    p = call([sys.executable, os.path.join(PROBE, name)], timeout=1200, cwd=PROBE)
    last = (p.stdout.strip().splitlines() or [""])[-1]
    green = p.returncode == 0 and ("ALL GREEN" in last or "checks passed" in last)
    return None if green else "%s:\n  %s" % (name, tail(p, 8))


def controls(v):
    t0 = time.time()
    n = lua_syntax()
    wrong = ["%s says %s" % x for x in toc_versions().items() if x[1] != v]
    if wrong:
        fail("the TOCs are not all at %s: %s" % (v, ", ".join(wrong)))
    tool("make_stub.py", "--check")
    packed = re.findall(r"^(\w+)\s+StatCap\S*\.toc\s+v(\S+)", tool("sync_clients.py", "--check"), re.M)
    if sorted(packed) != sorted((f, v) for f, _ in FLAVORS):
        fail("sync_clients.py --check did not build five packages at %s: %s" % (v, packed))
    try:
        for flavor, _ in FLAVORS:
            tool("release_notes.py", v, flavor)
    finally:
        if os.path.exists(NOTES):
            os.remove(NOTES)
    with concurrent.futures.ThreadPoolExecutor(len(SUITES)) as pool:
        bad = [r for r in pool.map(run_suite, SUITES) if r]
    if bad:
        fail("%d of %d test suites failed\n%s" % (len(bad), len(SUITES), "\n".join(bad)))
    step(4, "controls green: %d Lua files, 5 TOCs, StatCoach TOCs, 5 packages, 5 notes, %d suites (%.0f s)"
         % (n, len(SUITES), time.time() - t0))


def release_file(name):
    """A file a release itself changes: a TOC or the changelog."""
    return name.endswith(".toc") or name == "CHANGELOG.md"


def commit_and_tag(v, message_file, state):
    if tree_state() != state:
        fail("the code changed while the controls ran: run again with --resume")
    changes = git("diff", "HEAD", "--name-only").split()
    stray = [c for c in changes if not release_file(c)]
    if stray:
        fail("uncommitted changes besides the version and the changelog: commit them first (%s)" % ", ".join(stray))
    if changes:
        git("add", "-u")
        git("commit", "-q", *(["-F", os.path.abspath(message_file)] if message_file else ["-m", "Release " + v]))
        DONE.append("committed")
    git("tag", "v" + v)
    DONE.append("tagged v" + v)
    return changes


def push(v, changes):
    tag = "v" + v
    commit = git("rev-parse", tag + "^{commit}").strip()
    if not is_ancestor(commit, "origin/main"):
        git("push", "-q", "origin", commit + ":refs/heads/main")
        DONE.append("main pushed")
    there = git("ls-remote", "--tags", "origin", "refs/tags/" + tag).split()
    if not there:
        git("push", "-q", "origin", "refs/tags/" + tag)
        DONE.append("tag pushed")
    elif there[0] != git("rev-parse", tag).strip():
        fail("origin has another %s (%s)" % (tag, there[0][:7]))
    code = [c for c in changes if not c.endswith(".toc") and c != "CHANGELOG.md"]
    step(5, "%s is %s, main and tag on origin%s" % (tag, commit[:7], "; besides the version: " + ", ".join(code) if code else ""))


# ------------------------------------------------------------------ GitHub: one small function a command
def gh_json(*args):
    """A gh command that prints JSON. Asked three times, so one lost connection does not stop a release."""
    for attempt in range(3):
        p = call(["gh"] + list(args) + ["-R", REPO], timeout=120)
        if p.returncode == 0:
            return json.loads(p.stdout)
        time.sleep(5 * (attempt + 1))
    fail("gh %s failed:\n  %s" % (" ".join(args[:2]), tail(p)))


def gh_run_ids():
    return {r["databaseId"] for r in gh_json("run", "list", "--workflow", "Release", "-L", "30", "--json", "databaseId")}


def gh_start(v, flavor, publish):
    """Start one workflow run and return its id. gh does not name the new run, so it is the one that was not there."""
    before = gh_run_ids()
    run(["gh", "workflow", "run", "Release", "-R", REPO, "-f", "tag=v" + v, "-f", "flavor=" + flavor,
         "-f", "publish=" + ("true" if publish else "false")], "gh workflow run (%s)" % flavor)
    DONE.append("%s started: %s" % ("publish" if publish else "dry run", flavor))
    for _ in range(40):
        time.sleep(3)
        new = gh_run_ids() - before
        if len(new) > 1:
            fail("two Release runs appeared at once, is another release going? %s" % sorted(new))
        if new:
            return new.pop()
    fail("the %s run did not show within two minutes: gh run list -R %s" % (flavor, REPO))


def gh_wait(rid):
    """Wait for a run to finish; its conclusion ('success', 'failure', 'cancelled' ...)."""
    end = time.time() + RUN_LIMIT
    while time.time() < end:
        r = gh_json("run", "view", str(rid), "--json", "status,conclusion")
        if r["status"] == "completed":
            return r["conclusion"]
        time.sleep(10)
    fail("run %s is not finished after %d minutes: gh run view %s -R %s" % (rid, RUN_LIMIT // 60, rid, REPO))


def gh_failed_log(rid):
    return tail(call(["gh", "run", "view", str(rid), "--log-failed", "-R", REPO], timeout=300), 12)


def gh_artifact(rid, folder):
    run(["gh", "run", "download", str(rid), "-R", REPO, "-D", folder], "gh run download %s" % rid)


def gh_release_assets(v):
    """The file names of the GitHub release, or None when there is no release yet."""
    p = call(["gh", "release", "view", "v" + v, "-R", REPO, "--json", "assets"], timeout=120)
    if p.returncode == 0:
        return {x["name"] for x in json.loads(p.stdout)["assets"]}
    if "release not found" in p.stderr:
        return None
    fail("gh release view failed:\n  %s" % tail(p))


def gh_release_zips(v, folder):
    run(["gh", "release", "download", "v" + v, "-R", REPO, "-p", "*.zip", "-D", folder], "gh release download")


# ------------------------------------------------------------------ steps 6-9
def zip_names(v):
    return {"StatCap-%s-%s.zip" % (label, v) for _, label in FLAVORS}


def compare_zips(v, folder):
    have = {os.path.basename(p) for p in glob.glob(os.path.join(glob.escape(folder), "**", "*.zip"), recursive=True)}
    if have != zip_names(v):
        fail("expected the five %s zips, got: %s" % (v, ", ".join(sorted(have)) or "none"))
    tool("statcap_zipcmp.py", "v" + v, folder)


class Progress:
    """What GitHub has been asked to do for this version, kept between runs."""
    def __init__(self, v):
        self.path = os.path.join(ROOT, git("rev-parse", "--git-dir").strip(), "statcap-release-%s.json" % v)
        self.data = json.loads(read(self.path)) if os.path.exists(self.path) else {"compared": False, "publish": {}}

    def save(self):
        write(self.path, json.dumps(self.data, indent=1).encode())


def dry_runs(v, progress):
    if progress.data["compared"]:
        return step(6, "dry runs: compared by an earlier run")
    runs = [(flavor, gh_start(v, flavor, False)) for flavor, _ in FLAVORS]       # they run side by side
    ended = [(flavor, rid, gh_wait(rid)) for flavor, rid in runs]
    for flavor, rid, how in ended:
        if how != "success":
            fail("dry run %s (%s) ended with %s:\n  %s" % (flavor, rid, how, gh_failed_log(rid)))
    with tempfile.TemporaryDirectory() as tmp:
        for flavor, rid in runs:
            gh_artifact(rid, os.path.join(tmp, flavor))
        compare_zips(v, tmp)
    progress.data["compared"] = True
    progress.save()
    step(6, "dry runs: 5 zips equal to v%s (%s)" % (v, ", ".join(str(rid) for _, rid in runs)))


def publish(v, progress):
    state = progress.data["publish"]              # {flavor: {"run": id or None, "result": ...}}
    by_hand = ("Look at the run and at both stores, finish %s by hand (wago_only=true if CurseForge has the file), "
               "then: --resume --published %s")
    for flavor, label in FLAVORS:                 # one at a time: a second waiting run would be cancelled
        mine = state.get(flavor)
        if mine and mine["result"] == "success":
            continue
        if mine and mine["result"] != "running":
            fail("%s's publish run %s ended with %s. " % (flavor, mine["run"], mine["result"]) + by_hand % (flavor, flavor))
        if mine and not mine["run"]:
            fail("%s's publish run was started, but its number is not known. " % flavor + by_hand % (flavor, flavor))
        if not mine:
            if "StatCap-%s-%s.zip" % (label, v) in (gh_release_assets(v) or ()):
                fail("GitHub already has %s's zip, and this command did not publish it. " % flavor
                     + by_hand % (flavor, flavor))
            mine = state[flavor] = {"run": None, "result": "running"}
            progress.save()                       # before the start: a crash must never lead to a second upload
            mine["run"] = gh_start(v, flavor, True)
            progress.save()
        mine["result"] = gh_wait(mine["run"])
        progress.save()
        if mine["result"] != "success":
            fail("publishing %s (%s) ended with %s:\n  %s\n" % (flavor, mine["run"], mine["result"],
                 gh_failed_log(mine["run"])) + by_hand % (flavor, flavor))
        DONE.append("published " + flavor)
        print("   %s published (%s)" % (flavor, mine["run"]), flush=True)
    step(7, "published: " + ", ".join(f for f, _ in FLAVORS))


def verify(v, folder):
    missing = (zip_names(v) | {"release.json"}) - (gh_release_assets(v) or set())
    if missing:
        fail("the GitHub release v%s lacks %s" % (v, ", ".join(sorted(missing))))
    gh_release_zips(v, folder)
    compare_zips(v, folder)
    step(8, "GitHub v%s: 5 zips equal to the tag + release.json. Check by eye:" % v)
    for line in STORES:
        print("   " + line, flush=True)


def changelog_section(v):
    """This version's section, cut from the tag's CHANGELOG.md, without the line that parts it from the next."""
    text = git("show", "v%s:CHANGELOG.md" % v).replace("\r\n", "\n")
    m = re.search(r"^# StatCap %s[ \t]*\n(.*?)(?=^# Stat(?:Cap|Coach) |\Z)" % re.escape(v), text, re.M | re.S)
    if not m:
        fail("the tag's CHANGELOG.md has no '# StatCap %s' section" % v)
    return re.sub(r"\n+---\s*\Z", "", m.group(0).rstrip()).rstrip() + "\n"


def archive(v, folder):
    for name in sorted(zip_names(v)):
        shutil.copy2(os.path.join(folder, name), os.path.join(ARCHIVE, name))
    write(os.path.join(ARCHIVE, "CHANGELOG-%s.md" % v), changelog_section(v).encode("utf-8"))
    DONE.append("archived")


def install(v, folder):
    """Install from a clean checkout of the tag, so later edits in the tree stay out of the clients."""
    clients = [(f, c) for f, c in CLIENTS if os.path.isdir(os.path.join(WOW, c, "Interface", "AddOns", "StatCap"))]
    tree = os.path.join(folder, "tag")
    git("clone", "-q", "-c", "advice.detachedHead=false", "-b", "v" + v, ROOT, tree)
    for flavor, _ in clients:
        run([sys.executable, os.path.join(tree, "Tools", "sync_clients.py"), flavor], "sync_clients.py " + flavor)
        DONE.append("installed in " + flavor)
    return [f for f, _ in clients]


# ------------------------------------------------------------------ main
def main():
    sys.stdout.reconfigure(errors="replace")
    ap = argparse.ArgumentParser(description="StatCap's release in one command (the steps are in this file's head)")
    ap.add_argument("version", nargs="?", help="X.Y.Z; may be left out with --check")
    ap.add_argument("-m", "--message-file", help="the commit message, a file outside the repo ('Release X.Y.Z' without)")
    ap.add_argument("--silent", action="store_true", help="write the one-line changelog section of a silent release")
    ap.add_argument("--dry", action="store_true", help="stop before the commit")
    ap.add_argument("--resume", action="store_true", help="go on after a --dry or a run that stopped")
    ap.add_argument("--check", action="store_true", help="only the controls, on the tree as it is")
    ap.add_argument("--published", default="", metavar="FLAVORS", help="with --resume: flavors finished by hand")
    a = ap.parse_args()
    if not a.version and not a.check:
        ap.error("which version?")
    v = (a.version or max(toc_versions().values(), key=vtuple)).lstrip("vV")
    if not re.fullmatch(r"\d+\.\d+\.\d+", v):
        fail("version %r is not X.Y.Z" % v)
    if a.check:
        return controls(v)
    by_hand = [f for f in a.published.split(",") if f]
    if by_hand and (not a.resume or set(by_hand) - {f for f, _ in FLAVORS}):
        ap.error("--published goes with --resume and takes: " + ",".join(f for f, _ in FLAVORS))

    tagged = tag_exists(v)
    check_version(v, a, tagged)
    changes = []
    if not tagged:
        check_changelog(v, a.silent)
        set_version(v)
        state = tree_state()
        controls(v)
    if a.dry:
        print("DRY RUN: stopped before the commit. Changed by this run: %s. The release itself: --resume"
              % ("; ".join(DONE) or "nothing"))
        return
    if not tagged:
        changes = commit_and_tag(v, a.message_file, state)
    push(v, changes)
    if not on_github():
        fail("origin is not github.com/%s, so nothing is built or published (a rehearsal ends here)" % REPO)

    progress = Progress(v)
    for flavor in by_hand:
        progress.data["publish"][flavor] = {"run": "by hand", "result": "success"}
    if by_hand:
        progress.save()
    dry_runs(v, progress)
    publish(v, progress)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:      # git's read-only files, on Windows
        zips = os.path.join(tmp, "zips")
        verify(v, zips)
        archive(v, zips)
        clients = install(v, tmp)
    step(9, "archived 5 zips and CHANGELOG-%s.md; installed in %s" % (v, ", ".join(clients) or "no client"))


if __name__ == "__main__":
    main()
