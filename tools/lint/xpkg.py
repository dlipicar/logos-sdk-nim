#!/usr/bin/env python3
"""No read leaves its file's package: the cross-package lint (DECISIONS G506; stepW2-X-plan §4.4).

  python3 -I tools/lint/xpkg.py [--root .] [--map tools/restructure/liftmap.toml]
                                [--config tools/lint/xpkg.toml] [--tsv FILE]
  python3 -I tools/lint/xpkg.py --self-test

Every file of the tree but build outputs gets its package, `sdk`, `core`, `daemon` or `shared`,
from the path map (`liftmap.toml`): a planned `[[move]]` first, if one names it (X0.5's, until it
merged), then each package's `take` and `drop` on the moved path. A `spec/mirrors/` file is the package its `spec/mirrors.toml` entry
names. In every `.nim`, `.nims`, `.c` and `.h` file it then finds what leaves the file's package,
by class:

  import     a relative `import`, `include` or `from` of another package's file, or a
             package-path import of a package that is not one of its bases (the SDK for core,
             the SDK and core for the daemon)
  path       a path literal, alone or joined in order (`"spec" / "mirrors"`), resolved from the
             repository root, from the file's own directory, or under a directory a line near it
             names, that names another package's file, or walks a directory with another's
             files; also an exported path constant of another package's file, used by name
  mirror     a mirror of another package read by its path (`spec/mirrors/...`), or one that
             `mirror()` cannot find from the reader's package: specdata looks in the suite's
             repository and then beside the installed SDK, so only the SDK's mirrors are shared
  c-include  a C `#include "..."` of another package's file
  compile    `{.compile: ...}`, `staticRead` or `slurp` of another package's file
  cwd        installed code (a package's `src/`) that reads a tracked path from the working
             directory, by a literal or a path constant: installed, it runs from a dependent's
             repository
  self       installed code that climbs from its own file out of its package's source root
             (`currentSourcePath().parentDir...`)
  config     a `config.nims` another package's files read, as Nim reads every one above a file
  monorepo   a file of the SDK naming its own file by its monorepo path (`sdk/...`), or of the
             daemon by `daemon/...`: the lift moves them

Comments and the contents of import statements are not path literals; Nim's own tokenizer
(`layers.py`'s) separates them. A `shared` file is checked for its imports only: the lift writes
each repository's copy.

A finding passes only when `xpkg.toml` lists it. `allow` holds the reviewed false positives and
the intended reads, each with its reason. `pending` holds the reads a later step removes, each
naming that step. An entry matches by `file` and `target` (globs) and `class`, and by `edge`
(`core->daemon`) when it gives one. The lint fails on a finding no entry lists, on an entry that
matches nothing (no list goes stale), on a pending entry whose step is in `done` (a step's merge
clears its own entries), and on a step it does not know.

**What it cannot see** (its blind spots, tested instead by the lifted tree: S-X1's rehearsal with
X0.9's tooling):
  - a read through a proc: `repoPath(x)`, `daemonConfigDocument()`: the path is in the callee;
  - a join made at run time from values no line spells: `dir / name`;
  - a directory named in a bracketed list it does not walk on that line;
  - non-Nim files: `.py`, `.sh`, `.nix`, `.nimble`, `.toml`;
  - a `shared` file's paths, which the lift rewrites per repository.
The cases of these known to exist are `blind` in `xpkg.toml`, each naming the step that removes it,
and checked as the pending ones are: a listed case whose step is done fails.

`--self-test` plants one finding of each class in a clean tree and checks each is found, and checks
the list rules on it.
"""

