#!/usr/bin/env python3
"""Requirement traceability for the Logos Core specs.

Extracts every normative unit of the twelve spec documents into a ledger with
stable IDs, keeps those IDs across spec revisions, mirrors the CDDL the code is
built from, checks pinned values, and gates test coverage per claimed section.

Each spec's files sit under the conformance tree of the package that owns them: `conformance/`
for core, `sdk/conformance/` for the SDK. Claims and inspection items are also per package, and the
daemon has its own (`daemon/conformance/`, X0.4; DECISIONS G461).

Ledger: <tree>/requirements/<PFX>.jsonl, one JSON object per unit:
  id, kind, section, heading, line, fingerprint, text[, rule][, lang][, retired]
kind is one of:
  kw       a sentence, list item or table row with an uppercase BCP 14 keyword
  lc       one with a lowercase must/shall/should; informative, so not gated
           (every spec: lowercase forms keep their ordinary meaning; G117, B1)
  cddl     one CDDL rule, keyed by rule name
  block    any other fenced block (vectors, C declarations, examples)
  heading  a section heading (used for section coverage)

spec/repin-pending.toml lists what stays deferred past the re-pin to 6cac8335: each unit with the work
item that owns it, and each text entry that rides on one. `pending` checks it, and checks that what left
the re-pin's frozen list (spec/repin-baseline.toml) has its evidence in spec/repin-text-cleared.toml.
"""

from __future__ import annotations

import argparse
import contextlib
import difflib
import hashlib
import io
import json
import os
import re
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

from blake3 import blake3

SPECS = {
    "spec-module-transport.md": "TRN",
    "spec-module-interface.md": "IFC",
    "spec-module-runtime.md": "RUN",
    "spec-module-configuration.md": "CFG",
    "spec-module-loader.md": "LDR",
    "spec-module-package-manager.md": "PKG",
    "spec-module-capability-authority.md": "CAP",
    "spec-module-security-considerations.md": "SEC",
    "spec-module-system-bcp.md": "BCP",
    "spec-module-commitment-model.md": "CMT",
    "spec-module-hash-profile.md": "HSH",
    "spec-cdcddle.md": "CDE",
}
PREFIX_FILE = {v: k for k, v in SPECS.items()}

KW_RE = re.compile(
    r"\b(MUST NOT|MUST|REQUIRED|SHALL NOT|SHALL|SHOULD NOT|SHOULD|NOT RECOMMENDED|RECOMMENDED|MAY|OPTIONAL)\b"
)
LC_RE = re.compile(r"\b(must|shall|should)\b")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*$")
FENCE_RE = re.compile(r"^```\s*([A-Za-z0-9_-]*)\s*$")
LIST_RE = re.compile(r"^(\s*)([-*+]|\d+\.)\s+(.*)$")
RULE_RE = re.compile(r"^([A-Za-z@_$][A-Za-z0-9@_$.-]*)\s*(=|/=|//=)")
SECNUM_RE = re.compile(r"^((?:\d+\.)*\d+)\.?\s")
APPENDIX_RE = re.compile(r"^Appendix\s+([A-Z](?:\.\d+)*)\.?\s")
SUBAPPENDIX_RE = re.compile(r"^([A-Z]\.\d+(?:\.\d+)*)\.?\s")
SENTENCE_SPLIT_RE = re.compile(r"(?<=[.!?])\s+(?=[A-Z`(\"])")


@dataclass
class Unit:
    kind: str
    section: str
    heading: str
    line: int
    text: str
    rule: str | None = None
    lang: str | None = None
    id: str | None = None
    fingerprint: str = ""
    retired: bool = False
    extra: dict = field(default_factory=dict)

    def finish(self) -> "Unit":
        norm = " ".join(self.text.split())
        self.fingerprint = blake3(f"{self.kind}\0{norm}".encode()).hexdigest()[:32]
        return self

    def to_json(self) -> dict:
        d = {
            "id": self.id,
            "kind": self.kind,
            "section": self.section,
            "heading": self.heading,
            "line": self.line,
            "fingerprint": self.fingerprint,
            "text": self.text,
        }
        if self.rule:
            d["rule"] = self.rule
        if self.lang:
            d["lang"] = self.lang
        if self.retired:
            d["retired"] = True
        return d

    @staticmethod
    def from_json(d: dict) -> "Unit":
        return Unit(
            kind=d["kind"],
            section=d["section"],
            heading=d["heading"],
            line=d["line"],
            text=d["text"],
            rule=d.get("rule"),
            lang=d.get("lang"),
            id=d["id"],
            fingerprint=d["fingerprint"],
            retired=d.get("retired", False),
        )


def section_key(heading: str) -> str | None:
    """§4.4 for numbered sections, App B.1 for appendices, None otherwise."""
    m = SECNUM_RE.match(heading)
    if m:
        return "§" + m.group(1)
    m = APPENDIX_RE.match(heading) or SUBAPPENDIX_RE.match(heading)
    if m:
        return "App " + m.group(1)
    return None


class Sections:
    """Section keys; an unnumbered subheading nests under its numbered parent."""

    def __init__(self) -> None:
        self.stack: list[tuple[int, str]] = []

    def enter(self, level: int, heading: str) -> str:
        while self.stack and self.stack[-1][0] >= level:
            self.stack.pop()
        key = section_key(heading)
        if key is None:
            parent = self.stack[-1] if self.stack and self.stack[-1][0] >= 2 else None
            key = f"{parent[1]}/{heading}" if parent else heading
        self.stack.append((level, key))
        return key


def within(section: str, key: str) -> bool:
    return section == key or section.startswith((key + ".", key + "/"))


def text_kind(text: str) -> str | None:
    if KW_RE.search(text):
        return "kw"
    if LC_RE.search(text):
        return "lc"
    return None


def extract(path: Path) -> list[Unit]:
    lines = path.read_text(encoding="utf-8").splitlines()
    units: list[Unit] = []
    heading, section = "", "front"
    sections = Sections()
    i = 0
    para: list[tuple[int, str]] = []
    lead_in: str | None = None

    def flush_para() -> None:
        nonlocal para, lead_in
        if not para:
            return
        start = para[0][0]
        text = " ".join(t.strip() for _, t in para)
        lead_in = text if text.rstrip().endswith(":") and text_kind(text) == "kw" else None
        for sentence in SENTENCE_SPLIT_RE.split(text):
            kind = text_kind(sentence)
            if kind:
                units.append(Unit(kind, section, heading, start, sentence.strip()).finish())
        para = []

    while i < len(lines):
        line = lines[i]
        m = HEADING_RE.match(line)
        if m:
            flush_para()
            lead_in = None
            heading = m.group(2)
            section = sections.enter(len(m.group(1)), heading)
            units.append(Unit("heading", section, heading, i + 1, heading).finish())
            i += 1
            continue
        m = FENCE_RE.match(line)
        if m:
            flush_para()
            lang = m.group(1) or None
            start = i + 1
            body: list[str] = []
            i += 1
            while i < len(lines) and not lines[i].startswith("```"):
                body.append(lines[i])
                i += 1
            i += 1  # closing fence
            if lang == "cddl":
                units.extend(cddl_rules(body, start + 1, section, heading))
            else:
                units.append(
                    Unit("block", section, heading, start, "\n".join(body), lang=lang).finish()
                )
            continue
        if line.startswith("|"):
            flush_para()
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if not all(re.fullmatch(r":?-+:?", c) for c in cells if c):
                text = " | ".join(cells)
                kind = text_kind(text)
                if kind:
                    units.append(Unit(kind, section, heading, i + 1, text).finish())
            i += 1
            continue
        m = LIST_RE.match(line)
        if m:
            flush_para()
            indent = len(m.group(1))
            start = i + 1
            item = [m.group(3)]
            i += 1
            while (
                i < len(lines)
                and lines[i].strip()
                and not LIST_RE.match(lines[i])
                and not HEADING_RE.match(lines[i])
                and not FENCE_RE.match(lines[i])
                and len(lines[i]) - len(lines[i].lstrip()) > indent
            ):
                item.append(lines[i].strip())
                i += 1
            text = " ".join(item)
            kind = text_kind(text)
            if kind is None and lead_in is not None:
                text = lead_in + " … " + text
                kind = "kw"
            if kind:
                units.append(Unit(kind, section, heading, start, text).finish())
            continue
        if not line.strip():
            flush_para()
            i += 1
            continue
        para.append((i + 1, line))
        i += 1
    flush_para()
    return units


def cddl_rules(body: list[str], first_line: int, section: str, heading: str) -> list[Unit]:
    out: list[Unit] = []
    current: list[str] = []
    name, start = None, first_line
    for offset, line in enumerate(body):
        m = RULE_RE.match(line)
        if m and not line.startswith((" ", "\t")):
            if name is not None:
                out.append(rule_unit(name, current, start, section, heading))
            name, start, current = m.group(1), first_line + offset, [line]
        elif name is not None:
            current.append(line)
    if name is not None:
        out.append(rule_unit(name, current, start, section, heading))
    return out


def rule_unit(name: str, text: list[str], line: int, section: str, heading: str) -> Unit:
    while text and not text[-1].strip():
        text.pop()
    return Unit("cddl", section, heading, line, "\n".join(text), rule=name).finish()


# The re-pin's pending list ---------------------------------------------------------

PENDING_FILE = Path("spec") / "repin-pending.toml"
CLEARED_FILE = Path("spec") / "repin-text-cleared.toml"
BASELINE_FILE = Path("spec") / "repin-baseline.toml"
BASELINE_SHA256 = "3a1e52f94e36f1406d097f1f67f3ff45a0b2693a8a3fe123cb89f579a8d71103"
TEXT_ID_RE = re.compile(r"TXT-\d{4}")
READING_KINDS = {"reword", "removed", "informative", "holds"}
WORK_ITEMS = {"5-3a", "5-5", "5-6a", "5-6b", "5-7a", "5-7b", "5-8", "5-10", "5-12"}  # the work items that may own a unit after the re-pin
SITE_ROOTS = ("src/", "sdk/src/", "tests/", "sdk/tests/", "docs/", "daemon/src/", "daemon/tests/", "daemon/docs/")
TEST_TEMPLATES = "test|ltTest|peerTest|sceneTest"
# Conditions a test may sit under and still run somewhere: platforms, and the one build switch the suites use.
LIVE_CONDITION = re.compile(r"defined\((?:posix|windows|linux|macosx|android|ios)\)|declared\(caParity\)")


# Packages -----------------------------------------------------------------------

# [DECISIONS G670] Core's, the SDK's and the daemon's packages (stepW2-X-plan §3, §4 X0.4: the daemon
# claims what it implements), in the order findings and summaries name them. Each package's root holds
# its `conformance/` and `tests/`: inside the monorepo its directory below the monorepo's root, after the
# lift its repository's root. A command with `--package` sees that package and its upstreams, each at
# the root its option names (stepW2-X-plan §4 X0.7); without it, the monorepo's three.
PACKAGE_ORDER = ("core", "sdk", "daemon")
MONOREPO_DIRS = {"core": Path("."), "sdk": Path("sdk"), "daemon": Path("daemon")}
UPSTREAMS = {"sdk": (), "core": ("sdk",), "daemon": ("sdk", "core")}
# [IMPL] The lift map's planned moves (stepW2-X-plan §4.4, X0.4): a test file a `[[move]]` puts under
# another package's test tree is that package's evidence. X0.5 made the daemon's moves, and none is planned
# now. Absent, as in a package's own repository after the lift, every file is its tree's.
LIFT_MAP = Path("tools") / "restructure" / "liftmap.toml"


@dataclass
class Layout:
    """The package roots a command sees, each at `base / dirs[package]`. `dirs` keeps PACKAGE_ORDER.
    `spec` is the spec data directory (mirrors.toml, pins.toml, mirrors/); `lift_map` the planned moves,
    whose paths are relative to `base`. `src` is each package's source directory as its tree declares it,
    relative to its root (`--src-dir`, `--sdk-src-dir`, `--core-src-dir`): `src` in the monorepo and for
    core, `.` for the SDK and the daemon after the lift (option (c), stepW2-X-plan §3.1). It is never
    guessed from the files present."""

    base: Path
    dirs: dict[str, Path]
    spec: Path
    lift_map: Path | None = None
    own: str | None = None  # the package checked; None in the monorepo's mode, which checks all three
    src: dict[str, str] = field(default_factory=dict)  # a package not named has its sources in `src`

    @staticmethod
    def monorepo(root: Path) -> "Layout":
        """The monorepo's three packages, under one root."""
        return Layout(root, dict(MONOREPO_DIRS), root / "spec", root / LIFT_MAP)

    @property
    def packages(self) -> list[str]:
        return [p for p in PACKAGE_ORDER if p in self.dirs]

    @property
    def checked(self) -> list[str]:
        """The packages whose own files the command checks: `own`, or all three."""
        return self.packages if self.own is None else [self.own]

    def root(self, package: str) -> Path:
        return self.base / self.dirs[package]

    def shown(self, package: str, *parts: str) -> str:
        """A path in the package's root as findings name it: from the package's directory."""
        return Path(self.dirs[package], *parts).as_posix()

    def conformance(self, package: str) -> Path:
        return self.root(package) / "conformance"

    def tests(self, package: str) -> Path:
        return self.root(package) / "tests"

    def src_dir(self, package: str) -> str:
        """The package's source directory, relative to its root, as declared."""
        return self.src.get(package, "src")


def monorepo_file(lay: Layout, path: str) -> Path | None:
    """A file named by its monorepo path (as `owners-pending.toml` names suites), in the package that holds
    it; None when that package is not seen. A path under a package's monorepo `src/` is under its declared
    source directory (`Layout.src`): the package's root for the SDK and the daemon after the lift."""
    for package in sorted(MONOREPO_DIRS, key=lambda p: -len(MONOREPO_DIRS[p].parts)):
        prefix = MONOREPO_DIRS[package].as_posix()
        if prefix == "." or path.startswith(prefix + "/"):
            if package not in lay.dirs:
                return None
            rest = path if prefix == "." else path[len(prefix) + 1 :]
            if rest.startswith("src/"):
                return lay.root(package) / lay.src_dir(package) / rest.removeprefix("src/")
            return lay.root(package) / rest
    return None


class UsageError(Exception):
    """A command line that names the wrong roots: exit 2."""


def layout_of(args, upstreams: bool = True) -> Layout:
    """The packages a command sees: with `--package`, that package at `--root` and its upstreams at
    `--sdk-root` and `--core-root`, refused where not an upstream and, for a command that reads them
    (`upstreams`), required where one is."""
    root = Path(args.root)
    given = {"sdk": args.sdk_root, "core": args.core_root}
    if args.package is None:
        if any(given.values()):
            raise UsageError("--sdk-root and --core-root name a package's upstreams: give --package too")
        if any(getattr(args, a, None) for a in ("src_dir", "sdk_src_dir", "core_src_dir")):
            raise UsageError("the monorepo's sources are each package's src/: --src-dir needs --package")
        lay = Layout.monorepo(root)
    else:
        own, wanted = args.package, UPSTREAMS[args.package]
        extra = [f"--{u}-root" for u, d in given.items() if d and u not in wanted]
        if extra:
            raise UsageError(f"{own} has no such upstream: {', '.join(extra)}")
        missing = [f"--{u}-root" for u in wanted if not given[u]]
        if missing and upstreams:
            raise UsageError(f"{own} reads its upstreams' ledgers: {', '.join(missing)} is required")
        dirs = {own: root, **{u: Path(given[u]) for u in wanted if given[u]}}
        # [G676] Each package's source directory as its tree declares it, beside its root.
        ups = {"sdk": getattr(args, "sdk_src_dir", None), "core": getattr(args, "core_src_dir", None)}
        stray = [f"--{u}-src-dir" for u, d in ups.items() if d and (u not in wanted or not given[u])]
        if stray:
            raise UsageError(f"{', '.join(stray)} names an upstream's sources: give that upstream's root")
        src = {u: d for u, d in ups.items() if d} | ({own: args.src_dir} if getattr(args, "src_dir", None) else {})
        lay = Layout(Path("."), {p: dirs[p] for p in PACKAGE_ORDER if p in dirs}, root / "spec", None, own, src)
    if args.spec_dir:
        lay.spec = Path(args.spec_dir)
    if args.lift_map is not None:
        lay.lift_map = Path(args.lift_map) if args.lift_map else None
        # Its paths are the monorepo's, so each package must be at its monorepo directory.
        if lay.lift_map and lay.own and any(lay.dirs[p] != MONOREPO_DIRS[p] for p in lay.packages):
            raise UsageError("--lift-map names monorepo paths: run from the monorepo's root, at sdk, . and daemon")
    return lay


# Ledger -------------------------------------------------------------------------


def ledger_path(lay: Layout, prefix: str) -> Path:
    """The spec's ledger, in the package that holds it; where no package seen holds it, the SDK's extract
    of it (G671); else where a new ledger starts, in core's (or the checked package's) tree."""
    for package in lay.packages:
        path = lay.conformance(package) / "requirements" / f"{prefix}.jsonl"
        if path.exists():
            return path
    for package in lay.packages:
        path = lay.conformance(package) / EXTRACT_DIR / f"{prefix}.jsonl"
        if path.exists():
            return path
    return lay.conformance(lay.packages[0]) / "requirements" / f"{prefix}.jsonl"


def visible(paths) -> list[Path]:
    """Paths without a leading dot: AppleDouble `._` files on a non-Apple volume, an editor's swap files."""
    return [p for p in paths if not p.name.startswith(".")]


def ledger_files(lay: Layout) -> list[Path]:
    return [f for p in lay.packages for f in sorted(visible((lay.conformance(p) / "requirements").glob("*.jsonl")))]


def inspection_files(lay: Layout, packages=None) -> list[Path]:
    """Every inspection file of `packages` (every package seen by default), by name."""
    files = [f for p in (lay.packages if packages is None else packages)
             for f in visible((lay.conformance(p) / "inspection").glob("*.toml"))]
    return sorted(files, key=lambda f: (f.name, str(f)))


def load_ledger(path: Path) -> tuple[int, list[Unit]]:
    if not path.exists():
        return 1, []
    lines = path.read_text(encoding="utf-8").splitlines()
    meta = json.loads(lines[0])
    # An extract has no `next`: it assigns no ids.
    return meta.get("next", 0), [Unit.from_json(json.loads(l)) for l in lines[1:]]


