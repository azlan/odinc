#!/usr/bin/env python3
"""Deterministic incremental edit-sequence fuzzer for odinc.

Every seed deterministically generates a small multi-file Odin program (a
struct/const file, a helper file, a generic/when file and a main file) plus a
scripted sequence of source edits covering the classes incremental
compilation is most sensitive to:

  body edits           statement insert / delete / reorder
  signature edits      parameter rename / type change / default add-remove
  const edits          top-level constant value change / boolean toggle
  struct edits         field add / remove (constructors and accesses follow)
  procedure edits      add a procedure + its call / remove both
  import edits         add an import + its use / remove both / alias rename
  polymorphic edits    generic default, instantiation type, generic body
  when-group edits     when condition, when group in a body, type-position when

After every edit the program is rebuilt through the incremental daemon (one
cache directory per seed, kept warm across the whole sequence) and,
independently, from scratch with a FRESH cache directory and the daemon off
(ODINC_NO_INCREMENTAL=1) - the same cache feature set in both, so both skip
the checked-tree inliner and the comparison is apples to apples
(docs/inliner.md). The two binaries must be byte-identical and the produced
programs must behave identically (exit code + stdout). Any difference is a
divergence: the failing edit prefix is prefix-minimal by construction, and
the source states, binaries and edit log are saved under the findings dir.

The official Odin compiler can classify the divergence separately
(--oracle): at the final state of each seed the same source is built with
the oracle and the two programs' behavior is compared. An oracle-visible
difference is reported as such (it is an odinc-vs-official matter, not an
incremental one) and never counted as an incremental finding.

Usage:
  ODIN_ROOT=$HOME/code/Odin tools/incr_edit_fuzz.py --compiler bin/odinc
  tools/incr_edit_fuzz.py --seeds 0-49 --edits 14
  tools/incr_edit_fuzz.py --seeds 7 --edits 20 --keep --verbose
  tools/incr_edit_fuzz.py --seeds 0-9 --check-only   # generator self-test:
                                                     # only `odinc check` every state
  tools/incr_edit_fuzz.py --seeds 3 --oracle           # classify final state vs official

The harness gives each seed a private ODINC_CACHE_DIR under its scratch tree
(TMPDIR, default /var/tmp), kills the incremental daemons it started (matched
by /proc/<pid>/exe plus the private cache dir in their environment) and
removes the scratch tree unless --keep is given or a finding was recorded.
All randomness is seeded, so `--seeds S --edits N` reproduces a finding.
"""

import argparse
import copy
import hashlib
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ---------------------------------------------------------------------------
# Program model and rendering
# ---------------------------------------------------------------------------
# The model is the whole program: every edit mutates it and the files are
# re-rendered from it, so a structural edit (a struct field, a signature, an
# import alias) can never leave a stale use site behind. Only files whose
# rendered text changed are written.

FIELD_VALUES = {"x": "1", "y": "2", "z": "3", "w": "4"}


def initial_model():
    return {
        # top-level constants, in declaration order
        "consts": [["LIMIT", "10"], ["STEP", "3"], ["USE_FAST", "true"]],
        # Vec fields (struct field add/remove)
        "vec_fields": ["x", "y"],
        # mul2's signature/body (signature edits)
        "mul": {"pname": "v", "ptype": "int", "k": 2, "default": None},
        # import alias -> path
        "imports": [["fmt", "core:fmt"]],
        # added procedures: [name, multiplier]
        "extra": [],
        # the generic procedure
        "poly": {"default": 2, "body": "x + y", "call_type": "int"},
        # the condition of describe's when group
        "when_cond": "USE_FAST",
        # main's statement list; fixed items anchor the prologue/epilogue
        "body": [
            {"kind": "init", "fixed": True},
            {"kind": "vec", "fixed": True},
            {"kind": "add_const", "which": "LIMIT"},
            {"kind": "add_const", "which": "STEP"},
            {"kind": "add_mul"},
            {"kind": "add_poly"},
            {"kind": "sum_vec"},
            {"kind": "print_total", "fixed": True},
        ],
        "counter": 0,
    }


def const_value(m, name):
    for n, v in m["consts"]:
        if n == name:
            return v
    raise KeyError(name)


def fmt_alias(m):
    for a, p in m["imports"]:
        if p == "core:fmt":
            return a
    raise KeyError("core:fmt import removed")


def import_present(m, path):
    return any(p == path for _, p in m["imports"])


def has_item(m, kind):
    return any(it["kind"] == kind for it in m["body"])


