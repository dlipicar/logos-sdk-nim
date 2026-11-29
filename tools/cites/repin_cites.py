#!/usr/bin/env python3
"""Rewrite the spec line cites the pre-lift survey found stale at the 6cac8335 pin.

    repin_cites.py <repo> --phase 1|2 [--area a,b,...] [--table repin-table.tsv] [--base 199fd11] [--dry]

The table (built by the survey from its reading of tree 199fd11) has one row per changed line:
`phase area file old new rows`, where `old` and `new` are the line without its leading whitespace.
A row is keyed on its file and its whole line text (the cite and the clause around it), never on a
line number, so it finds its line wherever later commits moved it in the file. Per row:

- `applied`: every line of the file whose text (leading whitespace aside) is `old` becomes `new`;
- `already`: no line is `old` but some line is `new`, or, for a phase-1 row, the phase-2 result of
  `new` (an earlier run, or a branch that did it);
- `unmatched`: neither; the line was changed since 199fd11, so it is left for a reader.

A file moved since `--base` is followed through git's rename detection; a file that is gone is
searched for the unique line `old` in every tracked file. Lines the table does not name are never
touched, so cites written against 6cac8335 since come through as they are, and a second run changes
nothing. Phase 1 is the mechanical line-map rewrites, phase 2 the hand-read ones; run them in order.

After the rewrite, every ```cddl block of a tracked .md file that equalled, before this run, a .cddl
file this run changed is replaced by that file's new text (the docs' verbatim copies). The lcn-gen
outputs that embed .cddl text are not touched: run `nimble regen` afterwards (the script says when).
"""
import argparse, collections, csv, re, subprocess, sys
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument("repo")
ap.add_argument("--phase", type=int, required=True, choices=(1, 2))
ap.add_argument("--area", default="")
ap.add_argument("--table", default=str(Path(__file__).with_name("repin-table.tsv")))
ap.add_argument("--base", default="199fd11")
ap.add_argument("--dry", action="store_true")
a = ap.parse_args()
R = Path(a.repo)


def git(*args):
    return subprocess.run(["git", "-C", str(R), *args], capture_output=True, text=True, check=True).stdout


areas = set(filter(None, a.area.split(",")))
table = list(csv.DictReader(open(a.table, encoding="utf-8"), delimiter="\t", quoting=csv.QUOTE_NONE))
rows = [r for r in table if int(r["phase"]) == a.phase and (not areas or r["area"] in areas)]
# A line that both phases rewrite reads, after phase 2, as phase 2's result: a re-run of phase 1 counts
# that text as done too.
later = {(r["file"], r["old"]): r["new"] for r in table if int(r["phase"]) > a.phase}
tracked = set(filter(None, git("ls-files").split("\n")))
renames = {}
try:
    for ln in git("diff", "-M", "--name-status", a.base, "HEAD").split("\n"):
        p = ln.split("\t")
        if p[0].startswith("R") and len(p) == 3:
            renames[p[1]] = p[2]
except subprocess.CalledProcessError:
    pass

texts, orig = {}, {}


def load(f):
    if f not in texts:
        texts[f] = (R / f).read_text(encoding="utf-8").split("\n")
        orig[f] = list(texts[f])
    return texts[f]


def strip(ln):
    return ln[len(ln) - len(ln.lstrip()):]


count = collections.Counter()
for r in rows:
    f = r["file"]
    where = renames.get(f, f)
    if where not in tracked:
        hits = [g for g in tracked if g.rsplit(".", 1)[-1] == f.rsplit(".", 1)[-1]
                and any(ln.lstrip() == r["old"] for ln in load(g))]
        if len(hits) != 1:
            print(f"UNMATCHED\t{f}\t(file gone; {len(hits)} candidates)\t{r['old'][:100]}")
            count["unmatched"] += 1
            continue
        where = hits[0]
        print(f"MOVED\t{f} -> {where}")
    L = load(where)
    n = 0
    for k, ln in enumerate(L):
        if ln.lstrip() == r["old"]:
            L[k] = ln[: len(ln) - len(ln.lstrip())] + r["new"]
            n += 1
    if n:
        count["applied"] += 1
        count["lines"] += n
    elif any(ln.lstrip() in (r["new"], later.get((r["file"], r["new"]))) for ln in L):
        count["already"] += 1
    else:
        print(f"UNMATCHED\t{where}\t{r['old'][:120]}")
        count["unmatched"] += 1

changed = [f for f in texts if texts[f] != orig[f]]
cddl_before = {f: "\n".join(orig[f]) for f in changed if f.endswith(".cddl")}
fences = 0
if cddl_before:
    for d in sorted(g for g in tracked if g.endswith(".md")):
        t = "\n".join(load(d))
        if "```cddl\n" not in t:
            continue
        out, i = [], 0
        for m in re.finditer(r"```cddl\n(.*?)```", t, re.S):
            src = [f for f, before in cddl_before.items() if before == m.group(1)]
            if len(src) == 1:
                out += [t[i:m.start(1)], "\n".join(texts[src[0]])]
                i = m.end(1)
                fences += 1
        out.append(t[i:])
        texts[d] = "".join(out).split("\n")
    changed = [f for f in texts if texts[f] != orig[f]]

if not a.dry:
    for f in changed:
        (R / f).write_text("\n".join(texts[f]), encoding="utf-8")
print(f"phase {a.phase} areas {','.join(sorted(areas)) or 'all'}: rows {len(rows)}, applied {count['applied']} "
      f"({count['lines']} lines), already {count['already']}, unmatched {count['unmatched']}; "
      f"fence blocks resynced {fences}; files changed {len(changed)}{' (dry run)' if a.dry else ''}")
if any(f.endswith(".cddl") for f in changed):
    print("A .cddl file changed: run `nimble regen` (lcn-gen outputs embed its text).")