def save_ledger(path: Path, spec: str, rev: str, next_id: int, units: list[Unit]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as f:
        f.write(json.dumps({"spec": spec, "rev": rev, "next": next_id}, ensure_ascii=False) + "\n")
        for u in units:
            f.write(json.dumps(u.to_json(), ensure_ascii=False) + "\n")


def ledger_rev(path: Path) -> str:
    """The spec revision a ledger or an extract records."""
    return json.loads(path.read_text(encoding="utf-8").split("\n", 1)[0])["rev"]


# The SDK's extract of core's ledgers -----------------------------------------------

# [DECISIONS G671] The SDK depends on no package, so it cannot read core's ledgers, yet it claims units
# of three specs whose ledger is core's (RUN's Runtime Control schema units and RUN-0074, CFG-0068 to
# 0071 and its kit units, BCP-0104). It carries an extract (restructure-in-place §3.8): for each such
# spec, core's ledger lines, verbatim, of every unit the SDK claims or cites in a test or an inspection
# item. Its gate reads the extract where it cannot see core's ledger, so it checks its own claims and
# tags alone. The statuses its claims file records for units it does not claim (core's, mirrored, and
# `out-of-scope:<claimant>`) are left out, and those names are checked by the runs that hold core's
# ledger, which check every claims file they see for it; a name the SDK claims with no line fails in the
# SDK's own gate. Core's gate, which sees both, fails when a line is missing, extra or differs, or the
# revision differs; `spectrace extract --write`, from core with `--sdk-root` (or the monorepo), rewrites
# it. The SDK's `check` holds each line against its own fingerprint and the spec text, so an edited line
# or a re-pin shows in the SDK's own run. This widens restructure-in-place §3.8 ("the units it claims"):
# a re-pin that changes a unit the SDK only cites also needs an SDK commit.
EXTRACT_DIR = Path("extract")  # below the SDK's conformance/


def extract_files(lay: Layout) -> list[Path]:
    """The extracts the packages seen carry."""
    return [f for p in lay.packages for f in sorted(visible((lay.conformance(p) / EXTRACT_DIR).glob("*.jsonl")))]


def extract_wanted(lay: Layout) -> dict[str, tuple[str, dict[str, str]]]:
    """Per prefix, the SDK's extract as it should be: its text, and its lines by unit id. For each spec whose
    ledger is core's and for which the SDK has a claims file."""
    evidence, _ = package_evidence(lay)
    cited = evidence["sdk"]
    out: dict[str, tuple[str, dict[str, str]]] = {}
    for fname, prefix in SPECS.items():
        ledger = lay.conformance("core") / "requirements" / f"{prefix}.jsonl"
        claims_path = lay.conformance("sdk") / "claims" / f"{prefix}.toml"
        if not ledger.exists() or not claims_path.exists():
            continue
        claims = load_toml(claims_path)
        lines = ledger.read_text(encoding="utf-8").splitlines()
        rev = json.loads(lines[0])["rev"]
        kept: dict[str, str] = {}
        for line in lines[1:]:
            u = Unit.from_json(json.loads(line))
            claimed = not u.retired and u.kind in GATED_KINDS and unit_status(claims, u) == "claimed"
            if claimed or u.id in cited:
                kept[u.id] = line
        header = json.dumps({"spec": fname, "rev": rev, "extract": "core"}, ensure_ascii=False)
        out[prefix] = ("\n".join([header, *kept.values()]) + "\n", kept)
    return out


def extract_findings(lay: Layout, write: bool = False) -> list[str]:
    """The SDK's extract against core's ledgers, from a run that sees both (core's, the daemon's, the
    monorepo's); with `write`, rewritten instead."""
    wanted = extract_wanted(lay)
    where = lambda prefix: lay.conformance("sdk") / EXTRACT_DIR / f"{prefix}.jsonl"  # noqa: E731
    shown = lambda prefix: lay.shown("sdk", "conformance", EXTRACT_DIR.as_posix(), f"{prefix}.jsonl")  # noqa: E731
    findings = []
    for stale in extract_files(Layout(lay.base, {"sdk": lay.dirs["sdk"]}, lay.spec)):
        if stale.stem not in wanted:
            if write:
                stale.unlink()
            else:
                findings.append(f"{shown(stale.stem)}: the SDK claims nothing of {stale.stem} in core's ledger")
    for prefix, (text, kept) in wanted.items():
        path = where(prefix)
        if write:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
            continue
        if not path.exists():
            findings.append(f"{shown(prefix)}: missing; run `spectrace extract --write`")
            continue
        lines = path.read_text(encoding="utf-8").splitlines()
        before = len(findings)
        have = {}
        for line in lines[1:]:
            have[json.loads(line).get("id")] = line
        header = json.loads(lines[0]) if lines else {}
        want_header = json.loads(text.split("\n", 1)[0])
        if header != want_header:
            findings.append(f"{shown(prefix)}: header {header}, not {want_header}")
        for uid in kept:
            if uid not in have:
                findings.append(f"{shown(prefix)}: no line for {uid}, which the SDK claims or cites")
            elif have[uid] != kept[uid]:
                findings.append(f"{shown(prefix)}: {uid} differs from core's ledger")
        for uid in have:
            if uid not in kept:
                findings.append(f"{shown(prefix)}: {uid} is a unit the SDK neither claims nor cites")
        if len(findings) == before and path.read_text(encoding="utf-8") != text:
            findings.append(f"{shown(prefix)}: not in ledger order; run `spectrace extract --write`")
    return findings


def extract_text_findings(lay: Layout, specs: Path) -> list[str]:
    """The SDK's own check of its extract (G671): each line's fingerprint is its own text's, and each live
    line's unit is still extracted, kind and fingerprint, from its section of the pinned spec text."""
    findings = []
    for path in extract_files(lay):
        lines = path.read_text(encoding="utf-8").splitlines()
        fname = json.loads(lines[0])["spec"]
        found = {(u.kind, u.fingerprint, u.section) for u in extract(specs / fname)}
        for line in lines[1:]:
            u = Unit.from_json(json.loads(line))
            own = Unit(kind=u.kind, section=u.section, heading=u.heading, line=u.line, text=u.text).finish().fingerprint
            if own != u.fingerprint:
                findings.append(f"{path.stem}: {u.id}'s fingerprint is not its text's; the line was edited, not copied from core's ledger")
            elif not u.retired and (u.kind, u.fingerprint, u.section) not in found:
                findings.append(f"{path.stem}: {u.id} ({u.section} l.{u.line}) is no longer in {fname}; core's ledger moves first")
    return findings


def assign(prefix: str, next_id: int, old: list[Unit], new: list[Unit]):
    """Gives each new unit the ID of the old unit it continues, else a fresh one.

    Returns (next_id, units, report) where units includes retired old units.
    """
    live_old = [u for u in old if not u.retired]
    by_fp: dict[tuple[str, str], list[Unit]] = {}
    for u in live_old:
        by_fp.setdefault((u.kind, u.fingerprint), []).append(u)
    used: set[str] = set()
    report = {"added": [], "changed": [], "retired": [], "moved": []}

    unmatched: list[Unit] = []
    for u in new:
        cands = by_fp.get((u.kind, u.fingerprint), [])
        cand = next((c for c in cands if c.id not in used), None)
        if cand:
            u.id = cand.id
            used.add(cand.id)
            if cand.section != u.section:
                report["moved"].append(u.id)
        else:
            unmatched.append(u)

    remaining = [u for u in live_old if u.id not in used]
    for u in unmatched:
        best, best_ratio = None, 0.0
        for c in remaining:
            if c.id in used or c.kind != u.kind or c.section != u.section:
                continue
            if u.kind == "cddl" and c.rule != u.rule:
                continue
            ratio = difflib.SequenceMatcher(None, c.text, u.text).ratio()
            if ratio > best_ratio:
                best, best_ratio = c, ratio
        if best is not None and (best_ratio >= 0.8 or u.kind == "cddl"):
            u.id = best.id
            used.add(best.id)
            report["changed"].append(u.id)
        else:
            u.id = f"{prefix}-{next_id:04d}"
            next_id += 1
            report["added"].append(u.id)

    retired = [u for u in old if u.retired or u.id not in used]
    for u in retired:
        if not u.retired:
            report["retired"].append(u.id)
        u.retired = True
    units = sorted(new + retired, key=lambda u: u.id)
    return next_id, units, report


def cmd_extract(args) -> int:
    """[G671] The SDK's extract of core's ledgers: checked, or with `--write` rewritten. From a run that
    sees both packages: the monorepo's, or core's with `--sdk-root`."""
    lay = layout_of(args)
    if lay.own not in (None, "core"):
        raise UsageError("extract runs from core (with --sdk-root) or the monorepo, which see both ledgers")
    findings = extract_findings(lay, args.write)
    for f in findings:
        print(f)
    files = extract_files(Layout(lay.base, {"sdk": lay.dirs["sdk"]}, lay.spec))
    print(f"{'wrote' if args.write else 'checked'} the SDK's extract: {', '.join(f.stem for f in files)}; {len(findings)} findings")
    return 1 if findings else 0


def spec_rev(specs: Path) -> str:
    rev_file = specs / ".spec-rev"
    return rev_file.read_text().strip() if rev_file.exists() else "unknown"


def own_ledgers(lay: Layout) -> list[tuple[str, str]]:
    """(spec file, prefix) of each ledger the checked package holds; in the monorepo's mode every spec's,
    a new one starting in core's tree."""
    if lay.own is None:
        return list(SPECS.items())
    return [(f, x) for f, x in SPECS.items() if (lay.conformance(lay.own) / "requirements" / f"{x}.jsonl").exists()]


def cmd_sync(args) -> int:
    lay, specs = layout_of(args, upstreams=False), Path(args.specs)
    rev = args.rev or spec_rev(specs)
    total = {"added": 0, "changed": 0, "retired": 0, "moved": 0}
    for fname, prefix in own_ledgers(lay):
        path = ledger_path(lay, prefix)
        next_id, old = load_ledger(path)
        new = extract(specs / fname)
        next_id, units, report = assign(prefix, next_id, old, new)
        save_ledger(path, fname, rev, next_id, units)
        for k, v in report.items():
            total[k] += len(v)
            if v and not args.quiet:
                print(f"{prefix} {k}: {', '.join(v)}")
    print(
        "ledger synced to %s: %d added, %d changed, %d retired, %d moved"
        % (rev, total["added"], total["changed"], total["retired"], total["moved"])
    )
    return 0


def cmd_check(args) -> int:
    """The ledger must describe exactly the pinned spec text."""
    lay, specs = layout_of(args, upstreams=False), Path(args.specs)
    bad = 0
    if not own_ledgers(lay):
        print(f"{lay.own} holds no ledger: nothing to check")
        return 0
    for fname, prefix in own_ledgers(lay):
        next_id, old = load_ledger(ledger_path(lay, prefix))
        new = extract(specs / fname)
        _, _, report = assign(prefix, next_id, [Unit.from_json(u.to_json()) for u in old], new)
        drift = report["added"] + report["changed"] + report["retired"]
        if drift:
            bad += 1
            print(f"{prefix}: ledger differs from {fname}: {len(report['added'])} added, "
                  f"{len(report['changed'])} changed, {len(report['retired'])} retired")
    # [G671] The SDK's extract: against the spec text in the SDK's own run, against core's ledger in the
    # monorepo's (core's gate checks it too).
    if lay.own == "sdk":
        extracts = extract_text_findings(lay, specs)
    elif lay.own is None and (lay.conformance("sdk") / "claims").is_dir():
        extracts = extract_findings(lay)
    else:
        extracts = []
    for finding in extracts:
        print(finding)
    if bad:
        print("run `spectrace sync` against the new spec revision and review the report")
    if extracts:
        print("then run `spectrace extract --write` (the monorepo, or core with --sdk-root) and review the diff")
    if bad or extracts:
        return 1
    print("ledger matches the pinned specs")
    return 0


# Mirrors ------------------------------------------------------------------------


def fenced_blocks(path: Path) -> list[tuple[str, str, str]]:
    """(section, lang, body) for every fenced block, in order."""
    out = []
    section, sections = "front", Sections()
    lines = path.read_text(encoding="utf-8").splitlines()
    i = 0
    while i < len(lines):
        m = HEADING_RE.match(lines[i])
        if m:
            section = sections.enter(len(m.group(1)), m.group(2))
        f = FENCE_RE.match(lines[i])
        if f:
            lang = f.group(1)
            body = []
            i += 1
            while i < len(lines) and not lines[i].startswith("```"):
                body.append(lines[i])
                i += 1
            out.append((section, lang, "\n".join(body) + "\n"))
        i += 1
    return out


def tables(path: Path) -> list[tuple[str, str, str]]:
    """(section, "table", body) for every Markdown table outside fences, in order."""
    out = []
    section, sections, fenced = "front", Sections(), False
    lines = path.read_text(encoding="utf-8").splitlines()
    i = 0
    while i < len(lines):
        if lines[i].startswith("```"):
            fenced = not fenced
        m = None if fenced else HEADING_RE.match(lines[i])
        if m:
            section = sections.enter(len(m.group(1)), m.group(2))
        if not fenced and lines[i].startswith("|"):
            body = []
            while i < len(lines) and lines[i].startswith("|"):
                body.append(lines[i])
                i += 1
            out.append((section, "table", "\n".join(body) + "\n"))
            continue
        i += 1
    return out


def load_toml(path: Path) -> dict:
    return tomllib.loads(path.read_text(encoding="utf-8")) if path.exists() else {}


# [DECISIONS G459] The SDK installs its share of the spec data as test data, and
# `logos_sdk/testing/specdata` looks a mirror or a pin up in the suite's repository first, then
# beside the SDK: the first place that has it wins. So no mirror path and no pin name may be in two
# packages' sets, or a stale or misplaced copy would shadow the pinned one and a suite would pass
# against the wrong text. Inside the monorepo the sets are the `package` tags of the one spec/
# directory; after the extraction each repository's spec/ is its own, and `--base-spec` names a
# base package's (the installed SDK's spec/).


def mirror_sets(spec_dir: Path) -> tuple[dict[str, set[str]], list[str]]:
    """Per package, the mirror paths `spec_dir/mirrors.toml` lists; and its findings: an entry
    with no package, a path listed twice, and a file under `mirrors/` that no entry lists (a copy
    `specdata` would still serve)."""
    sets: dict[str, set[str]] = {}
    listed: dict[str, str] = {}
    findings = []
    for m in load_toml(spec_dir / "mirrors.toml").get("mirror", []):
        out, package = m["out"], m.get("package")
        if package not in PINS_NIM:
            findings.append(f"{spec_dir}/mirrors/{out}: `package` must be one of {sorted(PINS_NIM)}")
        if out in listed:
            findings.append(f"{spec_dir}/mirrors/{out}: listed twice, for {listed[out]} and {package}")
        listed[out] = package
        sets.setdefault(package, set()).add(out)
    mirrors = spec_dir / "mirrors"
    if mirrors.is_dir():
        for f in sorted(mirrors.rglob("*")):
            # Not exFAT's AppleDouble `._x`, which is no mirror.
            if f.is_file() and not f.name.startswith("._") and f.relative_to(mirrors).as_posix() not in listed:
                findings.append(f"{f}: no entry of mirrors.toml lists it, so no check covers what specdata serves")
    return sets, findings


def pin_sets(spec_dir: Path) -> tuple[dict[str, set[str]], list[str]]:
    """Per package, the pin names `spec_dir/pins.toml` holds; and its findings: a pin with no
    package."""
    sets: dict[str, set[str]] = {}
    findings = []
    for name, p in load_toml(spec_dir / "pins.toml").items():
        if p.get("package") not in PINS_NIM:
            findings.append(f"pin {name}: `package` must be one of {sorted(PINS_NIM)}")
        sets.setdefault(p.get("package"), set()).add(name)
    return sets, findings


def overlaps(kind: str, places: list[tuple[str, dict[str, set[str]]]]) -> list[str]:
    """Each name that is in two packages' sets, within one place or across places."""
    first: dict[str, tuple[str, str]] = {}
    findings = []
    for place, sets in places:
        for package in sorted(sets, key=str):
            for name in sorted(sets[package]):
                if name in first and first[name] != (place, package):
                    was = first[name]
                    findings.append(
                        f"{kind} {name}: in {was[1]}'s set ({was[0]}) and in {package}'s ({place})"
                    )
                first.setdefault(name, (place, package))
    return findings


def disjoint_findings(kind: str, spec_dir: Path, bases: list[Path]) -> list[str]:
    """The disjointness findings for `kind` ("mirror" or "pin") of `spec_dir` and its bases'."""
    read = mirror_sets if kind == "mirror" else pin_sets
    findings, places = [], []
    for place in [spec_dir, *bases]:
        sets, own = read(place)
        findings += own
        places.append((str(place), sets))
    return findings + overlaps(kind, places)


def spec_bases(lay: Layout, given: list[str], kind: str) -> tuple[list[Path], list[str]]:
    """The base packages' spec/ directories whose `kind` ("mirror" or "pin") sets this run's must be
    disjoint from (G459): `--base-spec`'s, which are then the whole base set; without them, in core's run,
    the SDK's own spec/ under --sdk-root once the two are apart, after the lift (G670; Fable's review of
    the plan, change 8). In the monorepo the SDK's share is tagged in the one spec/ that core's run reads.
    A core run that sees the SDK's set in neither place has none to hold its own against, and says so."""
    bases = [Path(b) for b in given]
    if lay.own != "core" or bases:
        return bases, []
    read = mirror_sets if kind == "mirror" else pin_sets
    sdk_spec = lay.root("sdk") / "spec" if "sdk" in lay.dirs else None
    if sdk_spec is not None and sdk_spec.is_dir() and sdk_spec.resolve() != lay.spec.resolve():
        return [sdk_spec], []
    if "sdk" in read(lay.spec)[0]:
        return bases, []
    return bases, [f"core's {kind} run sees no SDK spec data, neither tagged in {lay.spec} nor under --sdk-root: G459's overlap check needs the SDK's set (--sdk-root or --base-spec)"]


def disjoint_self_test() -> int:
    """The disjointness rules on planted spec directories."""
    import tempfile

    def plant(base: Path, name: str, mirrors: list[tuple[str, str]], pins: list[tuple[str, str]], files=None):
        spec = base / name
        (spec / "mirrors").mkdir(parents=True)
        entries = "".join(f'[[mirror]]\nout = "{o}"\npackage = "{p}"\n' for o, p in mirrors)
        (spec / "mirrors.toml").write_text(entries, encoding="utf-8")
        for out in files if files is not None else [o for o, _ in mirrors]:
            (spec / "mirrors" / out).parent.mkdir(parents=True, exist_ok=True)
            (spec / "mirrors" / out).write_text("x", encoding="utf-8")
        pinned = "".join(f'[{n}]\nvalue = "1"\n' + (f'package = "{p}"\n' if p else "") for n, p in pins)
        (spec / "pins.toml").write_text(pinned, encoding="utf-8")
        return spec

    cases = [
        # (what, core's mirrors, core's pins, the SDK's mirrors, the SDK's pins, files, kind, fails)
        ("disjoint sets pass", [("C/c.cddl", "core")], [("c", "core")], [("S/s.cddl", "sdk")], [("s", "sdk")], None, None, False),
        ("a mirror path in both places", [("S/s.cddl", "core")], [], [("S/s.cddl", "sdk")], [], None, "mirror", True),
        ("a pin name in both places", [], [("s", "core")], [], [("s", "sdk")], None, "pin", True),
        ("a mirror listed twice in one place", [("C/c.cddl", "core"), ("C/c.cddl", "sdk")], [], [], [], None, "mirror", True),
        ("a mirror file no entry lists", [("C/c.cddl", "core")], [], [], [], ["C/c.cddl", "S/stale.cddl"], "mirror", True),
        ("an AppleDouble file is no mirror", [("C/c.cddl", "core")], [], [], [], ["C/c.cddl", "C/._c.cddl"], "mirror", False),
        ("a mirror with no package", [("C/c.cddl", "")], [], [], [], None, "mirror", True),
        ("a pin with no package", [], [("c", "")], [], [], None, "pin", True),
    ]
    failures = []
    for what, cm, cp, sm, sp, files, kind, fails in cases:
        with tempfile.TemporaryDirectory() as tmp:
            core = plant(Path(tmp), "core", cm, cp, files)
            sdk = plant(Path(tmp), "sdk", sm, sp)
            found = []
            for k in ("mirror", "pin"):
                if kind is None or k == kind:
                    found += disjoint_findings(k, core, [sdk])
            if bool(found) != fails:
                failures.append(f"{what}: {'no finding' if fails else found}")
    # Core's own run, in a package root (G670; change 8 of Fable's review): the SDK's spec/ under
    # --sdk-root is a base without --base-spec; a spec/ shared with the SDK's tags needs none; a run
    # that sees the SDK's set nowhere fails.
    package_cases = [
        # (what, core's mirrors, core's pins, the SDK's pins or None for no spec/ under the SDK's root,
        #  --sdk-root given, fails)
        ("core's run takes the SDK's spec/ as a base", [("C/c.cddl", "core")], [("c", "core")], [("s", "sdk")], True, False),
        ("core's run finds a pin in the SDK's spec/ too", [("C/c.cddl", "core")], [("s", "core")], [("s", "sdk")], True, True),
        ("core's run finds a mirror in the SDK's spec/ too", [("S/s.cddl", "core")], [("c", "core")], [("s", "sdk")], True, True),
        ("core's run on a spec/ shared with the SDK's tags", [("C/c.cddl", "core"), ("S/s.cddl", "sdk")], [("c", "core"), ("s", "sdk")], None, True, False),
        ("core's run on a spec/ shared, a mirror in both packages' sets", [("S/s.cddl", "core"), ("S/s.cddl", "sdk")], [("s", "sdk")], None, True, True),
        ("core's run that sees no SDK set", [("C/c.cddl", "core")], [("c", "core")], None, True, True),
        ("core's run without --sdk-root", [("C/c.cddl", "core")], [("c", "core")], [("s", "sdk")], False, True),
        # [G676] A --base-spec beside the SDK's spec/ (the last field: its pins, the same mirrors as the
        # SDK's) is the whole base set: a copy of the SDK's data at another path is not read twice, and the
        # spec/ under --sdk-root is not read beside it.
        ("core's run given the SDK's data again, as --base-spec at another path",
         [("C/c.cddl", "core")], [("c", "core")], [("s", "sdk")], True, False, [("s", "sdk")]),
        ("core's run finds a pin in its --base-spec",
         [("C/c.cddl", "core")], [("x", "core")], [("s", "sdk")], True, True, [("x", "sdk")]),
        ("core's run with a --base-spec does not read the SDK's spec/ beside it",
         [("C/c.cddl", "core")], [("s", "core")], [("s", "sdk")], True, False, [("x", "sdk")]),
    ]
    for what, cm, cp, sp, given, fails, *base in package_cases:
        with tempfile.TemporaryDirectory() as tmp:
            plant(Path(tmp) / "CORE", "spec", cm, cp)
            if sp is not None:
                plant(Path(tmp) / "SDK", "spec", [("S/s.cddl", "sdk")], sp)
            else:
                (Path(tmp) / "SDK").mkdir()
            extra = [str(plant(Path(tmp) / "COPY", "spec", [("S/s.cddl", "sdk")], base[0]))] if base else []
            dirs = {"core": Path("CORE")} | ({"sdk": Path("SDK")} if given else {})
            lay = Layout(Path(tmp), dirs, Path(tmp) / "CORE" / "spec", None, "core")
            found = []
            for k in ("mirror", "pin"):
                bases, unseen = spec_bases(lay, extra, k)
                found += unseen + disjoint_findings(k, lay.spec, bases)
            if bool(found) != fails:
                failures.append(f"{what}: {'no finding' if fails else found}")
    for f in failures:
        print("self-test:", f)
    if failures:
        return 1
    print(f"disjointness self-test: {len(cases) + len(package_cases)} planted cases")
    return 0


def cmd_mirror(args) -> int:
    if args.self_test:
        return disjoint_self_test()
    if not args.specs:
        print("spectrace mirror: --specs or $SPECTRACE_SPECS is required")
        return 2
    lay, specs = layout_of(args, upstreams=False), Path(args.specs)
    cfg = load_toml(lay.spec / "mirrors.toml")
    if not cfg.get("mirror"):
        # A root with no mirror list is no checkout (a wrong --root), not a clean one.
        print(f"spectrace mirror: no mirror in {lay.spec / 'mirrors.toml'}: nothing to check")
        return 2
    bad = 0
    bases, unseen = spec_bases(lay, args.base_spec, "mirror")
    for finding in unseen + disjoint_findings("mirror", lay.spec, bases):
        print(finding)
        bad += 1
    # [G670] A package's run checks the mirrors tagged with its name; the monorepo's, all of them.
    mine = [m for m in cfg.get("mirror", []) if lay.own is None or m.get("package") == lay.own]
    for m in mine:
        lang = m.get("lang", "cddl")
        source = tables if lang == "table" else fenced_blocks
        blocks = [
            body
            for section, kind, body in source(specs / m["file"])
            if section == m["section"] and kind == lang
        ]
        ordinal = m.get("ordinal", 1)
        out = lay.spec / "mirrors" / m["out"]
        if not blocks or ordinal > len(blocks):
            print(f"{m['out']}: {m['file']} {m['section']} has no block #{ordinal}")
            bad += 1
            continue
        want = "\n".join(blocks) if ordinal == 0 else blocks[ordinal - 1]
        if args.write:
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(want, encoding="utf-8")
        elif not out.exists() or out.read_text(encoding="utf-8") != want:
            print(f"{m['out']}: differs from {m['file']} {m['section']} block #{ordinal}")
            if out.exists():
                sys.stdout.writelines(
                    difflib.unified_diff(
                        out.read_text(encoding="utf-8").splitlines(True),
                        want.splitlines(True),
                        "mirror",
                        "spec",
                    )
                )
            bad += 1
    if bad:
        print("run `spectrace mirror --write`, review the diff, and re-derive spec/pins.toml")
        return 1
    print("%s %d mirrors" % ("wrote" if args.write else "checked", len(mine)))
    return 0


def section_text(path: Path, section: str) -> str:
    out, current, sections, fenced = [], "front", Sections(), False
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("```"):
            fenced = not fenced
        m = None if fenced else HEADING_RE.match(line)
        if m:
            current = sections.enter(len(m.group(1)), m.group(2))
        if within(current, section):
            out.append(line)
    return "\n".join(out)


# Each package's generated modules, below its source directory: `src/` in the monorepo and in core, the
# package's root for the SDK after the lift (option (c), stepW2-X-plan §3.1).
PINS_NIM = {
    "sdk": Path("logos_sdk/pins.nim"),
    "core": Path("logos_core/pins.nim"),
}


def module_path(lay: Layout, package: str, module: Path) -> tuple[Path, str]:
    """Where a generated module of `package` is, and how findings name it: under its declared source
    directory (`Layout.src`)."""
    src = lay.src_dir(package)
    parts = (module.as_posix(),) if src == "." else (src, module.as_posix())
    return lay.root(package).joinpath(*parts), lay.shown(package, *parts)


def pins_nim(pins: dict, lay: Layout, package: str) -> str:
    """The Nim module of `package` holding its pins that carry a `code` name. A pin
    with a `mirror` is that mirror's whole text (a pinned document)."""
    out = [
        "## Generated by `spectrace pins --write` from spec/pins.toml. Do not edit: the",
        "## values are the spec's pinned identifiers and documents that code uses.",
        "",
        "#!fmt: off",
        "const",
    ]
    if package == "sdk":
        # The revision every ledger was synced to: generated headers carry it.
        revs = {json.loads(f.read_text(encoding="utf-8").split("\n", 1)[0])["rev"]
                for f in ledger_files(lay) + extract_files(lay)}
        if len(revs) != 1:
            raise SystemExit(f"the ledgers name {len(revs)} spec revisions; run `spectrace sync`")
        out.append("  # conformance/requirements/*.jsonl: the spec revision")
        out.append(f'  SpecRevision* = "{revs.pop()}"')
    for p in pins.values():
        if "code" in p and p.get("package") != package:
            continue
        if "code" in p and "mirror" in p:
            text = (lay.spec / "mirrors" / p["mirror"]).read_text(encoding="utf-8")
            if '"""' in text:
                raise SystemExit(f"{p['mirror']} cannot be a Nim triple-quoted string")
            out.append(f"  # {p['file']} {p['section']}, spec/mirrors/{p['mirror']}")
            out.append(f'  {p["code"]}* = """')
            out.extend(text.rstrip("\n").split("\n"))
            out[-1] += '\n"""'
        elif "code" in p:
            out.append(f"  # {p['file']} {p['section']}")
            out.append(f"  {p['code']}* = \"{p['value']}\"")
    common = [p for p in pins.values() if p.get("registry") == "common"]
    if common and package == "sdk":
        out.append(f"  # {common[0]['file']} {common[0]['section']}: (definition, kind, subtree root)")
        out.append("  CommonRegistry* = [")
        for p in common:
            out.append("    (")
            out.append(f"      \"{p['definition']}\", \"{p['declaration']}\",")
            out.append(f"      \"{p['value']}\",")
            out.append("    ),")
        out.append("  ]")
    return "\n".join(out) + "\n"


NAMES_NIM = {
    "sdk": Path("logos_sdk/testing/sdk_mirrored_names.nim"),
    "core": Path("logos_core/testing/core_mirrored_names.nim"),
}
NAME_CHARS = frozenset("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")


def logos_tokens(text: str) -> list[str]:
    """Each whole `logos.` token of `text` not inside a longer name, its trailing dots dropped
    (the bare prefix `logos.` leaves a namespace): `logosTokens(text, quoted = false)` of
    logos_sdk/testing/namescan.nim, which each package's [BCP-0104] case checks against this."""
    out = []
    i = text.find("logos.")
    while i >= 0:
        j = i + len("logos.")
        while j < len(text) and text[j] in NAME_CHARS:
            j += 1
        if i == 0 or text[i - 1] not in NAME_CHARS:
            out.append(text[i:j].rstrip("."))
        i = text.find("logos.", j)
    return out


def names_nim(lay: Layout, package: str) -> str:
    """The Nim module of `package`'s mirrored names (stepW2-X-plan §4 X0.3): every `logos.` name
    its mirrors hold, and the mirrors, so that a package's [BCP-0104] case checks its code against
    its own names and its bases' without reading another package's mirrors."""
    files = sorted(m["out"] for m in load_toml(lay.spec / "mirrors.toml").get("mirror", [])
                   if m.get("package") == package)
    names = sorted({t for f in files
                    for t in logos_tokens((lay.spec / "mirrors" / f).read_text(encoding="utf-8"))})
    out = [
        "## Generated by `spectrace pins --write` from spec/mirrors.toml and the mirrors it tags",
        f"## `{package}`. Do not edit: the mirrors, and every `logos.` name they hold, for the",
        "## [BCP-0104] scans (logos_sdk/testing/namescan.nim; stepW2-X-plan §4 X0.3).",
        "",
        "#!fmt: off",
        "const",
    ]
    for const, values in (("MirroredFiles", files), ("MirroredNames", names)):
        if not values:
            out.append(f"  {const}*: array[0, string] = []")
            continue
        out.append(f"  {const}* = [")
        out.extend(f'    "{v}",' for v in values)
        out.append("  ]")
    return "\n".join(out) + "\n"


def pins_package_self_test() -> int:
    """`pins` in a package's root (G670): the SDK's run checks and writes only its own pins and modules,
    and leaves core's, a core pin gone from the spec text included; core's run fails on that pin. The
    SDK's root has no src/ (option (c)), core's has one."""
    import tempfile
    from argparse import Namespace

    pinned = (
        '[s]\npackage = "sdk"\nfile = "spec-module-runtime.md"\nsection = "§1"\nvalue = "logos.x"\ncode = "SdkPin"\n\n'
        '[c]\npackage = "core"\nfile = "spec-module-runtime.md"\nsection = "§1"\nvalue = "logos.gone"\ncode = "CorePin"\n'
    )
    failures = []
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        (tmp / "specs").mkdir()
        (tmp / "specs" / "spec-module-runtime.md").write_text("## 1. One\n\nThe name is `logos.x`.\n", encoding="utf-8")
        (tmp / "spec" / "mirrors").mkdir(parents=True)
        (tmp / "spec" / "mirrors.toml").write_text("", encoding="utf-8")
        (tmp / "spec" / "pins.toml").write_text(pinned, encoding="utf-8")
        (tmp / "SDK" / "logos_sdk" / "testing").mkdir(parents=True)
        (tmp / "CORE" / "src" / "logos_core" / "testing").mkdir(parents=True)
        save_ledger(tmp / "SDK" / "conformance" / "requirements" / "IFC.jsonl", "spec-module-interface.md", "r", 1, [])
        sdk_pins, core_pins = tmp / "SDK" / "logos_sdk" / "pins.nim", tmp / "CORE" / "src" / "logos_core" / "pins.nim"

        def run(own: str, write: bool, src_dir: str | None = None) -> tuple[int, str]:
            # [G676] The SDK's sources at its root, as after the lift, declared by --src-dir.
            if src_dir is None:
                src_dir = "." if own == "sdk" else None
            args = Namespace(
                root=str(tmp / own.upper()), package=own, sdk_root=str(tmp / "SDK") if own == "core" else None,
                core_root=None, spec_dir=str(tmp / "spec"), lift_map=None, specs=str(tmp / "specs"),
                write=write, base_spec=[], self_test=False, src_dir=src_dir, sdk_src_dir="." if own == "core" else None,
            )
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = cmd_pins(args)
            return code, out.getvalue()

        code, out = run("sdk", True)
        if code or not sdk_pins.exists() or "CorePin" in sdk_pins.read_text(encoding="utf-8") or core_pins.exists():
            failures.append(f"the SDK's run writes its own modules only: exit {code}, {out!r}")
        elif 'SpecRevision* = "r"' not in sdk_pins.read_text(encoding="utf-8"):
            failures.append("the SDK's run takes SpecRevision from its own ledgers")
        if run("sdk", False)[0]:
            failures.append("the SDK's run, written, then checked")
        if run("sdk", False, src_dir="src")[0] != 1:
            failures.append("the SDK's run declared with its sources in src/ does not find them at its root")
        code, out = run("core", True)
        if code != 1 or "pin c: logos.gone not found" not in out or "pin s:" in out:
            failures.append(f"core's run fails on its own pin, and only on it: exit {code}, {out!r}")
    for f in failures:
        print("self-test:", f)
    if failures:
        return 1
    print("package pins self-test: 4 cases")
    return 0


def tokens_self_test() -> int:
    cases = [
        ("logos.a.b = 1", ["logos.a.b"]),
        ("x.logos.a", []),
        ("my_logos.a", []),
        ('"logos." prefix', ["logos"]),
        ("logos.a-b_c.d.;", ["logos.a-b_c.d"]),
        ("logos.a logos.b", ["logos.a", "logos.b"]),
    ]
    bad = [(text, want, logos_tokens(text)) for text, want in cases if logos_tokens(text) != want]
    for text, want, got in bad:
        print(f"self-test: logos_tokens({text!r}) = {got}, want {want}")
    if bad:
        return 1
    print(f"name-scan self-test: {len(cases)} cases")
    return 0


def cmd_pins(args) -> int:
    """Every pinned value must still appear in the section it is pinned from, every
    pin must say which package consumes it, no pin name may be in two packages' sets
    (DECISIONS G459), and both packages' pins.nim and mirrored names (X0.3) must be
    generated from the current pins and mirrors."""
    if args.self_test:
        return disjoint_self_test() or tokens_self_test() or pins_package_self_test()
    if not args.specs:
        print("spectrace pins: --specs or $SPECTRACE_SPECS is required")
        return 2
    lay, specs = layout_of(args, upstreams=False), Path(args.specs)
    pins = load_toml(lay.spec / "pins.toml")
    bad = 0
    bases, unseen = spec_bases(lay, args.base_spec, "pin")
    for finding in unseen + disjoint_findings("pin", lay.spec, bases):
        print(finding)
        bad += 1
    mirrored = {m["out"] for m in load_toml(lay.spec / "mirrors.toml").get("mirror", [])}
    # [G670] A package's run checks the pins tagged with its name and writes its own modules; the
    # monorepo's, every pin and both packages' modules. The daemon has neither.
    packages = [p for p in PINS_NIM if p in lay.checked]
    if not packages:
        print(f"{lay.own} has no pins: nothing to check")
        return 0
    for name, p in pins.items():
        if lay.own is not None and p.get("package") != lay.own:
            continue
        if "mirror" in p:
            # A pinned document: `spectrace mirror` checks its text against the spec.
            if p["mirror"] not in mirrored:
                print(f"pin {name}: {p['mirror']} is not a checked mirror")
                bad += 1
            continue
        text = section_text(specs / p["file"], p["section"])
        value = p["value"]
        found = f"`{value}`" in text if p.get("kind") == "length" else value in text
        if "registry" in p:
            # A registry row: definition, kind and root on one table row.
            found = f"| `{p['definition']}` | {p['declaration']} | `{value}` |" in text
        if not found:
            print(f"pin {name}: {value} not found in {p['file']} {p['section']}")
            bad += 1
    generated_modules = [(module_path(lay, package, PINS_NIM[package]), pins_nim(pins, lay, package)) for package in packages]
    generated_modules += [(module_path(lay, package, NAMES_NIM[package]), names_nim(lay, package)) for package in packages]
    for (target, path), generated in generated_modules:
        if args.write:
            target.write_text(generated, encoding="utf-8")
        elif not target.exists() or target.read_text(encoding="utf-8") != generated:
            print(f"{path} is stale: run `spectrace pins --write`")
            bad += 1
    if bad:
        return 1
    checked = sum(1 for p in pins.values() if lay.own is None or p.get("package") == lay.own)
    print(f"checked {checked} pins and {', '.join(path for (_, path), _ in generated_modules)}")
    return 0


# Coverage gate -------------------------------------------------------------------

TEST_ID_RE = re.compile(r"\[([A-Z]{3}-\d{4})\]")
# `lc` units stay in the ledger, so tests may still cite them, but no claim
# needs them covered: lowercase forms keep their ordinary meaning (G117, B1).
GATED_KINDS = {"kw", "cddl", "block"}


def lift_moved(moves: list[dict], path: str) -> str:
    """Where the lift map's first matching `[[move]]` puts `path` (tools/lint/xpkg.py's `moved`)."""
    for m in moves:
        source, target = m["from"], m["to"]
        if source.endswith("/") and path.startswith(source):
            return target + path[len(source) :]
        if path == source:
            return target
    return path


def package_tests(lay: Layout) -> dict[str, list[Path]]:
    """Each package's test files: the `.nim` files under its test tree, where a file the lift map moves
    into another package's test tree counts as that package's (and for none, if that package is not seen)."""
    moves = load_toml(lay.lift_map).get("move", []) if lay.lift_map and lay.lift_map.exists() else []
    trees = sorted(((lay.shown(p, "tests"), p) for p in lay.packages), key=lambda t: -len(t[0]))
    out: dict[str, list[Path]] = {package: [] for package in lay.packages}
    for package in lay.packages:
        for test in visible(lay.tests(package).rglob("*.nim")):
            dest = lift_moved(moves, lay.shown(package, "tests", test.relative_to(lay.tests(package)).as_posix()))
            home = next((p for t, p in trees if dest.startswith(t + "/")), package)
            out[home].append(test)
    return out


STATUS_RE = re.compile(r"claimed|deferred:tier-(?:[1-5]|4b)|informative|out-of-scope:.+")


def package_claims(lay: Layout, prefix: str) -> list[tuple[str, dict]]:
    """(package, claims) for each package with a claims file for the spec."""
    out = []
    for package in lay.packages:
        path = lay.conformance(package) / "claims" / f"{prefix}.toml"
        if path.exists():
            out.append((package, tomllib.loads(path.read_text(encoding="utf-8"))))
    return out


def owner_of(pclaims: list[tuple[str, dict]], unit) -> str | None:
    """The package that claims the unit; the owner lint makes it at most one."""
    return next((package for package, claims in pclaims if unit_status(claims, unit) == "claimed"), None)


def package_evidence(lay: Layout) -> tuple[dict[str, set[str]], dict[str, dict[str, str]]]:
    """Per package, the units its own tests cite or its own inspection files cover (restructure-in-place
    §3.8: evidence must be the owner's, from R9); and per unit, the package and file of each inspection.
    Each package's evidence is read from its own root alone."""
    evidence: dict[str, set[str]] = {package: set() for package in lay.packages}
    inspected: dict[str, dict[str, str]] = {}
    tests_of = package_tests(lay)
    for package in lay.packages:
        for test in tests_of[package]:
            evidence[package].update(TEST_ID_RE.findall(test.read_text(encoding="utf-8")))
        for extra in sorted(visible((lay.conformance(package) / "inspection").glob("*.toml"))):
            for item in load_toml(extra).get("item", []):
                evidence[package].update(item.get("ids", []))
                for i in item.get("ids", []):
                    inspected.setdefault(i, {}).setdefault(package, lay.shown(package, "conformance", "inspection", extra.name))
    return evidence, inspected


def section_status(claims: dict, section: str) -> str:
    """Longest matching section key wins; falls back to `default`."""
    best, status = -1, claims.get("default", "unclaimed")
    for key, value in claims.get("sections", {}).items():
        if within(section, key) and len(key) > best:
            best, status = len(key), value
    return status


def unit_status(claims: dict, unit) -> str:
    """A `[units]` entry for the unit's id overrides its section's status."""
    return claims.get("units", {}).get(unit.id) or section_status(claims, unit.section)


def ledger_owner(lay: Layout, prefix: str) -> str | None:
    """[G674] The package whose conformance/ holds the spec's ledger; for a ledger seen only through the
    SDK's extract, core, whose ledger it is (G671)."""
    for package in lay.packages:
        if (lay.conformance(package) / "requirements" / f"{prefix}.jsonl").exists():
            return package
    if any((lay.conformance(p) / EXTRACT_DIR / f"{prefix}.jsonl").exists() for p in lay.packages):
        return "core"
    return None


def status_across(pclaims: list[tuple[str, dict]], unit, holder: str | None = None) -> str:
    """The unit's status over the packages' claims: `claimed` if one of them claims it; else the status in
    the file of the ledger's owner, `holder`, which alone holds an unclaimed unit's status (G674); else, with
    the owner's file unseen, the first file's."""
    found = [(package, unit_status(claims, unit)) for package, claims in pclaims]
    if any(status == "claimed" for _, status in found):
        return "claimed"
    return next((status for package, status in found if package == holder), found[0][1])


def statuses(claims: dict):
    """(key, status) for the default, each section and each unit entry."""
    yield "default", claims.get("default", "")
    for key, value in claims.get("sections", {}).items():
        yield key, value
    for key, value in claims.get("units", {}).items():
        yield key, value


# [DECISIONS G672] Units every package must test for its own names, whichever package claims them:
# BCP-0104 (no identifier with the reserved prefix) is claimed by the SDK, the lowest package, and its
# claim speaks only for the SDK's names (stepW2-X-plan §4.2; planning, re-check §1). The list is data in
# the SDK's conformance/, which every package's run sees (its own, or through --sdk-root), so no package
# can drop its own case with its own entry. Each package's gate requires a runnable case of each listed
# unit in its own tree, and the implementation gate requires them in all three.
EVERY_PACKAGE = Path("every-package.toml")


def every_package_units(lay: Layout) -> tuple[list[str], list[str]]:
    """The SDK's list of units every package tests (G672), and the list's own findings: its shape, and
    each entry a live unit of a ledger (or the SDK's extract) this run sees."""
    path = lay.conformance("sdk") / EVERY_PACKAGE
    where = lay.shown("sdk", "conformance", EVERY_PACKAGE)
    if not path.exists():
        return [], [f"{where} is missing: it lists the units every package tests for its own names (G672)"]
    data = load_toml(path)
    units = data.get("units")
    if set(data) != {"units"} or not isinstance(units, list) or not all(isinstance(u, str) for u in units):
        return [], [f"{where}: it holds one key, `units`, a list of unit ids"]
    findings = []
    for uid in units:
        _, ledger = load_ledger(ledger_path(lay, uid[:3]))
        if uid not in {u.id for u in ledger if not u.retired}:
            findings.append(f"{where}: {uid} is not a live unit of a ledger this run sees")
    return units, findings


def every_package_findings(lay: Layout, packages: list[str]) -> list[str]:
    """Each of `packages` has a test that can run (`real_tests`) citing each unit of the SDK's
    every-package list."""
    units, findings = every_package_units(lay)
    for package in packages:
        cited = {uid for _, name in real_tests(lay, [package]) for uid in TEST_ID_RE.findall(name)}
        for uid in units:
            if uid not in cited:
                findings.append(f"{uid}: no test that can run cites it in {package}'s tree ({lay.shown(package, 'tests')}); every package checks its own names")
    return findings


def view_prefixes(lay: Layout, package: str) -> set[str]:
    """The specs whose units `package`'s tests and inspection items may name (G670): those whose ledger
    is in its own tree or an upstream's, and for the SDK those of its extract of core's ledgers."""
    out: set[str] = set()
    for p in (package, *UPSTREAMS[package]):
        if p in lay.dirs:
            for d in ("requirements", EXTRACT_DIR.name):
                out |= {f.stem for f in visible((lay.conformance(p) / d).glob("*.jsonl"))}
    return out


def gate_failures(lay: Layout, checked: list[str], closed_tiers, show: int) -> int:
    """The gate over the claims of `checked`, reading every package the layout sees: each live unit one of
    them claims is referenced by a test or an inspection item in its own tree (evidence must be the
    owner's, from R9); an inspected unit is claimed by the package whose file inspects it; no status
    defers to a closed tier. Prints what it finds; returns the count."""
    evidence, inspected = package_evidence(lay)
    # [G461] A unit on the pending list is counted apart, not as untested; `owners` checks the list.
    pending, _ = owner_pending(lay, evidence)
    failures = 0
    for extra in inspection_files(lay, checked):
        for item in load_toml(extra).get("item", []):
            if not str(item.get("reason", "")).strip():
                print(f"{extra.name}: inspection item {item.get('ids')} has no reason")
                failures += 1
    # Every package's ledgers, and the SDK's extract, follow one spec revision: `SpecRevision` is derived
    # from them, and a package and its upstreams name the same one.
    revs = {ledger_rev(f) for f in ledger_files(lay) + extract_files(lay)}
    if len(revs) > 1:
        print(f"the ledgers name {len(revs)} spec revisions: {sorted(revs)}")
        failures += 1
    closed = {f"deferred:tier-{t}" for t in closed_tiers}
    live_ids: set[str] = set()
    through_extract: set[str] = set()
    for fname, prefix in SPECS.items():
        pclaims = package_claims(lay, prefix)
        mine = [(package, claims) for package, claims in pclaims if package in checked]
        path = ledger_path(lay, prefix)
        _, units = load_ledger(path)
        live_ids.update(u.id for u in units if not u.retired)
        from_extract = path.parent.name == EXTRACT_DIR.name
        if from_extract:
            through_extract.add(prefix)
        holds = [p for p in checked if (lay.conformance(p) / "requirements" / f"{prefix}.jsonl").exists()]
        if not mine and len(checked) == 1 and not holds:
            continue  # neither this package's ledger nor its claim
        claim_sets = [claims for _, claims in mine]
        holder = ledger_owner(lay, prefix)
        bad_status = [
            s
            for claims in claim_sets
            for s in [claims.get("default", "")]
            + list(claims.get("sections", {}).values())
            + list(claims.get("units", {}).values())
            if not STATUS_RE.fullmatch(s)
        ]
        if not claim_sets or not all(claim_sets) or bad_status:
            print(f"{prefix}: missing claims file or invalid status {bad_status}")
            failures += 1
            claim_sets = claim_sets or [{}]
            mine = mine or [("", {})]
        # [W1] A closed tier has nothing deferred to it.
        for claims in claim_sets:
            for key, value in statuses(claims):
                if value in closed:
                    print(f"{prefix}: {key} is {value}, a closed tier")
                    failures += 1
        if not units:
            fix = "the SDK's extract holds no unit; run `spectrace extract --write`" if from_extract else "empty ledger; run `spectrace sync`"
            print(f"{prefix}: {fix}")
            failures += 1
        live = [u for u in units if not u.retired and u.kind in GATED_KINDS]
        gated_ids = {u.id for u in live}
        # [G671] Whose `[units]` names this run checks: its own packages'; and for a ledger one of them
        # holds, every claims file it sees for that ledger, so the owner checks the names another
        # package's run cannot judge alone. Through the SDK's extract, which holds the units the SDK
        # claims or cites, a name with no line is left to the gates that see core's ledger, unless the
        # SDK claims it: a claim with no line (a mistyped id) fails in the SDK's own gate.
        extract_ids = {u.id for u in units} if from_extract else set()
        for package, claims in pclaims if holds else mine:
            for uid, st in sorted(claims.get("units", {}).items()):
                if uid in gated_ids:
                    continue
                if from_extract and uid not in extract_ids:
                    if st == "claimed":
                        print(f"{prefix}: {package}'s [units] claims {uid}, for which the SDK's extract has no line: a mistyped id, or run `spectrace extract --write` from core")
                        failures += 1
                    continue
                print(f"{prefix}: {package}'s [units] names {uid}, which is not a live gated requirement")
                failures += 1
        by_status: dict[str, int] = {}
        by_label: dict[str, int] = {}
        for u in live:
            full = status_across(mine, u, holder)
            st = full.split(":")[0]
            by_status[st] = by_status.get(st, 0) + 1
            if st == "deferred":
                by_label[full] = by_label.get(full, 0) + 1
            # [W1] Inspection stands for a test, so it covers claimed units only, and only in the
            # inspecting package's own tree.
            owner = owner_of(pclaims, u)
            for package, where in sorted(inspected.get(u.id, {}).items()):
                if package in checked and owner != package:
                    claimed_by = f"claimed by {owner}" if owner else f"not claimed ({full})"
                    print(f"{prefix}: {u.id} is inspected ({where}) but {claimed_by}")
                    failures += 1
        owned = [(u, owner_of(pclaims, u)) for u in live]
        claimed = [(u, owner) for u, owner in owned if owner in checked]
        missing = [(u, owner) for u, owner in claimed if u.id not in evidence[owner]]
        waiting = [(u, owner) for u, owner in missing if owner == "core" and u.id in pending]
        missing = [m for m in missing if m not in waiting]
        summary = ", ".join(f"{v} {k}" for k, v in sorted(by_status.items()))
        later = f", {len(waiting)} pending in {OWNER_PENDING}" if waiting else ""
        print(f"{prefix}: {len(claimed) - len(missing) - len(waiting)}/{len(claimed)} claimed units tested{later} ({summary})")
        if len(mine) > 1:
            print("  " + ", ".join(f"{package} {sum(o == package for _, o in claimed)}" for package, _ in mine))
        if by_label:
            print("  " + ", ".join(f"{k} {v}" for k, v in sorted(by_label.items())))
        for u, owner in missing[:show]:
            elsewhere = [p for p in lay.packages if p != owner and u.id in evidence[p]]
            note = f"; evidence only in {', '.join(elsewhere)}'s tree" if elsewhere else ""
            print(f"  untested {u.id} ({u.section} l.{u.line}, claimed by {owner}{note}): {u.text[:100]!r}")
        failures += len(missing)
    # [G670] A package's tags name units of the specs in its view: its own ledgers, its upstreams', and
    # for the SDK its extract of core's. A tag beyond that has no ledger to be judged against in the
    # package's own run, so it fails there and in every run that sees the package.
    in_view: set[str] = set()
    for package in checked:
        view = view_prefixes(lay, package)
        for i in sorted(evidence[package]):
            if i[:3] in PREFIX_FILE and i[:3] not in view:
                print(f"{package}'s tree cites {i}, but {i[:3]} is out of its view (its ledgers, its upstreams' and its extract): a package tags only units it can be judged on")
                failures += 1
            else:
                in_view.add(i)
    stale = sorted(i for i in in_view if i[:3] in PREFIX_FILE and i not in live_ids)
    for i in stale:
        if i[:3] in through_extract:
            print(f"a test cites {i}, which the SDK's extract of core's ledger lacks or retires: run `spectrace extract --write`")
        else:
            print(f"a test references unknown or retired requirement {i}")
    return failures + len(stale)


def implementation_failures(lay: Layout, closed_tiers, show: int) -> int:
    """[DECISIONS G672] The implementation gate, in the daemon, the top package (stepW2-X-plan §4 X0.7):
    over all three packages' trees, each read from its own root, every claimed unit has its owner's
    evidence (each package's gate rules for its claims), the owners and pending rules hold in full, every
    tree's tags name live units, the SDK's extract matches core's ledgers, and each of the three trees has
    a runnable [BCP-0104] case: the SDK's claim speaks only for the SDK's names."""
    failures = gate_failures(lay, lay.packages, closed_tiers, show)
    rest = owner_findings(lay) + extract_findings(lay) + every_package_findings(lay, lay.packages)
    for f in rest:
        print(f)
    total = failures + len(rest)
    print(f"implementation: {', '.join(lay.packages)}: {total} findings")
    return total


def cmd_implementation(args) -> int:
    lay = layout_of(args)
    if lay.own not in (None, "daemon"):
        raise UsageError("the implementation gate is the daemon's: --package daemon with --sdk-root and --core-root, or the monorepo")
    return 1 if implementation_failures(lay, args.closed_tier, args.show) else 0


def package_gate(lay: Layout, closed_tiers=(), show: int = 20) -> int:
    """`gate`'s failures. With a package, its own gate over what it sees (G670): its claims and evidence,
    its own `[BCP-0104]` case, and for core the SDK's extract. In the monorepo's mode, the implementation
    gate, which covers every package's claims."""
    if lay.own is None:
        return implementation_failures(lay, closed_tiers, show)
    failures = gate_failures(lay, lay.checked, closed_tiers, show)
    extra = every_package_findings(lay, [lay.own])
    if lay.own == "core":
        extra += extract_findings(lay)
    for f in extra:
        print(f)
    return failures + len(extra)


def cmd_gate(args) -> int:
    if args.self_test:
        return gate_self_test()
    return 1 if package_gate(layout_of(args), args.closed_tier, args.show) else 0


def gate_self_test() -> int:
    """The gates across roots on planted three-package trees, each package in its own root (G670-G673)."""
    import tempfile
    from argparse import Namespace

    # One spec text per spec, so the SDK's extract can be held against it.
    texts = {
        "spec-module-runtime.md": "## 1. One\n\nThe Runtime MUST do one.\n\n## 2. Two\n\nThe Runtime MUST do two.\n\nThe Runtime MUST do three.\n",
        "spec-module-system-bcp.md": "## 5. Five\n\n### 5.4 Deployment\n\nA deployment MUST say so.\n\n### 5.5 Names\n\nA name MUST NOT start with logos.\n",
        "spec-module-interface.md": "## 1. One\n\nAn interface MUST do one.\n\nAn interface MUST do two.\n",
    }

    def unit(uid: str, section: str, heading: str, text: str, retired: bool = False) -> Unit:
        return Unit("kw", section, heading, 1, text, id=uid, retired=retired).finish()

    ledgers = {
        "core": {
            "RUN": ("spec-module-runtime.md", [
                unit("RUN-0001", "§1", "1. One", "The Runtime MUST do one."),
                unit("RUN-0002", "§2", "2. Two", "The Runtime MUST do two."),
                unit("RUN-0003", "§2", "2. Two", "The Runtime MUST do three."),
                unit("RUN-0004", "§2", "2. Two", "The Runtime MUST do four.", retired=True),
            ]),
            "BCP": ("spec-module-system-bcp.md", [
                unit("BCP-0001", "§5.4", "5.4 Deployment", "A deployment MUST say so."),
                unit("BCP-0104", "§5.5", "5.5 Names", "A name MUST NOT start with logos."),
            ]),
        },
        "sdk": {
            "IFC": ("spec-module-interface.md", [
                unit("IFC-0001", "§1", "1. One", "An interface MUST do one."),
                unit("IFC-0002", "§1", "1. One", "An interface MUST do two."),
            ]),
        },
    }
    # Who claims what: core RUN-0001; the SDK IFC, RUN-0002 and BCP-0104; the daemon RUN-0003 and BCP-0001.
    # The ledger owner's file names each claimant; another package's file holds its claims and its pointer
    # to the owner (G674).
    claims = {
        "core": {
            "RUN": 'default = "claimed"\n[units]\n"RUN-0002" = "out-of-scope:sdk"\n"RUN-0003" = "out-of-scope:daemon"\n',
            "BCP": 'default = "claimed"\n[units]\n"BCP-0104" = "out-of-scope:sdk"\n"BCP-0001" = "out-of-scope:daemon"\n',
            "IFC": 'default = "out-of-scope:sdk"\n',
        },
        "sdk": {
            "IFC": 'default = "claimed"\n',
            "RUN": 'default = "out-of-scope:core"\n[units]\n"RUN-0002" = "claimed"\n',
            "BCP": 'default = "out-of-scope:core"\n[units]\n"BCP-0104" = "claimed"\n',
        },
        "daemon": {
            "RUN": 'default = "out-of-scope:core"\n[units]\n"RUN-0003" = "claimed"\n',
            "BCP": 'default = "out-of-scope:core"\n[units]\n"BCP-0001" = "claimed"\n',
        },
    }
    tests = {
        "core": 'test "[RUN-0001] [BCP-0104] core":\n  check true\n',
        "sdk": 'test "[IFC-0001] [IFC-0002] [RUN-0002] [BCP-0104] sdk":\n  check true\n',
        "daemon": 'test "[RUN-0003] [BCP-0001] [BCP-0104] daemon":\n  check true\n',
    }
    deployment = (
        "# Deployment\n\n## Items\n\n"
        "| Item | BCP | Part | Verdict | Changes in | Answer | Section | Units |\n|---|---|---|---|---|---|---|---|\n"
        "| 1 | §5.4 | say | Supported | — | it does | [Items](#items) | BCP-0001 |\n\n"
        "| Spec | Line | Duty | Answer | Units |\n|---|---|---|---|---|\n\n"
        "```json deployment-facts\n{}\n```\n"
    )

    def plant(tmp: Path, monorepo: bool = False, change=None) -> dict[str, Path]:
        """The clean tree, each package in its own root (or the monorepo's layout); `change(roots)` then
        plants the case's violation."""
        roots = {p: tmp / (MONOREPO_DIRS[p] if monorepo else Path(p.upper())) for p in PACKAGE_ORDER}
        for package, root in roots.items():
            (root / "tests").mkdir(parents=True, exist_ok=True)
            (root / "tests" / f"test_{package}.nim").write_text(tests[package], encoding="utf-8")
            for prefix, text in claims[package].items():
                (root / "conformance" / "claims").mkdir(parents=True, exist_ok=True)
                (root / "conformance" / "claims" / f"{prefix}.toml").write_text(text, encoding="utf-8")
            for prefix, (fname, units) in ledgers.get(package, {}).items():
                save_ledger(root / "conformance" / "requirements" / f"{prefix}.jsonl", fname, "r", 9, units)
        # The other specs: a heading each, informative to core, as the gate over every package wants a
        # ledger and a claims file for every spec.
        for fname, prefix in SPECS.items():
            if prefix not in ("RUN", "BCP", "IFC"):
                save_ledger(roots["core"] / "conformance" / "requirements" / f"{prefix}.jsonl", fname, "r", 2,
                            [Unit("heading", "§1", "1. One", 1, "1. One", id=f"{prefix}-0001").finish()])
                (roots["core"] / "conformance" / "claims" / f"{prefix}.toml").write_text('default = "informative"\n', encoding="utf-8")
        (roots["core"] / OWNER_PENDING).write_text("maximum = 0\n", encoding="utf-8")
        (roots["sdk"] / "conformance" / EVERY_PACKAGE).write_text('units = ["BCP-0104"]\n', encoding="utf-8")
        (roots["daemon"] / "docs").mkdir()
        (roots["daemon"] / DEPLOY_DOC).write_text(deployment, encoding="utf-8")
        with contextlib.redirect_stdout(io.StringIO()):
            extract_findings(at(roots, "core"), write=True)
        (tmp / "specs").mkdir()
        for fname, text in texts.items():
            (tmp / "specs" / fname).write_text(text, encoding="utf-8")
        if change:
            change(roots)
        return roots

    def at(roots: dict[str, Path], own: str | None) -> Layout:
        """The layout of `own`'s run (the monorepo's when None), from the planted roots."""
        if own is None:
            base = roots["core"]
            return Layout(base, {p: roots[p].relative_to(base) for p in PACKAGE_ORDER}, base / "spec", None)
        seen = {own, *UPSTREAMS[own]}
        return Layout(Path("."), {p: roots[p] for p in PACKAGE_ORDER if p in seen}, roots[own] / "spec", None, own)

    def edit(path: Path, old: str, new: str) -> None:
        text = path.read_text(encoding="utf-8")
        assert old in text, (path, old)
        path.write_text(text.replace(old, new), encoding="utf-8")

    def fails(run, own: str | None, change=None, monorepo: bool = False) -> bool:
        """Whether `run` finds something in `own`'s run over the planted tree."""
        with tempfile.TemporaryDirectory() as d, contextlib.redirect_stdout(io.StringIO()):
            roots = plant(Path(d), monorepo, change)
            return bool(run(at(roots, own), Path(d) / "specs"))

    gate = lambda lay, specs: package_gate(lay)  # noqa: E731
    owners = lambda lay, specs: owner_findings(lay)  # noqa: E731
    lift = lambda lay, specs: owner_findings(lay, lift=True)  # noqa: E731
    impl = lambda lay, specs: implementation_failures(lay, (), 20)  # noqa: E731
    deploy = lambda lay, specs: deploydoc_failures(lay)  # noqa: E731
    extracts = lambda lay, specs: extract_findings(lay)  # noqa: E731
    text_check = lambda lay, specs: extract_text_findings(lay, specs)  # noqa: E731

    def usage(**given) -> bool:
        """Whether a command line with these options is refused."""
        args = Namespace(root=".", package=None, sdk_root=None, core_root=None, spec_dir=None, lift_map=None)
        for k, v in given.items():
            setattr(args, k, v)
        try:
            layout_of(args)
        except UsageError:
            return True
        return False

    def sdk_extract(prefix: str):
        return lambda roots: roots["sdk"] / "conformance" / EXTRACT_DIR / f"{prefix}.jsonl"

    run_extract = sdk_extract("RUN")
    entry = 'maximum = 1\n[[pending]]\nunit = "RUN-0001"\nevidence = "daemon/tests/test_daemon.nim"\nsuite = "tests/test_soon.nim"\nstep = "x"\n'

    def pending_on_daemon(roots, tagged: bool = True, coming: bool = True) -> None:
        """RUN-0001 core's, its only evidence a daemon test, on the pending list; `coming` plants the core
        suite its entry names."""
        edit(roots["core"] / "tests" / "test_core.nim", "[RUN-0001] ", "")
        if tagged:
            edit(roots["daemon"] / "tests" / "test_daemon.nim", "[RUN-0003]", "[RUN-0003] [RUN-0001]")
        if coming:
            (roots["core"] / "tests" / "test_soon.nim").write_text("discard\n", encoding="utf-8")
        (roots["core"] / OWNER_PENDING).write_text(entry, encoding="utf-8")

    def everywhere(name: str, own: str, change, run=None) -> list[tuple[str, bool, bool]]:
        """A planted defect `own`'s run catches, which the implementation gate catches too: the package
        gates and the implementation gate are written apart, so each such case is held against both
        (Fable's review of the plan, change 7). What only the implementation gate sees is then exactly
        the rules across packages."""
        return [
            (f"{name}: {own}'s {'gate' if run is None else 'run'}", fails(run or gate, own, change), True),
            (f"{name}: the implementation gate", fails(impl, "daemon", change), True),
        ]

    run_ledger = lambda r: r["core"] / "conformance" / "requirements" / "RUN.jsonl"  # noqa: E731
    extra_line = lambda r: edit(run_extract(r), '"extract": "core"}\n', '"extract": "core"}\n' + run_ledger(r).read_text(encoding="utf-8").splitlines()[1] + "\n")  # noqa: E731
    no_lines = lambda r: run_extract(r).write_text(run_extract(r).read_text(encoding="utf-8").splitlines()[0] + "\n", encoding="utf-8")  # noqa: E731
    core_ifc = lambda r: (  # noqa: E731
        edit(r["core"] / "conformance" / "claims" / "IFC.toml", "\n", '\n[units]\n"IFC-0002" = "claimed"\n'),
        edit(r["sdk"] / "conformance" / "claims" / "IFC.toml", "\n", '\n[units]\n"IFC-0002" = "out-of-scope:core"\n'))
    core_rev = lambda r: [edit(r["core"] / "conformance" / "requirements" / f"{x}.jsonl", '"rev": "r"', '"rev": "q"') for x in ("RUN", "BCP")]  # noqa: E731
    two_claimants = lambda r: edit(r["core"] / "conformance" / "claims" / "RUN.toml", '"RUN-0002" = "out-of-scope:sdk"', '"RUN-0002" = "claimed"')  # noqa: E731
    daemon_claims_two = lambda r: (  # noqa: E731
        edit(r["daemon"] / "conformance" / "claims" / "RUN.toml", '"RUN-0003" = "claimed"\n', '"RUN-0003" = "claimed"\n"RUN-0002" = "claimed"\n'),
        edit(r["daemon"] / "tests" / "test_daemon.nim", "[RUN-0003]", "[RUN-0003] [RUN-0002]"))
    unbacked = lambda r: (  # noqa: E731
        edit(r["core"] / "conformance" / "claims" / "RUN.toml", '"RUN-0002" = "out-of-scope:sdk"', '"RUN-0002" = "out-of-scope:sdk"\n"RUN-0001" = "out-of-scope:sdk"'),
        edit(r["core"] / "tests" / "test_core.nim", "[RUN-0001] ", ""))
    sdk_names = lambda line: lambda r: edit(r["sdk"] / "conformance" / "claims" / "RUN.toml", '"RUN-0002" = "claimed"\n', '"RUN-0002" = "claimed"\n' + line + "\n")  # noqa: E731
    listed = lambda body: lambda r: (r["sdk"] / "conformance" / EVERY_PACKAGE).write_text(body, encoding="utf-8")  # noqa: E731

    cases = [
        # The command line (G670).
        ("core without --sdk-root is refused", usage(package="core"), True),
        ("the daemon without --core-root is refused", usage(package="daemon", sdk_root="s"), True),
        ("the SDK with --core-root is refused", usage(package="sdk", core_root="c"), True),
        ("an upstream root without --package is refused", usage(sdk_root="s"), True),
        ("core with --sdk-root is taken", usage(package="core", sdk_root="s"), False),
        # The clean tree.
        ("the SDK's gate, alone", fails(gate, "sdk"), False),
        ("core's gate", fails(gate, "core"), False),
        ("the daemon's gate", fails(gate, "daemon"), False),
        ("the implementation gate", fails(impl, "daemon"), False),
        ("the monorepo's gate, in its layout", fails(gate, None, monorepo=True), False),
        ("the SDK's owners", fails(owners, "sdk"), False),
        ("core's owners", fails(owners, "core"), False),
        ("the daemon's owners", fails(owners, "daemon"), False),
        ("deploydoc reads BCP from core's root", fails(deploy, "daemon"), False),
        ("the extract against core's ledger", fails(extracts, "core"), False),
        ("the extract against the spec text", fails(text_check, "sdk"), False),
        # The SDK's extract (G671).
        *everywhere("an extra line", "core", extra_line),
        ("an extra line: the SDK's gate alone does not see it", fails(gate, "sdk", extra_line), False),
        *everywhere("a claimed line missing", "core", no_lines),
        *everywhere("a claimed line missing, through the SDK's tag", "sdk", no_lines),
        *everywhere("a changed line", "core", lambda r: edit(run_extract(r), '"line": 1', '"line": 2')),
        *everywhere("another revision in the extract", "core", lambda r: edit(run_extract(r), '"rev": "r"', '"rev": "q"')),
        *everywhere("another revision in the extract", "sdk", lambda r: edit(run_extract(r), '"rev": "r"', '"rev": "q"')),
        ("a line gone from the spec text: the SDK's check", fails(text_check, "sdk", lambda r: edit(r["core"].parent / "specs" / "spec-module-runtime.md", "MUST do two", "MUST do 2")), True),
        *everywhere("a line's text edited, its fingerprint kept", "sdk", lambda r: edit(run_extract(r), '"text": "The Runtime MUST do two."', '"text": "The Runtime MUST do 2."'), run=text_check),
        *everywhere("no extract file", "core", lambda r: run_extract(r).unlink()),
        *everywhere("the SDK claims a unit its extract has no line for (a mistyped id)", "sdk", sdk_names('"RUN-0009" = "claimed"')),
        ("a status-only name the extract has no line for: the SDK's gate leaves it", fails(gate, "sdk", sdk_names('"RUN-0001" = "out-of-scope:core"')), False),
        ("a status-only name the extract has no line for: core's gate checks it", fails(gate, "core", sdk_names('"RUN-0001" = "out-of-scope:core"')), False),
        ("a status-only unknown name: the SDK's gate leaves it", fails(gate, "sdk", sdk_names('"RUN-0009" = "out-of-scope:core"')), False),
        *everywhere("a status-only unknown name in the SDK's file, checked by the ledger's owner", "core", sdk_names('"RUN-0009" = "out-of-scope:core"')),
        # The gate per package.
        *everywhere("the SDK claims a unit no SDK test cites", "sdk", lambda r: edit(r["sdk"] / "tests" / "test_sdk.nim", "[IFC-0002] ", "")),
        ("core claims an IFC unit, tested in core", fails(gate, "core", lambda r: (
            core_ifc(r), edit(r["core"] / "tests" / "test_core.nim", "[RUN-0001]", "[RUN-0001] [IFC-0002]"))), False),
        *everywhere("core claims an IFC unit, tested only in the SDK", "core", core_ifc),
        *everywhere("the daemon's unit evidenced only in core's tree", "daemon", lambda r: (
            edit(r["daemon"] / "tests" / "test_daemon.nim", "[BCP-0001] ", ""),
            edit(r["core"] / "tests" / "test_core.nim", "[RUN-0001]", "[RUN-0001] [BCP-0001]"))),
        *everywhere("core inspects a unit the daemon claims", "core", lambda r: (
            (r["core"] / "conformance" / "inspection").mkdir(),
            (r["core"] / "conformance" / "inspection" / "RUN.toml").write_text('[[item]]\nids = ["RUN-0003"]\nreason = "read"\n', encoding="utf-8"))),
        *everywhere("a core test tags a retired unit", "core", lambda r: edit(r["core"] / "tests" / "test_core.nim", "[RUN-0001]", "[RUN-0001] [RUN-0004]")),
        *everywhere("an SDK test tags a unit of a spec out of its view", "sdk", lambda r: edit(r["sdk"] / "tests" / "test_sdk.nim", "[IFC-0001]", "[IFC-0001] [TRN-0001]")),
        ("a core test tags a unit of a spec in its view", fails(gate, "core", lambda r: edit(r["core"] / "tests" / "test_core.nim", "[RUN-0001]", "[RUN-0001] [IFC-0001]")), False),
        *everywhere("core's ledgers at another revision than the SDK's", "core", core_rev),
        ("core's ledgers at another revision: the SDK's gate alone does not see it", fails(gate, "sdk", core_rev), False),
        # The units every package tests (G672).
        *everywhere("core's [BCP-0104] case missing", "core", lambda r: edit(r["core"] / "tests" / "test_core.nim", "[BCP-0104] ", "")),
        ("core's [BCP-0104] case missing: the SDK's claim passes", fails(gate, "sdk", lambda r: edit(r["core"] / "tests" / "test_core.nim", "[BCP-0104] ", "")), False),
        *everywhere("the daemon's [BCP-0104] case only skips", "daemon", lambda r: (
            edit(r["daemon"] / "tests" / "test_daemon.nim", "[BCP-0104] ", ""),
            (r["daemon"] / "tests" / "test_daemon_names.nim").write_text('test "[BCP-0104] d":\n  skip()\n', encoding="utf-8"))),
        *everywhere("the SDK's [BCP-0104] case under `when false`", "sdk", lambda r: (
            edit(r["sdk"] / "tests" / "test_sdk.nim", "[BCP-0104] ", ""),
            (r["sdk"] / "tests" / "test_sdk_names.nim").write_text('when false:\n  test "[BCP-0104] s":\n    check true\n', encoding="utf-8"))),
        *everywhere("a unit added to the list, not tested in core", "core", listed('units = ["BCP-0104", "BCP-0001"]\n')),
        ("a unit added to the list, tested in core: core's gate", fails(gate, "core", lambda r: (
            listed('units = ["BCP-0104", "BCP-0001"]\n')(r), edit(r["core"] / "tests" / "test_core.nim", "[RUN-0001]", "[RUN-0001] [BCP-0001]"))), False),
        *everywhere("the list names a retired unit", "core", listed('units = ["BCP-0104", "RUN-0004"]\n')),
        *everywhere("the list is gone", "core", lambda r: (r["sdk"] / "conformance" / EVERY_PACKAGE).unlink()),
        *everywhere("the list has another key", "sdk", listed('units = ["BCP-0104"]\nskip = ["core"]\n')),
        # The owners rules across roots (X0.4, X0.5).
        *everywhere("two claimants across roots", "core", two_claimants, run=owners),
        ("two claimants across roots: the SDK's owners alone do not see it", fails(owners, "sdk", two_claimants), False),
        # [G674] Another package's file holds its claims and its pointer to the ledger's owner; the owner's
        # file names the claimant. A double claim across the SDK and the daemon fails in the run that sees
        # both sides of it (Fable's review §8).
        *everywhere("the SDK's file names the daemon for a unit the daemon claims", "sdk", sdk_names('"RUN-0003" = "out-of-scope:daemon"'), run=owners),
        *everywhere("the SDK's default for core's ledger is not its pointer to core", "sdk", lambda r: edit(
            r["sdk"] / "conformance" / "claims" / "RUN.toml", 'default = "out-of-scope:core"', 'default = "deferred:tier-5"'), run=owners),
        *everywhere("core's file names the daemon for a unit the SDK claims, the daemon too", "core", lambda r: (
            edit(r["core"] / "conformance" / "claims" / "RUN.toml", '"RUN-0002" = "out-of-scope:sdk"', '"RUN-0002" = "out-of-scope:daemon"'),
            daemon_claims_two(r)), run=owners),
        ("core's file names the SDK, the daemon claims it too: core's owners cannot see it", fails(owners, "core", daemon_claims_two), False),
        *everywhere("core's file names the SDK, the daemon claims it too", "daemon", daemon_claims_two, run=owners),
        ("core's file gives a unit to the SDK, which does not claim it: the SDK's owners cannot see it", fails(owners, "sdk", unbacked), False),
        *everywhere("core's file gives a unit to the SDK, which does not claim it", "core", unbacked, run=owners),
        *everywhere("a ledger in two roots", "core", lambda r: save_ledger(r["sdk"] / "conformance" / "requirements" / "RUN.jsonl", "x", "r", 9, []), run=owners),
        # The pending list per package (G461).
        ("a pending unit: core's gate, without the daemon's tree", fails(gate, "core", pending_on_daemon), False),
        ("a pending unit: the implementation gate", fails(impl, "daemon", pending_on_daemon), False),
        # [G677] The core suite to come names a file.
        *everywhere("a pending unit whose suite to come names no file", "core", lambda r: pending_on_daemon(r, coming=False), run=owners),
        ("a pending unit whose daemon suite lost its tag: core's gate cannot see it", fails(gate, "core", lambda r: pending_on_daemon(r, tagged=False)), False),
        ("a pending unit whose daemon suite lost its tag: the implementation gate", fails(impl, "daemon", lambda r: pending_on_daemon(r, tagged=False)), True),
        *everywhere("an entry above maximum 0", "core", lambda r: (pending_on_daemon(r), edit(r["core"] / OWNER_PENDING, "maximum = 1", "maximum = 0")), run=owners),
        ("an entry left at the lift: core's owners", fails(lift, "core", pending_on_daemon), True),
        ("the list empty at the lift: core's owners", fails(lift, "core"), False),
        # deploydoc in the daemon (G673).
        ("deploydoc: the daemon's unit with no daemon evidence", fails(deploy, "daemon", lambda r: edit(r["daemon"] / "tests" / "test_daemon.nim", "[BCP-0001] ", "")), True),
    ]
    failed = [name for name, got, want in cases if got != want]
    for name in failed:
        print(f"gate self-test: {name} went wrong")
    if not failed:
        print(f"gate self-test: {len(cases)} cases, {sum(c[2] for c in cases)} planted violations caught")
    return 1 if failed else 0


# One owner per unit ------------------------------------------------------------------


# [G461] Units core claims and implements whose only evidence is still in the daemon's tree, each waiting
# for a core suite (planning's ruling (B) of 2026-11-27, with Fable's conditions).
OWNER_PENDING = Path("conformance") / "owners-pending.toml"
PENDING_KEYS = {"unit", "evidence", "cases", "suite", "step", "note"}


def owner_pending(lay: Layout, evidence: dict[str, set[str]], lift: bool = False) -> tuple[set[str], list[str]]:
    """The pending list: the units it accepts, and its own findings. An entry names its unit, the suite
    whose tag is the unit's evidence today (`evidence`), the core suite to come (`suite`) and the step that
    owes it (`step`). It fails on an entry the list no longer needs (core does not claim the unit, or core's
    tree has evidence for it), a pending unit with no tag in the suite its entry names, a malformed or
    repeated entry, and more entries than the file's `maximum` (the list only shrinks). With `lift`, X0.9's
    entry condition: any entry is a finding."""
    if "core" not in lay.dirs:
        return set(), []
    path = lay.root("core") / OWNER_PENDING
    if not path.exists():
        return set(), []
    data = load_toml(path)
    entries = data.get("pending", [])
    findings: list[str] = []
    maximum = data.get("maximum")
    if not isinstance(maximum, int) or maximum < 0:
        findings.append(f"{OWNER_PENDING}: no `maximum`, or not a count")
    elif len(entries) > maximum:
        findings.append(f"{OWNER_PENDING}: {len(entries)} entries, above its maximum {maximum}")
    units: dict[str, object] = {}
    claims_of_prefix: dict[str, tuple[list, dict]] = {}
    accepted: set[str] = set()
    for e in entries:
        uid = str(e.get("unit", ""))
        bad = sorted(set(e) - PENDING_KEYS)
        need = [k for k in ("unit", "evidence", "suite", "step") if not str(e.get(k, "")).strip()]
        if bad or need:
            findings.append(f"{OWNER_PENDING}: entry {uid or '?'}: " + "; ".join(
                ([f"unknown keys {bad}"] if bad else []) + ([f"no {', '.join(need)}"] if need else [])))
            continue
        if uid in units:
            findings.append(f"{OWNER_PENDING}: {uid} listed twice")
            continue
        units[uid] = e
        prefix = uid[:3]
        if prefix not in claims_of_prefix:
            if prefix not in PREFIX_FILE or not ledger_path(lay, prefix).exists():
                claims_of_prefix[prefix] = ([], {})
            else:
                _, ledger = load_ledger(ledger_path(lay, prefix))
                claims_of_prefix[prefix] = (package_claims(lay, prefix), {u.id: u for u in ledger if not u.retired})
        pclaims, ledger = claims_of_prefix[prefix]
        unit = ledger.get(uid)
        if unit is None or unit.kind not in GATED_KINDS:
            findings.append(f"{OWNER_PENDING}: {uid} is not a live gated requirement")
            continue
        owner = owner_of(pclaims, unit)
        if owner != "core":
            findings.append(f"{OWNER_PENDING}: {uid} is no longer needed: claimed by {owner or 'no package'}")
            continue
        if uid in evidence["core"]:
            findings.append(f"{OWNER_PENDING}: {uid} is no longer needed: core's tree has its evidence")
            continue
        # [G677] The core suite to come names a file: an entry pointing to none is a finding.
        coming = monorepo_file(lay, str(e["suite"]))
        if coming is not None and not coming.is_file():
            findings.append(f"{OWNER_PENDING}: {uid}'s suite to come, {e['suite']}, names no file")
        # [G670] The suite is the daemon's: checked only where the daemon's tree is seen.
        suite = monorepo_file(lay, str(e["evidence"]))
        if suite is None:
            accepted.add(uid)
            continue
        if not suite.is_file() or uid not in TEST_ID_RE.findall(suite.read_text(encoding="utf-8")):
            findings.append(f"{OWNER_PENDING}: {uid} has no [{uid}] tag in {e['evidence']}, the suite its entry names")
            continue
        accepted.add(uid)
    if lift:
        findings += [f"{OWNER_PENDING}: {uid} is still pending; the lift requires the list empty" for uid in units]
    return accepted, findings


def owner_findings(lay: Layout, lift: bool = False) -> list[str]:
    """A ledger lives in one package, and each live gated unit of a spec is claimed by at most one of
    the packages with a claims file for it. From R9, a claimed unit's evidence is its claimant's: no unit
    is evidenced only by another package's tests, and no package's inspection file covers a unit another
    package claims (`gate` then counts the claimant's tree alone).

    [G674] Who answers a unit is read from the ledger owner's file. A file of a package that does not
    own the ledger holds its own claims and `default = "out-of-scope:<owner>"`, and nothing else: its
    pointer to the owner, never a claimant or a status of the owner's. The owner's file holds every
    other unit's status, and names a unit's claimant, `out-of-scope:<claimant>`, when another package
    claims it. An `out-of-scope:<package>` there that no claim backs fails where that package is seen:
    a unit handed to a package that never took it up. The claimant itself is the package whose file
    says `claimed`."""
    findings = []
    evidence, inspected = package_evidence(lay)
    pending, findings = owner_pending(lay, evidence, lift)
    for prefix in SPECS.values():
        homes = [lay.shown(p, "conformance") for p in lay.packages
                 if (lay.conformance(p) / "requirements" / f"{prefix}.jsonl").exists()]
        if len(homes) > 1:
            findings.append(f"{prefix}: a ledger in {' and '.join(homes)}")
        pclaims = package_claims(lay, prefix)
        _, units = load_ledger(ledger_path(lay, prefix))
        holder = ledger_owner(lay, prefix)
        pointer = f"out-of-scope:{holder}"
        held = dict(pclaims).get(holder) if holder else None
        for package, claims in pclaims:
            if holder is None or package == holder:
                continue
            for key, status in statuses(claims):
                if key == "default" and status != pointer:
                    findings.append(f"{prefix}: {package}'s claims file has default {status!r}: a file for {holder}'s ledger points to it, {pointer!r}")
                elif key != "default" and status not in ("claimed", pointer):
                    findings.append(f"{prefix}: {package}'s claims file gives {key} {status!r}: a file for {holder}'s ledger holds only its claims and {pointer!r}")
        for u in units:
            if u.retired or u.kind not in GATED_KINDS:
                continue
            found = [unit_status(claims, u) for _, claims in pclaims]
            claimants = [package for (package, _), status in zip(pclaims, found) if status == "claimed"]
            if len(claimants) > 1:
                findings.append(f"{u.id}: claimed by {' and '.join(claimants)}")
                continue
            owner = claimants[0] if claimants else None
            if held is not None:
                truth = unit_status(held, u)
                named = truth.removeprefix("out-of-scope:")
                if owner is not None and owner != holder and truth != f"out-of-scope:{owner}":
                    findings.append(f"{u.id}: claimed by {owner}, but {holder}'s claims file, the ledger owner's, says {truth!r}, not 'out-of-scope:{owner}'")
                elif owner is None and truth.startswith("out-of-scope:") and named in MONOREPO_DIRS:
                    if named == holder:
                        findings.append(f"{u.id}: {holder}'s claims file gives it to {holder} itself ({truth!r}); claim it, or give its status")
                    elif named in lay.dirs:
                        findings.append(f"{u.id}: {holder}'s claims file gives it to {named} ({truth!r}), which does not claim it")
            if owner is None:
                continue
            others = [p for p in lay.packages if p != owner and u.id in evidence[p]]
            if u.id not in evidence[owner] and others and not (owner == "core" and u.id in pending):
                findings.append(f"{u.id}: claimed by {owner}, evidence only in {', '.join(others)}'s tree")
            for package, where in sorted(inspected.get(u.id, {}).items()):
                if package != owner:
                    findings.append(f"{u.id}: claimed by {owner}, inspected in {where}")
    return findings


def owners_self_test() -> int:
    """The lint passes a clean split and catches each planted violation."""
    import tempfile

    def tree(
        core: str,
        sdk: str,
        daemon: str = "",
        both_ledgers: bool = False,
        tested: tuple[str, ...] = (),
        inspected_in: str = "",
        lifted: bool = False,
        pending: str = "",
        lift: bool = False,
        seen: tuple[str, ...] = PACKAGE_ORDER,
        sdk_default: str = "",
        sdk_entry: str = "",
        coming: bool = True,
    ) -> list[str]:
        """A one-unit tree. `daemon` gives the daemon a claims file with that status; `lifted` puts a test
        in core's tree that the lift map moves to the daemon's; `pending` is the pending list's text;
        `seen` the packages the run sees. CDE's ledger is core's, so core is the ledger's owner: its file's
        default is the status given. Another package's `claimed` is a [units] entry under its pointer to
        core (or `sdk_default` for the SDK); any other status is that file's default. `sdk_entry` gives the
        SDK's file a [units] entry with that status under its pointer to core."""
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            lay = Layout.monorepo(root)
            unit = Unit("kw", "1", "One", 1, "A MUST.", id="CDE-0001").finish()
            save_ledger(ledger_path(lay, "CDE"), "x.md", "r", 2, [unit])
            if both_ledgers:
                save_ledger(lay.conformance("sdk") / "requirements" / "CDE.jsonl", "x.md", "r", 2, [unit])
            for package, status in zip(PACKAGE_ORDER, (core, sdk, daemon)):
                if status:
                    (lay.conformance(package) / "claims").mkdir(parents=True, exist_ok=True)
                    text = f'default = "{status}"\n'
                    if package != "core" and status == "claimed":
                        pointer = sdk_default if package == "sdk" and sdk_default else "out-of-scope:core"
                        text = f'default = "{pointer}"\n[units]\n"CDE-0001" = "claimed"\n'
                    (lay.conformance(package) / "claims" / "CDE.toml").write_text(text, encoding="utf-8")
            if sdk_entry:
                (lay.conformance("sdk") / "claims").mkdir(parents=True, exist_ok=True)
                (lay.conformance("sdk") / "claims" / "CDE.toml").write_text(
                    f'default = "out-of-scope:core"\n[units]\n"CDE-0001" = "{sdk_entry}"\n', encoding="utf-8")
            for package in lay.packages:
                if package in tested:
                    lay.tests(package).mkdir(parents=True, exist_ok=True)
                    (lay.tests(package) / "test_one.nim").write_text('test "[CDE-0001] one": discard\n', encoding="utf-8")
                if package == inspected_in:
                    (lay.conformance(package) / "inspection").mkdir(parents=True, exist_ok=True)
                    (lay.conformance(package) / "inspection" / "CDE.toml").write_text(
                        '[[item]]\nids = ["CDE-0001"]\nreason = "read in the code"\n', encoding="utf-8"
                    )
            if lifted:
                lay.tests("core").mkdir(parents=True, exist_ok=True)
                (lay.tests("core") / "test_lifted.nim").write_text('test "[CDE-0001] two": discard\n', encoding="utf-8")
                lay.lift_map.parent.mkdir(parents=True, exist_ok=True)
                lay.lift_map.write_text(
                    f'[[move]]\nfrom = "{lay.shown("core", "tests")}/test_lifted.nim"\n'
                    f'to = "{lay.shown("daemon", "tests")}/test_lifted.nim"\n',
                    encoding="utf-8",
                )
            if pending:
                (root / OWNER_PENDING).parent.mkdir(parents=True, exist_ok=True)
                (root / OWNER_PENDING).write_text(pending, encoding="utf-8")
                if coming:  # the core suite to come its entries name
                    lay.tests("core").mkdir(parents=True, exist_ok=True)
                    (lay.tests("core") / "test_core_soon.nim").write_text("discard\n", encoding="utf-8")
            view = Layout(root, {p: d for p, d in lay.dirs.items() if p in seen}, lay.spec, lay.lift_map)
            return owner_findings(view, lift)

    out = "out-of-scope:other"
    # [X0.5] What a package records for a unit another one claims.
    by_core, by_sdk, by_daemon = "out-of-scope:core", "out-of-scope:sdk", "out-of-scope:daemon"
    entry = (
        'maximum = 1\n[[pending]]\nunit = "CDE-0001"\nevidence = "tests/test_lifted.nim"\n'
        'suite = "tests/test_core_soon.nim"\nstep = "5-7a-3"\n'
    )
    cases = [
        ("one package claims it", tree("claimed", by_core), False),
        ("neither claims it, the SDK points to the ledger's owner", tree(out, by_core), False),
        ("both claim it", tree("claimed", "claimed"), True),
        ("a ledger in both packages", tree("claimed", by_core, both_ledgers=True), True),
        ("the owner's tree tests it", tree("claimed", by_core, tested=("core",)), False),
        ("both trees test it", tree(by_sdk, "claimed", tested=("core", "sdk")), False),
        ("only the other package's tree tests it", tree("claimed", by_core, tested=("sdk",)), True),
        ("the owner's file inspects it", tree(by_sdk, "claimed", inspected_in="sdk"), False),
        ("the other package's file inspects it", tree(by_sdk, "claimed", tested=("sdk",), inspected_in="core"), True),
        # A third package (X0.4).
        ("the daemon claims it, tested in its tree", tree(by_daemon, by_core, daemon="claimed", tested=("daemon",)), False),
        ("core and the daemon claim it", tree("claimed", by_core, daemon="claimed", tested=("core",)), True),
        ("the daemon claims it, its test one the lift map moves to it", tree(by_daemon, by_core, daemon="claimed", lifted=True), False),
        ("core claims it, its only test one the lift map moves away", tree("claimed", by_core, daemon=by_core, lifted=True), True),
        ("the daemon's file inspects a unit core claims", tree("claimed", by_core, daemon=by_core, tested=("core",), inspected_in="daemon"), True),
        # [G674] A file of a package that does not own the ledger holds its claims and its pointer to the
        # owner, nothing else.
        ("the SDK's file mirrors core's status", tree(out, out), True),
        ("the SDK's file still defers a unit core claims", tree("claimed", "deferred:tier-5", tested=("core",)), True),
        ("the SDK's file gives another status", tree(out, "informative"), True),
        ("the daemon's file gives another status", tree(out, by_core, daemon="informative"), True),
        ("a non-owner's file names a third package", tree(by_daemon, by_daemon, daemon="claimed", tested=("daemon",)), True),
        ("a non-owner's entry names a third package", tree(by_daemon, "", daemon="claimed", tested=("daemon",), sdk_entry=by_daemon), True),
        ("a non-owner's entry gives a status of the owner's", tree("deferred:tier-5", "", sdk_entry="deferred:tier-5"), True),
        ("a non-owner's entry points to the owner", tree("deferred:tier-5", "", sdk_entry=by_core), False),
        ("a non-owner's default that is not its pointer to the owner", tree(by_sdk, "claimed", tested=("sdk",), sdk_default="deferred:tier-5"), True),
        ("the daemon claims it, the SDK points to core", tree(by_daemon, by_core, daemon="claimed", tested=("daemon",)), False),
        # The owner's file names the claimant, and a package it names claims the unit where seen (G674).
        ("the SDK claims it, core gives another reason", tree(out, "claimed", tested=("sdk",)), True),
        ("neither claims it, the owner's file defers it", tree("deferred:tier-5", by_core), False),
        ("the owner's file gives it to the SDK, which does not claim it", tree(by_sdk, by_core), True),
        ("the owner's file gives it to itself", tree(by_core, by_core), True),
        ("given to the daemon, not taken up: core's run cannot see that", tree(by_daemon, by_core, daemon=by_core, seen=("core", "sdk")), False),
        ("given to the daemon, not taken up: the daemon's run fails it", tree(by_daemon, by_core, daemon=by_core), True),
        # Double claims across the SDK and the daemon, each in the run that sees both sides (Fable §8).
        ("core's file names the daemon, the SDK claims it: core's run fails it",
         tree(by_daemon, "claimed", daemon="claimed", tested=("sdk", "daemon"), seen=("core", "sdk")), True),
        ("core's file names the SDK, the daemon claims it too: core's run cannot see that",
         tree(by_sdk, "claimed", daemon="claimed", tested=("sdk", "daemon"), seen=("core", "sdk")), False),
        ("core's file names the SDK, the daemon claims it too: the daemon's run fails it",
         tree(by_sdk, "claimed", daemon="claimed", tested=("sdk", "daemon")), True),
        ("core's file names neither, the daemon claims it: core's run cannot see that",
         tree(out, by_core, daemon="claimed", tested=("daemon",), seen=("core", "sdk")), False),
        ("core's file names neither, the daemon claims it: the daemon's run fails it",
         tree(out, by_core, daemon="claimed", tested=("daemon",)), True),
        # A unit's status across the files: `claimed` if one claims it, else the ledger owner's file's.
        ("an unclaimed IFC unit's status is the SDK's file's, not core's", status_across(
            [("core", {"default": by_sdk}), ("sdk", {"default": "deferred:tier-5"})], Unit("kw", "1", "One", 1, "x"), "sdk") != "deferred:tier-5", False),
        ("a claimed unit's status is claimed in every view", status_across(
            [("core", {"default": by_sdk}), ("sdk", {"default": "claimed"})], Unit("kw", "1", "One", 1, "x"), "core") != "claimed", False),
        # The pending list (G461).
        ("core claims it, its only test the daemon's, listed pending", tree("claimed", by_core, daemon=by_core, lifted=True, pending=entry), False),
        ("listed pending, but core's tree tests it", tree("claimed", by_core, daemon=by_core, tested=("core",), lifted=True, pending=entry), True),
        ("listed pending, but the daemon claims it", tree(by_daemon, by_core, daemon="claimed", lifted=True, pending=entry), True),
        ("listed pending, its suite to come names no file", tree("claimed", by_core, daemon=by_core, lifted=True, pending=entry, coming=False), True),
        ("listed pending, no tag in the suite it names", tree("claimed", by_core, daemon=by_core, tested=("daemon",), pending=entry), True),
        ("more entries than the maximum", tree("claimed", by_core, daemon=by_core, lifted=True, pending=entry.replace("maximum = 1", "maximum = 0")), True),
        ("an entry naming no step", tree("claimed", by_core, daemon=by_core, lifted=True, pending=entry.replace('step = "5-7a-3"', "")), True),
        ("a unit listed twice", tree("claimed", by_core, daemon=by_core, lifted=True, pending=entry.replace("maximum = 1", "maximum = 2") + entry.split("\n", 1)[1]), True),
        ("the lift, with an entry left", tree("claimed", by_core, daemon=by_core, lifted=True, pending=entry, lift=True), True),
        ("the lift, the list empty", tree("claimed", by_core, daemon=by_core, tested=("core",), pending="maximum = 0\n", lift=True), False),
    ]
    failed = [name for name, found, planted in cases if bool(found) != planted]
    # A root with no ledger is exit 2, not "0 findings"; a clean tree is 0.
    with tempfile.TemporaryDirectory() as d, contextlib.redirect_stdout(io.StringIO()):
        empty_status = owners_status(Layout.monorepo(Path(d)))
    if empty_status != 2:
        failed.append(f"an empty root (exit {empty_status}, want 2)")
    for name in failed:
        print(f"owners self-test: {name} went wrong")
    if not failed:
        print(f"owners self-test: {len(cases)} cases, {sum(c[2] for c in cases)} planted violations caught")
    return 1 if failed else 0


def cmd_owners(args) -> int:
    """Each spec unit has one owning package (the restructure's row 35)."""
    if args.self_test:
        return owners_self_test()
    return owners_status(layout_of(args), args.lift)


def owners_status(lay: Layout, lift: bool = False) -> int:
    """`owners`' exit status: 0 clean, 1 a finding, 2 no ledger under the root (no checkout)."""
    if not ledger_files(lay):
        print(f"owners: no ledger under {lay.base}: nothing to check")
        return 2
    findings = owner_findings(lay, lift)
    for f in findings:
        print(f)
    print(f"owners: {len(findings)} findings")
    return 1 if findings else 0


# The BCP §5.4 deployment document (DECISIONS G309, I97) ------------------------------

DEPLOY_DOC = Path("docs") / "DEPLOYMENT.md"  # in the daemon's root
DEPLOY_ITEM_HEADER = ["Item", "BCP", "Part", "Verdict", "Changes in", "Answer", "Section", "Units"]
DEPLOY_DUTY_HEADER = ["Spec", "Line", "Duty", "Answer", "Units"]
DEPLOY_VERDICTS = {"Supported", "None", "Not supported"}
DEPLOY_SPECS = {"R": "RUN", "T": "TRN", "CA": "CAP", "IF": "IFC", "CFG": "CFG", "PM": "PKG", "L": "LDR"}
DEPLOY_LINE_RE = re.compile(r"l\.\d+(?:-\d+)?")
DEPLOY_UNIT_RE = re.compile(r"\b[A-Z]{3}-\d{4}\b")
DEPLOY_TIER_RE = re.compile(r"Tier (?:[1-5]|4b)")
DEPLOY_ANCHOR_RE = re.compile(r"\]\(#([^)]+)\)")
DEPLOY_FACTS_FENCE = "```json deployment-facts"


def md_cells(line: str) -> list[str]:
    return [c.strip() for c in line.strip().strip("|").split("|")]


def md_table(lines: list[str], header: list[str]) -> list[tuple[int, list[str]]] | None:
    """The rows (1-based line, cells) of the table whose header is exactly `header`."""
    for i, line in enumerate(lines):
        if line.startswith("|") and md_cells(line) == header:
            rows = []
            j = i + 2  # past the delimiter row
            while j < len(lines) and lines[j].startswith("|"):
                rows.append((j + 1, md_cells(lines[j])))
                j += 1
            return rows
    return None


def gh_anchor(heading: str) -> str:
    """GitHub's anchor for a heading: lowercase, punctuation dropped, spaces to hyphens."""
    text = re.sub(r"[`*_\[\]]", "", heading).strip().lower()
    text = re.sub(r"[^\w\- ]", "", text)
    return text.replace(" ", "-")


def cmd_deploydoc(args) -> int:
    lay = layout_of(args)
    if lay.own not in (None, "daemon"):
        raise UsageError("deploydoc is the daemon's: --package daemon with --sdk-root and --core-root, or the monorepo")
    return 1 if deploydoc_failures(lay) else 0


def deploydoc_failures(lay: Layout) -> int:
    """G309 on daemon/docs/DEPLOYMENT.md: every gated BCP §5.4 unit is answered by an item row, each row's
    units are claimed with evidence, a None or Not supported row's units name its tier in their
    inspection reason, the duty table's units are claimed and its rows are named under BCP-0038,
    every in-page link resolves, and the facts block parses."""
    doc_path, doc = lay.root("daemon") / DEPLOY_DOC, lay.shown("daemon", DEPLOY_DOC.as_posix())
    failures: list[str] = []
    if not doc_path.exists():
        print(f"{doc}: missing")
        return 1
    lines = doc_path.read_text(encoding="utf-8").splitlines()

    evidence, _ = package_evidence(lay)
    reasons: dict[str, list[str]] = {}
    for extra in inspection_files(lay):
        for item in load_toml(extra).get("item", []):
            for i in item.get("ids", []):
                reasons.setdefault(i, []).append(str(item.get("reason", "")))

    claims_cache: dict[str, tuple[list[tuple[str, dict]], dict[str, Unit]]] = {}

    def lookup(uid: str) -> tuple[str | None, Unit | None, str | None]:
        prefix = uid[:3]
        if prefix not in PREFIX_FILE:
            return None, None, None
        if prefix not in claims_cache:
            pclaims = package_claims(lay, prefix)
            _, units = load_ledger(ledger_path(lay, prefix))
            claims_cache[prefix] = (pclaims, {u.id: u for u in units if not u.retired})
        pclaims, units = claims_cache[prefix]
        unit = units.get(uid)
        if not unit or not pclaims:
            return None, unit, None
        return status_across(pclaims, unit, ledger_owner(lay, prefix)), unit, owner_of(pclaims, unit)

    def check_claimed(where: str, uid: str) -> None:
        status, unit, owner = lookup(uid)
        if unit is None or unit.kind not in GATED_KINDS:
            failures.append(f"{where}: {uid} is not a live gated requirement")
        elif status != "claimed":
            failures.append(f"{where}: {uid} is {status}, not claimed")
        elif uid not in evidence[owner]:
            failures.append(f"{where}: {uid} is claimed by {owner} with no tagged test and no inspection item in its tree")

    anchors: set[str] = set()
    for line in lines:
        m = HEADING_RE.match(line)
        if m:
            anchors.add(gh_anchor(m.group(2)))
    for n, line in enumerate(lines, 1):
        for a in DEPLOY_ANCHOR_RE.findall(line):
            if a not in anchors:
                failures.append(f"l.{n}: the link #{a} names no heading")

    _, bcp_units = load_ledger(ledger_path(lay, "BCP"))
    gated = {
        u.id
        for u in bcp_units
        if not u.retired and u.kind in GATED_KINDS and within(u.section, "§5.4")
    }

    items = md_table(lines, DEPLOY_ITEM_HEADER)
    if items is None:
        failures.append("the item table (header " + " | ".join(DEPLOY_ITEM_HEADER) + ") is missing")
        items = []
    answered: set[str] = set()
    for n, cells in items:
        where = f"l.{n} item {cells[0] if cells else '?'}"
        if len(cells) != len(DEPLOY_ITEM_HEADER):
            failures.append(f"{where}: {len(cells)} cells, not {len(DEPLOY_ITEM_HEADER)}")
            continue
        row = dict(zip(DEPLOY_ITEM_HEADER, cells))
        verdict, tier = row["Verdict"], row["Changes in"]
        if verdict not in DEPLOY_VERDICTS:
            failures.append(f"{where}: Verdict {verdict!r} is not one of {sorted(DEPLOY_VERDICTS)}")
        if verdict == "Supported" and tier != "—":
            failures.append(f"{where}: a Supported row has Changes in {tier!r}, not —")
        if tier != "—" and not DEPLOY_TIER_RE.fullmatch(tier):
            failures.append(f"{where}: Changes in {tier!r} is neither — nor a tier")
        if not row["Answer"]:
            failures.append(f"{where}: no Answer")
        if not DEPLOY_ANCHOR_RE.search(row["Section"]):
            failures.append(f"{where}: the Section cell links no section")
        ids = DEPLOY_UNIT_RE.findall(row["Units"])
        if not ids:
            failures.append(f"{where}: no units")
        for uid in ids:
            if uid not in gated:
                failures.append(f"{where}: {uid} is not a gated unit of BCP §5.4")
                continue
            answered.add(uid)
            check_claimed(where, uid)
            if verdict != "Supported":
                rs = reasons.get(uid, [])
                if not rs:
                    failures.append(f"{where}: {uid} answers {verdict} with no inspection item")
                elif tier != "—" and not any(tier in r for r in rs):
                    failures.append(f"{where}: no inspection reason of {uid} names {tier}")
    for uid in sorted(gated - answered):
        failures.append(f"{uid} (BCP §5.4) is in no row of the item table")

    duties = md_table(lines, DEPLOY_DUTY_HEADER)
    if duties is None:
        failures.append("the duty table (header " + " | ".join(DEPLOY_DUTY_HEADER) + ") is missing")
        duties = []
    doc_reasons = reasons.get("BCP-0038", [])
    for n, cells in duties:
        where = f"l.{n} duty"
        if len(cells) != len(DEPLOY_DUTY_HEADER):
            failures.append(f"{where}: {len(cells)} cells, not {len(DEPLOY_DUTY_HEADER)}")
            continue
        row = dict(zip(DEPLOY_DUTY_HEADER, cells))
        spec, line_m = row["Spec"], DEPLOY_LINE_RE.search(row["Line"])
        if spec not in DEPLOY_SPECS:
            failures.append(f"{where}: Spec {spec!r} is not one of {sorted(DEPLOY_SPECS)}")
            continue
        if line_m is None:
            failures.append(f"{where}: Line {row['Line']!r} names no line")
            continue
        cite = f"{spec} {line_m.group(0)}"
        where = f"l.{n} duty {cite}"
        if not row["Answer"]:
            failures.append(f"{where}: no Answer")
        ids = DEPLOY_UNIT_RE.findall(row["Units"])
        if not ids:
            failures.append(f"{where}: no units")
        for uid in ids:
            if uid[:3] != DEPLOY_SPECS[spec]:
                failures.append(f"{where}: {uid} is not a unit of {spec}")
            check_claimed(where, uid)
        if not any(names_cite(r, cite) for r in doc_reasons):
            failures.append(f"{where}: no inspection item of BCP-0038 names {cite}")

    fence = [i for i, line in enumerate(lines) if line.strip() == DEPLOY_FACTS_FENCE]
    if len(fence) != 1:
        failures.append(f"{len(fence)} facts blocks ({DEPLOY_FACTS_FENCE}), not one")
    else:
        body: list[str] = []
        for line in lines[fence[0] + 1 :]:
            if line.startswith("```"):
                break
            body.append(line)
        try:
            if not isinstance(json.loads("\n".join(body)), dict):
                failures.append("the facts block is not a JSON object")
        except json.JSONDecodeError as e:
            failures.append(f"the facts block is not JSON: {e}")

    for f in failures:
        print(f)
    print(
        f"{doc}: {len(items)} item rows, {len(duties)} duty rows, "
        f"{len(answered)}/{len(gated)} BCP §5.4 units answered, {len(failures)} failures"
    )
    return len(failures)


def names_cite(reason: str, cite: str) -> bool:
    """[re-pin P9] Whether `reason` names the duty row's citation whole: "BCP l.36" is not named by
    "BCP l.360" or by the range "BCP l.36-40"."""
    return re.search(rf"(?<!\w){re.escape(cite)}(?![\d-])", reason) is not None


# The pending list's own rules --------------------------------------------------------


def code_lines(lines: list[str]) -> list[bool]:
    """Whether each line of a Nim file starts as code: not inside a long string or a block comment."""
    out, long_string, depth = [], False, 0
    for line in lines:
        out.append(not long_string and depth == 0)
        i = 0
        while i < len(line):
            if long_string:
                if line.startswith('"""', i):
                    long_string, i = False, i + 3
                else:
                    i += 1
            elif depth:
                if line.startswith("]#", i):
                    depth, i = depth - 1, i + 2
                elif line.startswith("#[", i):
                    depth, i = depth + 1, i + 2
                else:
                    i += 1
            elif line.startswith('"""', i):
                long_string, i = True, i + 3
            elif line.startswith(("#[", "##["), i):
                depth, i = 1, i + (3 if line[i + 1] == "#" else 2)
            elif line[i] == "#":
                break
            elif line.startswith("'\"'", i):
                i += 3
            elif line[i] == '"':
                i += 1
                while i < len(line) and line[i] != '"':
                    i += 2 if line[i] == "\\" else 1
                i += 1
            else:
                i += 1
    return out


def real_tests(lay: Layout, packages=None, monorepo: bool = False):
    """(suite path, test name) of each test that can run: in a suite file, not under `when false:`, and with a
    body that does more than `skip()` or `discard`. Re-pin evidence counts only these. Over `packages`' test
    trees (all the layout's by default); a suite path as findings name it, or with `monorepo` as the
    monorepo names it (`sdk/tests/…`), the form the re-pin's files keep after the lift (G675)."""
    name_re = re.compile(rf'^(\s*)(?:{TEST_TEMPLATES})\s+"([^"]*)"')

    def live(condition: str) -> bool:
        """A `when` on platforms only. Any other `when`, `if`, `elif` or `else` above a test may never run."""
        m = re.fullmatch(r"when\s+(.*):", condition)
        return m is not None and re.fullmatch(r"(?:T|and|or|not|[()\s])*", LIVE_CONDITION.sub("T", m.group(1))) is not None

    for package in lay.packages if packages is None else packages:
        tree = lay.tests(package)
        paths = sorted(visible(tree.glob("*.nim"))) if tree.is_dir() else []
        suites = [p for p in paths if p.name.startswith("test_")]
        for path in paths:
            if path not in suites and not (
                path.name.endswith("_body.nim")
                and any(re.search(rf"^\s*include\s+.*\b{path.stem}\b", q.read_text(encoding="utf-8"), re.M) for q in suites)
            ):
                continue  # helpers, and bodies no suite includes
            lines = path.read_text(encoding="utf-8").splitlines()
            code = code_lines(lines)
            for i, line in enumerate(lines):
                m = name_re.match(line)
                if not m or not code[i]:
                    continue
                indent, outer, dead = len(m.group(1)), len(m.group(1)), False
                for before in reversed(lines[:i]):
                    width = len(before) - len(before.lstrip())
                    if before.strip() and width < outer:
                        outer = width
                        above = before.strip()
                        if re.match(r"(?:when|if|elif|else)\b", above) and not live(above):
                            dead = True
                body = []
                for after in lines[i + 1 :]:
                    if after.strip() and len(after) - len(after.lstrip()) <= indent:
                        break
                    if after.strip() and not after.strip().startswith("#"):
                        body.append(after.strip())
                if not dead and body and body[0] not in ("skip()", "skip") and not all(b == "discard" for b in body):
                    shown = Path(MONOREPO_DIRS[package], "tests", path.name).as_posix() if monorepo else lay.shown(package, "tests", path.name)
                    yield shown, m.group(2)


def text_tags(lay: Layout, monorepo: bool = False) -> dict[str, set[str]]:
    """Each [TXT-nnnn] tag named by a test that can run, with the suites that name it."""
    found: dict[str, set[str]] = {}
    for suite, name in real_tests(lay, monorepo=monorepo):
        for tag in TEXT_ID_RE.findall(name):
            found.setdefault(tag, set()).add(suite)
    return found


def unit_evidence(lay: Layout) -> set[str]:
    """Units named by a test that can run, or by an inspection item with a real reason."""
    found = {uid for _, name in real_tests(lay) for uid in TEST_ID_RE.findall(name)}
    for extra in inspection_files(lay):
        for item in load_toml(extra).get("item", []):
            if len(str(item.get("reason", "")).strip()) >= 20:
                found.update(item.get("ids", []))
    return found


def claim_state(lay: Layout, uid: str) -> tuple[str, bool]:
    """The unit's status, and whether a claims file names the unit itself rather than its section."""
    pclaims = package_claims(lay, uid[:3])
    unit = next((u for u in load_ledger(ledger_path(lay, uid[:3]))[1] if u.id == uid), None)
    if unit is None:
        return "unknown", False
    return status_across(pclaims, unit, ledger_owner(lay, uid[:3])), any(uid in c.get("units", {}) for _, c in pclaims)


def decision_rows(root: Path) -> dict[str, str]:
    """Each decision's text by id: a `### G12` section up to the next heading, or a `| I12 |` table row."""
    path = root / "docs" / "DECISIONS.md"
    rows: dict[str, str] = {}
    current = None
    for line in path.read_text(encoding="utf-8").splitlines() if path.is_file() else []:
        heading = re.match(r"#{1,6}\s+([DGI]\d+)\b", line)
        table = re.match(r"\|\s*([DGIR]\d+)\s*\|", line)
        if heading:
            current = heading.group(1)
            rows[current] = line
        elif line.startswith("#"):
            current = None
        elif table:
            rows[table.group(1)] = rows.get(table.group(1), "") + line
        elif current:
            rows[current] += "\n" + line
    return rows


def spec_title(prefix: str) -> str:
    """The name one spec uses for another, such as `LOGOS-MODULE-RUNTIME` for RUN."""
    return "LOGOS-" + PREFIX_FILE.get(prefix, "").removeprefix("spec-").removesuffix(".md").upper()


def rides_within(entry: dict, unit: str, unit_section: str | None) -> bool:
    """[re-pin P6 Q5] Whether a deferred text entry may ride on `unit`: a unit of its own spec and
    section, or a unit of another spec when the entry's own sentence (`what`) names that spec and a
    section the unit belongs to, such as "LOGOS-MODULE-RUNTIME Section 9" for a unit of §9.3.1."""
    spec, prefix = str(entry.get("spec", "")), unit.split("-")[0]
    if prefix == spec:
        return unit_section == entry.get("section")
    if prefix not in PREFIX_FILE or not unit_section:
        return False
    named = re.finditer(re.escape(spec_title(prefix)) + r" Section (\d+(?:\.\d+)*)", str(entry.get("what", "")))
    return any(unit_section == f"§{m.group(1)}" or unit_section.startswith(f"§{m.group(1)}.") for m in named)


LINE_PART_RE = re.compile(r"(\d+)(?:-(\d+))?")


def derived_section(entry: dict, units: list[Unit]) -> str | None:
    """[re-pin P8b Q1] The section of a text entry: its `section`, else, for a new-side entry, the
    section of the last unit of its spec's ledger (`units`) at or before each of its lines, when
    every line gives the same one. A `line` part that is not a line or a range, such as "none",
    gives none, and so does an old-side entry."""
    if entry.get("section"):
        return str(entry["section"])
    if entry.get("side") != "new":
        return None
    lines: list[int] = []
    for part in str(entry.get("line", "")).split(","):
        m = LINE_PART_RE.fullmatch(part.strip())
        if not m:
            return None
        lines += [int(m.group(1)), int(m.group(2) or m.group(1))]
    ordered = sorted((u for u in units if not u.retired), key=lambda u: u.line)
    found = set()
    for n in lines:
        before = [u.section for u in ordered if u.line <= n]
        if not before:
            return None
        found.add(before[-1])
    return found.pop() if len(found) == 1 else None


def baseline_findings(lay: Layout, deferred: dict, cleared: dict, state, left: list[str]) -> list[str]:
    """[re-pin P9] Every unit and text entry of the frozen list is still in [deferred], or left with the
    evidence its kind needs (DECISIONS I104, note at re-pin P9).

    The units are those of the frozen list's [units] and [deferred], and those of a [[units]] record. A
    unit whose claims file still defers it (any `deferred:` status; the gate closes tiers 1 to 4b, so
    only deferred:tier-5 is left) belongs in [deferred]. A unit of the frozen list's [deferred] leaves
    only claimed. Any other leaves claimed, or with another status named in its claims file and a
    decision row that names it, as the [units] rule allowed when it joined [deferred].

    [G675] What rests on a package the layout does not see (a unit that package claims, a suite or code
    site in its tree) is not judged here: its id goes to `left`, for the daemon's run, which sees all three."""
    core = lay.root("core")
    base = load_toml(core / BASELINE_FILE)
    findings: list[str] = []
    evidence = unit_evidence(lay)
    rows = decision_rows(core)

    def unseen(path: str) -> bool:
        """A monorepo path into a package this run does not see."""
        return monorepo_file(lay, path) is None

    def elsewhere(status: str) -> bool:
        """The status a claims file gives a unit claimed by a package this run does not see."""
        claimant = status.removeprefix("out-of-scope:")
        return status.startswith("out-of-scope:") and claimant in MONOREPO_DIRS and claimant not in lay.dirs

    # A unit core claims with its evidence still in the suite the owners' pending list names (G461).
    owed = {str(e.get("unit")): str(e.get("evidence", "")) for e in load_toml(core / OWNER_PENDING).get("pending", [])} \
        if (core / OWNER_PENDING).exists() else {}

    def decided(uid: str, record: dict) -> bool:
        """A row of docs/DECISIONS.md that names this unit, not merely any row."""
        return re.search(rf"\b{uid}\b", rows.get(str(record.get("decision", "")).strip(), "")) is not None

    records = {r.get("id"): r for r in cleared.get("units", [])}
    base_units, base_held = base.get("units", {}), set(base.get("deferred", {}))
    tracked = set(base_units.get("added", {})) | set(base_units.get("changed", {})) | base_held | (set(records) - {None})
    for uid in sorted(tracked - set(deferred)):
        status, named = state(uid)
        record = records.get(uid, {})
        if elsewhere(status):
            left.append(uid)
            continue
        if status.startswith("deferred:"):
            findings.append(f"{uid}: its claims file still defers it ({status}), so it belongs in [deferred]")
        elif uid in base_held and status != "claimed":
            findings.append(f"{uid} left [deferred] without being claimed")
        elif status != "claimed" and not (named and decided(uid, record)):
            findings.append(f"{uid} left the list as {status}: claim it, or name it in its claims file with a decision row")
        if status == "claimed" and uid not in evidence:
            if uid in owed and unseen(owed[uid]):
                left.append(uid)
            else:
                findings.append(f"{uid} is claimed with no test that can run and no inspection item with a reason")
        if uid in base_units.get("changed", {}) and not str(record.get("compared", "")).strip():
            findings.append(f"{uid} left [units.changed] with no record of what was compared in {CLEARED_FILE}")
    riders = {r.get("id"): r for r in cleared.get("deferred", [])}
    for uid in sorted(set(deferred) - base_held):
        record = riders.get(uid, {}) if TEXT_ID_RE.fullmatch(uid) else records.get(uid, {})
        if not decided(uid, record):
            findings.append(f"{uid} joined [deferred] with no decision row in {CLEARED_FILE}")
    sections: dict[str, str] = {}

    def section_of(uid: str) -> str | None:
        """The section of a unit in its spec's ledger."""
        if not sections:
            for path in ledger_files(lay):
                for u in load_ledger(path)[1]:
                    sections[u.id] = u.section
        return sections.get(uid)

    def entry_section(entry: dict) -> str | None:
        """A text entry's section, derived from its lines when it names none (Q1)."""
        units = [u for path in ledger_files(lay) if path.stem == entry.get("spec") for u in load_ledger(path)[1]]
        return derived_section(entry, units)

    done = {e.get("id"): e for e in cleared.get("text", [])}
    lowered = {r.get("id") for r in cleared.get("lowered", []) if decided(r.get("id", ""), r)}
    tests = list(real_tests(lay, monorepo=True))
    for b in base.get("text", []):
        tid = b["id"]
        rider = riders.get(tid, {})
        unit = str(rider.get("rides", "")).strip()
        if tid in deferred:
            # [re-pin P4a] A text entry defers only riding on a unit deferred to the same work item, of
            # the same spec and section, with a decision row that names the entry. [re-pin P6 Q5] Or of
            # another spec, when the entry's own sentence names that spec and a section the unit is in.
            if not unit:
                findings.append(f"{tid} is in [deferred] with no [[deferred]] record naming the unit it rides on in {CLEARED_FILE}")
            elif deferred.get(unit) != deferred[tid]:
                findings.append(f"{tid} rides on {unit}, which is not deferred to {deferred[tid]}")
            elif not rides_within({**b, "section": entry_section(b)}, unit, section_of(unit)):
                derived = "" if b.get("section") else ", derived from its lines"
                findings.append(
                    f"{tid} ({b.get('spec')} {entry_section(b) or 'no section'}{derived}) rides on {unit},"
                    " of another section, or of another spec its sentence does not name with that section"
                )
        elif tid not in done:
            findings.append(f"{tid} is neither deferred nor cleared")
        else:
            e = done[tid]
            if str(e.get("reading", "")).strip():
                site, kind = str(e.get("site", "")).strip(), e.get("kind")
                path = site.split(":")[0]
                judged = not (path and unseen(path))  # else where its package is seen
                if not judged:
                    left.append(tid)
                target = monorepo_file(lay, path) if path and judged else None
                site_ok = target is not None and path.startswith(SITE_ROOTS) and target.is_file()
                if b["class"] == "behaviour" and tid not in lowered:
                    findings.append(f"{tid}: a behaviour entry clears only by a test")
                if not str(e.get("compared", "")).strip():
                    findings.append(f"{tid}: a reading says what was compared")
                if kind not in READING_KINDS:
                    findings.append(f"{tid}: a reading has a kind, one of {sorted(READING_KINDS)}")
                if b.get("guard") and (kind == "informative" or (judged and not site_ok)):
                    findings.append(f"{tid}: this entry names a code, state or table row: name the test or code site that was read")
                elif target is not None and not target.is_file():
                    # [G677] Every site names a file, guard or not (planning, 2026-11-27).
                    findings.append(f"{tid}: its site {path} names no file")
                old = next((x for x in base.get("text", []) if x["id"] == e.get("pair")), {})
                paired = old.get("side") == "old" and old.get("spec") == b.get("spec") and e.get("pair") in done and e.get("pair") != tid
                if kind == "reword" and (b.get("side") != "new" or not paired):
                    findings.append(f"{tid}: a reword names the cleared old-side entry of its spec that it replaces, in `pair`")
                if kind == "removed" and b.get("side") != "old":
                    findings.append(f"{tid}: only a removed sentence clears as `removed`")
                wanted = str(e.get("named", "")).strip()
                if kind == "holds" and judged and not (wanted and any(suite == path and wanted in name for suite, name in tests)):
                    findings.append(f"{tid}: `holds` names the suite in `site` and a test of it in `named`")
            if unit:
                # It was deferred: it leaves once its unit is claimed by a test that carries its tag. Its
                # record is id, step (the work item that claimed the unit) and test (the suite).
                suite = str(e.get("test", "")).strip()
                if unseen(suite) or elsewhere(state(unit)[0]):
                    left.append(tid)
                    continue
                carried = any(s == suite and f"[{tid}]" in n and f"[{unit}]" in n for s, n in tests)
                if not (state(unit)[0] == "claimed" and carried):
                    findings.append(f"{tid} left [deferred] before a test of {unit} that carries [{tid}] claimed it")
    return findings


def pending_findings(
    where: Path | Layout, digest: str | None = None, state=None, gated: set[str] | None = None, left: list[str] | None = None
) -> list[str]:
    """[re-pin P9] The list holds only [deferred], each unit in it is a live gated requirement that its
    claims file defers by name, each owner is a work item, and every entry of the frozen list that left
    has its evidence. `digest` is the frozen list's expected SHA-256; `state` (a unit's status) and
    `gated` (the live gated units) stand in for the claims files and the ledgers in the self-test.

    [G675] `where` is the monorepo's root, or a package's layout: the files are core's (its `spec/`), and
    an entry whose evidence rests on a package the layout does not see goes to `left` unjudged."""
    lay = where if isinstance(where, Layout) else Layout.monorepo(where)
    root = lay.root("core")
    left = [] if left is None else left
    data = load_toml(root / PENDING_FILE)
    findings: list[str] = []
    if digest is not None:
        path = root / BASELINE_FILE
        if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            findings.append(f"{BASELINE_FILE} is missing or was edited")
    for key in sorted(set(data) - {"deferred"}):
        findings.append(f"{PENDING_FILE}: [{key}]: every sub-step has closed, so the list holds only [deferred]")
    deferred = data.get("deferred", {})
    state = state or (lambda uid: claim_state(lay, uid))
    if gated is None:
        gated = {u.id for path in ledger_files(lay) for u in load_ledger(path)[1] if not u.retired and u.kind in GATED_KINDS}
    for uid, owner in deferred.items():
        if owner not in WORK_ITEMS:
            findings.append(f"[deferred] {uid}: {owner!r} is not one of the work items {sorted(WORK_ITEMS)}")
        if TEXT_ID_RE.fullmatch(uid):
            # A text entry rides on a deferred unit (`baseline_findings` checks which).
            continue
        status, named = state(uid)
        if uid not in gated:
            findings.append(f"[deferred] {uid} is not a live gated requirement")
        elif not (named and status.startswith("deferred:")):
            findings.append(f"[deferred] {uid}: its claims file must defer it by name, in [units]")

    tags = text_tags(lay, monorepo=True)
    cleared = load_toml(root / CLEARED_FILE)
    findings.extend(baseline_findings(lay, deferred, cleared, state, left))
    seen: set[str] = set()
    for entry in cleared.get("text", []):
        tid = entry.get("id", "")
        if not TEXT_ID_RE.fullmatch(tid) or tid in seen or tid in deferred:
            findings.append(f"{CLEARED_FILE}: {tid!r} is malformed, repeated or still in [deferred]")
        seen.add(tid)
        suite, reading = str(entry.get("test", "")).strip(), str(entry.get("reading", "")).strip()
        if bool(suite) == bool(reading):
            findings.append(f"{CLEARED_FILE}: {tid} needs exactly one of `test` and `reading`")
        elif suite and monorepo_file(lay, suite) is None:
            left.append(tid)
        elif suite and suite not in tags.get(tid, set()):
            findings.append(f"{CLEARED_FILE}: no test of {suite} names [{tid}]")
    return findings


def pending_self_test() -> int:
    """Each rule of the list passes its clean case and catches its planted violation."""
    import tempfile

    def tree(pending: str, tests: str = "") -> Path:
        root = Path(tempfile.mkdtemp())
        (root / "spec").mkdir()
        (root / PENDING_FILE).write_text(pending, encoding="utf-8")
        (root / "tests").mkdir()
        (root / "tests" / "test_a.nim").write_text(tests, encoding="utf-8")
        return root

    def frozen(open_list: str, base: str, done: str = "", tests: str = "", files: dict | None = None) -> Path:
        root = tree(open_list, tests=tests)
        (root / BASELINE_FILE).write_text(base, encoding="utf-8")
        (root / CLEARED_FILE).write_text(done, encoding="utf-8")
        for name, body in (files or {}).items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(body, encoding="utf-8")
        return root

    live = {"RUN-0001"}
    deferred = ("deferred:tier-5", True)
    out = ("out-of-scope:a recorded reason", True)

    def clean(root: Path, status: tuple[str, bool] = ("claimed", False)) -> bool:
        return not pending_findings(root, state=lambda uid: status, gated=live)

    def says(root: Path, text: str, status: tuple[str, bool] = deferred) -> bool:
        return any(text in f for f in pending_findings(root, state=lambda uid: status, gated=live))

    cleared = '[[text]]\nid = "TXT-0001"\nstep = "P3"\nspec = "RUN"\nline = "1"\nwhat = "x"\ntest = "tests/test_a.nim"\n'
    named = 'test "[TXT-0001] it holds":\n  check true\n'

    def with_cleared(body: str, tests: str) -> Path:
        root = tree("", tests=tests)
        (root / CLEARED_FILE).write_text(body, encoding="utf-8")
        return root

    todo = 'id = "TXT-0001"\nstep = "P3"\nspec = "RUN"\nline = "1"\nwhat = "x"\nclass = "todo"\n'
    must = todo.replace('"todo"', '"behaviour"')
    watch = todo + "guard = true\n"
    read = 'id = "TXT-0001"\nstep = "P3"\nkind = "informative"\nreading = "no change"\ncompared = "old and new text"\n'
    added, changed = '[units.added]\n"RUN-0001" = "P4"\n', '[units.changed]\n"RUN-0001" = "P4"\n'
    held = '[deferred]\n"RUN-0001" = "5-5"\n'
    record = '[[units]]\nid = "RUN-0001"\ncompared = "the test against the new text"\n'
    ruled = '[[units]]\nid = "RUN-0001"\ndecision = "G7"\ncompared = "the claim against the new text"\n'
    rows = {"docs/DECISIONS.md": "### G7 a decision on RUN-0001\n"}
    other = {"docs/DECISIONS.md": "### G7 a decision on something else\n"}
    plain = 'test "the rule holds":\n  check true\n'
    quoted = 'const text = """\ntest "[TXT-0001] x":\n  check true\n"""\n'
    commented = '#[\ntest "[TXT-0001] x":\n  check true\n]#\n'
    cites = 'test "[RUN-0001] it holds":\n  check true\n'
    two = 'test "[TXT-0001] [TXT-0002] both hold":\n  check true\n'
    # A text deferral: TXT-0001 (RUN §1) rides on RUN-0001, deferred to 5-7a.
    rides = '[deferred]\n"RUN-0001" = "5-7a"\n"TXT-0001" = "5-7a"\n'
    behind = '[[text]]\n' + todo + 'section = "§1"\n'
    rider = '[[deferred]]\nid = "TXT-0001"\nrides = "RUN-0001"\ndecision = "G8"\n'
    unit_line = '{"id": "RUN-0001", "kind": "kw", "section": "§1", "heading": "One", "line": 1, "fingerprint": "", "text": "x"}'
    ledger = {
        "conformance/requirements/RUN.jsonl": '{"spec": "s.md", "rev": "x", "next": 2}\n' + unit_line + "\n",
        "docs/DECISIONS.md": "### G7 a decision on RUN-0001\n### G8 TXT-0001 waits for 5-7a\n",
    }
    # A rider that left: its record is id, step (the work item that claimed its unit) and test.
    leaves = 'id = "TXT-0001"\nstep = "5-7a"\ntest = "tests/test_a.nim"\n'

    def abroad(what: str) -> str:
        """`behind` as an entry of CAP whose sentence is `what`: RUN-0001 is then of another spec."""
        return behind.replace('spec = "RUN"', 'spec = "CAP"').replace('what = "x"', f'what = "{what}"')

    both = 'test "[RUN-0001] [TXT-0001] it holds":\n  check true\n'
    # [re-pin P8b Q1] An entry with no section rides by the sections of its lines: RUN-0001 opens §1
    # at l.1 and RUN-0002 opens §2 at l.10.
    opens = '{"id": "RUN-0002", "kind": "kw", "section": "§2", "heading": "Two", "line": 10, "fingerprint": "", "text": "y"}'
    sectioned = {**ledger, "conformance/requirements/RUN.jsonl": ledger["conformance/requirements/RUN.jsonl"] + opens + "\n"}

    def unsectioned(lines: str, side: str = "new") -> str:
        return "[[text]]\n" + todo.replace('line = "1"', f'line = "{lines}"') + f'side = "{side}"\n'

    def derived(lines: str, side: str = "new") -> Path:
        return frozen(rides, unsectioned(lines, side), ruled + rider, files=sectioned)

    # [G675] Per package. The planted tree is the monorepo's; `apart` moves the SDK and the daemon out to roots
    # of their own, as after the lift, and gives the layout core's run (core and the SDK) or the daemon's
    # (all three) sees. Core's run judges what core and the SDK hold and leaves the rest; the daemon's judges all.
    import shutil
    from argparse import Namespace

    def apart(root: Path, own: str, src: dict[str, str] | None = None) -> Layout:
        dirs = {"core": root}
        for package in ("sdk", "daemon"):
            dirs[package] = Path(tempfile.mkdtemp()) / package
            if (root / package).exists():
                shutil.move(root / package, dirs[package])
            else:
                dirs[package].mkdir()
        seen = ("core", "sdk") if own == "core" else PACKAGE_ORDER
        return Layout(Path("."), {p: dirs[p] for p in PACKAGE_ORDER if p in seen}, root / "spec", None, own, src or {})

    def per_package(root: Path, own: str, status: tuple[str, bool] = ("claimed", False), src: dict[str, str] | None = None) -> tuple[bool, bool]:
        """(clean, whether anything was left unjudged) of `own`'s run; `src` the declared source directories."""
        left: list[str] = []
        found = pending_findings(apart(root, own, src), state=lambda uid: status, gated=live, left=left)
        return not found, bool(left)

    def refused(package: str) -> bool:
        args = Namespace(self_test=False, root=".", package=package, sdk_root="sdk" if package != "sdk" else None,
                         core_root="." if package == "daemon" else None, spec_dir=None, lift_map=None)
        try:
            pending_layout(args)
        except UsageError:
            return True
        return False

    def usage(**given) -> bool:
        """[G676] Whether layout_of refuses these options."""
        names = ("package", "sdk_root", "core_root", "src_dir", "sdk_src_dir", "core_src_dir", "spec_dir", "lift_map")
        args = Namespace(root=".", **{n: given.get(n) for n in names})
        try:
            layout_of(args, upstreams=False)
        except UsageError:
            return True
        return False

    in_daemon = cleared.replace("tests/test_a.nim", "daemon/tests/test_d.nim")
    in_sdk = cleared.replace("tests/test_a.nim", "sdk/tests/test_s.nim")
    holds_daemon = "[[text]]\n" + read.replace("informative", "holds") + 'site = "daemon/tests/test_d.nim:1"\nnamed = "the rule"\n'
    owed = '[[pending]]\nunit = "RUN-0001"\nevidence = "daemon/tests/test_d.nim"\n'
    # A code site read for a removal, as TXT-0067's (`sdk/src/logos_sdk/iface/cmap.nim`).
    holds_sdk_src = "[[text]]\n" + read.replace("informative", "removed") + 'site = "sdk/src/logos_sdk/x.nim:1"\n'
    holds_daemon_src = holds_sdk_src.replace("sdk/src/logos_sdk/x.nim", "daemon/src/logos_daemon/x.nim")
    watch_old = watch + 'side = "old"\n'
    reads_daemon_src = holds_daemon_src  # read for a removal; the base entry is not a guard
    lifted_src = {"sdk": ".", "daemon": "."}
    leaves_daemon = leaves.replace("tests/test_a.nim", "daemon/tests/test_d.nim")
    claimant = ("out-of-scope:daemon", True)
    package_cases = [
        ("core's run leaves a cleared entry whose suite is the daemon's",
         per_package(frozen("", "", in_daemon, files={"daemon/tests/test_d.nim": named}), "core"), (True, True)),
        ("the daemon's run judges it at the daemon's own root",
         per_package(frozen("", "", in_daemon, files={"daemon/tests/test_d.nim": named}), "daemon"), (True, False)),
        ("the daemon's run fails it when that suite lacks the tag",
         per_package(frozen("", "", in_daemon, files={"daemon/tests/test_d.nim": plain}), "daemon")[0], False),
        ("core's run judges an SDK suite through the SDK's root",
         per_package(frozen("", "", in_sdk, files={"sdk/tests/test_s.nim": named}), "core"), (True, False)),
        ("core's run fails an SDK suite that lacks the tag",
         per_package(frozen("", "", in_sdk, files={"sdk/tests/test_s.nim": plain}), "core")[0], False),
        ("core's run leaves a guarded site in the daemon's tree",
         per_package(frozen("", "[[text]]\n" + watch, holds_daemon), "core"), (True, True)),
        ("the daemon's run judges that site",
         per_package(frozen("", "[[text]]\n" + watch, holds_daemon, files={"daemon/tests/test_d.nim": plain}), "daemon"), (True, False)),
        ("the daemon's run fails a site it cannot find",
         per_package(frozen("", "[[text]]\n" + watch, holds_daemon), "daemon")[0], False),
        ("core's run leaves a unit the daemon claims",
         per_package(frozen("", added), "core", claimant), (True, True)),
        ("the daemon's run fails that unit with no evidence in the daemon's tree",
         per_package(frozen("", added), "daemon")[0], False),
        ("the daemon's run passes it with its test there",
         per_package(frozen("", added, files={"daemon/tests/test_d.nim": cites}), "daemon"), (True, False)),
        ("core's run leaves a unit whose evidence the owners' pending list puts in the daemon's suite",
         per_package(frozen("", added, files={"conformance/owners-pending.toml": owed}), "core"), (True, True)),
        ("core's run fails a claimed unit with no evidence that the list does not name",
         per_package(frozen("", added), "core")[0], False),
        ("core's run leaves a deferred text entry that left with a unit the daemon claims",
         per_package(frozen("", behind, ruled + rider + "[[text]]\n" + leaves_daemon, files={**ledger, "daemon/tests/test_d.nim": both}), "core", claimant), (True, True)),
        ("the daemon's run judges it",
         per_package(frozen("", behind, ruled + rider + "[[text]]\n" + leaves_daemon, files={**ledger, "daemon/tests/test_d.nim": both}), "daemon"), (True, False)),
        ("the daemon's run fails it when the daemon's test lacks the unit",
         per_package(frozen("", behind, ruled + rider + "[[text]]\n" + leaves_daemon, files={**ledger, "daemon/tests/test_d.nim": named}), "daemon")[0], False),
        # [G676] A code site under `sdk/src/` or `daemon/src/` is under the package's declared source
        # directory: its src/ by default, its root after the lift (option (c)), never guessed.
        ("core's run finds an SDK site under its src/",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_sdk_src, files={"sdk/src/logos_sdk/x.nim": plain}), "core"), (True, False)),
        ("core's run finds an SDK site at the root of an SDK declared so",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_sdk_src, files={"sdk/logos_sdk/x.nim": plain}), "core", src=lifted_src), (True, False)),
        ("core's run fails an SDK site missing from an SDK declared with its sources at its root",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_sdk_src, files={"sdk/logos_sdk/y.nim": plain}), "core", src=lifted_src)[0], False),
        ("core's run does not look in the src/ of an SDK declared with its sources at its root",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_sdk_src, files={"sdk/src/logos_sdk/x.nim": plain}), "core", src=lifted_src)[0], False),
        ("core's run does not look at the root of an SDK declared with src/",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_sdk_src, files={"sdk/logos_sdk/x.nim": plain}), "core")[0], False),
        ("the daemon's run finds its site at the root of a daemon declared so",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_daemon_src, files={"daemon/logos_daemon/x.nim": plain}), "daemon", src=lifted_src), (True, False)),
        ("the daemon's run fails a site missing from a daemon declared so",
         per_package(frozen("", "[[text]]\n" + watch_old, holds_daemon_src, files={"daemon/src/logos_daemon/x.nim": plain}), "daemon", src=lifted_src)[0], False),
        ("--sdk-src-dir in the SDK's own run is refused", usage(package="sdk", sdk_src_dir="."), True),
        ("--core-src-dir in core's own run is refused", usage(package="core", sdk_root="sdk", core_src_dir="src"), True),
        ("--src-dir without --package is refused", usage(src_dir="."), True),
        ("--sdk-src-dir with the SDK's root is allowed", usage(package="core", sdk_root="sdk", sdk_src_dir="."), False),
        # [G677] Every site names a file, guard or not, judged where its package is seen.
        ("core's run leaves an unguarded site in the daemon's tree", per_package(frozen("", "[[text]]\n" + todo + 'side = "old"\n', reads_daemon_src), "core"), (True, True)),
        ("the daemon's run fails an unguarded site it cannot find", per_package(frozen("", "[[text]]\n" + todo + 'side = "old"\n', reads_daemon_src), "daemon", src=lifted_src)[0], False),
        ("the daemon's run finds that site where its layout puts it",
         per_package(frozen("", "[[text]]\n" + todo + 'side = "old"\n', reads_daemon_src, files={"daemon/logos_daemon/x.nim": plain}), "daemon", src=lifted_src), (True, False)),
        ("pending from the SDK is refused", refused("sdk"), True),
        ("pending from core is allowed", refused("core"), False),
    ]

    edited = tree("")
    (edited / BASELINE_FILE).write_text("# changed\n", encoding="utf-8")
    nine = '[deferred]\n"RUN-0009" = "5-5"\n'
    nine_ruled = {"docs/DECISIONS.md": "### G7 a decision on RUN-0009\n"}
    cases = [
        # The list after the re-pin: [deferred] alone.
        ("[deferred] with a named deferral and a decision passes", clean(frozen(held, "", ruled, files=rows), deferred), True),
        ("a `closed` list fails", says(frozen('closed = ["P1"]\n', ""), "[closed]"), True),
        ("an empty section left in the list fails", says(frozen("[mirror]\n", ""), "[mirror]"), True),
        ("an open text entry fails", says(frozen("[[text]]\n" + todo, "[[text]]\n" + todo), "[text]"), True),
        ("an edited baseline fails", not pending_findings(edited, digest="0" * 64, state=lambda uid: ("claimed", False), gated=live), False),
        # [deferred]: owned by a work item, live, gated and deferred by name.
        ("[deferred] without a named deferral fails", clean(frozen(held, "", ruled, files=rows), ("deferred:tier-5", False)), False),
        ("[deferred] holding a unit its claims file no longer defers fails", says(frozen(held, "", ruled, files=rows), "must defer it by name", ("claimed", True)), True),
        ("[deferred] with a vague owner fails", clean(frozen('[deferred]\n"RUN-0001" = "later"\n', "", ruled, files=rows), deferred), False),
        ("an unknown work item fails", clean(frozen('[deferred]\n"RUN-0001" = "9-9"\n', "", ruled, files=rows), deferred), False),
        ("a deferred unit that is not live fails", says(frozen(nine, "", ruled.replace("0001", "0009"), files=nine_ruled), "RUN-0009 is not a live gated requirement"), True),
        ("a unit joining [deferred] with no decision row fails", says(frozen(held, "", record), "joined [deferred]"), True),
        # A unit that still defers belongs in [deferred] (the gap rule).
        ("a unit still deferred by name fails outside [deferred], even with a decision", says(frozen("", added, ruled, files=rows), "belongs in [deferred]"), True),
        ("a unit still deferred by its section fails outside [deferred]", says(frozen("", added), "belongs in [deferred]", ("deferred:tier-5", False)), True),
        ("a unit known by its [[units]] record alone, still deferred, fails outside [deferred]", says(frozen("", "", ruled, files=rows), "belongs in [deferred]"), True),
        # Leaving: the frozen list's [deferred] only claimed; any other unit claimed, or named with a decision row.
        ("a unit of the frozen [deferred] leaving claimed with a test passes", clean(frozen("", held, tests=cites)), True),
        ("a unit of the frozen [deferred] leaving out of scope fails, even with a decision", says(frozen("", held, ruled, files=rows), "without being claimed", out), True),
        ("a unit leaving out of scope by name with a decision passes", clean(frozen("", added, ruled, files=rows), out), True),
        ("a unit leaving out of scope with no decision fails", says(frozen("", added, record), "left the list as out-of-scope", out), True),
        ("a unit leaving out of scope by its section fails", clean(frozen("", added, ruled, files=rows), (out[0], False)), False),
        ("a unit of a [[units]] record leaving out of scope with no decision fails", clean(frozen("", "", record), out), False),
        ("a decision row that does not exist fails", clean(frozen("", added, ruled), out), False),
        ("a decision row about another matter fails", clean(frozen("", added, ruled, files=other), out), False),
        # A claimed unit's evidence.
        ("a claimed unit with a test passes", clean(frozen("", added, tests=cites)), True),
        ("a claimed unit cited only in a comment fails", clean(frozen("", added, tests="# [RUN-0001]\n")), False),
        ("a test that only skips is no evidence", clean(frozen("", added, tests='test "[RUN-0001] x":\n  skip()\n')), False),
        ("a test that starts by skipping is no evidence", clean(frozen("", added, tests='test "[RUN-0001] x":\n  skip()\n  check true\n')), False),
        ("a test under when false is no evidence", clean(frozen("", added, tests='when false:\n  test "[RUN-0001] x":\n    check true\n')), False),
        ("a test under if false is no evidence", clean(frozen("", added, tests='if false:\n  test "[RUN-0001] x":\n    check true\n')), False),
        ("a test under an unknown define is no evidence", clean(frozen("", added, tests='when defined(neverSet):\n  test "[RUN-0001] x":\n    check true\n')), False),
        ("a test under a platform condition counts", clean(frozen("", added, tests='when defined(posix):\n  test "[RUN-0001] x":\n    check true\n')), True),
        ("a body file no suite includes is no evidence", clean(frozen("", added, files={"tests/zz_body.nim": cites})), False),
        ("a body file a suite includes counts", clean(frozen("", added, tests="include zz_body\n", files={"tests/zz_body.nim": cites})), True),
        ("a changed unit with no record fails", clean(frozen("", changed, tests=cites)), False),
        ("a changed unit with a record passes", clean(frozen("", changed, record, tests=cites)), True),
        ("a test inside a long string is no evidence", bool(text_tags(Layout.monorepo(tree("", tests=quoted)))), False),
        ("a test inside a block comment is no evidence", bool(text_tags(Layout.monorepo(tree("", tests=commented)))), False),
        ("every tag in a test name counts", text_tags(Layout.monorepo(tree("", tests=two))).keys() == {"TXT-0001", "TXT-0002"}, True),
        ("a tag outside a test name does not count", bool(text_tags(Layout.monorepo(tree("", tests='echo "[TXT-0001]"\n')))), False),
        # A text entry of the frozen list: deferred, or cleared with its evidence.
        ("a deleted text entry fails", says(frozen("", "[[text]]\n" + todo), "neither deferred nor cleared", ("claimed", False)), True),
        ("a todo entry cleared by reading passes", clean(frozen("", "[[text]]\n" + todo, "[[text]]\n" + read)), True),
        ("a behaviour entry cleared by reading fails", clean(frozen("", "[[text]]\n" + must, "[[text]]\n" + read)), False),
        ("a lowered behaviour entry may clear by reading", clean(frozen("", "[[text]]\n" + must, "[[text]]\n" + read + '[[lowered]]\nid = "TXT-0001"\ndecision = "G7"\n', files={"docs/DECISIONS.md": "### G7 on TXT-0001\n"})), True),
        ("a reading without what was compared fails", clean(frozen("", "[[text]]\n" + todo, "[[text]]\n" + read.replace('compared = "old and new text"\n', ""))), False),
        ("a reading with no kind fails", clean(frozen("", "[[text]]\n" + todo, "[[text]]\n" + read.replace('kind = "informative"\n', ""))), False),
        ("a guarded reading without a site fails", clean(frozen("", "[[text]]\n" + watch, "[[text]]\n" + read)), False),
        ("a guarded entry cannot be informative", clean(frozen("", "[[text]]\n" + watch, "[[text]]\n" + read + 'site = "tests/test_a.nim:1"\n')), False),
        ("a guarded reading that holds passes", clean(frozen("", "[[text]]\n" + watch, "[[text]]\n" + read.replace("informative", "holds") + 'site = "tests/test_a.nim:1"\nnamed = "the rule"\n', tests=plain)), True),
        ("`holds` naming no real test fails", clean(frozen("", "[[text]]\n" + watch, "[[text]]\n" + read.replace("informative", "holds") + 'site = "tests/test_a.nim:1"\nnamed = "another rule"\n', tests=plain)), False),
        ("`holds` outside the tests fails", clean(frozen("", "[[text]]\n" + todo, "[[text]]\n" + read.replace("informative", "holds") + 'site = "spec/pins.toml"\n')), False),
        ("a guarded site outside the code fails", clean(frozen("", "[[text]]\n" + watch, "[[text]]\n" + read.replace("informative", "removed") + 'site = "spec/pins.toml"\n')), False),
        ("a reword without its pair fails", clean(frozen("", "[[text]]\n" + todo + 'side = "new"\n', "[[text]]\n" + read.replace("informative", "reword"))), False),
        ("a reword naming itself fails", clean(frozen("", "[[text]]\n" + todo + 'side = "new"\n', "[[text]]\n" + read.replace("informative", "reword") + 'pair = "TXT-0001"\n')), False),
        ("`removed` on a new sentence fails", clean(frozen("", "[[text]]\n" + todo + 'side = "new"\n', "[[text]]\n" + read.replace("informative", "removed"))), False),
        ("a cleared entry names its test", not pending_findings(with_cleared(cleared, named), gated=live), True),
        ("a cleared entry without that test fails", not pending_findings(with_cleared(cleared, ""), gated=live), False),
        ("a cleared entry still in [deferred] fails", says(frozen('[deferred]\n"TXT-0001" = "5-7a"\n', "", cleared, tests=named), "still in [deferred]"), True),
        # A text entry that rides on a deferred unit.
        ("a text entry riding on a unit of its section passes", clean(frozen(rides, behind, ruled + rider, files=ledger), deferred), True),
        ("a text entry deferred with no rider record fails", clean(frozen(rides, behind, ruled, files=ledger), deferred), False),
        ("a text deferral with no decision row fails", clean(frozen(rides, behind, ruled + rider, files={**ledger, "docs/DECISIONS.md": "### G7 a decision on RUN-0001\n"}), deferred), False),
        ("a text entry riding on another section's unit fails", clean(frozen(rides, behind.replace("§1", "§2"), ruled + rider, files=ledger), deferred), False),
        ("a text entry riding on another work item's unit fails", clean(frozen(rides.replace('"TXT-0001" = "5-7a"', '"TXT-0001" = "5-7b"'), behind, ruled + rider, files=ledger), deferred), False),
        ("a text entry riding on a unit of another spec its sentence names, in the section named, passes", clean(frozen(rides, abroad("see LOGOS-MODULE-RUNTIME Section 1."), ruled + rider, files=ledger), deferred), True),
        ("a text entry riding on a unit of another spec its sentence does not name fails", clean(frozen(rides, abroad("x"), ruled + rider, files=ledger), deferred), False),
        ("a text entry riding on a unit of a spec its sentence names, outside the section named, fails", clean(frozen(rides, abroad("see LOGOS-MODULE-RUNTIME Section 2."), ruled + rider, files=ledger), deferred), False),
        ("an entry with no section whose lines are in one section rides on its unit", clean(derived("3, 5"), deferred), True),
        ("an entry with no section whose lines are in two sections fails", clean(derived("3, 12"), deferred), False),
        ("an old-side entry with no section fails", clean(derived("3, 5", "old"), deferred), False),
        ("an entry with no section and the line \"none\" fails", clean(derived("none"), deferred), False),
        ("the finding names the derived section", says(derived("12"), "(RUN §2, derived from its lines)"), True),
        ("a deferred text entry leaving with its unit's test passes", clean(frozen("", behind, ruled + rider + "[[text]]\n" + leaves, tests=both, files=ledger)), True),
        ("a deferred text entry leaving by a test without its unit fails", clean(frozen("", behind, ruled + rider + "[[text]]\n" + leaves, tests=named, files=ledger)), False),
        ("a deferred text entry leaving before its unit is claimed fails", says(frozen("", behind, ruled + rider + "[[text]]\n" + leaves, tests=both, files=ledger), "left [deferred] before", ("out-of-scope:x", True)), True),
        # deploydoc: a duty row's citation is named whole.
        ("a duty citation is named whole", names_cite("(IF l.1473; BCP l.360)", "BCP l.360"), True),
        ("a citation ending a sentence is named", names_cite("as BCP l.360.", "BCP l.360"), True),
        ("a longer line number does not name a shorter one", names_cite("BCP l.3600", "BCP l.360"), False),
        ("a range does not name the line it starts at", names_cite("BCP l.360-410", "BCP l.360"), False),
        ("another spec's citation does not name it", names_cite("RCA l.1", "CA l.1"), False),
        *package_cases,
    ]
    failed = [name for name, got, want in cases if got != want]
    for name in failed:
        print(f"pending self-test: {name} went wrong")
    if not failed:
        print(f"pending self-test: {len(cases)} cases")
    return 1 if failed else 0


