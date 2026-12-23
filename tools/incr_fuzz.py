#!/usr/bin/env python3
"""Randomized incremental differential stress for odinc.

Applies a seeded random walk of source edits to a program, rebuilding after
every step through the incremental daemon, and compares each result against
independent builds of the same source:

  * the strict gate: a fresh-cache build with the same cache feature set and
    the daemon off (ODINC_NO_INCREMENTAL=1) - must be byte-identical, and
  * a behavioral reference: an ODINC_NO_CACHE=1 build in the same directory -
    exit status and diagnostics must agree and the produced programs must
    behave identically. Its bytes are recorded but differ from a cache-mode
    build by design even on the baseline program (a pre-existing mode-family
    layout difference; see docs/incremental_plan.md), so a byte difference
    against it is only fatal with --strict-nocache.

Edit classes (only ones the compiler supports): comment and whitespace
edits, live-proc body edits, top-level const add/edit/remove, import alias
add/use/remove, dead-proc add/edit/rename-local/remove, global add/edit/
remove, a semantic error followed by its fix, #branch_location-bearing code,
generic instantiation edits (a new type argument, a changed default), a
reachable proc added and called in one edit, a still-referenced proc removed
(an error, then the fix) or uncalled/recalled, entry-spelling switches
(relative, ./relative, absolute, package directory), test-mode (-build-mode:
test) builds, daemon restarts (the next build resumes from the on-disk
session), a kill -9 of the daemon while a request is in flight, a request
racing a daemon that just retired on its memory budget, a constant added and
used by an edited body in the same request, and an import alias added
together with a signature edit in one request (the combination must fall
back). Every edit is snapshotted, so a step can undo the previous one and the
walk stays well formed.

Usage:
  ODIN_ROOT=/home/yuzer/code/Odin tools/incr_fuzz.py --compiler bin/odinc
  tools/incr_fuzz.py --workload hello,bst --seed 0,1,2 --steps 100
  tools/incr_fuzz.py --workload testing --seed 0 --steps 100   # -build-mode:test
  tools/incr_fuzz.py --workload ols --ols-root /home/yuzer/code/ols --steps 30
  tools/incr_fuzz.py --ref-mode same          # skip the no-cache reference
  tools/incr_fuzz.py --strict                 # layout-only diffs fail too
  tools/incr_fuzz.py --strict-nocache         # byte gate against no-cache too
  tools/incr_fuzz.py --save-layout            # keep the artifacts of layout diffs

The harness copies each workload into a scratch tree under TMPDIR (default
/var/tmp), gives it a private ODINC_CACHE_DIR and kills the incremental
daemons it started (matched by /proc/<pid>/exe plus the private cache dir in
their environment). Its scratch tree is removed at the end unless --keep is
given or a finding was recorded. A finding saves the produced binaries, the
record and the action log under <workdir>/findings/; the sequence is
reproducible with the --workload/--seed/--steps invocation it prints.
"""

import argparse
import copy
import hashlib
import json
import os
import random
import re
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

DEFAULT_OLS_ROOT = "/home/yuzer/code/ols"

# ---------------------------------------------------------------------------
# Workloads
# ---------------------------------------------------------------------------
# A workload is a source tree plus the anchors the edit generators use. Every
# anchor is replaced exactly once, and an edit that cannot apply (anchor moved
# or no longer unique) is simply skipped by the random walk.

HELLO = """package main

import "core:fmt"

LIMIT :: 10

add :: proc(a, b: int) -> int {
	return a + b
}

main :: proc() {
	total := 0
	for i in 0 ..< 10 {
		total = add(total, i)
	}
	fmt.println("hello", total)
}
"""


def bst_text():
    with open(os.path.join(REPO, "tests", "src", "bst.odin")) as f:
        return f.read()


def hello_workload():
    return {
        "name": "hello",
        "files": {"hello.odin": HELLO},
        "entry": "hello.odin",
        "edit_file": "hello.odin",
        "extra_args": [],
        "runnable": True,
        "proc_anchor": "main :: proc() {",
        "body": [
            ("total = add(total, i)", "total = add(total, i * 2)"),
            ('fmt.println("hello", total)', 'fmt.println("hello!", total)'),
            ("total := 0", "total := 1"),
        ],
        "error": [("total = add(total, i)", 'total = add(total, "x")')],
        "alias": {
            "import_old": 'import "core:fmt"',
            "import_new": 'import "core:fmt"\nimport s "core:fmt"',
            "alias": "s",
            "use_old": 'fmt.println("hello", total)',
            "use_new": 's.println("hello", total)',
        },
        "renames": [[("word", "total", "acc")]],
        "const_use": ("total := 0", "total := FUZZ_CONST_%d"),
        "sig_edit": [("add :: proc(a, b: int) -> int {", "add :: proc(a, b: int, c: int = 0) -> int {")],
        "entry_variants": ["hello.odin", "./hello.odin", "{root}/hello.odin", "."],
    }


def bst_workload():
    return {
        "name": "bst",
        "files": {"bst.odin": bst_text()},
        "entry": "bst.odin",
        "edit_file": "bst.odin",
        "extra_args": [],
        "runnable": True,
        "proc_anchor": "main :: proc() {",
        "body": [
            ("insert(&tree, 5)", "insert(&tree, 6)"),
            ('fmt.print("Inorder: ")', 'fmt.print("Inorder:  ")'),
        ],
        "error": [("insert(&tree, 5)", 'insert(&tree, "x")')],
        "alias": {
            "import_old": 'import "core:mem"',
            "import_new": 'import "core:mem"\nimport m "core:mem"',
            "alias": "m",
            "use_old": "mem.tracking_allocator_init(&track, context.allocator)",
            "use_new": "m.tracking_allocator_init(&track, context.allocator)",
        },
        "renames": [[("word", "track", "talloc")]],
        "const_use": ("insert(&tree, 5)", "insert(&tree, FUZZ_CONST_%d)"),
        "sig_edit": [("insert :: proc(tree: ^BST, v: int) {", "insert :: proc(tree: ^BST, v: int, w: int = 0) {")],
        "entry_variants": ["bst.odin", "./bst.odin", "{root}/bst.odin", "."],
    }


def testing_workload():
    """A test-mode package (-build-mode:test): @(test) procedures and no main,
    so the testing runner is the entry and the daemon/session still apply."""
    return {
        "name": "testing",
        "files": {"lib.odin": TEST_LIB},
        "entry": "lib.odin",
        "edit_file": "lib.odin",
        "extra_args": ["-build-mode:test"],
        "runnable": True,
        # The runner's output carries a timestamp, a random seed and timings.
        "normalize": [
            (r"\[INFO \] --- \[[^\]]*\]", "[INFO] --- <stamp>"),
            (r"random seed sent to every test is: \d+", "random seed sent to every test is: <seed>"),
            (r"Finished (\d+) tests in [^\n]*", r"Finished \1 tests"),
            (r"with \d+ threads", "with <n> threads"),
        ],
        "proc_anchor": "add :: proc(a, b: int) -> int {",
        "body": [
            ("return a + b", "return a + b + 0"),
            ("testing.expect(t, add(1, 2) == 3)", "testing.expect(t, add(1, 3) == 4)"),
        ],
        "error": [("return a + b", 'return a + "x"')],
        "alias": {
            "import_old": 'import "core:testing"',
            "import_new": 'import "core:testing"\nimport tt "core:testing"',
            "alias": "tt",
            "use_old": "testing.expect(t, add(1, 2) == 3)",
            "use_new": "tt.expect(t, add(1, 2) == 3)",
        },
        "renames": [[("word", "add", "sum")]],
        "const_use": ("return a + b", "return a + b + FUZZ_CONST_%d"),
        "sig_edit": [("add :: proc(a, b: int) -> int {", "add :: proc(a, b: int, c: int = 0) -> int {")],
        "entry_variants": ["lib.odin", "./lib.odin", "{root}/lib.odin", "."],
    }


