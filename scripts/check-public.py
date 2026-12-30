#!/usr/bin/env python3
"""Fails if anything that must not be published is in the tracked files or in the commits since a base revision.

usage: scripts/check-public.py [base revision]

Looks for console executables and modules (ELF with the console's OS ABI, SELF, PKG, PSARC), save data and
game archives, compiled or dumped shaders, recompiled game code, disk or memory images, build products,
private paths, addresses and keys. Text rules skip this file.
"""
import re, subprocess, sys

MAGIC = {
    b"\x4f\x15\x3d\x1d": "SELF executable", b"\x54\x14\xf5\xee": "SELF executable", b"\x7fCNT": "PKG", b"\x7fFIH": "PKG",
    b"PSAR": "PSARC archive", b"\x00PSF": "param.sfo", b"MTLB": "Metal library", b"\xcf\xfa\xed\xfe": "Mach-O binary",
    b"\xca\xfe\xba\xbe": "universal Mach-O binary", b"\xca\xfe\xba\xbf": "universal Mach-O binary",
    b"!<arch>": "static library", b"\x03\x02\x23\x07": "SPIR-V", b"\xdc\xa2\x4d\x00": "trophy file", b"\xdc\xa2\x4d": "trophy file",
}
NAME = re.compile(r"(\.(sprx|prx|self|pkg|psarc|sfo|trp|gsc|metallib|mlib|spv|at9|dds|gnf|pem|p12|key)|guest_image[^/]*\.bin"
                  r"|(^|/)code_\d+\.s|(^|/)eboot[^/]*|timeline\.txt|build-1\.log|LAST_GUARDIAN\.md)$", re.I)
TEXT = [(re.compile(p), w) for p, w in (
    (rb"/Users/(?!<|you|name|\$)[A-Za-z0-9._-]+", "home folder path"), (rb"/Volumes/(?!<)[A-Za-z0-9._ -]+/", "private volume path"),
    (rb"[A-Za-z0-9._%+-]+@(?:gmail|icloud|hotmail|outlook|yahoo|proton)\.[a-z]+", "private email address"),
    (rb"\bsk-(?:or-|ant-|proj-)?[A-Za-z0-9_-]{20,}", "API key"), (rb"\bgh[pousr]_[A-Za-z0-9]{30,}", "GitHub token"),
    (rb"-----BEGIN [A-Z ]*PRIVATE KEY-----", "private key"), (rb"claude\.ai/code/session", "session link"))]
LIMIT = 1 << 20  # larger files need a look


def git(*a, **k):
    return subprocess.run(["git", *a], check=True, capture_output=True, **k).stdout


def check(path, data, known):
    out = []
    for m, w in MAGIC.items():
        if data.startswith(m):
            out.append(w)
    if data[:4] == b"\x7fELF" and data[7:8] == b"\x09":
        out.append("console ELF")
    if NAME.search(path):
        out.append("file name")
    if len(data) > LIMIT:
        out.append("%d KiB" % (len(data) >> 10))
    if not path.endswith("check-public.py"):
        for r, w in TEXT:
            m = r.search(data)
            if m:
                out.append("%s: %s" % (w, m.group(0)[:60].decode("utf-8", "replace")))
    return [(path, w) for w in out if (path, w.split(":")[0]) not in known]


def main():
    base = sys.argv[1] if len(sys.argv) > 1 else None
    # what the base revision already published stays the business of its authors
    known, seen, bad = set(), set(), []
    if base:
        for path in git("ls-tree", "-r", "-z", "--name-only", base).decode().split("\0"):
            if path:
                for p, w in check(path, subprocess.run(["git", "show", "%s:%s" % (base, path)], capture_output=True).stdout, ()):
                    known.add((p, w.split(":")[0]))
    for path in git("ls-files", "-z").decode().split("\0"):
        try:
            bad += check(path, open(path, "rb").read(), known) if path else []
        except (IsADirectoryError, FileNotFoundError):
            pass
    if base:
        for line in git("rev-list", "--objects", "%s..HEAD" % base).decode().splitlines():
            oid, _, path = line.partition(" ")
            if path and oid not in seen and git("cat-file", "-t", oid).strip() == b"blob":
                seen.add(oid)
                bad += [(p + " (history)", w) for p, w in check(path, git("cat-file", "blob", oid), known)]
    for p, w in sorted(set(bad)):
        print("%s: %s" % (p, w))
    print("%d problems" % len(set(bad)))
    return bool(bad)


if __name__ == "__main__":
    sys.exit(main())
