#!/usr/bin/env python3
"""Random differential fuzzer for the SSA backend.

Generates small Odin programs in the subset the SSA backend lowers, then
builds each one with the direct emitter and with -backend:ssa under both
allocators (with ODINC_DEBUG_SSA_VERIFY=1) and compares the exit codes.

usage: ssa_fuzz.py [--odinc PATH] [--count N] [--seed S] [--keep DIR]
"""
import argparse
import os
import random
import subprocess
import sys
import tempfile

TEMPLATE_HEAD = "package main\n\n"


def gen_expr(rng, depth=0):
    if depth > 2:
        return str(rng.randint(-9, 9))
    kind = rng.randrange(11)
    if kind < 4:
        return str(rng.randint(-20, 20))
    if kind == 4:
        return f"({gen_expr(rng, depth + 1)} {rng.choice(['+', '-', '*', '&', '|', '~'])} {gen_expr(rng, depth + 1)})"
    if kind == 5:
        return f"({gen_expr(rng, depth + 1)} {rng.choice(['+', '-', '*'])} {rng.randint(1, 9)})"
    if kind == 10:
        # Shift counts stay small and non-negative: Odin leaves out-of-range
        # counts undefined, so they cannot be a differential oracle.
        return f"({gen_expr(rng, depth + 1)} {rng.choice(['<<', '>>'])} {rng.randint(0, 7)})"
    if kind == 6:
        return f"min({gen_expr(rng, depth + 1)}, {gen_expr(rng, depth + 1)})"
    if kind == 7:
        return f"max({gen_expr(rng, depth + 1)}, {gen_expr(rng, depth + 1)})"
    if kind == 8:
        return f"({gen_expr(rng, depth + 1)} < {gen_expr(rng, depth + 1)} ? {gen_expr(rng, depth + 1)} : {gen_expr(rng, depth + 1)})"
    return f"({gen_expr(rng, depth + 1)} > 0 ? {gen_expr(rng, depth + 1)} : -({gen_expr(rng, depth + 1)}))"


def gen_proc(rng, idx, n):
    body = []
    body.append("\tx := a")
    for _ in range(rng.randint(1, 4)):
        choice = rng.randrange(6)
        if choice == 0:
            body.append(f"\tif x {rng.choice(['<', '>', '==', '<='])} {rng.randint(-5, 5)} {{")
            body.append(f"\t\tx = {gen_expr(rng)}")
            body.append("\t} else {")
            body.append(f"\t\tx = x + {rng.randint(1, 7)}")
            body.append("\t}")
        elif choice == 1:
            body.append(f"\tfor i := 0; i < {rng.randint(1, 4)}; i += 1 {{")
            body.append(f"\t\tx = x {rng.choice(['+', '-', '*', '~'])} {gen_expr(rng)}")
            body.append("\t}")
        elif choice == 2 and idx + 1 < n:
            body.append(f"\tx = helper{idx + 1}(x)")
        elif choice == 3:
            body.append(f"\tswitch x % {rng.randint(2, 4)} {{")
            body.append("\tcase 0:")
            body.append("\t\tx += 1")
            body.append("\tcase 1:")
            body.append("\t\tx = x * 2")
            body.append("\tcase:")
            body.append("\t\tx -= 3")
            body.append("\t}")
        elif choice == 4:
            body.append(f"\tx = {gen_expr(rng)}")
        else:
            body.append(f"\tif x > {rng.randint(-3, 3)} {{ x = x - 1 }}")
    body.append("\treturn x")
    return f"helper{idx} :: #force_no_inline proc(a: int) -> int {{\n" + "\n".join(body) + "\n}\n"


def gen_program(rng):
    n = rng.randint(1, 3)
    src = TEMPLATE_HEAD
    for i in range(n):
        src += gen_proc(rng, i, n)
    src += "\nmain :: proc() -> int {\n"
    args = ", ".join(str(rng.randint(-10, 10)) for _ in range(n))
    src += f"\tr := 0\n"
    for i in range(n):
        src += f"\tr += helper{i}({args.split(', ')[i]})\n"
    src += "\treturn r % 251\n}\n"
    return src


def run(cmd, env):
    p = subprocess.run(cmd, env=env, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--odinc", default=os.environ.get("ODINC_BIN", "bin/odinc"))
    ap.add_argument("--count", type=int, default=50)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--keep", default="")
    args = ap.parse_args()
    odinc = os.path.abspath(args.odinc)
    base_env = dict(os.environ)
    base_env["ODIN_ROOT"] = base_env.get("ODIN_ROOT", "/home/server/code/Odin")
    work = args.keep or tempfile.mkdtemp(prefix="ssa_fuzz_")
    os.makedirs(work, exist_ok=True)
    rng = random.Random(args.seed)
    failures = 0
    for i in range(args.count):
        src = gen_program(rng)
        d = os.path.join(work, f"case_{i}")
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, "main.odin")
        with open(path, "w") as f:
            f.write(src)
        results = {}
        for name, flags, env_extra in (
            ("direct", [], {}),
            ("ssa_linear", ["-backend:ssa", "-ssa-regalloc:linear"], {"ODINC_DEBUG_SSA_VERIFY": "1"}),
            ("ssa_spill", ["-backend:ssa", "-ssa-regalloc:spill"], {"ODINC_DEBUG_SSA_VERIFY": "1"}),
        ):
            env = dict(base_env)
            env.update(env_extra)
            out = os.path.join(d, name)
            rc, so, se = run([odinc, "build", path, "-no-cache", "-o", out] + flags, env)
            if rc != 0:
                print(f"case {i} ({name}): build failed rc={rc}\n{se[:2000]}")
                failures += 1
                results[name] = None
                continue
            rrc, rso, rse = run([out], env)
            results[name] = rrc
        if None not in results.values() and len(set(results.values())) > 1:
            print(f"case {i}: MISMATCH {results} (kept in {d})")
            failures += 1
    print(f"{args.count} programs, {failures} failure(s), seed {args.seed}, dir {work}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
