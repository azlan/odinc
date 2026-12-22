#!/usr/bin/env python3
"""Per-request RSS of the incremental daemon over a long edit stream.

Drives the daemon with a repeating stream of supported edits (body edits,
import aliases, dead-procedure add/edit/remove, signature edits, const edits,
daemon restarts) and samples the daemon's resident set after every request,
from /proc/<pid>/status (VmRSS, VmHWM, VmData) and /proc/<pid>/smaps_rollup
(Rss, Pss, Anonymous). A bounded daemon holds a flat RSS after its first
requests; a growing one shows the structure that leaks.

The daemon is identified by /proc/<pid>/exe matching the compiler binary and
/proc/<pid>/environ naming this run's private cache directory, so other
daemons or shells mentioning the path are not touched. Every process this
script starts is killed at the end.

Usage:
  ODIN_ROOT=$HOME/code/Odin tools/daemon_rss.py --compiler bin/odinc
  tools/daemon_rss.py --workload bst --requests 120
  tools/daemon_rss.py --workload hello --requests 100 --restart-every 25
  tools/daemon_rss.py --json /var/tmp/rss_before.json
"""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

HELLO = """package main

import "core:fmt"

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
    return open(os.path.join(REPO, "tests", "src", "bst.odin")).read()


# An edit stream that stays supported by the daemon: each step is applied to
# the current source, in cycle. "restart" kills the daemon; the next build
# resumes the on-disk session. Anchors are re-inserted in a fixed cycle, so
# the stream is a closed loop of add/edit/remove.
HELLO_BODY = [
    ("body", [("total = add(total, i)", "total = add(total, i * 2)")]),
    ("body", [("total = add(total, i * 2)", "total = add(total, i)")]),
]

BST_BODY = [
    ("body", [("insert(&tree, 5)", "insert(&tree, 6)")]),
    ("body", [("insert(&tree, 6)", "insert(&tree, 5)")]),
]

OLS_BODY = [
    ("body", [('fmt.println("ols version", VERSION)', 'fmt.println("ols version!", VERSION)')]),
    ("body", [('fmt.println("ols version!", VERSION)', 'fmt.println("ols version", VERSION)')]),
]

HELLO_CYCLE = [
    ("body", [("total = add(total, i)", "total = add(total, i * 2)")]),
    ("body", [("total = add(total, i * 2)", "total = add(total, i)")]),
    ("add_dead", [("main :: proc() {",
                   "dead_helper :: proc(x: int) -> int {\n\treturn x + 1\n}\n\nmain :: proc() {")]),
    ("body", [("return x + 1", "return x + 2")]),
    ("remove_dead", [("dead_helper :: proc(x: int) -> int {\n\treturn x + 2\n}\n\n", "")]),
    ("const_add", [("add :: proc(a, b: int)", "LIMIT :: 10\n\nadd :: proc(a, b: int)"),
                   ("for i in 0 ..< 10", "for i in 0 ..< LIMIT")]),
    ("const_edit", [("LIMIT :: 10", "LIMIT :: 12")]),
    ("const_remove", [("for i in 0 ..< LIMIT", "for i in 0 ..< 10"),
                      ("LIMIT :: 12\n\n", "")]),
    ("import_alias", [('import "core:fmt"', 'import "core:fmt"\nimport s "core:fmt"')]),
    ("import_alias_use", [("fmt.println(", "s.println(")]),
    ("import_alias_unuse", [("s.println(", "fmt.println(")]),
    ("import_alias_rm", [('\nimport s "core:fmt"', "")]),
    ("restart", []),
]

BST_CYCLE = [
    ("body", [("insert(&tree, 5)", "insert(&tree, 6)")]),
    ("body", [("insert(&tree, 6)", "insert(&tree, 5)")]),
    ("add_dead", [("main :: proc() {",
                   "dead_helper :: proc(x: int) -> int {\n\treturn x + 1\n}\n\nmain :: proc() {")]),
    ("body", [("return x + 1", "return x + 2")]),
    ("remove_dead", [("dead_helper :: proc(x: int) -> int {\n\treturn x + 2\n}\n\n", "")]),
    ("const_add", [("inorder :: proc(n: ^Node) {", 'SEP :: " "\n\ninorder :: proc(n: ^Node) {'),
                   ('fmt.print("{} ", n.value)', 'fmt.print("{}{}", n.value, SEP)')]),
    ("const_edit", [('SEP :: " "', 'SEP :: "  "')]),
    ("const_remove", [('fmt.print("{}{}", n.value, SEP)', 'fmt.print("{} ", n.value)'),
                      ('SEP :: "  "\n\n', "")]),
    ("import_alias", [('import "core:mem"', 'import "core:mem"\nimport m "core:mem"')]),
    ("import_alias_use", [("mem.tracking_allocator_init(", "m.tracking_allocator_init(")]),
    ("import_alias_unuse", [("m.tracking_allocator_init(", "mem.tracking_allocator_init(")]),
    ("import_alias_rm", [('\nimport m "core:mem"', "")]),
    ("restart", []),
]


def ols_cycle():
    return [
        ("body", [('fmt.println("ols version", VERSION)', 'fmt.println("ols version!", VERSION)')]),
        ("body", [('fmt.println("ols version!", VERSION)', 'fmt.println("ols version", VERSION)')]),
        ("add_dead", [("main :: proc() {",
                       "dead_helper :: proc(x: int) -> int {\n\treturn x + 1\n}\n\nmain :: proc() {")]),
        ("body", [("return x + 1", "return x + 2")]),
        ("remove_dead", [("dead_helper :: proc(x: int) -> int {\n\treturn x + 2\n}\n\n", "")]),
        ("import_alias", [('import "core:fmt"', 'import "core:fmt"\nimport f "core:fmt"')]),
        ("import_alias_use", [('fmt.println("ols version", VERSION)', 'f.println("ols version", VERSION)')]),
        ("import_alias_unuse", [('f.println("ols version", VERSION)', 'fmt.println("ols version", VERSION)')]),
        ("import_alias_rm", [('\nimport f "core:fmt"', "")]),
        ("restart", []),
    ]


def daemon_pids(compiler, cache):
    """Daemons of this run: compiler executable and our cache dir in environ."""
    target = os.path.realpath(compiler)
    marker = f"ODINC_CACHE_DIR={cache}".encode()
    pids = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            exe = os.readlink(f"/proc/{pid}/exe")
            env = open(f"/proc/{pid}/environ", "rb").read()
        except OSError:
            continue
        if exe.endswith(" (deleted)"):
            exe = exe[:-len(" (deleted)")]
        if exe == target and marker in env:
            pids.add(int(pid))
    return pids


def proc_rss(pid):
    """(status fields, smaps_rollup fields) of one process, kB."""
    st = {}
    try:
        for line in open(f"/proc/{pid}/status"):
            m = re.match(r"(Vm\w+):\s+(\d+) kB", line)
            if m:
                st[m.group(1)] = int(m.group(2))
    except OSError:
        return None
    roll = {}
    try:
        for line in open(f"/proc/{pid}/smaps_rollup"):
            m = re.match(r"(\w+):\s+(\d+) kB", line)
            if m:
                roll[m.group(1)] = int(m.group(2))
    except OSError:
        pass
    return st, roll


def apply_ops(root, ops):
    for name, old, new in ops:
        path = os.path.join(root, name)
        with open(path) as f:
            text = f.read()
        n = text.count(old)
        if n != 1:
            raise SystemExit(f"anchor for {name} occurs {n} times, expected 1: {old[:60]!r}")
        with open(path, "w") as f:
            f.write(text.replace(old, new, 1))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--compiler", default=os.path.join(REPO, "bin", "odinc"))
    ap.add_argument("--workload", default="hello")
    ap.add_argument("--requests", type=int, default=120)
    ap.add_argument("--stream", choices=("body", "mixed"), default="mixed",
                    help="body: alternate one body edit (a clean growth line); mixed: the full edit cycle")
    ap.add_argument("--settle", type=float, default=0.05)
    ap.add_argument("--workdir", default=None)
    ap.add_argument("--tmpdir", default=os.environ.get("TMPDIR", "/var/tmp"))
    ap.add_argument("--json", default=None)
    ap.add_argument("--keep", action="store_true")
    args = ap.parse_args()
    args.compiler = os.path.abspath(args.compiler)

    wl = args.workload
    root = args.workdir or tempfile.mkdtemp(prefix=f"daemon_rss_{wl}_", dir=args.tmpdir)
    src = os.path.join(root, "src")
    cache = os.path.join(root, "cache")
    os.makedirs(src, exist_ok=True)
    os.makedirs(cache, exist_ok=True)
    extra_args = []
    if wl == "hello":
        files = {"hello.odin": HELLO}
        entry = "hello.odin"
        cycle = HELLO_BODY if args.stream == "body" else HELLO_CYCLE
    elif wl == "bst":
        files = {"bst.odin": bst_text()}
        entry = "bst.odin"
        cycle = BST_BODY if args.stream == "body" else BST_CYCLE
    elif wl == "ols":
        ols_root = os.environ.get("OLS_ROOT", "/home/yuzer/code/ols")
        shutil.copytree(os.path.join(ols_root, "src"), src, dirs_exist_ok=True)
        files = {}
        entry = "src/main.odin"
        cycle = OLS_BODY if args.stream == "body" else ols_cycle()
        extra_args = ["-collection:src=" + src]
    else:
        raise SystemExit(f"unsupported workload {wl}")
    for name, text in files.items():
        open(os.path.join(src, name), "w").write(text)

    env = dict(os.environ)
    env.pop("ODINC_NO_CACHE", None)
    env.pop("ODINC_NO_INCREMENTAL", None)
    env["ODINC_CACHE_DIR"] = cache
    env["TMPDIR"] = args.tmpdir
    env.setdefault("ODIN_ROOT", os.path.expanduser("~/code/Odin"))
    entry_path = os.path.join(src, entry) if wl != "ols" else os.path.join(root, entry)
    edit_root = root if wl == "ols" else src
    out = os.path.join(root, "out.bin")
    cmd = [args.compiler, "build", entry_path, "-out:" + out, "-show-timings"] + extra_args

    pids_before = daemon_pids(args.compiler, cache)
    rows = []
    try:
        # Seed: full build, spawns the daemon.
        p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=600)
        if p.returncode != 0:
            print(p.stderr, file=sys.stderr)
            return 1
        time.sleep(0.2)
        step = 0
        for i in range(args.requests):
            name, ops = cycle[step % len(cycle)]
            step += 1
            if name == "restart":
                time.sleep(0.2)
                for pid in daemon_pids(args.compiler, cache):
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except OSError:
                        pass
                time.sleep(0.05)
                action = "restart"
            else:
                apply_ops(edit_root, [(entry, o, n) for (o, n) in ops])
                action = name
            p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=600)
            time.sleep(args.settle)
            served = "timings: incremental server" in (p.stderr or "")
            daemons = daemon_pids(args.compiler, cache)
            sample = {}
            for pid in daemons:
                r = proc_rss(pid)
                if r:
                    st, roll = r
                    sample[pid] = {
                        "VmRSS": st.get("VmRSS"), "VmHWM": st.get("VmHWM"),
                        "VmData": st.get("VmData"), "VmSize": st.get("VmSize"),
                        "Rss": roll.get("Rss"), "Pss": roll.get("Pss"),
                        "Anonymous": roll.get("Anonymous"),
                        "Shared_Clean": roll.get("Shared_Clean"),
                        "Private_Dirty": roll.get("Private_Dirty"),
                    }
            row = {"request": i, "action": action, "ok": p.returncode == 0,
                   "served": served, "ms": None, "daemons": sample}
            rows.append(row)
            rss = ",".join(str(s.get("VmRSS")) for s in sample.values()) or "-"
            print(f"req {i:3d} {action:18s} ok={int(p.returncode == 0)} served={int(served)} daemon VmRSS={rss} kB",
                  file=sys.stderr)
    finally:
        for pid in daemon_pids(args.compiler, cache) - pids_before:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        if args.json:
            json.dump({"workload": wl, "requests": rows}, open(args.json, "w"), indent=1)
        if not args.keep and not args.workdir:
            shutil.rmtree(root, ignore_errors=True)
    # Summary: RSS at the first and last steady samples.
    vals = [max(s["VmRSS"] for s in r["daemons"].values())
            for r in rows if r["daemons"] and r["action"] != "restart"]
    if vals:
        n = len(vals)
        print(f"\n{wl}: {n} served samples, first {vals[0]} kB, "
              f"median-of-5 {sorted(vals[:5])[2]} kB, last-5 {vals[-5:]} kB, "
              f"max {max(vals)} kB, growth {vals[-1] - vals[0]} kB")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
