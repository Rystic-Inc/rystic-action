#!/usr/bin/env python3
"""Reads the JUnit XML reports a test run wrote and prints their tests as JSON.

usage: test-results.py ROOT CWD SINCE PATTERN...

ROOT is the repository's top directory and CWD the directory the tests ran
in. Each PATTERN is a glob, or a directory of .xml files, relative to CWD.
Only reports modified at or after SINCE (seconds since the epoch) count, so a
report left from an earlier run is not read as this one's.

It prints null when no report was read, or else
  {"total", "passed", "failed", "skipped", "failures", "more_failures", "unreadable"}
where each failure is {"name", "suite", "file", "line", "message", "details",
"seconds"}. file is a path in the repository and line a line in it, or null
when the report does not tell or the path is not in the repository: the
deepest line of the test's own file (its file attribute, else its class
name) in the failure's stack, else its line attribute, else the first frame
in a test file. A frame under node_modules or site-packages is never one.
"""

import glob
import json
import math
import os
import re
import signal
import subprocess
import sys
import xml.etree.ElementTree as ET

MAX_FAILURES = 30
MAX_MESSAGE = 1000
MAX_DETAILS = 4000
MAX_NAME = 1000
MAX_SCAN = 64 << 10
MAX_REPORT_BYTES = 64 << 20
# A stack frame in a dependency or the runtime, never the test's own place.
LIBRARY = re.compile(r"(^|/)(node_modules|site-packages|dist-packages|vendor|\.venv|venv|hostedtoolcache)/|^(/usr/lib/|/usr/local/lib/|/usr/local/go/|/usr/local/bundle/|node:)|/gems/[^/]+-[0-9][^/]*/")
# path:line, as pytest, Go, Vitest and the at-lines of Node and Java print it.
FRAME = re.compile(r"(?P<path>(?:[A-Za-z]:)?[^\s:()'\"<>\[\]`]{1,300}\.[A-Za-z][A-Za-z0-9]{0,5}):(?P<line>\d{1,7})(?::\d+)?")
PY_FRAME = re.compile(r'File "(?P<path>[^"]{1,300})", line (?P<line>\d{1,7})')
INNER_FIRST = re.compile(r"^\s+at\s", re.M)
TESTISH = re.compile(r"(^|[/_.\-])(test|tests|spec|specs|__tests__)([/_.\-]|$)", re.I)
SOURCE_EXTS = (".py", ".java", ".kt", ".scala", ".cs", ".rb", ".go", ".ts", ".js")


class Repo:
    """The repository's files, indexed by every path suffix."""

    def __init__(self, root, cwd):
        self.root = os.path.realpath(root)
        rel = os.path.relpath(os.path.realpath(cwd), self.root)
        self.cwd = "" if rel == "." or rel.startswith("..") else rel
        self.files = set(tracked(self.root))
        self.by_suffix = {}
        for f in self.files:
            parts = f.split("/")
            for i in range(len(parts)):
                self.by_suffix.setdefault("/".join(parts[i:]), []).append(f)

    def resolve(self, path):
        """The repository path a report's path names, or None."""
        p = path.strip().replace("\\", "/")
        if p.startswith("file://"):
            p = p[len("file://"):]
        if not p:
            return None
        if os.path.isabs(p):
            real = os.path.normpath(p)
            if real.startswith(self.root + "/") and real[len(self.root) + 1:] in self.files:
                return real[len(self.root) + 1:]
        else:
            for c in (os.path.normpath(os.path.join(self.cwd, p)), os.path.normpath(p)):
                if c in self.files:
                    return c
        parts = [x for x in p.split("/") if x not in ("", ".")]
        for i in range(len(parts)):
            hits = self.by_suffix.get("/".join(parts[i:]), [])
            if len(hits) > 1 and self.cwd:
                hits = [h for h in hits if h.startswith(self.cwd + "/")] or hits
            if len(hits) == 1:
                return hits[0]
            if hits:
                return None
        return None

    def module(self, dotted):
        """The file a dotted or slashed class name names, such as tests.test_x.TestY."""
        if not dotted or " " in dotted:
            return None
        if "/" in dotted:
            return self.resolve(dotted)
        parts = dotted.split(".")
        for k in range(len(parts), 0, -1):
            for ext in SOURCE_EXTS:
                f = self.resolve("/".join(parts[:k]) + ext)
                if f:
                    return f
        return None


def tracked(root):
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-z"], capture_output=True, check=True, timeout=60).stdout
        return [f for f in out.decode("utf-8", "replace").split("\0") if f]
    except (OSError, subprocess.SubprocessError):
        files = []
        for d, dirs, names in os.walk(root):
            dirs[:] = [x for x in dirs if x not in (".git", "node_modules", ".venv", "venv")]
            files += [os.path.relpath(os.path.join(d, n), root).replace(os.sep, "/") for n in names]
            if len(files) > 200000:
                break
        return files