TEST_LIB = """package main

import "core:fmt"
import "core:testing"

add :: proc(a, b: int) -> int {
	return a + b
}

describe :: proc(v: int) -> string {
	return fmt.tprintf("%d", v)
}

@(test)
test_add :: proc(t: ^testing.T) {
	testing.expect(t, add(1, 2) == 3)
}

@(test)
test_add_zero :: proc(t: ^testing.T) {
	testing.expect_value(t, add(0, 0), 0)
	testing.expect_value(t, describe(0), "0")
}
"""


def ols_workload(ols_root):
    src = os.path.join(ols_root, "src")
    if not os.path.isdir(src):
        return None
    return {
        "name": "ols",
        "source_tree": src,
        "files": {},
        "entry": "src/main.odin",
        "edit_file": "src/main.odin",
        "extra_args": [],  # -collection:src is added once the scratch tree exists
        "collection": ("src", "src"),
        "runnable": False,
        "proc_anchor": "main :: proc() {",
        "body": [
            ('fmt.println("ols version", VERSION)', 'fmt.println("ols version!", VERSION)'),
        ],
        "error": [('fmt.println("ols version", VERSION)', 'fmt.println("ols version", VERSION + 1)')],
        "alias": {
            "import_old": 'import "core:fmt"',
            "import_new": 'import "core:fmt"\nimport f "core:fmt"',
            "alias": "f",
            "use_old": 'fmt.println("ols version", VERSION)',
            "use_new": 'f.println("ols version", VERSION)',
        },
        "renames": [[
            ("exact", "reader := server.make_reader(os_read, cast(rawptr)os.stdin)",
             "input := server.make_reader(os_read, cast(rawptr)os.stdin)"),
            ("exact", "run(&reader, &writer)", "run(&input, &writer)"),
        ]],
        "const_use": ('fmt.println("ols version", VERSION)', 'fmt.println("ols version", VERSION + FUZZ_CONST_%d)'),
        "sig_edit": [("run :: proc(reader: ^server.Reader, writer: ^server.Writer) {",
                      "run :: proc(reader: ^server.Reader, writer: ^server.Writer, verbose: bool = false) {")],
        "entry_variants": ["src/main.odin", "./src/main.odin", "{root}/src/main.odin", "src"],
    }


# ---------------------------------------------------------------------------
# Timing output parsing (same vocabulary as tools/incr_stream.py)
# ---------------------------------------------------------------------------

RE_SERVER = re.compile(r"timings: incremental server ([\d.]+) ms")
RE_SESSION = re.compile(r"timings: session resume ([\d.]+) ms( \(rejected\))?")


def classify(stderr):
    """Return (served, session) for a daemon build's stderr."""
    served = bool(RE_SERVER.search(stderr))
    session = ""
    m = RE_SESSION.search(stderr)
    if m:
        session = "rejected" if m.group(2) else "resumed"
    return served, session


# ---------------------------------------------------------------------------
# Process helpers
# ---------------------------------------------------------------------------

def _limits():
    # Heavy compiler invocations are capped like the suites cap them
    # (AGENTS.md: ulimit -v 8000000 plus a timeout).
    try:
        resource.setrlimit(resource.RLIMIT_AS, (8 << 30, 8 << 30))
    except (ValueError, OSError):
        pass


def run(cmd, env, cwd, timeout, capture=True):
    t0 = time.monotonic()
    try:
        p = subprocess.run(cmd, env=env, cwd=cwd, capture_output=capture, text=True,
                           timeout=timeout, preexec_fn=_limits)
        rc, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        rc, out, err = -9, "", "timeout after %ss" % timeout
    except OSError as e:
        rc, out, err = -1, "", "spawn failed: %s" % e
    return {"rc": rc, "stdout": out or "", "stderr": err or "",
            "wall_ms": (time.monotonic() - t0) * 1000.0}


def sha256(path):
    if not os.path.exists(path):
        return None
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_kill_mid(cmd, env, cwd, timeout, cache, rng):
    """Run a build and SIGKILL its daemon while the request is in flight: the
    client must fall back to a full build and still produce the right output.
    With no daemon running yet there is nothing to interrupt, so the build
    just runs normally."""
    # Draw the delay first: the random stream must not depend on whether a
    # daemon happened to be running, or a run is not reproducible.
    delay = rng.uniform(0.001, 0.03)
    if not daemon_pids(cache):
        return run(cmd, env, cwd, timeout)
    t0 = time.monotonic()
    p = subprocess.Popen(cmd, env=env, cwd=cwd, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, text=True, preexec_fn=_limits)
    killed = False
    deadline = time.monotonic() + min(30.0, timeout)
    while time.monotonic() < deadline and p.poll() is None:
        # The client itself runs the compiler executable with the same cache
        # dir in its environment: it is not a daemon, never kill it.
        pids = daemon_pids(cache) - {p.pid}
        if pids:
            time.sleep(delay)
            for pid in pids:
                try:
                    os.kill(pid, signal.SIGKILL)
                    killed = True
                except OSError:
                    pass
            break
        time.sleep(0.002)
    try:
        out, err = p.communicate(timeout=timeout)
        rc = p.returncode
    except subprocess.TimeoutExpired:
        p.kill()
        out, err = p.communicate()
        rc = -9
    return {"rc": rc, "stdout": out or "", "stderr": err or "",
            "wall_ms": (time.monotonic() - t0) * 1000.0, "killed": killed}


def daemon_pids(cache_dir):
    """Daemons of this run: the compiler executable with our cache dir in env."""
    target = os.path.realpath(COMPILER[0]) if COMPILER else None
    want = ("ODINC_CACHE_DIR=" + cache_dir).encode()
    pids = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            exe = os.readlink("/proc/%s/exe" % pid)
        except OSError:
            continue
        if exe.endswith(" (deleted)"):
            exe = exe[:-len(" (deleted)")]
        if exe != target:
            continue
        try:
            with open("/proc/%s/environ" % pid, "rb") as f:
                env = f.read()
        except OSError:
            continue
        if want in env.split(b"\0"):
            pids.add(int(pid))
    return pids


def kill_daemons(cache_dir):
    for pid in daemon_pids(cache_dir):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


