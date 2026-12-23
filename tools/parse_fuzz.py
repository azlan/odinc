#!/usr/bin/env python3
"""Deterministic malformed-input robustness fuzzer for the odinc frontend.

Takes seed programs (the repo's tests/src files, a few official stdlib files
from $ODIN_ROOT when it is set, plus small built-in valid programs), applies
random mutations to them and runs `odinc check <file>` under a timeout.  A
compiler must always exit cleanly with a diagnostic (or succeed) on arbitrary
input: a crash (signal / panic / assert) or a hang is a bug.

Mutations: byte flips and junk insertion, span deletion / duplication / swap,
truncation, token insertion / deletion / duplication / swap, unterminated
strings, comments, runes and brackets, deep nesting past the parser limit,
invalid / exotic UTF-8, NUL bytes and CRLF conversion.

Every input is a pure function of its fuzz seed (a local splitmix64 PRNG; no
dependence on Python's random module), so a finding is reproduced with
`--dump <seed>` alone.

Outcomes are classified as
    ok      the compiler accepted the input (exit 0)
    error   a clean diagnostic (exit 1)
    CRASH   a signal, panic, assert or unexpected exit code
    HANG    the timeout expired

Crashes and hangs are saved under --keep, then minimized with ddmin on bytes
and the minimized input is saved next to the original.  With --oracle the
official compiler is also run on each crashing input: if it accepts what odinc
crashed on, the input is a valid-syntax rejection, not just a robustness bug.

usage:
    tools/parse_fuzz.py --count 2000 --jobs 2
    tools/parse_fuzz.py --seed-base 1 --count 200 --keep /var/tmp/findings
    tools/parse_fuzz.py --dump 12345            # exact input for one seed
    tools/parse_fuzz.py --minimize crash.odin   # ddmin an arbitrary input
    tools/parse_fuzz.py --list-seeds

Set ODIN_ROOT (or --odin-root) so seeds can import core collections; the
fuzzer itself needs no imports to resolve - a mutated file that cannot resolve
one is just another input the compiler must reject cleanly.
"""

import argparse
import concurrent.futures
import os
import shutil
import subprocess
import sys
import tempfile

MASK64 = (1 << 64) - 1