import argparse
import fnmatch
import importlib.util
import os
import posixpath
import re
import sys
import tempfile
import tomllib
from collections import Counter, defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
SKIPPED_DIRS = {".git", "build", "nimbledeps", "nimcache", "node_modules"}
SCANNED = (".nim", ".nims", ".c", ".h")
SEARCH = ("src", "sdk/src")  # the root config.nims's search paths
PACKAGES = ("sdk", "core", "daemon")
BASES = {"sdk": set(), "core": {"sdk"}, "daemon": {"sdk", "core"}, "shared": {"sdk"}}
MIRROR_HOMES = {"sdk"}  # whose mirrors specdata finds from any package (beside the installed SDK)
MONOREPO_PREFIX = {"sdk": "sdk/", "daemon": "daemon/"}
INSTALLED_ROOTS = ("src", "sdk/src", "daemon/src")
TOPLEVEL = {"sdk", "src", "tests", "spec", "docs", "tools", "conformance", "contrib", "oracle", "nix", "daemon"}
READS = {
    "readFile", "fileExists", "dirExists", "staticRead", "slurp", "readRepoFile", "open", "copyFile",
    "walkDir", "walkDirRec", "walkFiles", "walkPattern", "walkDirs", "loadConfig", "repoPath",
}
WALKS = {"walkDir", "walkDirRec", "walkFiles", "walkPattern", "walkDirs"}
CLASSES = ("import", "path", "mirror", "c-include", "compile", "cwd", "self", "config", "monorepo")
CINC = re.compile(r'^\s*#\s*include\s*"([^"]+)"')
SELF = re.compile(r"currentSourcePath(?:\(\))?((?:\.parentDir(?:\(\))?)+)")
NEAR = 15  # lines within which a directory a line names is a base for a bare name


