#!/usr/bin/env python3
"""Check that every taint source and sink name used in the code has a pref.

Collects the names passed to MarkTaintSource*/ReportTaintSink/JS_ReportTaintSink
(and to wrappers that forward a const char* name to them), then compares them
with the kSourcePrefs/kSinkPrefs tables in dom/tainting/nsTaintingUtils.cpp and
the tainting.source.*/tainting.sink.* prefs in StaticPrefList.yaml.

Exits non-zero if a name has no table entry, or tables and prefs disagree.
Run from anywhere inside the tree: python3 taint/misc/check_taint_prefs.py
"""

import argparse
import os
import re
import subprocess
import sys
from collections import defaultdict

UTILS = "dom/tainting/nsTaintingUtils.cpp"
YAML = "modules/libpref/init/StaticPrefList.yaml"

# Entry points taking the name as a const char*. The name follows the string
# (or value/flow) argument, which may itself follow a JSContext.
SOURCE_APIS = {
    "MarkTaintSource",
    "MarkTaintSourceElement",
    "MarkTaintSourceAttribute",
}
SINK_APIS = {"ReportTaintSink", "JS_ReportTaintSink"}

# Calls whose name is intentionally chosen at runtime: the foxhound_sink test
# hook in String.cpp reports to a sink named by script.
IGNORED_DYNAMIC = {("js/src/builtin/String.cpp", "JS_ReportTaintSink")}

PLAIN_LITERAL_RE = re.compile(r'(?<![A-Za-z0-9_])"((?:\\.|[^"\\])*)"(?!\s*_ns)')
FUNC_DEF_RE = re.compile(
    r"(?:^|\n)[^\n;{}#]*?\b([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)\s*\(([^;{}()]*(?:\([^()]*\)[^;{}()]*)*)\)\s*(?:const\s*)?(?:override\s*)?\{"
)


def repo_root():
    return subprocess.check_output(
        ["git", "rev-parse", "--show-toplevel"], text=True
    ).strip()


