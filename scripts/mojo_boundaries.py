#!/usr/bin/env python3
"""Module-boundary checker for Mojo (a tach-style check).

Scans `from pkg.mod import ...` / `import pkg.mod` lines, maps each file to a
top-level module, and checks every cross-module import against
`mojo-boundaries.toml`. Findings print as `[FAIL] path:line: message` so the
Trunk plugin can reuse tach's parse_regex.

Usage:
  mojo_boundaries.py check [--config mojo-boundaries.toml]
  mojo_boundaries.py init  [--root src --package mojo_otel --extra cmd=cmd]
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import tomllib

IMPORT_RE = re.compile(r"^\s*(?:from|import)\s+([A-Za-z_][\w]*)(?:\.(\w+))?")


def scan(base, root, package, extra):
    """Yield (path, line, src_module, dst_module) for cross-module imports."""
    roots = [(root, None)] + [(d, m) for d, m in extra.items()]
    for rdir, fixed in roots:
        top = os.path.join(base, rdir)
        for d, _, files in os.walk(top):
            for f in sorted(files):
                if not f.endswith((".mojo", "🔥")):
                    continue
                p = os.path.join(d, f)
                rel = os.path.relpath(p, top)
                src = fixed or rel.split(os.sep)[0].removesuffix(".mojo").removesuffix("🔥")
                with open(p, encoding="utf-8", errors="ignore") as fh:
                    for n, line in enumerate(fh, 1):
                        m = IMPORT_RE.match(line)
                        if not m or m.group(1) != package or not m.group(2):
                            continue
                        dst = m.group(2)
                        if dst != src:
                            yield os.path.relpath(p, base), n, src, dst


def find_cycles(edges):
    """Return sorted 2-node cycles (the common case) from {a: {b}}."""
    return sorted({tuple(sorted((a, b))) for a in edges for b in edges[a] if a in edges.get(b, ())})


def cmd_check(args):
    base = os.path.dirname(os.path.abspath(args.config)) or "."
    with open(args.config, "rb") as fh:
        cfg = tomllib.load(fh)
    s = cfg["settings"]
    mods = {m["name"]: set(m.get("depends_on", [])) for m in cfg["module"]}
    allowed_cycles = {tuple(sorted(c)) for c in s.get("allowed_cycles", [])}
    fails, edges = [], {}
    for path, line, src, dst in scan(base, s["root"], s["package"], s.get("extra", {})):
        edges.setdefault(src, set()).add(dst)
        if src not in mods:
            fails.append(f"[FAIL] {path}:{line}: module '{src}' is not declared in {args.config}")
        elif dst not in mods:
            fails.append(f"[FAIL] {path}:{line}: import of undeclared module '{dst}'")
        elif dst not in mods[src]:
            fails.append(f"[FAIL] {path}:{line}: '{src}' may not depend on '{dst}'")
    for a, b in find_cycles(edges):
        if (a, b) not in allowed_cycles:
            fails.append(f"[FAIL] {args.config}:1: dependency cycle between '{a}' and '{b}'")
    print("\n".join(dict.fromkeys(fails)), file=sys.stderr)
    return 1 if fails else 0


def cmd_init(args):
    extra = dict(e.split("=", 1) for e in args.extra)
    edges, names = {}, set()
    for _, _, src, dst in scan(".", args.root, args.package, extra):
        edges.setdefault(src, set()).add(dst)
        names |= {src, dst}
    out = ["[settings]", f'root = "{args.root}"', f'package = "{args.package}"']
    if extra:
        out.append("extra = { " + ", ".join(f'{k} = "{v}"' for k, v in extra.items()) + " }")
    cyc = find_cycles(edges)
    out.append("allowed_cycles = [" + ", ".join(f'["{a}", "{b}"]' for a, b in cyc) + "]")
    for n in sorted(names):
        deps = ", ".join(f'"{d}"' for d in sorted(edges.get(n, ())))
        out += ["", "[[module]]", f'name = "{n}"', f"depends_on = [{deps}]"]
    print("\n".join(out))
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--config", default="mojo-boundaries.toml")
    c.set_defaults(fn=cmd_check)
    i = sub.add_parser("init")
    i.add_argument("--root", default="src")
    i.add_argument("--package", required=True)
    i.add_argument("--extra", nargs="*", default=[])
    i.set_defaults(fn=cmd_init)
    args = ap.parse_args()
    sys.exit(args.fn(args))


if __name__ == "__main__":
    main()