# ---------------------------------------------------------------------------
# State, edits and undo
# ---------------------------------------------------------------------------

SNAP_FIELDS = ("dead", "glob", "konst", "alias", "counter",
               "branch", "generic", "live", "spelling")


def snapshot(st):
    s = {"files": dict(st["files"])}
    for k in SNAP_FIELDS:
        s[k] = copy.deepcopy(st[k])
    return s


def restore(st, s):
    st["files"] = s["files"]
    for k in SNAP_FIELDS:
        st[k] = s[k]


def apply_edit(st, edit):
    snap = snapshot(st)
    snap["edit"] = edit["name"]
    st["stack"].append(snap)
    for op in edit["ops"]:
        if op[0] == "<append>":
            _, name, text = op
            st["files"][name] = st["files"][name] + text
        elif op[0] == "<write>":
            _, name, text = op
            st["files"][name] = text
        else:
            name, old, new = op
            text = st["files"][name]
            if text.count(old) != 1:
                raise RuntimeError("anchor %r occurs %d times" % (old[:60], text.count(old)))
            st["files"][name] = text.replace(old, new, 1)
    for k, v in edit.get("update", {}).items():
        st[k] = v


def undo(st):
    if not st["stack"]:
        return None
    s = st["stack"].pop()
    name = s.pop("edit", "")
    restore(st, s)
    return {"name": "undo:" + name, "kind": "undo", "ops": []}


def anchor_ok(st, w, old):
    return st["files"][w["edit_file"]].count(old) == 1


def pick(rng, items):
    return items[rng.randrange(len(items))]


# Each generator returns (edit dict) or None. An edit dict:
#   name, kind, ops, update (state fields to set)

def gen_comment(st, w, rng):
    st["counter"] += 1
    n = st["counter"]
    return {"name": "comment%d" % n, "kind": "comment",
            "ops": [("<append>", w["edit_file"], "\n// fuzz comment %d\n" % n)]}


def gen_whitespace(st, w, rng):
    st["counter"] += 1
    return {"name": "whitespace%d" % st["counter"], "kind": "whitespace",
            "ops": [("<append>", w["edit_file"], "\n\n")]}


def gen_body(st, w, rng):
    options = [(o, n) for (o, n) in w["body"] if anchor_ok(st, w, o)]
    if not options:
        return None
    old, new = pick(rng, options)
    return {"name": "body", "kind": "body", "ops": [(w["edit_file"], old, new)]}


def gen_const_add(st, w, rng):
    # Half of the additions also use the constant from an edited body in the
    # same request (the combined edit below).
    if w.get("const_use") and rng.random() < 0.5:
        combined = gen_const_body_add(st, w, rng)
        if combined is not None:
            return combined
    st["counter"] += 1
    n = st["counter"]
    k = rng.randint(2, 99)
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    return {"name": "const_add%d" % n, "kind": "const_add",
            "ops": [(w["edit_file"], anchor, "FUZZ_CONST_%d :: %d\n\n%s" % (n, k, anchor))],
            "update": {"konst": {"n": n, "k": k}}}


def gen_const_edit(st, w, rng):
    c = st["konst"]
    if not c:
        return None
    old = "FUZZ_CONST_%d :: %d" % (c["n"], c["k"])
    if not anchor_ok(st, w, old):
        return None
    k2 = c["k"] + rng.randint(1, 9)
    return {"name": "const_edit", "kind": "const",
            "ops": [(w["edit_file"], old, "FUZZ_CONST_%d :: %d" % (c["n"], k2))],
            "update": {"konst": {"n": c["n"], "k": k2}}}


def gen_dead_add(st, w, rng):
    st["counter"] += 1
    n = st["counter"]
    k = rng.randint(1, 9)
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    body = "fuzz_dead_%d :: proc(x: int) -> int {\n\treturn x + %d\n}\n\n" % (n, k)
    return {"name": "dead_add%d" % n, "kind": "add_proc",
            "ops": [(w["edit_file"], anchor, body + anchor)],
            "update": {"dead": {"n": n, "k": k, "param": "x"}}}


def gen_dead_edit(st, w, rng):
    d = st["dead"]
    if not d:
        return None
    old = "return %s + %d" % (d["param"], d["k"])
    if not anchor_ok(st, w, old):
        return None
    k2 = d["k"] + rng.randint(1, 9)
    return {"name": "dead_edit", "kind": "body",
            "ops": [(w["edit_file"], old, "return %s + %d" % (d["param"], k2))],
            "update": {"dead": {"n": d["n"], "k": k2, "param": d["param"]}}}


def gen_dead_rename(st, w, rng):
    d = st["dead"]
    if not d:
        return None
    old_decl = "fuzz_dead_%d :: proc(%s: int) -> int {" % (d["n"], d["param"])
    old_ret = "return %s + %d" % (d["param"], d["k"])
    if not anchor_ok(st, w, old_decl) or not anchor_ok(st, w, old_ret):
        return None
    new_param = "y" if d["param"] == "x" else "z"
    return {"name": "dead_rename", "kind": "rename",
            "ops": [(w["edit_file"], old_decl, "fuzz_dead_%d :: proc(%s: int) -> int {" % (d["n"], new_param)),
                    (w["edit_file"], old_ret, "return %s + %d" % (new_param, d["k"]))],
            "update": {"dead": {"n": d["n"], "k": d["k"], "param": new_param}}}


def gen_global_add(st, w, rng):
    st["counter"] += 1
    n = st["counter"]
    k = rng.randint(2, 99)
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    return {"name": "global_add%d" % n, "kind": "global_add",
            "ops": [(w["edit_file"], anchor, "fuzz_global_%d := %d\n\n%s" % (n, k, anchor))],
            "update": {"glob": {"n": n, "k": k}}}


def gen_global_edit(st, w, rng):
    g = st["glob"]
    if not g:
        return None
    old = "fuzz_global_%d := %d" % (g["n"], g["k"])
    if not anchor_ok(st, w, old):
        return None
    k2 = g["k"] + rng.randint(1, 9)
    return {"name": "global_edit", "kind": "body",
            "ops": [(w["edit_file"], old, "fuzz_global_%d := %d" % (g["n"], k2))],
            "update": {"glob": {"n": g["n"], "k": k2}}}


def gen_alias_add(st, w, rng):
    a = w["alias"]
    if st["alias"] or not anchor_ok(st, w, a["import_old"]):
        return None
    return {"name": "alias_add", "kind": "import",
            "ops": [(w["edit_file"], a["import_old"], a["import_new"])],
            "update": {"alias": {"used": False}}}


def gen_alias_use(st, w, rng):
    a = w["alias"]
    if not st["alias"] or st["alias"]["used"] or not anchor_ok(st, w, a["use_old"]):
        return None
    return {"name": "alias_use", "kind": "body",
            "ops": [(w["edit_file"], a["use_old"], a["use_new"])],
            "update": {"alias": {"used": True}}}