def render_types(m):
    out = ["package main", ""]
    for n, v in m["consts"]:
        out.append("%s :: %s" % (n, v))
    out += ["", "Vec :: struct {"]
    for f in m["vec_fields"]:
        out.append("\t%s: int," % f)
    out += ["}", "", "Value :: struct {", "\tv: (int when USE_FAST else i64),", "}"]
    return "\n".join(out) + "\n"


def render_mul(m):
    h = m["mul"]
    params = "%s: %s" % (h["pname"], h["ptype"])
    if h["default"] is not None:
        params += ", k: int = %d" % h["default"]
    if h["ptype"] == "int":
        if h["default"] is not None:
            body = "return %s * k" % h["pname"]
        else:
            body = "return %s * %d" % (h["pname"], h["k"])
    else:
        if h["default"] is not None:
            body = "return int(%s * i64(k))" % h["pname"]
        else:
            body = "return int(%s * i64(%d))" % (h["pname"], h["k"])
    return "mul2 :: proc(%s) -> int {\n\t%s\n}" % (params, body)


def render_util(m):
    procs = [
        "add :: proc(a, b: int) -> int {\n\treturn a + b\n}",
        render_mul(m),
        "sum_vec :: proc(v: Vec) -> int {\n\treturn %s\n}" % " + ".join(
            "v.%s" % f for f in m["vec_fields"]),
    ]
    for name, k in m["extra"]:
        procs.append("%s :: proc(x: int) -> int {\n\treturn x * %d + 1\n}" % (name, k))
    return "package main\n\n" + "\n\n".join(procs) + "\n"


def render_poly(m):
    p = m["poly"]
    idp = "id :: proc(x: $T, y: T = T(%d)) -> T {\n\treturn %s\n}" % (p["default"], p["body"])
    desc = ("describe :: proc(n: int) -> int {\n"
            "\twhen %s {\n\t\treturn n * 2\n\t} else {\n\t\treturn n + 2\n\t}\n}" % m["when_cond"])
    return "package main\n\n" + idp + "\n\n" + desc + "\n"


def render_imports(m):
    lines = []
    for alias, path in m["imports"]:
        natural = path.split(":")[-1].split("/")[-1]
        if alias == natural:
            lines.append('import "%s"' % path)
        else:
            lines.append('import %s "%s"' % (alias, path))
    return "\n".join(lines)


def mul_arg(m):
    return "i64(STEP)" if m["mul"]["ptype"] == "i64" else "STEP"


def poly_arg(m):
    t = m["poly"]["call_type"]
    return "5" if t == "int" else "%s(5)" % t


def poly_expr(m):
    a = poly_arg(m)
    return "id(%s)" % a if m["poly"]["call_type"] == "int" else "int(id(%s))" % a


def render_item(m, it):
    k = it["kind"]
    fa = fmt_alias(m)
    if k == "init":
        return "\ttotal := 0"
    if k == "vec":
        return "\tv := Vec{%s}" % ", ".join(FIELD_VALUES[f] for f in m["vec_fields"])
    if k == "add_const":
        return "\ttotal = add(total, %s)" % it["which"]
    if k == "add_mul":
        return "\ttotal = add(total, mul2(%s))" % mul_arg(m)
    if k == "add_poly":
        return "\ttotal = add(total, describe(%s))" % poly_expr(m)
    if k == "sum_vec":
        return "\ttotal = add(total, sum_vec(v))"
    if k == "print":
        return '\t%s.println("mark", total)' % fa
    if k == "print_total":
        return '\t%s.println("total", total)' % fa
    if k == "bits":
        return "\ttotal = add(total, bits.len(u32(7)))"
    if k == "extra":
        return "\ttotal = add(total, %s(STEP))" % it["name"]
    if k == "value_use":
        if const_value(m, "USE_FAST") == "true":
            return "\tw := Value{1}\n\ttotal = add(total, w.v)"
        return "\tw := Value{1}\n\ttotal = add(total, int(w.v))"
    if k == "when_print":
        return ("\twhen %s {\n\t\t%s.println(\"big\", total)\n\t} else {\n\t\t%s.println(\"small\", total)\n\t}"
                % (m["when_cond"], fa, fa))
    raise KeyError(k)


def render_main(m):
    out = ["package main", "", render_imports(m), "", "main :: proc() {"]
    for it in m["body"]:
        out.append(render_item(m, it))
    out.append("}")
    return "\n".join(out) + "\n"


def render(m):
    return {
        "main.odin": render_main(m),
        "types.odin": render_types(m),
        "util.odin": render_util(m),
        "poly.odin": render_poly(m),
    }