def load_layers():
    spec = importlib.util.spec_from_file_location("layers", os.path.join(HERE, "layers.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


L = load_layers()


def norm(p):
    p = posixpath.normpath(p)
    return "" if p == "." else p


def covers(entry, path):
    return entry == "" or (entry.endswith("/") and path.startswith(entry)) or path == entry


def moved(moves, path):
    for m in moves:
        f, t = m["from"], m["to"]
        if f.endswith("/") and path.startswith(f):
            return t + path[len(f) :]
        if path == f:
            return t
    return path


def tree_files(root):
    out = []
    for directory, subdirs, files in os.walk(root):
        subdirs[:] = sorted(d for d in subdirs if d not in SKIPPED_DIRS and not d.startswith("result"))
        for f in sorted(files):
            if f.startswith("._") or f == ".DS_Store":
                continue
            out.append(os.path.relpath(os.path.join(directory, f), root).replace(os.sep, "/"))
    return out


def mirror_packages(root):
    path = os.path.join(root, "spec", "mirrors.toml")
    if not os.path.isfile(path):
        return {}
    with open(path, "rb") as fh:
        data = tomllib.load(fh)
    return {m["out"]: m.get("package", "none") for m in data.get("mirror", [])}


def packages_of(files, pmap, mirrors):
    moves = pmap.get("move", [])
    shared = set(pmap.get("shared", {}).get("files", []))
    owner = {}
    for path in files:
        if path.startswith("spec/mirrors/"):
            owner[path] = mirrors.get(path[len("spec/mirrors/") :], "none")
            continue
        if path in shared:
            owner[path] = "shared"
            continue
        after = moved(moves, path)
        takers = [
            p
            for p in PACKAGES
            if any(covers(t, after) for t in pmap.get(p, {}).get("take", []))
            and not any(covers(d, after) for d in pmap.get(p, {}).get("drop", []))
        ]
        owner[path] = "shared" if len(takers) > 1 else (takers[0] if takers else "none")
    return owner


class Lint:
    def __init__(self, root, files, pmap):
        self.root = root
        self.files = files
        self.moves = pmap.get("move", [])
        self.owner = packages_of(files, pmap, mirror_packages(root))
        self.dirs = defaultdict(set)
        for path, pkg in self.owner.items():
            parts = path.split("/")
            for i in range(1, len(parts)):
                self.dirs["/".join(parts[:i])].add(pkg)
        self.findings = set()
        self.texts = {}
        self.consts = {}  # name -> (home file, target)
        for f in files:
            if f.endswith((".nim", ".nims")):
                self.texts[f] = self.read(f)
                for name, lit in self.exported_paths(self.texts[f]):
                    t = norm(lit)
                    # a path with a `/`: a field's default (`kind*: string = "nix"`) is a word
                    if "/" in lit and self.target(t):
                        self.consts[name] = (f, t)

    def read(self, f):
        with open(os.path.join(self.root, f), encoding="utf-8", errors="replace") as fh:
            return fh.read()

    def target(self, path):
        """(kind, owners) of a file or directory of the tree, or None."""
        path = norm(path)
        if path in self.owner:
            return "file", {self.owner[path]}
        if path in self.dirs:
            return "dir", self.dirs[path]
        return None

    def installed(self, f):
        after = moved(self.moves, f)
        return self.owner[f] != "shared" and any(after.startswith(r + "/") for r in INSTALLED_ROOTS)

    def add(self, f, line, cls, edge, lit, tgt, how):
        self.findings.add((f, line, cls, edge, lit, tgt, how))

    @staticmethod
    def cross(pkg, owners):
        return {o for o in owners if o not in (pkg, "shared", "none")}

    @staticmethod
    def exported_paths(text):
        """(name, literal) of each line `name* = "..."` (or with a type, or after const/let)."""
        out = []
        by_line = defaultdict(list)
        for t in L.tokenize(text):
            if t[0] != "nl":
                by_line[t[2]].append(t)
        for toks in by_line.values():
            kinds = [(k, x) for k, x, *_ in toks]
            if kinds and kinds[0] in (("id", "const"), ("id", "let")):
                kinds = kinds[1:]
            if len(kinds) >= 4 and kinds[0][0] == "id" and kinds[1] in (("op", "*"), ("op", "*:")):
                rest = kinds[2:]
                if kinds[1][1] == "*:" and len(rest) >= 1 and rest[0][0] == "id":
                    rest = rest[1:]
                elif len(rest) >= 2 and rest[0] == ("op", ":") and rest[1][0] == "id":
                    rest = rest[2:]
                if len(rest) == 2 and rest[0] == ("op", "=") and rest[1][0] == "str":
                    out.append((kinds[0][1], rest[1][1]))
        return out

    # -- imports -----------------------------------------------------------------------------

    def resolve_module(self, fdir, item):
        rel = item.startswith(".")
        bases = [fdir] if rel else [fdir, *SEARCH]
        for b in bases:
            for cand in (f"{b}/{item}.nim", f"{b}/{item}", f"{b}/{item}.nims"):
                t = self.target(cand)
                if t and (t[0] == "file" or cand == f"{b}/{item}"):
                    return norm(cand), t, rel or b == fdir
        return None

    def check_imports(self, f, pkg, fdir, text):
        skip = []
        for st in L.statements(text):
            for entry in st["items"]:
                skip.append((entry["start"], entry["end"]))
                paths = (
                    [entry["path"] + m[0] for m in entry["members"]] if "members" in entry else [entry["path"]]
                )
                for item in paths:
                    if item.startswith(("std/", "pkg/")) or not item:
                        continue
                    r = self.resolve_module(fdir, item)
                    if not r:
                        continue
                    tgt, (_, owners), relative = r
                    others = self.cross(pkg, owners)
                    allowed = BASES.get(pkg, set())
                    if others and (relative or not others <= allowed):
                        how = "relative" if relative else "package path"
                        for o in sorted(others):
                            self.add(f, entry["line"], "import", f"{pkg}->{o}", item, tgt, how)
        return skip

    # -- path literals -----------------------------------------------------------------------

    def resolve_lit(self, fdir, lit, joined, near):
        """(target, how) for a path literal: from the root (or a join onto a value), from the
        file's own directory, then under a directory a line near it names."""
        for cand, how in ((lit, "joined" if joined else "root"), (f"{fdir}/{lit}", "file-dir")):
            t = norm(cand)
            if t and not t.startswith("..") and self.target(t):
                return t, how
        for b in near:
            t = norm(f"{b}/{lit}")
            if self.target(t):
                return t, f"under {b}"
        return None

    def classify(self, f, pkg, line, lit, tgt, how, walks, installed):
        kind, owners = self.target(tgt)
        others = self.cross(pkg, owners)
        if tgt == "spec/mirrors" or tgt.startswith("spec/mirrors/"):
            for o in sorted(others):
                self.add(f, line, "mirror", f"{pkg}->{o}", lit, tgt, how)
            if installed and how == "root":
                self.add(f, line, "cwd", pkg, lit, tgt, how)
            return
        if installed and how == "root":
            self.add(f, line, "cwd", pkg, lit, tgt, how)
        prefix = MONOREPO_PREFIX.get(pkg)
        if prefix and lit.startswith(prefix) and not others and how in ("root", "joined"):
            self.add(f, line, "monorepo", pkg, lit, tgt, how)
            return
        if not others:
            return
        if kind == "dir" and pkg in owners and not walks:
            return  # a base a file is joined onto; the join is checked where it resolves
        for o in sorted(others):
            self.add(f, line, "path", f"{pkg}->{o}", lit, tgt, how + (" (dir)" if kind == "dir" else ""))

    def scan_nim(self, f, text):
        pkg = self.owner[f]
        fdir = posixpath.dirname(f)
        skip = self.check_imports(f, pkg, fdir, text)
        if pkg == "shared":
            return
        installed = self.installed(f)
        by_line = defaultdict(list)
        for t in L.tokenize(text):
            if t[0] == "nl" or any(s <= t[3] < e for s, e in skip):
                continue
            by_line[t[2]].append(t)
        if installed:
            after_dir = posixpath.dirname(moved(self.moves, f))
            for n, toks in by_line.items():
                compact = "".join(x for k, x, *_ in toks if k in ("id", "op"))
                m = SELF.search(compact)
                if m:
                    reached = after_dir
                    for _ in range(m.group(1).count("parentDir") - 1):
                        reached = posixpath.dirname(reached)
                    if not any(reached == r or reached.startswith(r + "/") for r in INSTALLED_ROOTS):
                        self.add(f, n, "self", pkg, m.group(0), reached or ".", "own location")
        chains_by_line = []
        for n in sorted(by_line):
            toks = by_line[n]
            ids = {x for k, x, *_ in toks if k == "id"}
            done = set()
            for i, (k, x, *_) in enumerate(toks):
                nxt = toks[i + 1] if i + 1 < len(toks) else None
                arg = toks[i + 2] if i + 2 < len(toks) else None
                if k == "id" and nxt and nxt[1] == "(" and arg and arg[0] == "str":
                    if x in ("mirror", "mirrorHex"):
                        done.add(i + 2)
                        self.mirror_call(f, pkg, n, arg[1])
                    elif x in ("staticRead", "slurp"):
                        done.add(i + 2)
                        self.compile_ref(f, pkg, fdir, n, arg[1])
                elif k == "id" and x == "compile" and nxt and nxt[1] == ":" and arg and arg[0] == "str":
                    done.add(i + 2)
                    self.compile_ref(f, pkg, fdir, n, arg[1])
            for name, (home, tgt) in self.consts.items():
                if f != home and name in ids:
                    _, owners = self.target(tgt)
                    if self.cross(pkg, owners):
                        self.classify(f, pkg, n, name, tgt, f"through {name}", False, False)
                    if installed:  # the constant's path is from the repository root
                        self.add(f, n, "cwd", pkg, name, tgt, f"through {name}")
            chains = []
            i = 0
            while i < len(toks):
                if toks[i][0] != "str" or i in done:
                    i += 1
                    continue
                parts, j = [toks[i][1]], i + 1
                while j + 1 < len(toks) and toks[j][:2] == ("op", "/") and toks[j + 1][0] == "str":
                    parts.append(toks[j + 1][1])
                    j += 2
                prev = toks[i - 1] if i > 0 else None
                nxt = toks[j] if j < len(toks) else None
                continued = nxt is not None and nxt[:2] == ("op", "/")
                joined = prev is not None and prev[:2] == ("op", "/")
                argument = nxt is not None and nxt[1] == "," and not (prev and prev[1] in ("[", "("))
                text_ = "/".join(parts)
                first = text_.split("/")[0]
                pathish = (
                    re.search(r"[A-Za-z0-9]", text_)
                    and "\n" not in text_
                    and (
                        ("/" in text_ and " " not in text_ and not text_.startswith(("-", "http", "$", "%")))
                        or (first in TOPLEVEL and (continued or len(parts) > 1 or joined or ids & READS))
                    )
                )
                if pathish:
                    chains.append((text_, continued, joined, argument))
                i = j
            if chains:
                chains_by_line.append((n, ids, chains))
        bases = []
        for n, _, chains in chains_by_line:
            for text_, _, joined, _ in chains:
                r = self.resolve_lit(fdir, text_, joined, [])
                if r and self.target(r[0])[0] == "dir":
                    bases.append((n, r[0]))
        for n, ids, chains in chains_by_line:
            walks = bool(ids & WALKS)
            near = [b for bn, b in bases if abs(bn - n) <= NEAR]
            for text_, _, joined, argument in chains:
                r = self.resolve_lit(fdir, text_, joined, near)
                if r:
                    t, how = r
                    is_dir = self.target(t)[0] == "dir"
                    self.classify(f, pkg, n, text_, t, how, walks or (is_dir and argument), installed)

    def mirror_call(self, f, pkg, line, rel):
        tgt = norm(f"spec/mirrors/{rel}")
        t = self.target(tgt)
        if not t:
            return
        for o in sorted(o for o in self.cross(pkg, t[1]) if o not in MIRROR_HOMES):
            self.add(f, line, "mirror", f"{pkg}->{o}", f'mirror("{rel}")', tgt, "mirror()")

    def compile_ref(self, f, pkg, fdir, line, rel):
        tgt = norm(f"{fdir}/{rel}")
        t = self.target(tgt)
        if t:
            for o in sorted(self.cross(pkg, t[1])):
                self.add(f, line, "compile", f"{pkg}->{o}", rel, tgt, "file-dir")

    def scan_c(self, f, text):
        pkg = self.owner[f]
        fdir = posixpath.dirname(f)
        for n, line in enumerate(text.split("\n"), 1):
            m = CINC.match(line)
            if m:
                tgt = norm(f"{fdir}/{m.group(1)}")
                t = self.target(tgt)
                if t:
                    for o in sorted(self.cross(pkg, t[1])):
                        self.add(f, n, "c-include", f"{pkg}->{o}", m.group(1), tgt, "file-dir")

    def check_configs(self):
        """Nim reads every `config.nims` from the file's directory up to the root."""
        configs = {posixpath.dirname(f): f for f in self.files if posixpath.basename(f) == "config.nims"}
        readers = Counter()
        for f in self.files:
            if not f.endswith(".nim"):
                continue
            pkg = self.owner[f]
            d = posixpath.dirname(f)
            while True:
                c = configs.get(d)
                if c and self.owner[c] not in (pkg, "shared"):
                    readers[(c, pkg)] += 1
                if not d:
                    break
                d = posixpath.dirname(d)
        for (c, pkg), count in readers.items():
            self.add(c, 0, "config", f"{pkg}->{self.owner[c]}", "config.nims", c, f"{count} {pkg} files read it")

    def run(self):
        self.check_configs()
        for f in self.files:
            if f.endswith((".nim", ".nims")):
                self.scan_nim(f, self.texts[f])
            elif f.endswith((".c", ".h")):
                self.scan_c(f, self.read(f))
        return sorted(self.findings)


def matches(entry, finding):
    f, _, cls, edge, _, tgt, _ = finding
    return (
        fnmatch.fnmatchcase(f, entry["file"])
        and entry["class"] == cls
        and fnmatch.fnmatchcase(tgt, entry.get("target", "*"))
        and entry.get("edge", edge) == edge
    )


def check_lists(findings, config, root):
    """(problems, counts): unlisted findings, stale or wrong entries; findings per list."""
    problems = []
    steps = set(config.get("steps", []))
    done = set(config.get("done", []))
    allow = config.get("allow", [])
    pending = config.get("pending", [])
    blind = config.get("blind", [])
    for kind, entries in (("allow", allow), ("pending", pending)):
        for e in entries:
            missing = [k for k in ("file", "class") if k not in e]
            if missing or e.get("class") not in CLASSES:
                problems.append(f"xpkg.toml: {kind} entry {e}: needs file and a class of {', '.join(CLASSES)}")
            if kind == "allow" and not e.get("reason"):
                problems.append(f"xpkg.toml: allow entry {e.get('file')}: no reason")
    for e in pending + blind:
        step = e.get("step")
        if step not in steps:
            problems.append(f"xpkg.toml: entry {e.get('file')}: step {step!r} is not one of `steps`")
        elif step in done:
            problems.append(f"xpkg.toml: entry {e.get('file')} names {step}, which is done: remove the read")
    for e in blind:
        if not os.path.isfile(os.path.join(root, e.get("file", ""))):
            problems.append(f"xpkg.toml: blind entry {e.get('file')}: no such file")
        if not e.get("why"):
            problems.append(f"xpkg.toml: blind entry {e.get('file')}: no `why`")
    used = Counter()
    counts = Counter()
    for fd in findings:
        hit = next((("allow", i) for i, e in enumerate(allow) if matches(e, fd)), None)
        if hit is None:
            hit = next((("pending", i) for i, e in enumerate(pending) if matches(e, fd)), None)
        if hit is None:
            f, line, cls, edge, lit, tgt, how = fd
            problems.append(f"{f}:{line}: {cls} {edge}: {lit} -> {tgt} ({how})")
            continue
        used[hit] += 1
        counts["allowed" if hit[0] == "allow" else "pending " + pending[hit[1]].get("step", "?")] += 1
    for kind, entries in (("allow", allow), ("pending", pending)):
        for i, e in enumerate(entries):
            if not used[(kind, i)]:
                problems.append(
                    f"xpkg.toml: stale {kind} entry: nothing matches {e.get('file')} {e.get('class')} "
                    f"{e.get('target', '*')}"
                )
    return problems, counts


def lint(root, pmap, config):
    files = tree_files(root)
    findings = Lint(root, files, pmap).run()
    problems, counts = check_lists(findings, config, root)
    return findings, problems, counts


# -- self-test ---------------------------------------------------------------------------------

SELF_MAP = {
    "shared": {"files": ["config.nims"]},
    "sdk": {"take": ["sdk/", "spec/mirrors.toml"]},
    "core": {"take": [""], "drop": ["sdk/", "daemon/"]},
    "daemon": {"take": ["daemon/"]},
    "move": [
        {"from": "src/logos_core/daemon/", "to": "daemon/src/logos_daemon/"},
        {"from": "tests/test_daemon.nim", "to": "daemon/tests/test_daemon.nim"},
    ],
}

CLEAN_TREE = {
    "config.nims": 'switch("path", "src")\nswitch("path", "sdk/src")\n',
    "spec/mirrors.toml": (
        '[[mirror]]\nout = "A/x.cddl"\npackage = "sdk"\n\n[[mirror]]\nout = "B/y.cddl"\npackage = "core"\n'
    ),
    "spec/mirrors/A/x.cddl": "x = 1\n",
    "spec/mirrors/B/y.cddl": "y = 1\n",
    "sdk/src/logos_sdk/base.nim": "proc base*() = discard\n",
    "sdk/src/logos_sdk/gen.h": "int gen(void);\n",
    "sdk/src/logos_sdk/testing/specdata.nim": (
        "import std/os\n## a comment naming tests/data/a.txt is no read\n"
        'const here = currentSourcePath().parentDir.parentDir.parentDir\nlet dirs = [here / "spec"]\n'
    ),
    "sdk/tests/data.txt": "\n",
    "sdk/tests/test_sdk.nim": 'import logos_sdk/base\nlet m = mirror("A/x.cddl")\n',
    "src/logos_core/runtime.nim": "import logos_sdk/base\nimport ./host\n",
    "src/logos_core/host.nim": "proc host*() = discard\n",
    "src/logos_core/testing/helper.nim": (
        'import std/os\nconst coreSrcDir* = currentSourcePath().parentDir.parentDir.parentDir\n'
        'let built = absolutePath("build" / "kits")\n'
    ),
    "src/logos_core/daemon/main.nim": "import logos_core/runtime\nimport logos_sdk/base\n",
    "tests/config.nims": 'switch("define", "lcnTestHooks")\n',
    "tests/data/a.txt": "\n",
    "tests/host/h.c": '#include "../../src/logos_core/runtime.h"\n',
    "src/logos_core/runtime.h": "void runtime(void);\n",
    "tests/test_core.nim": (
        'import ../src/logos_core/runtime\nimport logos_sdk/base\nlet a = readFile("tests/data/a.txt")\n'
        'let m = mirror("A/x.cddl") & mirror("B/y.cddl")\n'
    ),
    "daemon/tests/config.nims": "\n",
    "tests/paths.nim": 'const dataPath* = "tests/data/a.txt"\n',
}

PLANTS = [
    ("import", "core->daemon", "src/logos_core/bad.nim", "import ./daemon/main\n"),
    ("import", "core->daemon", "tests/test_bad.nim", "import logos_core/daemon/main\n"),
    ("path", "core->daemon", "tests/test_bad.nim", 'let s = readFile("src/logos_core/daemon/main.nim")\n'),
    ("path", "core->sdk", "tests/test_bad.nim", 'for f in walkDirRec("sdk/src"): discard\n'),
    ("mirror", "core->sdk", "tests/test_bad.nim", 'let s = readFile("spec/mirrors/A/x.cddl")\n'),
    ("mirror", "daemon->core", "src/logos_core/daemon/bad.nim", 'let s = mirror("B/y.cddl")\n'),
    ("c-include", "core->sdk", "tests/host/bad.c", '#include "../../sdk/src/logos_sdk/gen.h"\n'),
    ("compile", "core->sdk", "tests/test_bad.nim", 'const h = staticRead("../sdk/src/logos_sdk/gen.h")\n'),
    ("cwd", "core", "src/logos_core/bad.nim", 'let s = readFile("tests/data/a.txt")\n'),
    ("cwd", "core", "src/logos_core/bad.nim", "let s = readFile(dataPath)\n"),
    ("path", "daemon->core", "src/logos_core/daemon/bad.nim", "let s = readFile(dataPath)\n"),
    ("self", "core", "src/logos_core/bad.nim", "const r = currentSourcePath().parentDir.parentDir.parentDir\n"),
    ("config", "daemon->core", "tests/test_daemon.nim", "discard\n"),
    ("monorepo", "sdk", "sdk/tests/test_bad.nim", 'let s = readFile("sdk/tests/data.txt")\n'),
]


def plant_tree(root, tree):
    for path, text in tree.items():
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as fh:
            fh.write(text)


def self_test():
    failures = []
    steps = {"steps": ["X0.3", "X0.5"], "done": ["X0.2"]}

    def run(tree, config=None):
        with tempfile.TemporaryDirectory() as root:
            plant_tree(root, tree)
            return lint(root, SELF_MAP, dict(steps, **(config or {})))

    findings, problems, _ = run(CLEAN_TREE)
    if findings or problems:
        failures.append(f"the clean tree: {findings} {problems}")
    for cls, edge, path, text in PLANTS:
        tree = dict(CLEAN_TREE, **{path: CLEAN_TREE.get(path, "") + text})
        findings, problems, _ = run(tree)
        if not any(fd[2] == cls and fd[3] == edge and fd[0] in (path, "tests/config.nims") for fd in findings):
            failures.append(f"planted {cls} {edge} in {path} not found: {findings}")
        if not problems:
            failures.append(f"planted {cls} in {path}: the lint passed")
    planted = {c for c, *_ in PLANTS}
    if planted != set(CLASSES):
        failures.append(f"no plant for {set(CLASSES) - planted}")
    bad = dict(CLEAN_TREE, **{"tests/test_bad.nim": PLANTS[2][3]})
    entry = {"file": "tests/test_bad.nim", "class": "path", "target": "src/logos_core/daemon/*"}
    cases = [
        ("an allow entry lists it", {"allow": [dict(entry, reason="planted")]}, bad, False),
        ("an allow entry with no reason", {"allow": [entry]}, bad, True),
        ("a pending entry lists it", {"pending": [dict(entry, step="X0.3")]}, bad, False),
        ("a pending entry naming a done step", {"pending": [dict(entry, step="X0.2")]}, bad, True),
        ("a pending entry naming an unknown step", {"pending": [dict(entry, step="X9")]}, bad, True),
        ("a pending entry of another edge", {"pending": [dict(entry, step="X0.3", edge="core->sdk")]}, bad, True),
        ("a stale entry", {"pending": [dict(entry, step="X0.3")]}, CLEAN_TREE, True),
        ("a blind case of a known step", {"blind": [{"file": "tests/test_core.nim", "why": "p", "step": "X0.3"}]},
         CLEAN_TREE, False),
        ("a blind case of a done step", {"blind": [{"file": "tests/test_core.nim", "why": "p", "step": "X0.2"}]},
         CLEAN_TREE, True),
        ("a blind case of no file", {"blind": [{"file": "tests/none.nim", "why": "p", "step": "X0.3"}]},
         CLEAN_TREE, True),
    ]
    for name, config, tree, should_fail in cases:
        _, problems, _ = run(tree, config)
        if bool(problems) != should_fail:
            failures.append(f"{name}: {'passed' if not problems else problems}")
    for f in failures:
        print(f"self-test: {f}")
    if failures:
        return 1
    print(f"self-test: {len(PLANTS)} planted findings, {len(CLASSES)} classes, {len(cases)} list cases")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=".")
    ap.add_argument("--map", default=None, help="default: <root>/tools/restructure/liftmap.toml")
    ap.add_argument("--config", default=None, help="default: <root>/tools/lint/xpkg.toml")
    ap.add_argument("--tsv", help="write every finding, listed or not, here")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    root = a.root
    mpath = a.map or os.path.join(root, "tools", "restructure", "liftmap.toml")
    cpath = a.config or os.path.join(root, "tools", "lint", "xpkg.toml")
    for p in (mpath, cpath):
        if not os.path.isfile(p):
            print(f"xpkg: no {p}: run from the repository root or give --root", file=sys.stderr)
            return 2
    with open(mpath, "rb") as fh:
        pmap = tomllib.load(fh)
    with open(cpath, "rb") as fh:
        config = tomllib.load(fh)
    findings, problems, counts = lint(root, pmap, config)
    scanned = sum(1 for f in tree_files(root) if f.endswith(SCANNED))
    if not scanned:
        print(f"xpkg: no {', '.join(SCANNED)} file under {root}", file=sys.stderr)
        return 2
    if a.tsv:
        with open(a.tsv, "w") as out:
            out.write("file\tline\tclass\tedge\tliteral\ttarget\thow\n")
            for fd in findings:
                out.write("\t".join(map(str, fd)) + "\n")
    for p in problems:
        print(p)
    summary = ", ".join(f"{k} {v}" for k, v in sorted(counts.items()))
    print(
        f"xpkg: {scanned} files, {len(findings)} findings ({summary or 'none'}); "
        f"{len(config.get('blind', []))} known blind cases; {len(problems)} problems"
    )
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