def gen_rename(st, w, rng):
    """Rename a local: ("word", old, new) is a whole-identifier rename of the
    edit file, ("exact", old, new) one exact replacement."""
    text = st["files"][w["edit_file"]]
    options = []
    for entry in w["renames"]:
        ok = True
        for kind, a, _ in entry:
            if kind == "word":
                ok = ok and re.search(r"\b%s\b" % re.escape(a), text) is not None
            else:
                ok = ok and text.count(a) == 1
        if ok:
            options.append(entry)
    if not options:
        return None
    entry = pick(rng, options)
    ops = []
    for kind, a, b in entry:
        if kind == "word":
            new_text = re.sub(r"\b%s\b" % re.escape(a), b, st["files"][w["edit_file"]])
            ops.append(("<write>", w["edit_file"], new_text))
        else:
            ops.append((w["edit_file"], a, b))
    return {"name": "rename_local", "kind": "rename", "ops": ops}


def gen_error(st, w, rng):
    options = [(o, n) for (o, n) in w["error"] if anchor_ok(st, w, o)]
    if not options:
        return None
    old, new = pick(rng, options)
    return {"name": "error", "kind": "error", "ops": [(w["edit_file"], old, new)],
            "pending": ["error_fix"]}


def gen_const_body_add(st, w, rng):
    """Add a constant and use it from an edited body in the same request: the
    session edit path must apply both halves against one baseline."""
    use = w.get("const_use")
    if st["konst"] is not None or not use:
        return None
    old, fmt = use
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, old) or not anchor_ok(st, w, anchor):
        return None
    st["counter"] += 1
    n = st["counter"]
    k = rng.randint(2, 99)
    return {"name": "const_body_add%d" % n, "kind": "const_body",
            "ops": [(w["edit_file"], anchor, "FUZZ_CONST_%d :: %d\n\n%s" % (n, k, anchor)),
                    (w["edit_file"], old, fmt % n)],
            "update": {"konst": {"n": n, "k": k}}}


def gen_import_sig(st, w, rng):
    """Add an import alias and change a signature in one request. Each half
    has its own resume path, the combination must fall back (and still be
    correct). The edit is undone on the next step so the walk's anchors stay
    valid."""
    a = w["alias"]
    specs = w.get("sig_edit")
    if not specs or st["alias"] is not None:
        return None
    if not anchor_ok(st, w, a["import_old"]):
        return None
    for old, _ in specs:
        if not anchor_ok(st, w, old):
            return None
    ops = [(w["edit_file"], a["import_old"], a["import_new"])]
    for old, new in specs:
        ops.append((w["edit_file"], old, new))
    return {"name": "import_sig", "kind": "import_sig", "ops": ops,
            "update": {"alias": {"used": False}}, "pending": ["undo"],
            "expect_fallback": True}


def gen_retire(st, w, rng):
    """A no-op request while the daemon is made to retire on its memory
    budget (ODINC_DEBUG_DAEMON_MEM_MB=0): the next client races the daemon's
    exit on a stale socket."""
    return {"name": "retire", "kind": "retire", "ops": [], "retire": True}


def gen_dead_remove(st, w, rng):
    """Remove a checked-but-unreferenced procedure declaration directly (the
    add class already covers the inverse; this exercises removal of a checked
    record from the session program)."""
    d = st["dead"]
    if not d:
        return None
    block = "fuzz_dead_%d :: proc(%s: int) -> int {\n\treturn %s + %d\n}\n\n" % (
        d["n"], d["param"], d["param"], d["k"])
    if not anchor_ok(st, w, block):
        return None
    return {"name": "dead_remove", "kind": "remove_proc",
            "ops": [(w["edit_file"], block, "")], "update": {"dead": None}}


# --- #branch_location ------------------------------------------------------

def gen_branch_add(st, w, rng):
    if st["branch"] is not None:
        return None
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    st["counter"] += 1
    n = st["counter"]
    cur = ('\n\tdefer {\n\t\tloc := #branch_location\n'
           '\t\tfmt.println("branch%d", loc.file_path, loc.line, loc.column)\n\t}' % n)
    return {"name": "branch_add%d" % n, "kind": "branch_add",
            "ops": [(w["edit_file"], anchor, anchor + cur)],
            "update": {"branch": {"n": n, "cur": cur, "extra": False}}}


def gen_branch_edit(st, w, rng):
    b = st["branch"]
    if not b or not anchor_ok(st, w, b["cur"]):
        return None
    if b["extra"]:
        new = b["cur"].replace('column, "e")', "column)")
    else:
        new = b["cur"].replace("column)", 'column, "e")')
    return {"name": "branch_edit", "kind": "body", "ops": [(w["edit_file"], b["cur"], new)],
            "update": {"branch": {"n": b["n"], "cur": new, "extra": not b["extra"]}}}


def gen_branch_remove(st, w, rng):
    b = st["branch"]
    if not b or not anchor_ok(st, w, b["cur"]):
        return None
    return {"name": "branch_remove", "kind": "remove_branch",
            "ops": [(w["edit_file"], b["cur"], "")], "update": {"branch": None}}


# --- generic instantiations ------------------------------------------------

# Type arguments the generic's `T(7)` default can be evaluated for.
GENERIC_ARGS = ["1", "1.5", "u8(3)"]


def gen_generic_add(st, w, rng):
    """Add a generic procedure and a call to it in one edit."""
    if st["generic"] is not None:
        return None
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    st["counter"] += 1
    n = st["counter"]
    k = rng.randint(2, 9)
    decl = "fuzz_gen_%d :: proc(x: $T, y: T = T(%d)) -> T {\n\treturn x + y\n}\n\n" % (n, k)
    call = "\n\tfmt.println(fuzz_gen_%d(1))" % n
    return {"name": "generic_add%d" % n, "kind": "add_generic",
            "ops": [(w["edit_file"], anchor, decl + anchor),
                    (w["edit_file"], anchor, anchor + call)],
            "update": {"generic": {"n": n, "arg": "1", "k": k}}}


def gen_generic_arg(st, w, rng):
    """Call the generic with a new type argument: a new instantiation."""
    g = st["generic"]
    if not g:
        return None
    old = "fuzz_gen_%d(%s)" % (g["n"], g["arg"])
    if not anchor_ok(st, w, old):
        return None
    new_arg = pick(rng, [a for a in GENERIC_ARGS if a != g["arg"]])
    return {"name": "generic_arg", "kind": "body",
            "ops": [(w["edit_file"], old, "fuzz_gen_%d(%s)" % (g["n"], new_arg))],
            "update": {"generic": {"n": g["n"], "arg": new_arg, "k": g["k"]}}}


def gen_generic_default(st, w, rng):
    g = st["generic"]
    if not g:
        return None
    old = "T = T(%d)" % g["k"]
    if not anchor_ok(st, w, old):
        return None
    k2 = g["k"] + rng.randint(1, 9)
    return {"name": "generic_default", "kind": "body",
            "ops": [(w["edit_file"], old, "T = T(%d)" % k2)],
            "update": {"generic": {"n": g["n"], "arg": g["arg"], "k": k2}}}


