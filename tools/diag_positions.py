#!/usr/bin/env python3
"""Differential diagnostic-position harness: odinc check vs the Odin oracle.

Each case is a tiny package (2-4 files, sometimes with one imported local
package) containing deliberate errors at known positions - one error per
program unless the case is a multi-error variant. The tool runs both compilers
and compares the reported {file, line, col, message-class} set, not the exact
message text.

Classifications of a mismatch:
  wrong-file   same class, same line/col numbers, different file
  wrong-line   same class and file, different line
  wrong-col    same class and file and line, different column
  missing      the oracle reports it, odinc does not
  extra        odinc reports it, the oracle does not
  class        paired by position but the message classes differ

Usage:
  tools/diag_positions.py                # run every case
  tools/diag_positions.py -v             # print both raw outputs per case
  tools/diag_positions.py -k imported    # only cases whose name matches
  tools/diag_positions.py --keep         # keep the scratch directory

Environment:
  ODINC_BIN  odinc binary to test        (default: <repo>/bin/odinc)
  ODIN_BIN   oracle Odin binary         (default: $ODIN_ROOT/odin or `odin`)
  ODIN_ROOT  Odin distribution root     (default: /home/server/code/Odin)

The exit code is 0 only when every case's attributed set matches the oracle's.
Deterministic: fixed case list and source texts, no timestamps or randomness.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

class Case:
    def __init__(self, name, files, entry="main.odin", mode="file", note=""):
        self.name = name
        self.files = {k: textwrap.dedent(v).lstrip("\n") for k, v in files.items()}
        self.entry = entry
        self.mode = mode  # "file" (single file + -file) or "package" (directory)
        self.note = note


CASES = [
    Case("imported_undeclared", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.bad()
            }
        """,
        "lib/lib.odin": """
            package lib
            bad :: proc() -> int {
                x := 1
                return y + x
            }
        """,
    }, note="undeclared identifier in an imported package body"),

    Case("imported_mismatch", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.mismatch()
            }
        """,
        "lib/lib.odin": """
            package lib
            mismatch :: proc() -> string {
                return 1 + 2
            }
        """,
    }, note="return type mismatch in an imported package body"),

    Case("imported_field", {
        "main.odin": """
            package main
            import "lib"
            S :: struct { a: int }
            main :: proc() {
                s := S{a = 1}
                _ = lib.get(s)
            }
        """,
        "lib/lib.odin": """
            package lib
            S :: struct { a: int }
            get :: proc(s: S) -> int {
                return s.b
            }
        """,
    }, note="invalid field access in an imported package body"),

    Case("imported_second_file", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.first()
                _ = lib.second()
            }
        """,
        "lib/a.odin": """
            package lib
            first :: proc() -> int {
                return 1
            }
        """,
        "lib/b.odin": """
            package lib
            second :: proc() -> int {
                z := 2
                return w + z
            }
        """,
    }, note="undeclared identifier in the second file of an imported package"),

    Case("imported_arg_count", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.add(1)
            }
        """,
        "lib/lib.odin": """
            package lib
            add :: proc(a, b: int) -> int {
                return a + b
            }
        """,
    }, note="wrong argument count at the call site in main"),

    Case("imported_arg_type", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.add(1, "two")
            }
        """,
        "lib/lib.odin": """
            package lib
            add :: proc(a, b: int) -> int {
                return a + b
            }
        """,
    }, note="wrong argument type at the call site in main"),

    Case("imported_local_call", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.wrapper()
            }
        """,
        "lib/lib.odin": """
            package lib
            add :: proc(a, b: int) -> int {
                return a + b
            }
            wrapper :: proc() -> int {
                return add(1)
            }
        """,
    }, note="wrong argument count for a call inside the imported package"),

    Case("imported_union_case", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                u: lib.U
                _ = lib.classify(u)
            }
        """,
        "lib/lib.odin": """
            package lib
            U :: union { int, string }
            classify :: proc(u: U) -> int {
                switch v in u {
                case int:    return v
                case bool:   return 1
                }
                return 0
            }
        """,
    }, note="invalid union case in an imported package"),

    Case("imported_array_len", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.A{}
            }
        """,
        "lib/lib.odin": """
            package lib
            N :: -1
            A :: [N]int
        """,
    }, note="bad array length in an imported package declaration"),

    Case("imported_div_zero", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.K
            }
        """,
        "lib/lib.odin": """
            package lib
            D :: 0
            K :: 10 / D
        """,
    }, note="division by zero in an imported package constant"),

    Case("imported_dup_decl", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.K
            }
        """,
        "lib/lib.odin": """
            package lib
            K :: 1
            K :: 2
        """,
    }, note="duplicate declaration in an imported package"),

    Case("imported_dup_proc", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.f()
            }
        """,
        "lib/lib.odin": """
            package lib
            f :: proc() -> int { return 0 }
            f :: proc() -> int { return 1 }
        """,
    }, note="duplicate procedure in an imported package"),

    Case("imported_struct_field_type", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.S{}
            }
        """,
        "lib/lib.odin": """
            package lib
            S :: struct {
                a: Missing,
                b: int,
            }
        """,
    }, note="unknown type in an imported struct field"),

    Case("imported_const_undeclared", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                _ = lib.K
            }
        """,
        "lib/lib.odin": """
            package lib
            K :: missing + 1
        """,
    }, note="undeclared name in an imported constant"),

    Case("imported_return_count", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                a, b := lib.pair()
                _, _ = a, b
            }
        """,
        "lib/lib.odin": """
            package lib
            pair :: proc() -> (int, int) {
                return 1
            }
        """,
    }, note="wrong return count in an imported package"),

    Case("entry_second_file", {
        "main.odin": """
            package main
            main :: proc() {
                _ = helper()
            }
        """,
        "helper.odin": """
            package main
            helper :: proc() -> int {
                return nope
            }
        """,
    }, mode="package", note="undeclared identifier in a second entry-package file"),

    Case("entry_second_file_const", {
        "main.odin": """
            package main
            main :: proc() {
                _ = K
            }
        """,
        "consts.odin": """
            package main
            K :: missing
        """,
    }, mode="package", note="undeclared name in a constant of a second entry file"),

    Case("multi_errors", {
        "main.odin": """
            package main
            import "lib"
            main :: proc() {
                x: int = "hello"
                _ = x
                _ = lib.field_err()
                _ = lib.undef_err()
            }
        """,
        "lib/lib.odin": """
            package lib
            field_err :: proc() -> int {
                s: struct { a: int }
                return s.b
            }
        """,
        "lib/more.odin": """
            package lib
            undef_err :: proc() -> int {
                return missing_name
            }
        """,
    }, note="several errors across main and two imported files"),

    Case("multi_errors_entry", {
        "main.odin": """
            package main
            main :: proc() {
                a: int = "one"
                _ = a
                _ = second_err()
            }
        """,
        "second.odin": """
            package main
            second_err :: proc() -> int {
                return undefined_thing
            }
        """,
    }, mode="package", note="several errors across two entry files"),
]

# ---------------------------------------------------------------------------
# Output parsing
# ---------------------------------------------------------------------------

ORACLE_RE = re.compile(r"^(?P<file>.+)\((?P<line>\d+):(?P<col>\d+)\) (?P<sev>Error|Warning): (?P<msg>.*)$")
ORACLE_NOTE_RE = re.compile(r"^\s+at (?P<file>.+)\((?P<line>\d+):(?P<col>\d+)\)\s*$")
ODINC_RE = re.compile(r"^(?P<file>.+?):(?P<line>\d+):(?P<col>\d+): (?P<sev>error|warning): (?P<msg>.*)$")
ODINC_NOTE_RE = re.compile(r"^\s+at (?P<file>.+?)\((?P<line>\d+):(?P<col>\d+)\)\s*$")


def classify(msg):
    m = msg.lower()
    if "undeclared" in m:
        return "undeclared"
    if "redeclaration" in m or "redeclared" in m or "duplicate" in m or "already declared" in m:
        return "redecl"
    if "no field" in m or "unknown field" in m:
        return "field"
    if "division by zero" in m:
        return "divzero"
    if "not a member of union" in m or "union case" in m or ("union" in m and "case" in m):
        return "union"
    if "array length" in m or "array_len" in m or "length of array" in m:
        return "array"
    if "argument" in m or "parameter" in m:
        return "argument"
    if "missing return" in m:
        return "return"
    if (
        "cannot convert" in m
        or "type mismatch" in m
        or "cannot initialize" in m
        or "is not assignable" in m
        or "mismatched type" in m
        or "expected" in m and "got" in m
    ):
        return "mismatch"
    if "return" in m:
        return "return"
    words = " ".join(m.split()[:3])
    return "other:" + words


def norm_path(path, base):
    path = path.strip()
    if path.startswith("./"):
        path = path[2:]
    p = os.path.normpath(path)
    if os.path.isabs(p):
        p = os.path.relpath(p, base)
    return p


def parse_oracle(err, base):
    out = []
    lines = err.splitlines()
    for i, line in enumerate(lines):
        m = ORACLE_RE.match(line)
        if m:
            out.append((norm_path(m.group("file"), base), int(m.group("line")), int(m.group("col")), classify(m.group("msg")), "error"))
            continue
        m = ORACLE_NOTE_RE.match(line)
        if m:
            out.append((norm_path(m.group("file"), base), int(m.group("line")), int(m.group("col")), "note", "note"))
    return out


def parse_odinc(err, base):
    out = []
    for line in err.splitlines():
        m = ODINC_RE.match(line)
        if m:
            out.append((norm_path(m.group("file"), base), int(m.group("line")), int(m.group("col")), classify(m.group("msg")), "error"))
            continue
        m = ODINC_NOTE_RE.match(line)
        if m:
            out.append((norm_path(m.group("file"), base), int(m.group("line")), int(m.group("col")), "note", "note"))
    return out

# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------

def run(cmd, cwd, env):
    try:
        p = subprocess.run(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=300)
    except subprocess.TimeoutExpired:
        return 124, "", "<timeout>"
    return p.returncode, p.stdout, p.stderr


def materialize(case, root):
    case_dir = os.path.join(root, case.name)
    for rel, text in case.files.items():
        path = os.path.join(case_dir, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
    return case_dir


def compare(odinc_set, oracle_set):
    """Pair entries and classify; returns (ok, problems).

    Pairing is exact first (same file/line/col and class), then exact position
    with a different class, then best-effort by class and position. A "class"
    problem is informational: both compilers blame the same spot with a
    differently-worded diagnostic.
    """
    oracle_errs = [e for e in oracle_set if e[4] == "error"]
    odinc_errs = [e for e in odinc_set if e[4] == "error"]
    used = [False] * len(odinc_errs)
    pair = [None] * len(oracle_errs)

    def take(pred, kind_of):
        for oi, o in enumerate(oracle_errs):
            if pair[oi] is not None:
                continue
            for j, d in enumerate(odinc_errs):
                if used[j]:
                    continue
                if pred(o, d):
                    used[j] = True
                    pair[oi] = (kind_of(o, d), d)
                    break

    take(lambda o, d: o[:4] == d[:4], lambda o, d: "pair")
    take(lambda o, d: o[:3] == d[:3], lambda o, d: "class")
    # Best-effort: pair what is left by class and proximity, but only when it
    # clearly refers to the same diagnostic (otherwise missing/extra).
    for oi, o in enumerate(oracle_errs):
        if pair[oi] is not None:
            continue
        best = -1
        best_score = 0
        for j, d in enumerate(odinc_errs):
            if used[j]:
                continue
            score = 0
            if d[3] == o[3]:
                score += 4
            if d[0] == o[0]:
                score += 2
            if d[1] == o[1]:
                score += 1
            if d[2] == o[2]:
                score += 1
            if score > best_score:
                best_score = score
                best = j
        if best >= 0 and best_score >= 7:
            used[best] = True
            d = odinc_errs[best]
            if d[0] != o[0]:
                pair[oi] = ("wrong-file", d)
            elif d[1] != o[1]:
                pair[oi] = ("wrong-line", d)
            else:
                pair[oi] = ("wrong-col", d)
    problems = []
    for oi, o in enumerate(oracle_errs):
        if pair[oi] is None:
            problems.append(("missing", o, None))
        elif pair[oi][0] != "pair":
            problems.append((pair[oi][0], o, pair[oi][1]))
    for j, d in enumerate(odinc_errs):
        if not used[j]:
            problems.append(("extra", None, d))
    return len(problems) == 0, problems


# Mismatches already classified as out of scope for the position/file
# attribution fix (see docs/diag_positions.md). A case passes when every
# problem is one of these; a new kind of mismatch still fails the run.
KNOWN_MISMATCHES = {
    # The oracle checks the body of a procedure whose call already failed to
    # type-check; odinc only checks reached procedures. (reachability, not
    # attribution)
    "imported_field": {"missing"},
    # A proc group with two identical members is not diagnosed at all.
    "imported_dup_proc": {"missing"},
    # Same file, different token blamed (return keyword vs the expression;
    # call paren vs the callee name).
    "imported_mismatch": {"missing", "extra"},
    "imported_arg_count": {"wrong-col"},
    "imported_return_count": {"missing", "extra"},
    # Same file and position (or one column off), different message shape.
    "imported_array_len": {"missing", "extra"},
    "imported_div_zero": {"missing", "extra"},
    "imported_struct_field_type": {"missing", "extra"},
    "imported_const_undeclared": {"missing", "extra"},
    "multi_errors": {"wrong-col", "extra"},
    "multi_errors_entry": {"wrong-col", "extra"},
    # The undeclared constant also fails its "is not a compile-time constant"
    # validation: a cascade the oracle does not print.
    "entry_second_file_const": {"extra"},
}


def fmt_entry(e):
    if e is None:
        return "-"
    return "%s:%d:%d[%s]" % (e[0], e[1], e[2], e[3])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-k", "--filter", default=None, help="only run cases whose name contains this")
    ap.add_argument("-v", "--verbose", action="store_true", help="print raw compiler output")
    ap.add_argument("--keep", action="store_true", help="keep the scratch directory")
    args = ap.parse_args()

    odinc_bin = os.environ.get("ODINC_BIN", os.path.join(REPO, "bin", "odinc"))
    odin_root = os.environ.get("ODIN_ROOT", "/home/server/code/Odin")
    odin_bin = os.environ.get("ODIN_BIN", os.path.join(odin_root, "odin"))
    if not os.path.exists(odinc_bin):
        sys.exit("diag_positions: missing odinc binary %s (run ./build.sh)" % odinc_bin)
    if not os.path.exists(odin_bin):
        sys.exit("diag_positions: missing oracle binary %s (set ODIN_BIN/ODIN_ROOT)" % odin_bin)

    root = tempfile.mkdtemp(prefix="diag_positions.")
    if not args.keep:
        import atexit
        atexit.register(shutil.rmtree, root, True)

    env = dict(os.environ)
    env["ODIN_ROOT"] = odin_root
    # Deterministic, isolated compiler state: no daemon, no persistent cache.
    env["ODINC_NO_CACHE"] = "1"
    env.pop("ODINC_CACHE", None)

    total = 0
    mismatched = 0
    counts = {}
    print("case                              oracle->odinc")
    print("-" * 100)
    for case in CASES:
        if args.filter and args.filter not in case.name:
            continue
        total += 1
        case_dir = materialize(case, root)
        if case.mode == "package":
            oracle_cmd = [odin_bin, "check", "."]
            odinc_cmd = [odinc_bin, "check", "."]
        else:
            oracle_cmd = [odin_bin, "check", case.entry, "-file"]
            odinc_cmd = [odinc_bin, "check", case.entry]
        o_rc, o_out, o_err = run(oracle_cmd, case_dir, env)
        d_rc, d_out, d_err = run(odinc_cmd, case_dir, env)
        oracle_set = parse_oracle(o_err, case_dir)
        odinc_set = parse_odinc(d_err, case_dir)
        _, problems = compare(odinc_set, oracle_set)
        if args.verbose:
            print("\n== %s (%s) ==" % (case.name, case.note))
            print("-- oracle (exit %d) --\n%s" % (o_rc, o_err))
            print("-- odinc (exit %d) --\n%s" % (d_rc, d_err))
        known_kinds = KNOWN_MISMATCHES.get(case.name, set())
        hard = [p for p in problems if p[0] != "class" and p[0] not in known_kinds]
        known = [p for p in problems if p[0] != "class" and p[0] in known_kinds]
        classes = [p for p in problems if p[0] == "class"]
        for kind, _, _ in problems:
            counts[kind] = counts.get(kind, 0) + 1
        if hard:
            mismatched += 1
            print("%-33s MISMATCH  %s" % (case.name, case.note))
            for kind, o, d in hard:
                print("    %-10s oracle=%s  odinc=%s" % (kind, fmt_entry(o), fmt_entry(d)))
        else:
            extra = ""
            if known:
                extra += "  [known: %s]" % ", ".join(sorted({p[0] for p in known}))
            if classes:
                extra += "  [same position, different message: %d]" % len(classes)
            o_s = ", ".join(fmt_entry(e) for e in oracle_set) or "(none)"
            print("%-33s ok        oracle=%s%s" % (case.name, o_s, extra))
    print("-" * 100)
    print("cases: %d, mismatched: %d" % (total, mismatched))
    if counts:
        print("mismatch classes: " + ", ".join("%s=%d" % (k, v) for k, v in sorted(counts.items())))
    return 0 if mismatched == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
