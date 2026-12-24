# -*- coding: utf-8 -*-
"""Compare every StatCap zip in a folder with a tag of this repo.

    python Tools/statcap_zipcmp.py v1.3.3 <folder with zips>

Each file in a zip must equal the tag's file, and each file the package needs must be in the zip. Two differences are
the packager's own and are passed over: line endings, and the BOM it strips off a TOC. The Forever zip carries
StatCap_Forever.toc and StatCoach_Forever.toc under their plain names. Exit code 1 when any zip differs.
"""
import glob
import os
import re
import subprocess
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BOM = b"\xef\xbb\xbf"


def tag_file(tag, path):
    r = subprocess.run(["git", "-C", ROOT, "show", "%s:%s" % (tag, path)], capture_output=True)
    return r.stdout if r.returncode == 0 else None


def tag_names(tag):
    r = subprocess.run(["git", "-C", ROOT, "ls-tree", "-r", "-z", "--name-only", tag], capture_output=True, check=True)
    return [p for p in r.stdout.decode("utf-8").split("\0") if p]


def norm(name, data):
    data = data.replace(b"\r\n", b"\n")
    return data[3:] if name.endswith(".toc") and data.startswith(BOM) else data


def compare(tag, path):
    """(number of files, the versions its TOCs name, [what differs]) for one zip."""
    forever = "-forever-" in os.path.basename(path).lower()
    bad, versions = [], set()
    with zipfile.ZipFile(path) as zf:
        names = [n for n in zf.namelist() if not n.endswith("/")]
        for name in names:
            data = norm(name, zf.read(name))
            # StatCap/x is the repo's x; StatCoach/x is the repo's StatCoach/x
            rel = name[len("StatCap/"):] if name.startswith("StatCap/") else name
            if forever and rel.endswith(".toc"):
                rel = rel[:-4] + "_Forever.toc"
            want = tag_file(tag, rel)
            if want is None:
                bad.append(name + " is not in the tag")
            elif norm(rel, want) != data:
                bad.append(name + " differs")
            if name.endswith(".toc"):
                versions |= set(re.findall(r"^## Version:\s*(\S+)", data.decode("utf-8", "replace"), re.M))
        # what must be there: one TOC per folder, every file StatCap's TOC lists, all of Libs and Media
        need = ["StatCap/" + p for p in tag_names(tag) if p.startswith(("Libs/", "Media/"))]
        for folder in ("StatCap", "StatCoach"):
            tocs = [n for n in names if re.fullmatch(folder + r"/[^/]+\.toc", n)]
            if len(tocs) != 1:
                bad.append("%s has %d TOCs" % (folder, len(tocs)))
            for toc in tocs:
                lines = norm(toc, zf.read(toc)).decode("utf-8", "replace").splitlines()
                need += [folder + "/" + l.strip().replace("\\", "/") for l in lines
                         if l.strip() and not l.startswith("#")]
        bad += [n + " is missing" for n in sorted(set(need) - set(names))]
    return len(names), sorted(versions), bad


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: statcap_zipcmp.py <tag> <folder with zips>")
    tag, folder = sys.argv[1:]
    zips = sorted(glob.glob(os.path.join(glob.escape(folder), "**", "*.zip"), recursive=True))
    if not zips:
        sys.exit("no zip under %s" % folder)
    failed = False
    for z in zips:
        n, versions, bad = compare(tag, z)
        if versions != [tag.lstrip("v")]:
            bad.append("its TOCs say version %s" % (", ".join(versions) or "nothing"))
        failed = failed or bool(bad)
        print("%s | %d files | %s" % (os.path.basename(z), n, "; ".join(bad) if bad else "equal to " + tag))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