def gen_generic_remove(st, w, rng):
    g = st["generic"]
    if not g:
        return None
    decl = "fuzz_gen_%d :: proc(x: $T, y: T = T(%d)) -> T {\n\treturn x + y\n}\n\n" % (g["n"], g["k"])
    call = "\n\tfmt.println(fuzz_gen_%d(%s))" % (g["n"], g["arg"])
    if not anchor_ok(st, w, decl) or not anchor_ok(st, w, call):
        return None
    return {"name": "generic_remove", "kind": "remove_generic",
            "ops": [(w["edit_file"], decl, ""), (w["edit_file"], call, "")],
            "update": {"generic": None}}


# --- live procedure add/call/remove ----------------------------------------

def gen_live_add(st, w, rng):
    """Add a procedure and a call to it in one edit."""
    if st["live"] is not None:
        return None
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    st["counter"] += 1
    n = st["counter"]
    k = rng.randint(2, 9)
    decl = "fuzz_live_%d :: proc(x: int) -> int {\n\treturn x * %d\n}\n\n" % (n, k)
    call = "\n\t_ = fuzz_live_%d(1)" % n
    return {"name": "live_add%d" % n, "kind": "add_proc",
            "ops": [(w["edit_file"], anchor, decl + anchor),
                    (w["edit_file"], anchor, anchor + call)],
            "update": {"live": {"n": n, "k": k, "called": True}}}


def gen_live_edit(st, w, rng):
    l = st["live"]
    if not l:
        return None
    old = "return x * %d" % l["k"]
    if not anchor_ok(st, w, old):
        return None
    k2 = l["k"] + rng.randint(1, 9)
    return {"name": "live_edit", "kind": "body", "ops": [(w["edit_file"], old, "return x * %d" % k2)],
            "update": {"live": {"n": l["n"], "k": k2, "called": l["called"]}}}


def gen_live_uncall(st, w, rng):
    l = st["live"]
    if not l or not l["called"]:
        return None
    call = "\n\t_ = fuzz_live_%d(1)" % l["n"]
    if not anchor_ok(st, w, call):
        return None
    return {"name": "live_uncall", "kind": "unreachable",
            "ops": [(w["edit_file"], call, "")],
            "update": {"live": {"n": l["n"], "k": l["k"], "called": False}}}


def gen_live_recall(st, w, rng):
    l = st["live"]
    if not l or l["called"]:
        return None
    anchor = w["proc_anchor"]
    if not anchor_ok(st, w, anchor):
        return None
    return {"name": "live_recall", "kind": "reachable",
            "ops": [(w["edit_file"], anchor, anchor + "\n\t_ = fuzz_live_%d(1)" % l["n"])],
            "update": {"live": {"n": l["n"], "k": l["k"], "called": True}}}


def gen_live_remove_proc(st, w, rng):
    """Remove a still-called procedure: a semantic error, then the fix."""
    l = st["live"]
    if not l or not l["called"]:
        return None
    decl = "fuzz_live_%d :: proc(x: int) -> int {\n\treturn x * %d\n}\n\n" % (l["n"], l["k"])
    if not anchor_ok(st, w, decl):
        return None
    return {"name": "live_remove_proc", "kind": "remove_referenced",
            "ops": [(w["edit_file"], decl, "")], "pending": ["error_fix"]}


def gen_live_remove(st, w, rng):
    l = st["live"]
    if not l:
        return None
    decl = "fuzz_live_%d :: proc(x: int) -> int {\n\treturn x * %d\n}\n\n" % (l["n"], l["k"])
    call = "\n\t_ = fuzz_live_%d(1)" % l["n"]
    if not anchor_ok(st, w, decl):
        return None
    ops = [(w["edit_file"], decl, "")]
    if l["called"]:
        if not anchor_ok(st, w, call):
            return None
        ops.append((w["edit_file"], call, ""))
    return {"name": "live_remove", "kind": "remove_proc", "ops": ops,
            "update": {"live": None}}


# --- entry spelling -------------------------------------------------------

def gen_entry_spelling(st, w, rng):
    """Spell the same entry differently for the next build (a new client):
    relative, ./relative, absolute or package-directory form."""
    variants = w.get("entry_variants") or []
    if len(variants) < 2:
        return None
    options = [i for i in range(len(variants)) if i != st["spelling"]]
    return {"name": "entry_spelling", "kind": "entry", "ops": [],
            "update": {"spelling": pick(rng, options)}}


# ---------------------------------------------------------------------------
# The random walk
# ---------------------------------------------------------------------------

def next_action(st, w, rng):
    """Pick a weighted action name from what is possible right now."""
    cand = [("comment", 3), ("whitespace", 2), ("body", 5),
            ("restart", 2), ("kill_mid", 2)]
    if w.get("entry_variants"):
        cand.append(("entry_spelling", 2))
    if st["konst"] is None:
        cand.append(("const_add", 2))
    else:
        cand += [("const_edit", 3), ("undo", 2)]
    if st["dead"] is None:
        cand.append(("dead_add", 3))
    else:
        cand += [("dead_edit", 3), ("dead_rename", 2), ("dead_remove", 1), ("undo", 2)]
    if st["glob"] is None:
        cand.append(("global_add", 2))
    else:
        cand += [("global_edit", 3), ("undo", 2)]
    if st["alias"] is None:
        cand.append(("alias_add", 2))
    elif not st["alias"]["used"]:
        cand.append(("alias_use", 4))
    else:
        cand += [("undo", 1)]
    if st["branch"] is None:
        cand.append(("branch_add", 2))
    else:
        cand += [("branch_edit", 2), ("branch_remove", 1), ("undo", 1)]
    if st["generic"] is None:
        cand.append(("generic_add", 2))
    else:
        cand += [("generic_arg", 3), ("generic_default", 1), ("generic_remove", 1), ("undo", 1)]
    if w.get("const_use") and st["konst"] is None:
        cand.append(("const_body_add", 2))
    if w.get("sig_edit") and st["alias"] is None:
        cand.append(("import_sig", 2))
    cand.append(("retire", 1))
    if st["live"] is None:
        cand.append(("live_add", 3))
    elif st["live"]["called"]:
        cand += [("live_edit", 3), ("live_uncall", 2), ("live_remove_proc", 1),
                 ("live_remove", 1), ("undo", 1)]
    else:
        cand += [("live_edit", 2), ("live_recall", 3), ("live_remove", 1), ("undo", 1)]
    cand += [("rename", 3), ("error", 2), ("revert", 1)]
    if not st["stack"]:
        cand = [c for c in cand if c[0] != "undo"]
    names = [c[0] for c in cand]
    weights = [c[1] for c in cand]
    return rng.choices(names, weights=weights)[0]