class Rng:
    """splitmix64: deterministic across Python versions and platforms."""

    def __init__(self, seed):
        self.state = seed & MASK64

    def next_u64(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK64
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK64
        return z ^ (z >> 31)

    def range(self, n):
        return self.next_u64() % n

    def choice(self, seq):
        return seq[self.range(len(seq))]

    def chance(self, num, den):
        return self.range(den) < num


# ---------------------------------------------------------------------------
# seed programs

# Small valid programs kept in the tool so the corpus never depends on an
# external checkout.  They exercise the constructs whose edge cases matter
# most: generics, unions, bit_set, switch, defer, structs, maps, when, #soa.
BUILTIN_SEEDS = [
    ("builtin_basics", b"""package main

import "core:fmt"

Vec :: struct { x, y: int }

add :: proc(a, b: Vec) -> Vec { return {a.x + b.x, a.y + b.y} }

main :: proc() {
	v := add({1, 2}, {3, 4})
	fmt.println(v)
}
"""),
    ("builtin_generic", b"""package main

import "core:fmt"

Pair :: struct($A, $B: typeid) { a: A, b: B }

map_slice :: proc(xs: []$T, f: proc(_: T) -> T) -> []T {
	out := make([]T, len(xs))
	for x, i in xs do out[i] = f(x)
	return out
}

main :: proc() {
	xs := map_slice([]int{1, 2, 3}, proc(x: int) -> int { return x * 2 })
	p := Pair(int, string){1, "one"}
	fmt.println(xs, p)
}
"""),
    ("builtin_union_when", b"""package main

import "core:fmt"

Value :: union #no_nil { int, string, []u8 }

Kind :: enum { A, B, C }
Flags :: bit_set[Kind; u8]

classify :: proc(v: Value) -> string {
	switch x in v {
	case int:   return "int"
	case string: return "string"
	case []u8:  return "bytes"
	}
	return "?"
}

main :: proc() {
	when ODIN_OS == .Linux {
		f: Flags = {.A, .C}
		fmt.println(classify(Value(1)), classify(Value("s")), f)
	}
}
"""),
    ("builtin_defer_switch", b"""package main

import "core:fmt"

State :: struct { n: int, log: [dynamic]string }

step :: proc(s: ^State, k: int) {
	defer delete(s.log)
	defer append(&s.log, "done")
	switch k {
	case 0:
		s.n += 1
	case 1..=3:
		s.n *= k
	case:
		s.n = -1
	}
}

main :: proc() {
	s: State
	for k in 0..=4 do step(&s, k)
	fmt.println(s.n)
}
"""),
]

# Official stdlib files used as seeds when ODIN_ROOT is available.  They are
# realistic, large inputs for the parser; long ones are truncated at a line
# boundary to --max-seed-bytes.
OFFICIAL_SEEDS = [
    "core/strings/strings.odin",
    "core/slice/slice.odin",
    "core/fmt/fmt.odin",
    "core/encoding/base64/base64.odin",
    "core/text/scanner/scanner.odin",
    "core/mem/mem.odin",
    "core/math/math.odin",
    "core/os/os.odin",
    "core/container/bit_array/bit_array.odin",
    "core/sort/sort.odin",
    "core/reflect/reflect.odin",
    "core/unicode/unicode.odin",
]


def truncate_at_line(data, cap):
    if len(data) <= cap:
        return data
    cut = data.rfind(b"\n", 0, cap)
    return data[: cut + 1] if cut > 0 else data[:cap]


def load_seeds(repo_root, odin_root, max_seed_bytes):
    """All seed programs, deterministically ordered by name."""
    seeds = []
    for name, data in BUILTIN_SEEDS:
        seeds.append((name, data))
    src_dir = os.path.join(repo_root, "tests", "src")
    if os.path.isdir(src_dir):
        for dirpath, dirnames, filenames in os.walk(src_dir):
            dirnames.sort()
            for fn in sorted(filenames):
                if not fn.endswith(".odin"):
                    continue
                path = os.path.join(dirpath, fn)
                rel = os.path.relpath(path, src_dir)
                try:
                    with open(path, "rb") as f:
                        data = f.read()
                except OSError:
                    continue
                seeds.append(("tests_src_" + rel.replace("/", "_"), truncate_at_line(data, max_seed_bytes)))
    if odin_root:
        for rel in OFFICIAL_SEEDS:
            path = os.path.join(odin_root, rel)
            try:
                with open(path, "rb") as f:
                    data = f.read()
            except OSError:
                continue
            seeds.append(("official_" + rel.replace("/", "_"), truncate_at_line(data, max_seed_bytes)))
    seeds.sort(key=lambda s: s[0])
    return seeds


# ---------------------------------------------------------------------------
# mutations

TOKENS = [
    b"{", b"}", b"(", b")", b"[", b"]", b"\"", b"'", b"`", b"/*", b"*/", b"//",
    b"#", b"@", b"$", b"::", b":=", b"->", b"<-", b"..", b"...", b"^", b"&",
    b"\\", b"\x00", b"0x", b"1e999", b"'\\u{", b"\xff", b"%", b"when", b"where",
    b"proc", b"struct", b"union", b"enum", b"using", b"import", b"foreign",
    b"map[", b"bit_set[", b"matrix[", b"distinct", b"#soa", b"#simd", b"#align",
    b"#assert", b"#load", b"$T", b"_", b"::", b"package", b"main",
]

UNICODE_JUNK = [
    b"\xef\xbf\xbd",          # U+FFFD replacement
    b"\xcc\x81",              # combining acute
    b"\xe2\x80\x8b",          # zero-width space
    b"\xe2\x80\xae",          # right-to-left override
    b"\xef\xbb\xbf",          # BOM
    b"\xc0\xaf",              # overlong '/'
    b"\x80",                  # lone continuation
    b"\xf0\x9f\x98\x80",      # emoji (4 bytes)
    b"\xed\xa0\x80",          # UTF-16 surrogate
    b"\xe2\x82",              # truncated 3-byte sequence
    b"\xf4\x90\x80\x80",      # beyond U+10FFFF
    b"\xe3\x80\x80",          # ideographic space
]

TOKEN_RE = None


def tokenize(data):
    """Crude token split (idents, numbers, whitespace, single punctuation)."""
    global TOKEN_RE
    import re
    if TOKEN_RE is None:
        TOKEN_RE = re.compile(rb"[A-Za-z_][A-Za-z0-9_]*|[0-9][0-9A-Za-z_.]*|\s+|[^\sA-Za-z0-9_]")
    return TOKEN_RE.findall(data)


# Each mutator takes (rng, data) and returns the mutated bytes.

def mut_flip_byte(rng, data):
    if not data:
        return data
    pos = rng.range(len(data))
    b = bytearray(data)
    if rng.chance(1, 2):
        b[pos] ^= 1 << rng.range(8)
    else:
        b[pos] = rng.range(256)
    return bytes(b)


def mut_insert_junk(rng, data):
    pos = rng.range(len(data) + 1)
    n = 1 + rng.range(8)
    if rng.chance(1, 2):
        junk = bytes(rng.range(256) for _ in range(n))
    else:
        pool = b"{}()[]<>\"'`@#$%^&*~_-+=:;,./\\|!?0123456789abcxyz \t\n"
        junk = bytes(pool[rng.range(len(pool))] for _ in range(n))
    return data[:pos] + junk + data[pos:]


def mut_delete_span(rng, data):
    if len(data) < 2:
        return data
    start = rng.range(len(data))
    ln = 1 + rng.range(max(1, min(len(data) - start, 64)))
    return data[:start] + data[start + ln:]


def mut_duplicate_span(rng, data):
    if len(data) < 2:
        return data
    start = rng.range(len(data))
    ln = 1 + rng.range(max(1, min(len(data) - start, 64)))
    chunk = data[start:start + ln]
    pos = rng.range(len(data) + 1)
    return data[:pos] + chunk + data[pos:]


def mut_swap_spans(rng, data):
    if len(data) < 4:
        return data
    a = rng.range(len(data))
    la = 1 + rng.range(min(len(data) - a, 32))
    b = rng.range(len(data))
    lb = 1 + rng.range(min(len(data) - b, 32))
    if a > b:
        a, b, la, lb = b, a, lb, la
    if a + la > b:
        return data
    return data[:a] + data[b:b + lb] + data[a + la:b] + data[a:a + la] + data[b + lb:]


def mut_truncate(rng, data):
    if len(data) < 2:
        return data
    return data[:rng.range(len(data))]


def mut_insert_token(rng, data):
    tok = rng.choice(TOKENS)
    if rng.chance(1, 8):
        tok = tok * (2 + rng.range(8))
    pos = rng.range(len(data) + 1)
    return data[:pos] + tok + data[pos:]


def mut_unterminated(rng, data):
    opener = rng.choice([b"\"", b"'", b"`", b"/*", b"{", b"(", b"[", b"<", b"#(", b"#["])
    if rng.chance(1, 3) and data:
        # Remove a closing delimiter of the same kind instead of inserting.
        closer = {b"\"": b"\"", b"'": b"'", b"`": b"`", b"/*": b"*/", b"{": b"}",
                  b"(": b")", b"[": b"]", b"<": b">", b"#(": b")", b"#[": b"]"}[opener]
        pos = data.rfind(closer)
        if pos >= 0:
            return data[:pos] + data[pos + len(closer):]
    pos = rng.range(len(data) + 1)
    return data[:pos] + opener + data[pos:]


def mut_deep_nesting(rng, data):
    opener = rng.choice([b"(", b"[", b"{", b"#(", b"#[", b"map["])
    # Usually just past the parser's depth limit; rarely deep enough to have
    # overflowed the stack before the limit stopped the descent.
    if rng.chance(1, 8):
        depth = 10000 + rng.range(190000)
    else:
        depth = 100 + rng.range(400)
    pos = rng.range(len(data) + 1)
    return data[:pos] + opener * depth + data[pos:]


def mut_weird_unicode(rng, data):
    pos = rng.range(len(data) + 1)
    junk = b"".join(rng.choice(UNICODE_JUNK) for _ in range(1 + rng.range(4)))
    return data[:pos] + junk + data[pos:]


def mut_nul_bytes(rng, data):
    pos = rng.range(len(data) + 1)
    n = 1 + rng.range(8)
    if rng.chance(1, 2) and data:
        start = rng.range(len(data))
        ln = 1 + rng.range(max(1, min(len(data) - start, 32)))
        return data[:start] + b"\x00" * ln + data[start + ln:]
    return data[:pos] + b"\x00" * n + data[pos:]


def mut_crlf(rng, data):
    if rng.chance(1, 2):
        return data.replace(b"\n", b"\r\n")
    return data.replace(b"\r\n", b"\n")


def mut_token_op(rng, data):
    toks = tokenize(data)
    if len(toks) < 2:
        return data
    i = rng.range(len(toks))
    op = rng.range(4)
    if op == 0:
        del toks[i]
    elif op == 1:
        toks.insert(rng.range(len(toks) + 1), toks[i])
    elif op == 2:
        j = rng.range(len(toks))
        toks[i], toks[j] = toks[j], toks[i]
    else:
        toks.insert(i, rng.choice(TOKENS))
    return b"".join(toks)


def mut_line_op(rng, data):
    lines = data.split(b"\n")
    if len(lines) < 2:
        return data
    i = rng.range(len(lines))
    op = rng.range(4)
    if op == 0:
        del lines[i]
    elif op == 1:
        lines.insert(i, lines[i])
    elif op == 2:
        j = rng.range(len(lines))
        lines[i], lines[j] = lines[j], lines[i]
    else:
        lines[i] = lines[i][: rng.range(len(lines[i]) + 1)]
    return b"\n".join(lines)


# "Gentle" mutators keep the input lexically valid much longer (they edit
# token text or whole lines instead of the byte stream), so a mutated seed
# reaches the parser and sema instead of dying in the lexer.

IDENT_POOL = [
    b"main", b"proc", b"struct", b"union", b"enum", b"int", b"string", b"T",
    b"_", b"x", b"when", b"foreign", b"map", b"bit_set", b"#soa", b"#assert",
    b"context", b"allocator", b"defer", b"using", b"import", b"package",
]

NUMBER_POOL = [
    b"0", b"-1", b"0xFFFFFFFFFFFFFFFF", b"0x7FFFFFFFFFFFFFFF", b"1e999",
    b"9223372036854775808", b"18446744073709551616", b"0b", b"0o8", b"0x",
    b"1_000_000", b"999999999999999999999999999999", b"1e-999", b"0..0",
]

STRING_POOL = [
    b'"%v"', b'"\\u{110000}"', b'"\\u{"', b'"\\x"', b'"\\%"', b'"\xff"',
    b'"{}"', b'"%!(EXTRA)"', b'"\\q"', b'"', b'`', b'"#"',
]


def _token_spans(data):
    import re
    return [(m.start(), m.end(), m.group()) for m in
            re.finditer(rb"[A-Za-z_][A-Za-z0-9_]*|[0-9][0-9A-Za-z_.]*|\"[^\"\n]*\"?|`[^`]*`?|\S", data)]


def mut_ident_rename(rng, data):
    spans = _token_spans(data)
    idents = [s for s in spans if s[2][:1].isalpha() or s[2][:1] == b"_"]
    if not idents:
        return data
    start, end, _ = rng.choice(idents)
    return data[:start] + rng.choice(IDENT_POOL) + data[end:]


def mut_number_tweak(rng, data):
    spans = _token_spans(data)
    nums = [s for s in spans if s[2][:1].isdigit()]
    if not nums:
        return data
    start, end, _ = rng.choice(nums)
    return data[:start] + rng.choice(NUMBER_POOL) + data[end:]


def mut_string_content(rng, data):
    spans = _token_spans(data)
    strs = [s for s in spans if s[2][:1] in (b'"', b"`")]
    if not strs:
        return data
    start, end, _ = rng.choice(strs)
    return data[:start] + rng.choice(STRING_POOL) + data[end:]


def mut_comment_content(rng, data):
    """Inject lexer-hostile text into (or open) a comment."""
    pos = rng.range(len(data) + 1)
    junk = rng.choice([b"/*", b"*/", b"//", b"\x00", b"\xff\xfe", b"\n", b"/*/*/",
                      b"//\\", b"/*\n", b"#+"])
    return data[:pos] + junk + data[pos:]


def mut_prepend_header(rng, data):
    """Give a broken file a package header so it parses further."""
    if data.lstrip().startswith(b"package"):
        return data
    return b"package main\n\n" + data


MUTATORS = [
    (mut_flip_byte, 8),
    (mut_insert_junk, 6),
    (mut_delete_span, 6),
    (mut_duplicate_span, 4),
    (mut_swap_spans, 3),
    (mut_truncate, 2),
    (mut_insert_token, 8),
    (mut_unterminated, 4),
    (mut_deep_nesting, 1),
    (mut_weird_unicode, 3),
    (mut_nul_bytes, 2),
    (mut_crlf, 1),
    (mut_token_op, 6),
    (mut_line_op, 4),
    (mut_ident_rename, 5),
    (mut_number_tweak, 3),
    (mut_string_content, 3),
    (mut_comment_content, 3),
    (mut_prepend_header, 2),
]


def mutate(rng, data, n_ops):
    total = sum(w for _, w in MUTATORS)
    for _ in range(n_ops):
        pick = rng.range(total)
        for fn, w in MUTATORS:
            if pick < w:
                data = fn(rng, data)
                break
            pick -= w
    return data


def generate(seed, seeds):
    """The exact input for a fuzz seed: (seed_name, bytes)."""
    rng = Rng(seed)
    name, base = seeds[rng.range(len(seeds))]
    n_ops = 1 + rng.range(4)
    return name, mutate(rng, base, n_ops)


# ---------------------------------------------------------------------------
# running and classifying

def classify(rc, stderr):
    # A panic/assert in the Odin runtime ends in trap() -> a fatal signal, and
    # `check` exits 1 exactly for a clean diagnostic, so the exit code alone is
    # the classifier.  Exit 2 is a usage error and never expected here.
    if rc == 0:
        return "ok"
    if rc == 1:
        return "error"
    return "CRASH"


def run_check(odinc, path, timeout, env, cwd):
    """Run odinc check; returns (kind, returncode, stderr)."""
    try:
        r = subprocess.run(
            [odinc, "check", path],
            cwd=cwd,
            timeout=timeout,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
    except subprocess.TimeoutExpired:
        return "HANG", None, b""
    return classify(r.returncode, r.stderr), r.returncode, r.stderr


def brief(stderr, limit=300):
    text = stderr.decode("utf-8", "replace").strip()
    lines = text.splitlines()
    if len(lines) > 4:
        text = "\n".join(lines[:4]) + "\n..."
    return text[:limit]


# ---------------------------------------------------------------------------
# ddmin

def split_chunks(data, n):
    if n >= len(data):
        return [data[i:i + 1] for i in range(len(data))]
    size, rem = divmod(len(data), n)
    out, pos = [], 0
    for i in range(n):
        ln = size + (1 if i < rem else 0)
        out.append(data[pos:pos + ln])
        pos += ln
    return out


def ddmin(data, test, max_runs):
    """Delta-debug data down while test(candidate) stays true."""
    runs = 0
    n = 2
    while len(data) >= 2 and runs < max_runs:
        chunks = split_chunks(data, n)
        reduced = False
        for i in range(len(chunks)):
            candidate = b"".join(chunks[:i] + chunks[i + 1:])
            runs += 1
            if runs >= max_runs:
                break
            if test(candidate):
                data = candidate
                n = max(n - 1, 2)
                reduced = True
                break
        if not reduced:
            if n >= len(data):
                break
            n = min(n * 2, len(data))
    return data


# ---------------------------------------------------------------------------
# main

def default_odinc(repo_root):
    return os.path.join(repo_root, "bin", "odinc")


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--count", type=int, default=200, help="number of mutated inputs")
    ap.add_argument("--seed-base", type=int, default=1, help="first fuzz seed (input i uses seed-base+i)")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--timeout", type=float, default=10.0, help="seconds per compiler run")
    ap.add_argument("--odinc", default=None, help="compiler binary (default: <repo>/bin/odinc)")
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--odin", default=None, help="official compiler for --oracle (default: $ODIN_ROOT/odin)")
    ap.add_argument("--keep", default="parse_fuzz_findings", help="directory for findings")
    ap.add_argument("--max-seed-bytes", type=int, default=16384)
    ap.add_argument("--dump", type=int, default=None, metavar="SEED", help="print the exact input of one seed and exit")
    ap.add_argument("--minimize", default=None, metavar="FILE", help="ddmin an input that already crashes/hangs")
    ap.add_argument("--minimize-max-runs", type=int, default=1500)
    ap.add_argument("--oracle", action="store_true", help="also run the official compiler on crashing inputs")
    ap.add_argument("--list-seeds", action="store_true")
    ap.add_argument("--no-minimize", action="store_true")
    args = ap.parse_args(argv)

    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    odinc = args.odinc or default_odinc(repo_root)
    seeds = load_seeds(repo_root, args.odin_root, args.max_seed_bytes)
    if not seeds:
        print("parse_fuzz: no seeds found", file=sys.stderr)
        return 2

    if args.list_seeds:
        for name, data in seeds:
            print(f"{len(data):8d}  {name}")
        return 0

    if args.dump is not None:
        name, data = generate(args.dump, seeds)
        sys.stderr.write(f"# seed {args.dump}: {name}, {len(data)} bytes\n")
        sys.stdout.buffer.write(data)
        return 0

    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if args.odin_root:
        env["ODIN_ROOT"] = args.odin_root
    scratch = tempfile.mkdtemp(prefix="parse_fuzz_", dir=env.get("TMPDIR") or None)

    def scratch_file(name, data):
        path = os.path.join(scratch, name)
        with open(path, "wb") as f:
            f.write(data)
        return path

    if args.minimize:
        with open(args.minimize, "rb") as f:
            data = f.read()

        def bad(candidate):
            path = scratch_file("minimize.odin", candidate)
            kind, _, _ = run_check(odinc, path, args.timeout, env, scratch)
            return kind in ("CRASH", "HANG")

        if not bad(data):
            print(f"parse_fuzz: {args.minimize} does not crash or hang", file=sys.stderr)
            return 1
        small = ddmin(data, bad, args.minimize_max_runs)
        path = scratch_file("minimized.odin", small)
        kind, rc, err = run_check(odinc, path, args.timeout, env, scratch)
        print(f"minimized {len(data)} -> {len(small)} bytes: {kind} (exit {rc})")
        print(brief(err))
        out = os.path.abspath(args.minimize + ".min")
        with open(out, "wb") as f:
            f.write(small)
        print(f"wrote {out}")
        shutil.rmtree(scratch, ignore_errors=True)
        return 0

    if not os.path.exists(odinc):
        print(f"parse_fuzz: compiler not found: {odinc}", file=sys.stderr)
        shutil.rmtree(scratch, ignore_errors=True)
        return 2

    os.makedirs(args.keep, exist_ok=True)

    def one(seed):
        name, data = generate(seed, seeds)
        d = os.path.join(scratch, f"s{seed}")
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, "main.odin")
        with open(path, "wb") as f:
            f.write(data)
        kind, rc, err = run_check(odinc, path, args.timeout, env, d)
        return seed, name, data, kind, rc, err

    counts = {}
    findings = []
    seeds_run = list(range(args.seed_base, args.seed_base + args.count))
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        for seed, name, data, kind, rc, err in ex.map(one, seeds_run):
            counts[kind] = counts.get(kind, 0) + 1
            if kind in ("CRASH", "HANG"):
                findings.append((seed, name, data, kind, rc, err))
                print(f"{kind} seed {seed} ({name}, {len(data)} bytes)", flush=True)
            elif (seed - args.seed_base) % 100 == 0:
                print(f"  ... {seed - args.seed_base}/{args.count}", flush=True)

    print("summary: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))

    if findings and not args.no_minimize:
        print(f"minimizing {len(findings)} finding(s)")
        for seed, name, data, kind, rc, err in findings:
            orig = os.path.join(args.keep, f"seed{seed}_{kind}.odin")
            with open(orig, "wb") as f:
                f.write(data)
            with open(orig + ".txt", "w") as f:
                f.write(f"seed {seed} base {name} {kind} exit {rc}\n{brief(err, 4000)}\n")

            def bad(candidate):
                path = scratch_file(f"min{seed}.odin", candidate)
                k, _, _ = run_check(odinc, path, args.timeout, env, scratch)
                return k == kind or (kind == "CRASH" and k == "HANG")

            small = ddmin(data, bad, args.minimize_max_runs)
            path = scratch_file(f"min{seed}.odin", small)
            k2, rc2, err2 = run_check(odinc, path, args.timeout, env, scratch)
            mini = os.path.join(args.keep, f"seed{seed}_{kind}.min.odin")
            with open(mini, "wb") as f:
                f.write(small)
            print(f"  seed {seed}: {len(data)} -> {len(small)} bytes, {kind} -> {k2} (exit {rc2})")
            if k2 in ("CRASH", "HANG"):
                print(brief(err2, 1000))

            if args.oracle and args.odin_root:
                odin = args.odin or os.path.join(args.odin_root, "odin")
                if os.path.exists(odin):
                    for label, blob in (("original", data), ("minimized", small)):
                        p = scratch_file(f"oracle_{seed}.odin", blob)
                        try:
                            r = subprocess.run([odin, "check", p, "-file"], cwd=scratch,
                                               timeout=args.timeout, stdout=subprocess.PIPE,
                                               stderr=subprocess.PIPE, env=env)
                            verdict = "ACCEPTS" if r.returncode == 0 else f"rejects (exit {r.returncode})"
                        except subprocess.TimeoutExpired:
                            verdict = "hangs"
                        print(f"  seed {seed} ({label}): oracle {verdict}")

    shutil.rmtree(scratch, ignore_errors=True)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