def render_state(args, m):
    """Files to write for the current model. --single-file merges the package
    into one main.odin: the persistent session is disabled for directory
    entries, so only a file entry exercises the on-disk session resume."""
    files = render(m)
    if not args.single_file:
        return files
    parts = []
    for name in ("types.odin", "util.odin", "poly.odin", "main.odin"):
        lines = files[name].splitlines()
        if lines and lines[0].startswith("package "):
            lines = lines[1:]
        parts.append("\n".join(lines).strip("\n"))
    return {"main.odin": "package main\n\n" + "\n\n".join(parts) + "\n"}


def entry_of(args):
    return "main.odin" if args.single_file else "."


# ---------------------------------------------------------------------------
# Edits
# ---------------------------------------------------------------------------
# Every edit mutates the model and returns a one-line description. Edits that
# are inapplicable in the current state degrade into their inverse so the
# generated sequence never stalls and stays reproducible.

def editable_indices(m):
    return [i for i, it in enumerate(m["body"]) if not it.get("fixed")]


def insert_editable(m, item, rng):
    """Insert among the editable statements (between the fixed prologue and
    the fixed final print)."""
    lo = 2
    hi = len(m["body"]) - 1
    idx = rng.randint(lo, hi) if hi > lo else hi
    m["body"].insert(idx, item)


def e_body_insert(m, rng):
    kinds = ["add_const", "add_mul", "add_poly", "sum_vec", "print"]
    if import_present(m, "core:math/bits"):
        kinds.append("bits")
    if m["extra"]:
        kinds.append("extra")
    if not has_item(m, "value_use"):
        kinds.append("value_use")
    if not has_item(m, "when_print"):
        kinds.append("when_print")
    k = rng.choice(kinds)
    it = {"kind": k}
    if k == "add_const":
        it["which"] = rng.choice(["LIMIT", "STEP"])
    if k == "extra":
        it["name"] = m["extra"][-1][0]
    insert_editable(m, it, rng)
    return "body_insert: %s" % k


def e_body_delete(m, rng):
    idx = editable_indices(m)
    if not idx:
        return e_body_insert(m, rng)
    i = rng.choice(idx)
    k = m["body"].pop(i)["kind"]
    return "body_delete: %s" % k


def e_body_reorder(m, rng):
    idx = editable_indices(m)
    pairs = [(a, b) for a, b in zip(idx, idx[1:]) if b == a + 1]
    if not pairs:
        return e_body_insert(m, rng)
    a, b = rng.choice(pairs)
    m["body"][a], m["body"][b] = m["body"][b], m["body"][a]
    return "body_reorder: %s <-> %s" % (m["body"][b]["kind"], m["body"][a]["kind"])


def e_sig_rename(m, rng):
    h = m["mul"]
    old = h["pname"]
    h["pname"] = "w" if old == "v" else "v"
    return "sig_rename: %s -> %s" % (old, h["pname"])


def e_sig_type(m, rng):
    h = m["mul"]
    h["ptype"] = "i64" if h["ptype"] == "int" else "int"
    return "sig_type: %s" % h["ptype"]


def e_sig_default(m, rng):
    h = m["mul"]
    if h["default"] is None:
        h["default"] = 2
    else:
        h["default"] = None
        h["k"] = h["k"] + 1 if h["k"] < 9 else 2
    return "sig_default: %r" % h["default"]


def e_const_edit(m, rng):
    i = rng.randrange(2)  # LIMIT or STEP, never USE_FAST
    name, val = m["consts"][i]
    delta = rng.choice([-1, 1]) * rng.randint(1, 3)
    new = str(max(1, int(val) + delta))
    m["consts"][i] = [name, new]
    return "const_edit: %s %s -> %s" % (name, val, new)


def e_const_toggle(m, rng):
    for i, (n, v) in enumerate(m["consts"]):
        if n == "USE_FAST":
            nv = "false" if v == "true" else "true"
            m["consts"][i] = [n, nv]
            return "const_toggle: USE_FAST -> %s" % nv
    raise KeyError("USE_FAST")


def e_field_add(m, rng):
    for f in ("z", "w"):
        if f not in m["vec_fields"]:
            m["vec_fields"].append(f)
            return "field_add: %s" % f
    return e_field_remove(m, rng)


def e_field_remove(m, rng):
    if len(m["vec_fields"]) <= 1:
        return e_field_add(m, rng)
    f = m["vec_fields"].pop()
    return "field_remove: %s" % f


def e_proc_add(m, rng):
    m["counter"] += 1
    name = "neg%d" % m["counter"]
    m["extra"].append([name, rng.randint(2, 9)])
    m["body"].insert(len(m["body"]) - 1, {"kind": "extra", "name": name})
    return "proc_add: %s" % name


def e_proc_remove(m, rng):
    if not m["extra"]:
        return e_proc_add(m, rng)
    name = m["extra"].pop()[0]
    m["body"] = [it for it in m["body"]
                 if not (it["kind"] == "extra" and it["name"] == name)]
    return "proc_remove: %s" % name


