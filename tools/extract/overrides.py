#!/usr/bin/env python3
"""Prints the flags that point a checkout's flake inputs of ours at the sibling checkouts (X0.9).

  python3 -I tools/extract/overrides.py [<checkout>] [--workspace DIR]
  nix build $(python3 -I tools/extract/overrides.py) '.#checks.<system>.<check>'

[IMPL; stepW2-X-plan §6's `flake.lock` row; Fable's review of X0.9-tools §6, taken by planning,
2026-11-27] Core's and the daemon's flakes name the SDK (and the daemon core) by address, and none
is fetched before its push. Until `nix flake lock` writes a repository's lock after its upstream's
push, every local command overrides those inputs with the sibling checkouts and writes no lock.
This prints, for each of our packages that the checkout's nimble.lock names and its flake.nix takes
as an input,

  --override-input <repository> git+file://<workspace>/<repository>?rev=<the lock's revision>

and then `--no-write-lock-file`, on one line. The revision is the lock's, because the flake reader
asserts an input's revision against it (stepW2-X-spike S-X4): an override at another commit fails
evaluation. `git+file:`, never `path:`, which copies the checkout into the store on each run and
skips the assertion. The workspace is the checkout's parent unless `--workspace` says otherwise.

It refuses a checkout with no nimble.lock, a lock that names none of our packages (relock first:
bump.py), an entry not in the one spelling (lint-packaging's), and a sibling that is not a git
checkout or lacks the lock's commit.
"""

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
import urllib.parse

sys.dont_write_bytecode = True
LINT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lint")


class OverrideError(Exception):
    pass


def load_packaging():
    spec = importlib.util.spec_from_file_location("packaging", os.path.join(LINT, "packaging.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


packaging = load_packaging()


def takes_input(flake, name):
    """Whether flake.nix declares input `name` (`name.url = ...` or `name = { ... }`)."""
    return re.search(r"(?m)^\s*" + re.escape(name) + r"(\.url\s*=|\s*=\s*\{)", flake) is not None


def overrides(checkout, workspace=None):
    checkout = os.path.abspath(checkout)
    workspace = os.path.abspath(workspace or os.path.dirname(checkout))
    lock_path = os.path.join(checkout, "nimble.lock")
    if not os.path.isfile(lock_path):
        raise OverrideError(f"{checkout} has no nimble.lock")
    with open(lock_path) as fh:
        packages = json.load(fh).get("packages", {})
    flake_path = os.path.join(checkout, "flake.nix")
    flake = open(flake_path).read() if os.path.isfile(flake_path) else ""
    flags = []
    for name, entry in sorted(packages.items()):
        url = entry.get("url", "")
        if not packaging.ADDRESS.search(url):
            continue
        if not packaging.CANONICAL_NIMBLE.match(url):
            raise OverrideError(f"{name}: `{url}` is not an address in the one spelling")
        repository = url.rsplit("/", 1)[1]
        if not takes_input(flake, repository):
            continue
        rev = entry.get("vcsRevision", "")
        sibling = os.path.join(workspace, repository)
        if not os.path.isdir(os.path.join(sibling, ".git")):
            raise OverrideError(f"{name}: no checkout {sibling}")
        found = subprocess.run(["git", "-C", sibling, "cat-file", "-e", rev + "^{commit}"], capture_output=True)
        if not rev or found.returncode != 0:
            raise OverrideError(f"{name}: {sibling} has no commit {rev or '(none in the lock)'}")
        flags += ["--override-input", repository, f"git+file://{urllib.parse.quote(sibling)}?rev={rev}"]
    if not flags:
        raise OverrideError(f"{checkout}: its nimble.lock names none of our packages that its flake.nix takes (relock first: bump.py)")
    return flags + ["--no-write-lock-file"]


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("checkout", nargs="?", default=".")
    ap.add_argument("--workspace", help="where the sibling checkouts are (default: the checkout's parent)")
    a = ap.parse_args()
    try:
        print(" ".join(overrides(a.checkout, a.workspace)))
    except (OverrideError, OSError, ValueError) as e:
        print(f"overrides: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