def strip_comments(src):
    """Blank out comments, keeping offsets and string literals intact."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            out.append(src[i : j + 1])
            i = j + 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def split_args(src, open_paren):
    """Return (args, end) for the call whose '(' is at open_paren."""
    depth, i, start, args = 0, open_paren, open_paren + 1, []
    while i < len(src):
        c = src[i]
        if c in "\"'":
            j = i + 1
            while j < len(src) and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            i = j
        elif c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                args.append(src[start:i].strip())
                return args, i
        elif c == "," and depth == 1:
            args.append(src[start:i].strip())
            start = i + 1
        i += 1
    return None, i


def is_context(arg):
    return bool(
        re.search(r"\b(a?[cC]x|GetCurrentJSContext\(\))", arg)
    ) and not re.search(r"[\"&*]", arg)


def name_index(api, args):
    return 2 if args and is_context(args[0]) else 1


def git_grep_files(root, names):
    pattern = r"\b(" + "|".join(sorted(names)) + r")\s*\("
    res = subprocess.run(
        ["git", "grep", "-lE", pattern, "--", "*.cpp", "*.h", "*.mm", "*.c"],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )
    return [
        f for f in res.stdout.split() if f != UTILS and not f.startswith("taint/test/")
    ]


KEYWORDS = {"if", "for", "while", "switch", "catch", "return", "sizeof", "do", "else"}


def enclosing_function(src, offset):
    best = None
    for m in FUNC_DEF_RE.finditer(src, 0, offset):
        if m.group(1) not in KEYWORDS:
            best = m
    return best


def local_literals(src, fn, offset, ident):
    """Literals assigned to a local const char* ident before offset."""
    body = src[fn.end() : offset] if fn else src[max(0, offset - 2000) : offset]
    found = []
    for m in re.finditer(r"\bchar\s*\*\s*" + ident + r"\s*=\s*([^;]*);", body):
        found += PLAIN_LITERAL_RE.findall(m.group(1))
    return found


def scan(root):
    """Return ({kind: {name: [locations]}}, [dynamic call sites])."""
    apis = {n: ("source", None) for n in SOURCE_APIS}
    apis.update({n: ("sink", None) for n in SINK_APIS})
    used = {"source": defaultdict(list), "sink": defaultdict(list)}
    dynamic = []
    cache = {}
    scanned = set()

    while True:
        new = {}
        names = set(apis)
        for path in git_grep_files(root, names):
            if path not in cache:
                with open(
                    os.path.join(root, path), encoding="utf-8", errors="replace"
                ) as f:
                    cache[path] = strip_comments(f.read())
            src = cache[path]
            call_re = re.compile(
                r"(?<![\w:])(?:[\w:]*::)?(" + "|".join(sorted(names)) + r")\s*\("
            )
            for m in call_re.finditer(src):
                key = (path, m.start())
                if key in scanned:
                    continue
                prefix = src[max(0, m.start() - 200) : m.start()]
                if re.search(
                    r"\b(nsresult|void|bool|static|inline|extern|JS_PUBLIC_API)\s*$",
                    prefix,
                ):
                    continue  # declaration or definition
                args, _ = split_args(src, m.end() - 1)
                if args is None:
                    continue
                scanned.add(key)
                api = m.group(1)
                kind, idx = apis[api]
                if idx is None:
                    idx = name_index(api, args)
                if idx >= len(args):
                    continue
                arg = args[idx]
                line = src.count("\n", 0, m.start()) + 1
                loc = f"{path}:{line}"
                literals = PLAIN_LITERAL_RE.findall(arg)
                if literals:
                    for lit in literals:
                        used[kind][lit].append(loc)
                    continue
                ident = re.fullmatch(r"[A-Za-z_]\w*", arg)
                fn = enclosing_function(src, m.start()) if ident else None
                literals = local_literals(src, fn, m.start(), arg) if ident else []
                if literals:
                    for lit in literals:
                        used[kind][lit].append(loc)
                    continue
                if fn:
                    params = [p.strip() for p in fn.group(2).split(",")]
                    for pi, p in enumerate(params):
                        if re.search(r"char\s*\*\s*" + arg + r"$", p):
                            wrapper = fn.group(1).split("::")[-1]
                            if wrapper not in apis and wrapper not in new:
                                new[wrapper] = (kind, pi)
                            break
                    else:
                        fn = None
                if not fn and (path, api) not in IGNORED_DYNAMIC:
                    dynamic.append((loc, api, arg))
        if not new:
            return used, dynamic
        apis.update(new)


def parse_tables(root):
    with open(os.path.join(root, UTILS), encoding="utf-8") as f:
        src = f.read()
    tables = {}
    for kind, var in (("source", "kSourcePrefs"), ("sink", "kSinkPrefs")):
        m = re.search(var + r"\[\]\s*=\s*\{(.*?)\n\};", src, re.S)
        if not m:
            sys.exit(f"error: {var} not found in {UTILS}")
        tables[kind] = {
            n: g
            for n, g in re.findall(
                r'\{\s*"([^"]*)"\s*,\s*StaticPrefs::(\w+)\s*\}', m.group(1)
            )
        }
    return tables


def parse_yaml(root):
    with open(os.path.join(root, YAML), encoding="utf-8") as f:
        names = re.findall(r"^- name: (tainting\.(?:source|sink)\.\S+)", f.read(), re.M)
    return {n.replace(".", "_"): n for n in names}


def pref_for(kind, name):
    suffix = re.sub(r"\.+", ".", name.replace("(", ".").replace(")", "")).strip(".")
    return f"tainting.{kind}.{suffix}"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="list every name with its call sites",
    )
    opts = ap.parse_args()

    root = repo_root()
    used, dynamic = scan(root)
    tables = parse_tables(root)
    prefs = parse_yaml(root)
    errors = 0

    for kind in ("source", "sink"):
        table = tables[kind]
        if opts.verbose:
            print(f"{kind}s used in code:")
            for name in sorted(used[kind]):
                print(f"  {name}: {', '.join(used[kind][name])}")
        missing = sorted(set(used[kind]) - set(table))
        for name in missing:
            errors += 1
            pref = pref_for(kind, name)
            getter = pref.replace(".", "_")
            print(f"MISSING {kind} '{name}' ({', '.join(used[kind][name])})")
            print(f'    table: {{"{name}", StaticPrefs::{getter}}},')
            if getter not in prefs:
                print(f"    yaml:  - name: {pref}")
        for name in sorted(set(table) - set(used[kind])):
            print(f"warning: {kind} '{name}' has a pref but no call site was found")
        for name, getter in sorted(table.items()):
            if getter not in prefs:
                errors += 1
                print(
                    f"ERROR: {kind} '{name}' uses StaticPrefs::{getter}, which is not in {YAML}"
                )

    in_tables = {g for t in tables.values() for g in t.values()}
    for getter, pref in sorted(prefs.items()):
        if getter not in in_tables:
            errors += 1
            print(f"ERROR: pref {pref} is not referenced by kSourcePrefs/kSinkPrefs")

    for loc, api, arg in dynamic:
        print(f"warning: {loc}: {api} name '{arg}' is not a literal; check it by hand")

    total = sum(len(used[k]) for k in used)
    print(
        f"{total} names in code, {len(tables['source'])} source and "
        f"{len(tables['sink'])} sink prefs, {errors} error(s)"
    )
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