def e_import_add(m, rng):
    if import_present(m, "core:math/bits"):
        return e_import_alias(m, rng)
    m["imports"].append(["bits", "core:math/bits"])
    m["body"].insert(len(m["body"]) - 1, {"kind": "bits"})
    return "import_add: core:math/bits"


def e_import_remove(m, rng):
    if not import_present(m, "core:math/bits"):
        return e_import_add(m, rng)
    m["imports"] = [i for i in m["imports"] if i[1] != "core:math/bits"]
    m["body"] = [it for it in m["body"] if it["kind"] != "bits"]
    return "import_remove: core:math/bits"


def e_import_alias(m, rng):
    for i, (a, p) in enumerate(m["imports"]):
        if p == "core:fmt":
            na = "f" if a == "fmt" else "fmt"
            m["imports"][i] = [na, p]
            return "import_alias: %s -> %s" % (a, na)
    raise KeyError("core:fmt")


def e_poly_default(m, rng):
    p = m["poly"]
    p["default"] = 3 if p["default"] == 2 else 2
    return "poly_default: T(%d)" % p["default"]


def e_poly_call_type(m, rng):
    p = m["poly"]
    p["call_type"] = "u8" if p["call_type"] == "int" else "int"
    return "poly_call_type: %s" % p["call_type"]


def e_poly_body(m, rng):
    p = m["poly"]
    p["body"] = "y + x" if p["body"] == "x + y" else "x + y"
    return "poly_body: %s" % p["body"]


WHEN_CONDS = ["USE_FAST", "!USE_FAST", "USE_FAST && LIMIT > 5", "LIMIT > 5"]


def e_when_cond(m, rng):
    cur = m["when_cond"]
    nxt = WHEN_CONDS[(WHEN_CONDS.index(cur) + 1) % len(WHEN_CONDS)] if cur in WHEN_CONDS else WHEN_CONDS[0]
    m["when_cond"] = nxt
    return "when_cond: %s" % nxt


def e_when_body(m, rng):
    if has_item(m, "when_print"):
        m["body"] = [it for it in m["body"] if it["kind"] != "when_print"]
        return "when_body: remove"
    m["body"].insert(len(m["body"]) - 1, {"kind": "when_print"})
    return "when_body: add"


def e_when_type(m, rng):
    if not has_item(m, "value_use"):
        m["body"].insert(len(m["body"]) - 1, {"kind": "value_use"})
        return "when_type: add Value use"
    return e_const_toggle(m, rng)


EDITS = {
    "body_insert": e_body_insert, "body_delete": e_body_delete,
    "body_reorder": e_body_reorder,
    "sig_rename": e_sig_rename, "sig_type": e_sig_type,
    "sig_default": e_sig_default,
    "const_edit": e_const_edit, "const_toggle": e_const_toggle,
    "field_add": e_field_add, "field_remove": e_field_remove,
    "proc_add": e_proc_add, "proc_remove": e_proc_remove,
    "import_add": e_import_add, "import_remove": e_import_remove,
    "import_alias": e_import_alias,
    "poly_default": e_poly_default, "poly_call_type": e_poly_call_type,
    "poly_body": e_poly_body,
    "when_cond": e_when_cond, "when_body": e_when_body,
    "when_type": e_when_type,
}

# One class of every group is guaranteed in a sequence, the rest is random.
GROUPS = {
    "body": ["body_insert", "body_delete", "body_reorder"],
    "sig": ["sig_rename", "sig_type", "sig_default"],
    "const": ["const_edit", "const_toggle"],
    "struct": ["field_add", "field_remove"],
    "proc": ["proc_add", "proc_remove"],
    "import": ["import_add", "import_remove", "import_alias"],
    "poly": ["poly_default", "poly_call_type", "poly_body"],
    "when": ["when_cond", "when_body", "when_type"],
}
ALL_CLASSES = [c for v in GROUPS.values() for c in v]


def make_sequence(seed, n):
    """Seed -> the n edit class names applied in order (deterministic).

    The deck is drawn at a fixed length so that `--edits k` is always a
    prefix of `--edits N` for k <= N: a finding reproduces with a smaller
    edit count.
    """
    rng = random.Random("incr_edit_fuzz_seq-%d" % seed)
    seq = [rng.choice(v) for v in GROUPS.values()]
    deck = max(n, 64)
    while len(seq) < deck:
        seq.append(rng.choice(ALL_CLASSES))
    rng.shuffle(seq)
    return seq[:n]


def apply_edit(m, cls, rng):
    return EDITS[cls](m, rng)