def frames(text):
    text = text[:MAX_SCAN]
    found = [(m.start(), m.group("path"), int(m.group("line"))) for m in PY_FRAME.finditer(text)]
    found += [(m.start(), m.group("path"), int(m.group("line"))) for m in FRAME.finditer(text)]
    return [(p, n) for _, p, n in sorted(found)]


def locate(repo, case, suite, text):
    """The (file, line) a failing testcase names, or (None, None)."""
    resolved = [(f, n) for f, n in ((None if LIBRARY.search(p) else repo.resolve(p), n) for p, n in frames(text)) if f and n > 0]
    # Python prints its outermost frame first, Node and Java their innermost.
    if not INNER_FIRST.search(text[:MAX_SCAN]):
        resolved.reverse()
    line = case.get("line") or ""
    line = int(line) if line.isascii() and line.isdigit() and int(line) > 0 else None
    named = next((f for f in map(repo.resolve, filter(None, (case.get("file"), suite.get("file")))) if f), None)
    guessed = None if named else repo.module(case.get("classname") or "")
    for test_file in filter(None, (named, guessed)):
        hit = next(((f, n) for f, n in resolved if f == test_file), None)
        if hit:
            return hit
        if named or line or not resolved:
            return test_file, line
    for f, n in resolved:
        if TESTISH.search(f):
            return f, n
    return resolved[0] if resolved else (None, None)


def read(path, repo, out):
    try:
        if os.path.getsize(path) > MAX_REPORT_BYTES:
            raise ValueError("too large")
        tree = ET.parse(path)
    except (OSError, ValueError, ET.ParseError):
        out["unreadable"] += 1
        return
    parents = {c: p for p in tree.iter() for c in p}
    for case in tree.iter("testcase"):
        suite = parents.get(case)
        while suite is not None and suite.tag != "testsuite":
            suite = parents.get(suite)
        suite = suite if suite is not None else ET.Element("testsuite")
        out["total"] += 1
        bad = case.find("failure")
        if bad is None:
            bad = case.find("error")
        if bad is None:
            if case.find("skipped") is not None:
                out["skipped"] += 1
            else:
                out["passed"] += 1
            continue
        out["failed"] += 1
        if len(out["failures"]) >= MAX_FAILURES:
            out["more_failures"] += 1
            continue
        message = (bad.get("message") or "").strip()
        details = (bad.text or "").strip()
        for extra in ("system-out", "system-err"):
            e = case.find(extra)
            if not details and e is not None and e.text:
                details = e.text.strip()
        f, line = locate(repo, case, suite, message + "\n" + details)
        try:
            seconds = round(float(case.get("time") or ""), 3)
        except ValueError:
            seconds = None
        if seconds is not None and not math.isfinite(seconds):
            seconds = None
        out["failures"].append({
            "name": (case.get("name") or case.get("classname") or "")[:MAX_NAME],
            "suite": (case.get("classname") or suite.get("name") or "")[:MAX_NAME],
            "file": f, "line": line,
            "message": (message or details.split("\n", 1)[0])[:MAX_MESSAGE],
            "details": details[:MAX_DETAILS],
            "seconds": seconds,
        })


def main(argv):
    if len(argv) < 4:
        sys.exit("usage: test-results.py ROOT CWD SINCE PATTERN...")
    root, cwd, since, patterns = argv[0], argv[1], float(argv[2]), argv[3:]
    # A hung read must not hold the job: past this, the report goes without tests.
    signal.alarm(120)
    paths = []
    for pat in patterns:
        full = pat if os.path.isabs(pat) else os.path.join(cwd, pat)
        hits = glob.glob(os.path.join(full, "**", "*.xml"), recursive=True) if os.path.isdir(full) else glob.glob(full, recursive=True)
        paths += [p for p in sorted(hits) if os.path.isfile(p)]
    seen, unique = set(), []
    for p in paths:
        if os.path.realpath(p) not in seen:
            seen.add(os.path.realpath(p))
            unique.append(p)
    paths = [p for p in unique if os.path.getmtime(p) >= since]
    if not paths:
        print("null")
        return
    repo = Repo(root, cwd)
    out = {"total": 0, "passed": 0, "failed": 0, "skipped": 0, "failures": [], "more_failures": 0, "unreadable": 0}
    for p in paths:
        read(p, repo, out)
    print(json.dumps(out, allow_nan=False))


if __name__ == "__main__":
    main(sys.argv[1:])