def pending_layout(args) -> Layout:
    """[G675] The re-pin's files are core's (they stay in its `spec/` after the lift): core's run, which sees
    the SDK too, and the daemon's, which sees all three, check them; the SDK's cannot."""
    lay = layout_of(args)
    if lay.own not in (None, "core", "daemon"):
        raise UsageError("the re-pin's list is core's: run pending from core (with --sdk-root), the daemon or the monorepo")
    return lay


def cmd_pending(args) -> int:
    """[re-pin P9] The list of what stays deferred past the re-pin is well formed, and what left the
    re-pin's frozen list has its evidence."""
    if args.self_test:
        return pending_self_test()
    lay = pending_layout(args)
    left: list[str] = []
    findings = pending_findings(lay, digest=BASELINE_SHA256, left=left)
    for f in findings:
        print(f)
    deferred = load_toml(lay.root("core") / PENDING_FILE).get("deferred", {})
    riders = sum(1 for uid in deferred if TEXT_ID_RE.fullmatch(uid))
    print(f"{PENDING_FILE}: {len(deferred) - riders} units and {riders} text entries deferred; {len(findings)} findings")
    unseen = [p for p in PACKAGE_ORDER if p not in lay.dirs]
    if unseen:
        print(f"pending: {lay.own}: {len(set(left))} entries rest on the {' and '.join(unseen)}'s tree, judged in the daemon's run")
    elif lay.own is not None:
        print(f"pending: {lay.own}: every entry judged, over {', '.join(lay.packages)}")
    return 1 if findings else 0