def do_action(name, st, w, rng):
    """Return (edit or None, restart mode or None)."""
    if name == "undo":
        return undo(st), None
    if name == "revert":
        st["files"] = dict(st["baseline"])
        st["stack"].clear()
        st["pending"].clear()
        st["konst"] = st["dead"] = st["glob"] = st["alias"] = None
        st["branch"] = st["generic"] = st["live"] = None
        st["spelling"] = None
        return {"name": "revert", "kind": "revert", "ops": []}, None
    if name in ("restart", "kill_mid"):
        return None, name
    gen = {
        "comment": gen_comment, "whitespace": gen_whitespace, "body": gen_body,
        "const_add": gen_const_add, "const_edit": gen_const_edit,
        "dead_add": gen_dead_add, "dead_edit": gen_dead_edit, "dead_rename": gen_dead_rename,
        "dead_remove": gen_dead_remove,
        "global_add": gen_global_add, "global_edit": gen_global_edit,
        "alias_add": gen_alias_add, "alias_use": gen_alias_use,
        "rename": gen_rename, "error": gen_error,
        "branch_add": gen_branch_add, "branch_edit": gen_branch_edit,
        "branch_remove": gen_branch_remove,
        "generic_add": gen_generic_add, "generic_arg": gen_generic_arg,
        "generic_default": gen_generic_default, "generic_remove": gen_generic_remove,
        "live_add": gen_live_add, "live_edit": gen_live_edit,
        "live_uncall": gen_live_uncall, "live_recall": gen_live_recall,
        "live_remove_proc": gen_live_remove_proc, "live_remove": gen_live_remove,
        "entry_spelling": gen_entry_spelling,
        "const_body_add": gen_const_body_add, "import_sig": gen_import_sig,
        "retire": gen_retire,
    }[name]
    edit = gen(st, w, rng)
    if edit is not None:
        apply_edit(st, edit)
        for p in edit.get("pending", []):
            st["pending"].append(p)
    return edit, None


# ---------------------------------------------------------------------------
# Building and comparing
# ---------------------------------------------------------------------------

def build_cmd(compiler, entry, extra_args, out):
    return [compiler, "build", entry] + list(extra_args) + ["-out:" + out, "-show-timings"]


def base_env(args, cache):
    # Start from a clean ODINC_* environment: a debug knob inherited from the
    # caller's shell would add lines to stderr that the differential reads as
    # diagnostics, or change the cache feature set under the run.
    env = {k: v for k, v in os.environ.items() if not k.startswith("ODINC_")}
    # Knobs that only write side files are harmless and always passed; knobs
    # that print to stderr are opt-in (--debug-env), because their output would
    # otherwise be read as diagnostics by the differential.
    for _k in ("ODINC_DEBUG_TI_DUMP", "ODINC_DEBUG_GLOBAL_DUMP"):
        if _k in os.environ:
            env[_k] = os.environ[_k]
    for _k in (args.debug_env or "").split(","):
        if _k and _k in os.environ:
            env[_k] = os.environ[_k]
    env["ODIN_ROOT"] = args.odin_root
    env["ODINC_CACHE_DIR"] = cache
    if args.cache:
        env["ODINC_CACHE"] = args.cache
    env["TMPDIR"] = args.tmpdir
    return env


def diag_lines(stderr):
    """Diagnostic lines of a failed build: everything but timing output."""
    out = []
    for line in stderr.splitlines():
        if line.startswith("timings:") or line.startswith("timings: "):
            continue
        if not line.strip():
            continue
        out.append(line)
    return out


def diag_set(lines):
    return sorted(set(lines))


def run_program(path, timeout):
    try:
        p = subprocess.run([path], capture_output=True, text=True, timeout=timeout,
                           preexec_fn=_limits, stdin=subprocess.DEVNULL)
        return {"rc": p.returncode, "out": p.stdout, "err": p.stderr}
    except subprocess.TimeoutExpired:
        return {"rc": -9, "out": "", "err": "timeout"}
    except OSError as e:
        return {"rc": -1, "out": "", "err": str(e)}


def normalize_program_output(w, b):
    """Strip run-varying noise (a test runner's timestamp, seed and timings)
    so program behavior comparison stays exact where it can be."""
    for pat, repl in w.get("normalize", []):
        b["out"] = re.sub(pat, repl, b["out"])
        b["err"] = re.sub(pat, repl, b["err"])
    return b


def behavior_equal(a, b):
    """Exact, or equal as line multisets (map iteration order in leak reports)."""
    if a["rc"] != b["rc"]:
        return "rc", False
    if a["out"] == b["out"]:
        return "exact", True
    if sorted(a["out"].splitlines()) == sorted(b["out"].splitlines()):
        return "lines", True
    return "stdout", False