# ---------------------------------------------------------------------------
# Process helpers
# ---------------------------------------------------------------------------

COMPILER = [None]


def run(cmd, env, cwd, timeout):
    t0 = time.monotonic()
    try:
        p = subprocess.run(cmd, env=env, cwd=cwd, capture_output=True, text=True,
                           timeout=timeout, stdin=subprocess.DEVNULL)
        rc, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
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


def daemon_pids(cache_dir):
    """Daemons of this run: the compiler executable with our cache dir in env."""
    target = os.path.realpath(COMPILER[0]) if COMPILER[0] else None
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


def write_files(root, files, written):
    for name, text in files.items():
        if written.get(name) == text:
            continue
        path = os.path.join(root, name)
        os.makedirs(os.path.dirname(path) or root, exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            f.write(text)
        os.replace(tmp, path)
        written[name] = text


def base_env(args, cache):
    # A clean ODINC_* environment: an inherited debug knob could change the
    # cache feature set or flood stderr.
    env = {k: v for k, v in os.environ.items() if not k.startswith("ODINC_")}
    env["ODIN_ROOT"] = args.odin_root
    env["ODINC_CACHE_DIR"] = cache
    env["TMPDIR"] = args.tmpdir
    if args.cache:
        env["ODINC_CACHE"] = args.cache
    # Debug knobs are opt-in: their stderr output would otherwise be read as
    # part of the differential.
    for name in (getattr(args, "debug_env", "") or "").split(","):
        if name and name in os.environ:
            env[name] = os.environ[name]
    return env


def build_cmd(compiler, entry, out):
    return [compiler, "build", entry, "-out:" + out, "-show-timings"]


RE_SERVER = re.compile(r"timings: incremental server ([\d.]+) ms")
RE_SESSION = re.compile(r"timings: session resume ([\d.]+) ms( \(rejected\))?")


def classify(stderr):
    m = RE_SESSION.search(stderr)
    session = ("rejected" if m.group(2) else "resumed") if m else ""
    return bool(RE_SERVER.search(stderr)), session


def diag_lines(stderr):
    return sorted({ln for ln in stderr.splitlines()
                   if ln.strip() and not ln.startswith("timings:")})


def run_program(path, timeout):
    try:
        p = subprocess.run([path], capture_output=True, text=True, timeout=timeout,
                           stdin=subprocess.DEVNULL)
        return {"rc": p.returncode, "out": p.stdout, "err": p.stderr}
    except subprocess.TimeoutExpired:
        return {"rc": -9, "out": "", "err": "timeout"}
    except OSError as e:
        return {"rc": -1, "out": "", "err": str(e)}


# ---------------------------------------------------------------------------
# The per-seed run
# ---------------------------------------------------------------------------

def compare_step(args, d, r, out, ref):
    """Problems between the daemon build and the fresh-cache reference."""
    problems = []
    if d["rc"] == 0 and r["rc"] != 0:
        problems.append(("high", "daemon built but reference failed: " + r["stderr"][-400:]))
    elif d["rc"] != 0 and r["rc"] == 0:
        problems.append(("high", "daemon failed but reference built: " + d["stderr"][-400:]))
    elif d["rc"] == 0 and r["rc"] == 0:
        ds, rs = sha256(out), sha256(ref)
        if ds != rs:
            same_size = os.path.getsize(out) == os.path.getsize(ref)
            sev = "high"
            detail = ""
            if same_size:
                # A same-size difference can be the documented non-canonical
                # layout of a partial emission replay. It is only downgraded
                # when the programs actually behave identically.
                b1 = run_program(out, args.run_timeout)
                b2 = run_program(ref, args.run_timeout)
                if (b1["rc"], b1["out"]) == (b2["rc"], b2["out"]):
                    sev = "layout"
                else:
                    detail = "; behavior differs: %r vs %r" % (b1, b2)
            problems.append((sev, "binary differs from fresh-cache reference "
                                   "(%s/%d vs %s/%d)%s" % (ds[:12], os.path.getsize(out),
                                                          rs[:12], os.path.getsize(ref), detail)))
        else:
            b1 = run_program(out, args.run_timeout)
            b2 = run_program(ref, args.run_timeout)
            if (b1["rc"], b1["out"]) != (b2["rc"], b2["out"]):
                problems.append(("high", "program behavior differs: %r vs %r" % (b1, b2)))
            elif b1["rc"] not in (0, 1):
                problems.append(("high", "produced program exited %d: %r" % (b1["rc"], b1)))
    else:
        if diag_lines(d["stderr"]) != diag_lines(r["stderr"]):
            problems.append(("high", "diagnostics differ from reference:\n  daemon: %s\n  ref:    %s"
                             % (diag_lines(d["stderr"]), diag_lines(r["stderr"]))))
    return problems


def oracle_classify(args, root, out):
    """Build the final source with the official compiler and compare behavior.
    Returns None when --oracle is off."""
    if not args.oracle:
        return None
    orc = os.path.join(root, "oracle.bin")
    env = {k: v for k, v in os.environ.items() if not k.startswith("ODINC_")}
    env["ODIN_ROOT"] = args.odin_root
    env["TMPDIR"] = args.tmpdir
    o = run([args.oracle_bin, "build", ".", "-out:" + orc], env, root, args.timeout)
    if o["rc"] != 0:
        return {"status": "oracle build failed", "detail": o["stderr"][-300:]}
    b1 = run_program(out, args.run_timeout)
    b2 = run_program(orc, args.run_timeout)
    if (b1["rc"], b1["out"]) == (b2["rc"], b2["out"]):
        return {"status": "oracle matches"}
    return {"status": "oracle differs", "odinc": b1, "oracle": b2}


def run_seed(args, seed, sequence=None, quiet=False):
    """Run one seed. With an explicit sequence, replay that exact edit list
    (used by the minimizer). Returns the record."""
    seq = sequence if sequence is not None else make_sequence(seed, args.edits)
    rng = random.Random("incr_edit_fuzz-%d" % seed)
    root = os.path.join(args.workdir, "seed%03d" % seed)
    # A replay trial (minimization) starts from the same clean state as the
    # original run: a warm cache from a previous trial would change the
    # history being tested.
    shutil.rmtree(root, ignore_errors=True)
    os.makedirs(root, exist_ok=True)
    cache = os.path.join(root, "cache")
    m = initial_model()
    written = {}
    write_files(root, render_state(args, m), written)
    env = base_env(args, cache)
    out = os.path.join(root, "out.bin")
    ref = os.path.join(root, "ref.bin")
    refbase = os.path.join(root, "refcache")
    records = []
    findings = 0
    layouts = 0
    t0 = time.monotonic()
    if not quiet:
        print("\n## seed %d (%d edits)" % (seed, len(seq)))
    finding = None
    try:
        for step in range(len(seq) + 1):
            prev = copy.deepcopy(m) if step > 0 else None
            if step > 0:
                desc = apply_edit(m, seq[step - 1], rng)
                write_files(root, render_state(args, m), written)
            else:
                desc = "seed"
            d = run(build_cmd(args.compiler, entry_of(args), out), env, root, args.timeout)
            served, session = classify(d["stderr"])
            ref_cache = os.path.join(refbase, "c%d" % step)
            shutil.rmtree(ref_cache, ignore_errors=True)
            renv = dict(env)
            renv["ODINC_CACHE_DIR"] = ref_cache
            renv["ODINC_NO_INCREMENTAL"] = "1"
            # Debug knobs are for the daemon build under investigation: the
            # reference must not overwrite their side files.
            for name in (getattr(args, "debug_env", "") or "").split(","):
                renv.pop(name, None)
            r = run(build_cmd(args.compiler, entry_of(args), ref), renv, root, args.timeout)
            problems = compare_step(args, d, r, out, ref)
            rec = {
                "step": step, "edit": seq[step - 1] if step else "seed",
                "desc": desc, "daemon": {"rc": d["rc"], "wall_ms": round(d["wall_ms"], 1),
                                        "sha": sha256(out) if d["rc"] == 0 else None,
                                        "served": served, "session": session},
                "ref": {"rc": r["rc"], "wall_ms": round(r["wall_ms"], 1),
                        "sha": sha256(ref) if r["rc"] == 0 else None},
                "problems": problems,
            }
            records.append(rec)
            lay = [p for p in problems if p[0] == "layout"]
            hard = [p for p in problems if p[0] == "high" or (p[0] == "layout" and args.strict)]
            findings += bool(hard)
            layouts += bool(lay)
            if not quiet:
                mark = "FINDING" if hard else ("layout" if lay else ("warn" if problems else "ok"))
                print("  %2d %-16s %-28s d=%d %6.1fms ref=%d %s%s" % (
                    step, rec["edit"], desc[:28], d["rc"], d["wall_ms"], r["rc"], mark,
                    ("  " + problems[0][1].splitlines()[0][:90]) if problems else ""))
                for sev, msg in problems:
                    if sev == "high" or args.verbose:
                        print("      [%s] %s" % (sev, msg.replace("\n", "\n      ")))
            if hard:
                finding = {"seed": seed, "step": step, "seq": seq[:step],
                           "edit": seq[step - 1], "desc": desc,
                           "record": rec, "records": records[:],
                           "src_before": render_state(args, prev) if prev is not None else None,
                           "src_after": render_state(args, m)}
                save_finding(args, finding)
                if args.fail_fast:
                    break
            if not args.keep:
                shutil.rmtree(ref_cache, ignore_errors=True)
            if args.restart_every and step > 0 and step % args.restart_every == 0:
                # Kill the daemon between requests: the next build is a fresh
                # process that has to resume the session from disk (or fall
                # back). The save runs after the reply, so give it a moment.
                time.sleep(0.3)
                kill_daemons(cache)
        orc = None
        if args.oracle and (finding is None or not args.fail_fast):
            orc = oracle_classify(args, root, out)
            if not quiet:
                print("  oracle: %s" % orc["status"])
    finally:
        kill_daemons(cache)

    served = sum(1 for r in records[1:] if r["daemon"]["served"])
    resumed = sum(1 for r in records[1:] if r["daemon"]["session"] == "resumed")
    rejected = sum(1 for r in records[1:] if r["daemon"]["session"] == "rejected")
    wall = time.monotonic() - t0
    if not quiet:
        print("  summary: %d steps, %d findings, %d layout-only, daemon-served %d, "
              "session resumed %d, rejected %d, %.1fs" % (
                  len(records) - 1, findings, layouts, served, resumed, rejected, wall))
    return {"seed": seed, "records": records, "finding": finding,
            "summary": {"steps": len(records) - 1, "findings": findings, "layouts": layouts,
                        "served": served, "resumed": resumed, "rejected": rejected,
                        "wall_s": round(wall, 1)},
            "oracle": orc}


def save_finding(args, finding):
    d = os.path.join(args.findings_dir, "seed%d-step%d" % (finding["seed"], finding["step"]))
    os.makedirs(d, exist_ok=True)
    for label, files in (("before", finding["src_before"]), ("after", finding["src_after"])):
        if not files:
            continue
        for name, text in files.items():
            os.makedirs(os.path.join(d, label), exist_ok=True)
            with open(os.path.join(d, label, name), "w") as f:
                f.write(text)
    root = os.path.join(args.workdir, "seed%03d" % finding["seed"])
    for name in ("out.bin", "ref.bin"):
        p = os.path.join(root, name)
        if os.path.exists(p):
            shutil.copy(p, os.path.join(d, name))
    with open(os.path.join(d, "repro.json"), "w") as f:
        json.dump({"seed": finding["seed"], "step": finding["step"],
                   "edit": finding["edit"], "desc": finding["desc"],
                   "sequence": finding["seq"],
                   "reproduce": "%s --seeds %d --edits %d" % (
                       os.path.basename(sys.argv[0]), finding["seed"], finding["step"]),
                   "record": finding["record"]}, f, indent=1)
    print("      finding saved to %s" % d)


# ---------------------------------------------------------------------------
# Minimization
# ---------------------------------------------------------------------------

def diverges(args, seed, seq):
    """Replay a candidate sequence in a fresh tree; true when any step's
    binary/behavior differs from the fresh-cache reference."""
    rec = run_seed(args, seed, sequence=seq, quiet=True)
    return rec["summary"]["findings"] > 0





def minimize(args, seed, seq):
    """Greedy delta-minimization of a failing edit sequence."""
    best = list(seq)
    changed = True
    while changed:
        changed = False
        for i in range(len(best)):
            cand = best[:i] + best[i + 1:]
            if cand and diverges(args, seed, cand):
                best = cand
                changed = True
                break
    return best


# ---------------------------------------------------------------------------
# Self-test: render every state and check it
# ---------------------------------------------------------------------------

def check_only(args, seeds):
    bad = 0
    env = base_env(args, os.path.join(args.workdir, "checkcache"))
    for seed in seeds:
        seq = make_sequence(seed, args.edits)
        rng = random.Random("incr_edit_fuzz-%d" % seed)
        m = initial_model()
        root = os.path.join(args.workdir, "check%03d" % seed)
        shutil.rmtree(root, ignore_errors=True)
        os.makedirs(root)
        written = {}
        write_files(root, render_state(args, m), written)
        for step in range(len(seq) + 1):
            desc = "seed"
            if step > 0:
                desc = apply_edit(m, seq[step - 1], rng)
                write_files(root, render_state(args, m), written)
            c = run([args.compiler, "check", entry_of(args)], env, root, args.timeout)
            if c["rc"] != 0:
                bad += 1
                print("seed %d step %d (%s): check failed\n%s" % (seed, step, desc, c["stderr"][-1500:]))
    print("check-only: %d bad states" % bad)
    return 1 if bad else 0


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def parse_seeds(s):
    out = []
    for part in s.split(","):
        if "-" in part:
            a, b = part.split("-")
            out.extend(range(int(a), int(b) + 1))
        elif part:
            out.append(int(part))
    return out


def main():
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--compiler", default=os.path.join(REPO, "bin", "odinc"))
    ap.add_argument("--seeds", default="0-49", help="e.g. 0-49 or 0,3,7")
    ap.add_argument("--edits", type=int, default=14, help="edits per seed")
    ap.add_argument("--cache", default=None, help="ODINC_CACHE value for the daemon builds")
    ap.add_argument("--debug-env", default="",
                    help="comma-separated ODINC_DEBUG_* names to pass through (debugging only)")
    ap.add_argument("--timeout", type=float, default=300, help="per compiler invocation (s)")
    ap.add_argument("--run-timeout", type=float, default=60, help="per produced program run (s)")
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT", os.path.expanduser("~/code/Odin")))
    ap.add_argument("--oracle", action="store_true",
                    help="classify the final state against the official compiler")
    ap.add_argument("--oracle-bin", default=None,
                    help="official compiler (default: <odin-root>/odin)")
    ap.add_argument("--sequence", default=None,
                    help="comma-separated edit classes to replay (a minimized finding) "
                         "instead of the seed's generated deck")
    ap.add_argument("--single-file", action="store_true",
                    help="merge the generated package into one main.odin (enables session resume)")
    ap.add_argument("--restart-every", type=int, default=0,
                    help="kill the daemon every K edits (exercises on-disk session resume)")
    ap.add_argument("--strict", action="store_true",
                    help="fail on same-size layout-only differences too (behavior is verified equal)")
    ap.add_argument("--check-only", action="store_true",
                    help="only render every state and run `odinc check` (generator self-test)")
    ap.add_argument("--minimize", action="store_true",
                    help="greedily minimize a finding's edit sequence before saving")
    ap.add_argument("--workdir", default=None)
    ap.add_argument("--findings-dir", default=None)
    ap.add_argument("--tmpdir", default=os.environ.get("TMPDIR", "/var/tmp"))
    ap.add_argument("--fail-fast", action="store_true")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--json", default=None)
    args = ap.parse_args()

    args.compiler = os.path.abspath(args.compiler)
    if not os.path.exists(args.compiler):
        raise SystemExit("compiler not found: %s (run ./build.sh)" % args.compiler)
    COMPILER[0] = args.compiler
    args.oracle_bin = args.oracle_bin or os.path.join(args.odin_root, "odin")
    os.makedirs(args.tmpdir, exist_ok=True)
    if args.workdir is None:
        args.workdir = tempfile.mkdtemp(prefix="incr_edit_fuzz_", dir=args.tmpdir)
    os.makedirs(args.workdir, exist_ok=True)
    args.findings_dir = args.findings_dir or os.path.join(args.workdir, "findings")
    os.makedirs(args.findings_dir, exist_ok=True)

    seeds = parse_seeds(args.seeds)
    if args.check_only:
        rc = check_only(args, seeds)
        if not args.keep:
            shutil.rmtree(args.workdir, ignore_errors=True)
        return rc

    results = []
    t0 = time.monotonic()
    replay = args.sequence.split(",") if args.sequence else None
    for seed in seeds:
        rec = run_seed(args, seed, sequence=replay)
        if args.minimize and rec["finding"] is not None:
            seq = rec["finding"]["seq"] + [rec["finding"]["edit"]]
            print("  minimizing %d-edit sequence ..." % len(seq))
            mini = minimize(args, seed, seq)
            print("  minimized: %d edits -> %s" % (len(mini), mini))
            rec["finding"]["minimized"] = mini
            with open(os.path.join(args.findings_dir, "seed%d-step%d" % (
                    rec["finding"]["seed"], rec["finding"]["step"]), "minimized.json"), "w") as f:
                json.dump(mini, f, indent=1)
        results.append(rec)
        if args.fail_fast and rec["finding"] is not None:
            break

    total_steps = sum(r["summary"]["steps"] for r in results)
    total_findings = sum(r["summary"]["findings"] for r in results)
    total_layouts = sum(r["summary"]["layouts"] for r in results)
    wall = time.monotonic() - t0
    print("\n== %d seeds, %d steps, %d findings, %d layout-only, %.1fs" % (
        len(results), total_steps, total_findings, total_layouts, wall))
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"results": [{k: v for k, v in r.items() if k != "records"}
                                   for r in results]}, f, indent=1)
    if not args.keep and total_findings == 0:
        shutil.rmtree(args.workdir, ignore_errors=True)
    return 1 if total_findings else 0


if __name__ == "__main__":
    sys.exit(main())