def main() -> int:
    ap = argparse.ArgumentParser(prog="spectrace")
    ap.add_argument(
        "--root",
        default=".",
        help="the root of the package --package names (sdk, . or daemon in the monorepo); without --package, the monorepo's",
    )
    ap.add_argument("--package", choices=PACKAGE_ORDER, help="check this package, with its upstreams at their roots (G670)")
    ap.add_argument("--sdk-root", metavar="DIR", help="the SDK's root: core's and the daemon's upstream")
    ap.add_argument("--core-root", metavar="DIR", help="core's root: the daemon's upstream")
    ap.add_argument("--spec-dir", metavar="DIR", help="mirrors.toml, pins.toml and mirrors/ (default: <root>/spec)")
    ap.add_argument("--src-dir", metavar="DIR", help="the package's sources, relative to --root, as its tree declares them (default: src; . for the SDK and the daemon after the lift)")
    ap.add_argument("--sdk-src-dir", metavar="DIR", help="the SDK's sources, relative to --sdk-root (default: src)")
    ap.add_argument("--core-src-dir", metavar="DIR", help="core's sources, relative to --core-root (default: src)")
    ap.add_argument(
        "--lift-map",
        metavar="FILE",
        help="the planned [[move]]s, in monorepo paths (default: the monorepo's, without --package; none with it)",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("sync", "check", "mirror", "pins"):
        p = sub.add_parser(name)
        env_specs = os.environ.get("SPECTRACE_SPECS")
        p.add_argument(
            "--specs",
            default=env_specs,
            required=env_specs is None and name not in ("mirror", "pins"),
            help="docs/logos-core/raw of the spec revision (default: $SPECTRACE_SPECS)",
        )
        if name == "sync":
            p.add_argument(
                "--rev",
                default=os.environ.get("SPECTRACE_REV"),
                help="spec revision recorded in the ledger (default: $SPECTRACE_REV, then <specs>/.spec-rev)",
            )
            p.add_argument("--quiet", action="store_true")
        if name in ("mirror", "pins"):
            p.add_argument("--write", action="store_true")
            p.add_argument(
                "--base-spec",
                action="append",
                default=[],
                metavar="DIR",
                help="a base package's spec/ directory, whose sets must be disjoint from this root's (DECISIONS G459)",
            )
            p.add_argument("--self-test", action="store_true", help="check the disjointness rules on planted sets")
    x = sub.add_parser("extract", help="the SDK's extract of core's ledgers (G671): check it, or --write it")
    x.add_argument("--write", action="store_true")
    sub.add_parser("deploydoc", help="check the daemon's docs/DEPLOYMENT.md against the claims (DECISIONS G309, G673)")
    o = sub.add_parser("owners", help="each unit has one owning package")
    o.add_argument("--self-test", action="store_true", help="check the lint on planted violations")
    o.add_argument("--lift", action="store_true", help="X0.9's entry condition: also fail on any pending entry (G461)")
    n = sub.add_parser("pending", help="check the list of what stays deferred past the re-pin")
    n.add_argument("--self-test", action="store_true", help="check the list's rules on planted violations")
    g = sub.add_parser("gate", help="a package's gate; without --package, every package's claims")
    g.add_argument("--self-test", action="store_true", help="check the gates across roots on planted trees")
    i = sub.add_parser("implementation", help="the daemon's gate over all three packages' trees (G672)")
    for parser in (g, i):
        parser.add_argument("--show", type=int, default=20, help="missing units listed per spec")
        parser.add_argument(
            "--closed-tier",
            action="append",
            default=[],
            metavar="N",
            help="fail on any status deferred:tier-N (repeatable)",
        )
    args = ap.parse_args()
    try:
        return run(args)
    except UsageError as e:
        print(f"spectrace: {e}")
        return 2


def run(args) -> int:
    return {
        "sync": cmd_sync,
        "check": cmd_check,
        "extract": cmd_extract,
        "mirror": cmd_mirror,
        "pins": cmd_pins,
        "gate": cmd_gate,
        "implementation": cmd_implementation,
        "deploydoc": cmd_deploydoc,
        "owners": cmd_owners,
        "pending": cmd_pending,
    }[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