def write_files(root, files, written):
    """Write only files whose text changed since the last write."""
    for name, text in files.items():
        if written.get(name) == text:
            continue
        path = os.path.join(root, name)
        os.makedirs(os.path.dirname(path) or root, exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        written[name] = text


def run_workload(args, w, seed):
    rng = random.Random("%s-%d" % (w["name"], seed))
    root = os.path.join(args.workdir, "%s-s%d" % (w["name"], seed))
    cache = os.path.join(root, "cache")
    os.makedirs(root, exist_ok=True)

    files = dict(w["files"])
    if w.get("source_tree"):
        tree = os.path.join(root, "src")
        if not os.path.isdir(tree):
            shutil.copytree(w["source_tree"], tree)
        for dirpath, _, names in os.walk(tree):
            for n in names:
                if not n.endswith(".odin"):
                    continue
                p = os.path.join(dirpath, n)
                rel = os.path.relpath(p, root)
                with open(p) as f:
                    files[rel] = f.read()
    extra_args = list(w["extra_args"])
    if w.get("collection"):
        cname, cdir = w["collection"]
        extra_args.append("-collection:%s=%s" % (cname, os.path.join(root, cdir)))

    st = {"files": dict(files), "baseline": dict(files), "stack": [],
          "dead": None, "glob": None, "konst": None, "alias": None,
          "branch": None, "generic": None, "live": None, "spelling": None,
          "counter": 0, "pending": []}
    written = {}
    write_files(root, st["files"], written)

    # The entry is spelled relative to the scratch root by default (the
    # builds run with cwd=root): that is the spelling a user gives, and it is
    # the one whose file names end up in diagnostics and Source_Code_Location
    # data. entry_variants lets the walk switch the spelling (including the
    # absolute and the package-directory form) so the daemon's and session's
    # path handling is exercised by the differential.
    def current_entry():
        variants = w.get("entry_variants")
        if not variants or st["spelling"] is None:
            return w["entry"]
        return variants[st["spelling"]].replace("{root}", root)

    out = os.path.join(root, "out.bin")
    ref = os.path.join(root, "ref", "ref.bin")
    nc = os.path.join(root, "nc.bin")
    env = base_env(args, cache)

    ref_mode = args.ref_mode or w.get("ref_mode", "both")
    records = []
    findings = 0
    layouts = 0
    t_start = time.monotonic()

    print("\n## %s seed %d (%d steps, ref-mode %s)" % (w["name"], seed, args.steps, ref_mode))
    try:
        for step in range(args.steps + 1):
            # ---- pick and apply the edit for this step -------------------
            edit = None
            restart = None
            if step > 0:
                # A pending follow-up (an error fix) runs first.
                while st["pending"] and edit is None:
                    pending = st["pending"].pop(0)
                    if pending in ("error_fix", "undo"):
                        undo(st)
                        edit = {"name": "error_fix" if pending == "error_fix" else "undo_pending",
                                "kind": "fix", "ops": []}
                if edit is None:
                    action = next_action(st, w, rng)
                    edit, restart = do_action(action, st, w, rng)
                    # A failed generation is not a step: try once more.
                    tries = 0
                    while edit is None and not restart and tries < 6:
                        action = next_action(st, w, rng)
                        edit, restart = do_action(action, st, w, rng)
                        tries += 1
                    if edit is None and not restart:
                        edit, restart = do_action("comment", st, w, rng)
            else:
                edit = {"name": "seed", "kind": "seed", "ops": []}

            if restart == "restart":
                # Clean restart: kill the daemon between requests; the next
                # build has to resume from disk.
                time.sleep(0.3)
                kill_daemons(cache)
                action = "restart"
                # A restart is a step of its own: build right after it.
                edit = {"name": "restart", "kind": "restart", "ops": []}
            elif restart == "kill_mid":
                # Second restart pattern: kill -9 while the request is being
                # served (the kill happens inside run_kill_mid below).
                action = "kill_mid"
                edit = {"name": "kill_mid", "kind": "kill_mid", "ops": []}
            else:
                action = edit["name"] if edit else "none"

            write_files(root, st["files"], written)
            entry = current_entry()

            if step == args.snapshot_before:
                # Debug aid for a nondeterministic finding: keep the exact
                # pre-build state (source + cache history) and stop the walk.
                # Restoring it over the same path reproduces the step.
                snap = os.path.join(args.workdir, "snapshot-pre%d" % step)
                shutil.rmtree(snap, ignore_errors=True)
                shutil.copytree(root, snap, symlinks=True)
                print("  snapshot of the step-%d pre-build state saved to %s" % (step, snap))
                break

            # ---- daemon build -------------------------------------------
            denv = env
            if edit is not None and edit.get("retire"):
                # Force the daemon to retire after this request (memory
                # budget): the next request races its exit on the socket.
                denv = dict(env)
                denv["ODINC_DEBUG_DAEMON_MEM_MB"] = "0"
            if action == "kill_mid":
                d = run_kill_mid(build_cmd(args.compiler, entry, extra_args, out),
                                 denv, root, args.timeout, cache, rng)
            else:
                d = run(build_cmd(args.compiler, entry, extra_args, out), denv, root, args.timeout)
            served, session = classify(d["stderr"])
            d_sha = sha256(out) if d["rc"] == 0 else None
            d_size = os.path.getsize(out) if d["rc"] == 0 else None

            # ---- strict reference: fresh cache, daemon off ----------------
            ref_cache = os.path.join(root, "ref", "c%d" % step)
            shutil.rmtree(ref_cache, ignore_errors=True)
            ref_env = dict(env)
            ref_env["ODINC_CACHE_DIR"] = ref_cache
            ref_env["ODINC_NO_INCREMENTAL"] = "1"
            r = run(build_cmd(args.compiler, entry, extra_args, ref), ref_env, root, args.timeout)
            r_sha = sha256(ref) if r["rc"] == 0 else None
            r_size = os.path.getsize(ref) if r["rc"] == 0 else None

            # ---- no-cache reference --------------------------------------
            n = None
            if ref_mode == "both":
                nc_env = dict(env)
                nc_env["ODINC_NO_CACHE"] = "1"
                n = run(build_cmd(args.compiler, entry, extra_args, nc), nc_env, root, args.timeout)
                n["sha"] = sha256(nc) if n["rc"] == 0 else None
                n["size"] = os.path.getsize(nc) if n["rc"] == 0 else None

            # ---- compare --------------------------------------------------
            problems = []  # (severity, message)
            if edit is not None and edit.get("expect_fallback") and served:
                problems.append(("low", "the daemon served a request expected to fall back (import + signature change)"))
            if d["rc"] == 0 and r["rc"] != 0:
                problems.append(("high", "daemon built but reference failed: " + r["stderr"][-400:]))
            elif d["rc"] != 0 and r["rc"] == 0:
                problems.append(("high", "daemon failed but reference built: " + d["stderr"][-400:]))
            elif d["rc"] == 0 and r["rc"] == 0:
                if d_sha != r_sha:
                    # A same-size difference is the documented layout artifact
                    # of incremental replay (docs/incremental_plan.md); a size
                    # difference is a real emission divergence.
                    sev = "layout" if d_size == r_size else "high"
                    problems.append((sev, "binary differs from fresh-cache reference (%s/%d vs %s/%d)"
                                     % (d_sha[:12], d_size, r_sha[:12], r_size)))
            else:
                dl, rl = diag_lines(d["stderr"]), diag_lines(r["stderr"])
                if diag_set(dl) != diag_set(rl):
                    problems.append(("high", "diagnostics differ from reference:\n  daemon: %s\n  ref:    %s" % (dl, rl)))
                elif sorted(dl) != sorted(rl):
                    problems.append(("low", "diagnostic multiset differs from reference:\n  daemon: %s\n  ref:    %s" % (dl, rl)))
            if n is not None:
                if (d["rc"] == 0) != (n["rc"] == 0):
                    problems.append(("high", "daemon/no-cache success disagreement (daemon %d, no-cache %d): %s"
                                     % (d["rc"], n["rc"], (d["stderr"] or n["stderr"])[-300:])))
                elif d["rc"] != 0:
                    dl, nl = diag_lines(d["stderr"]), diag_lines(n["stderr"])
                    if diag_set(dl) != diag_set(nl):
                        problems.append(("high", "diagnostics differ from no-cache:\n  daemon: %s\n  no-cache: %s" % (dl, nl)))
                elif args.strict_nocache and d_sha != n["sha"]:
                    problems.append(("high", "binary differs from no-cache build"))

            # Behavior of the produced programs (only runnable workloads).
            # The daemon binary is compared with both references while their
            # binaries still exist.
            run_detail = None
            if w["runnable"] and d["rc"] == 0:
                b1 = normalize_program_output(w, run_program(out, args.run_timeout))
                if b1["rc"] not in (0, 1):
                    problems.append(("high", "produced program exited %d: %r" % (b1["rc"], b1)))
                for label, other in (("ref", ref if r["rc"] == 0 else None),
                                     ("no-cache", nc if n is not None and n["rc"] == 0 else None)):
                    if other is None:
                        continue
                    b2 = normalize_program_output(w, run_program(other, args.run_timeout))
                    how, ok = behavior_equal(b1, b2)
                    if run_detail is None:
                        run_detail = how
                    if not ok:
                        problems.append(("high", "program behavior differs from %s (%s): %r vs %r"
                                         % (label, how, b1, b2)))

            rec = {
                "step": step, "action": action, "kind": edit["kind"] if edit else "?",
                "ops": edit["ops"] if edit else [],
                "daemon": {"rc": d["rc"], "wall_ms": round(d["wall_ms"], 1), "sha": d_sha,
                           "size": d_size, "served": served, "session": session,
                           "killed": bool(d.get("killed"))},
                "ref": {"rc": r["rc"], "sha": r_sha, "size": r_size},
                "nocache": None if n is None else {"rc": n["rc"], "sha": n["sha"], "size": n["size"]},
                "run": run_detail,
                "problems": problems,
            }
            records.append(rec)
            finding = any(sev == "high" for sev, _ in problems)
            if finding:
                rec["stderr"] = d["stderr"]
                rec["ref_stderr"] = r["stderr"]
            layout = any(sev == "layout" for sev, _ in problems)
            if finding:
                findings += 1
            if layout:
                layouts += 1
            mark = "FINDING" if finding else ("layout" if layout else ("warn" if problems else "ok"))
            extra = ""
            if problems:
                extra = "  " + problems[0][1].splitlines()[0][:110]
            print("  %3d %-18s %-10s d=%s %5.1fms ref=%s nc=%s %s%s" % (
                step, action, edit["kind"] if edit else "?", d["rc"], d["wall_ms"],
                r["rc"], "n/a" if n is None else n["rc"], mark, extra))
            if problems and (finding or args.verbose):
                for sev, msg in problems:
                    print("      [%s] %s" % (sev, msg.replace("\n", "\n      ")))
            if finding or (layout and args.save_layout):
                save_finding(args, w, seed, step, records, rec)
                if args.fail_fast:
                    break
            if not args.keep:
                shutil.rmtree(ref_cache, ignore_errors=True)
                for p in (ref, nc):
                    if os.path.exists(p):
                        os.remove(p)
    finally:
        kill_daemons(cache)

    served = sum(1 for r in records[1:] if r["daemon"]["served"])
    resumed = sum(1 for r in records[1:] if r["daemon"]["session"] == "resumed")
    rejected = sum(1 for r in records[1:] if r["daemon"]["session"] == "rejected")
    wall = time.monotonic() - t_start
    print("  summary: %d steps, %d findings, %d layout-only, daemon-served %d, session resumed %d, rejected %d, %.1fs" % (
        len(records) - 1, findings, layouts, served, resumed, rejected, wall))
    return {"workload": w["name"], "seed": seed, "records": records,
            "summary": {"steps": len(records) - 1, "findings": findings, "layouts": layouts,
                        "served": served, "resumed": resumed, "rejected": rejected,
                        "wall_s": round(wall, 1)}}


def save_finding(args, w, seed, step, records, rec):
    d = os.path.join(args.findings_dir, "%s-s%d-step%d" % (w["name"], seed, step))
    os.makedirs(d, exist_ok=True)
    scratch = os.path.join(args.workdir, "%s-s%d" % (w["name"], seed))
    for name in ("out.bin", "nc.bin", os.path.join("ref", "ref.bin")):
        p = os.path.join(scratch, name)
        if os.path.exists(p):
            shutil.copy(p, os.path.join(d, os.path.basename(name)))
    with open(os.path.join(d, "repro.json"), "w") as f:
        json.dump({"workload": w["name"], "seed": seed, "step": step,
                   "reproduce": "%s --workload %s --seed %d --steps %d" % (
                       os.path.basename(sys.argv[0]), w["name"], seed, step),
                   "record": rec, "steps": records[:step + 1]}, f, indent=1)
    print("      finding saved to %s" % d)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

COMPILER = [None]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--compiler", default=os.path.join(REPO, "bin", "odinc"))
    ap.add_argument("--workload", default="hello,bst",
                    help="comma-separated: hello,bst,testing,ols")
    ap.add_argument("--seed", default="0", help="comma-separated seeds")
    ap.add_argument("--steps", type=int, default=100, help="steps per seed")
    ap.add_argument("--ref-mode", choices=("same", "both"), default=None,
                    help="strict reference only, or also the no-cache reference (default: per workload)")
    ap.add_argument("--cache", default=None,
                    help="ODINC_CACHE value for the daemon builds, e.g. all,-session_persist")
    ap.add_argument("--strict-nocache", action="store_true",
                    help="treat byte differences against the no-cache build as findings too")
    ap.add_argument("--timeout", type=float, default=300, help="per compiler invocation (s)")
    ap.add_argument("--run-timeout", type=float, default=60, help="per produced program run (s)")
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT", os.path.expanduser("~/code/Odin")))
    ap.add_argument("--ols-root", default=DEFAULT_OLS_ROOT)
    ap.add_argument("--workdir", default=None)
    ap.add_argument("--findings-dir", default=None)
    ap.add_argument("--tmpdir", default=os.environ.get("TMPDIR", "/var/tmp"))
    ap.add_argument("--fail-fast", action="store_true")
    ap.add_argument("--save-layout", action="store_true",
                    help="save the artifacts of same-size layout differences too")
    ap.add_argument("--strict", action="store_true",
                    help="exit nonzero on layout-only and diagnostic-order differences too")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--snapshot-before", type=int, default=-1,
                    help="copy the pre-build state of this step aside and stop (debugging a finding)")
    ap.add_argument("--json", default=None)
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--debug-env", default="",
                    help="comma-separated ODINC_DEBUG_* names to pass through (debugging only: "
                         "their stderr output becomes part of the differential)")
    args = ap.parse_args()

    args.compiler = os.path.abspath(args.compiler)
    if not os.path.exists(args.compiler):
        raise SystemExit("compiler not found: %s (run ./build.sh)" % args.compiler)
    COMPILER[0] = args.compiler
    os.makedirs(args.tmpdir, exist_ok=True)
    if args.workdir is None:
        args.workdir = tempfile.mkdtemp(prefix="incr_fuzz_", dir=args.tmpdir)
    os.makedirs(args.workdir, exist_ok=True)
    args.findings_dir = args.findings_dir or os.path.join(args.workdir, "findings")
    os.makedirs(args.findings_dir, exist_ok=True)

    workloads = []
    for name in args.workload.split(","):
        if name == "hello":
            workloads.append(hello_workload())
        elif name == "bst":
            workloads.append(bst_workload())
        elif name == "testing":
            workloads.append(testing_workload())
        elif name == "ols":
            w = ols_workload(args.ols_root)
            if w is None:
                print("skipping ols: no src tree under %s" % args.ols_root, file=sys.stderr)
                continue
            workloads.append(w)
        else:
            raise SystemExit("unknown workload %r" % name)
    if not workloads:
        raise SystemExit("no workload to run")

    seeds = [int(s) for s in args.seed.split(",")]
    results = []
    bad = 0
    for w in workloads:
        for seed in seeds:
            res = run_workload(args, w, seed)
            results.append(res)
            bad += res["summary"]["findings"]
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1, default=str)
        print("json written to %s" % args.json)
    soft = sum(r["summary"].get("layouts", 0) for r in results) if args.strict else 0
    print("\n%d finding(s) over %d workload-seed run(s)" % (
        bad, len(results)))
    if args.keep or bad > 0:
        # A finding's scratch tree holds the binaries and the cache history it
        # was found in: never delete it silently.
        print("scratch kept at %s" % args.workdir)
    else:
        shutil.rmtree(args.workdir, ignore_errors=True)
    return 0 if bad == 0 and soft == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
