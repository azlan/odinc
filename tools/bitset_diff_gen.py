#!/usr/bin/env python3
"""Deterministic enum / bit_set differential generator for the odinc backends.

Emits small, valid Odin programs that stress everything around enums and bit
sets: enum declarations (dense, sparse, explicit backing i8..u64, negative
members), bit_set types over integer ranges at the edge widths (0..<1, 0..<33,
0..<64, 0..<65, 0..<128, ...), over non-zero-based ranges and over enums
(dense/sparse/wide), with default and explicit backing types (u8..u128,
endian-distinct, signed).

Operations cover set algebra (| & &~ + - ~ and compound forms), membership
(in / not_in), subset comparisons (== != <= < >= >), card, transmute round
trips between a set and u8..u128, literals, constant expressions (all of the
above folded at compile time), runtime values of the same shapes, bit_set
fields in plain and #soa structs, bit_set map keys, slices of bit sets,
enum-keyed arrays and sets on the stack and through pointers.

Every value is printed exactly: card, the raw backing bytes, and %v of the set.

The program for a seed is fully deterministic (the local splitmix64 PRNG shared
with tools/operand_diff_gen.py; no dependence on Python's random module), so a
failed sweep can be re-run with just its seed.

usage:
  tools/bitset_diff_gen.py --seed 7                  # print the program
  tools/bitset_diff_gen.py --sweep 0 --count 200 --jobs 2
  tools/bitset_diff_gen.py --sweep 0 --count 50 --oracle-always \
      --oracle /home/server/code/Odin/odin
  tools/bitset_diff_gen.py --minimize prog.odin

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code.  With --oracle the official compiler also builds diverging programs
("auto") or every program ("always"), so a finding is classified as odinc
wrong or oracle quirk immediately; the `card` column is ignored against the
oracle because the reference reports it byte-swapped for endian-backed sets.
"""

import argparse
import concurrent.futures
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from operand_diff_gen import Rng, run_cmd, first_diff_entries  # noqa: E402

U64_MAX = (1 << 64) - 1


# ---------------------------------------------------------------------------
# types
# ---------------------------------------------------------------------------

class BsType:
    """A generated bit_set type and what the generator needs to know of it."""

    __slots__ = ("tname", "hid", "backing", "nbytes", "elems", "full", "enum_name")

    def __init__(self, tname, hid, backing, nbytes, elems, full=None, enum_name=None):
        self.tname = tname          # Odin type expression
        self.hid = hid              # unique helper-name suffix
        self.backing = backing      # exact backing type expression
        self.nbytes = nbytes        # size_of the backing
        self.elems = elems          # element expressions usable in a typed literal
        self.full = full or elems   # element expressions usable outside a set context
        self.enum_name = enum_name  # set when the index type is an enum


# (type expression, first index, last index, backing, backing bytes)
INT_RANGES = [
    ("bit_set[0..<1]", 0, 0, "u8", 1),
    ("bit_set[0..<8]", 0, 7, "u8", 1),
    ("bit_set[0..<9]", 0, 8, "u16", 2),
    ("bit_set[0..<16]", 0, 15, "u16", 2),
    ("bit_set[0..<17]", 0, 16, "u32", 4),
    ("bit_set[0..<32]", 0, 31, "u32", 4),
    ("bit_set[0..<33]", 0, 32, "u64", 8),
    ("bit_set[0..<63]", 0, 62, "u64", 8),
    ("bit_set[0..<64]", 0, 63, "u64", 8),
    ("bit_set[0..<65]", 0, 64, "u128", 16),
    ("bit_set[0..<127]", 0, 126, "u128", 16),
    ("bit_set[0..<128]", 0, 127, "u128", 16),
    ("bit_set[5..<13]", 5, 12, "u8", 1),
    ("bit_set[1..=8]", 1, 8, "u8", 1),
    ("bit_set[0..<8; u16be]", 0, 7, "u16be", 2),
    ("bit_set[0..<8; u16le]", 0, 7, "u16le", 2),
    ("bit_set[0..<16; u32be]", 0, 15, "u32be", 4),
    ("bit_set[0..<8; i8]", 0, 7, "i8", 1),
    ("bit_set[0..<8; u128]", 0, 7, "u128", 16),
    ("bit_set[0..<33; u128]", 0, 32, "u128", 16),
    ("bit_set[0..<64; u128]", 0, 63, "u128", 16),
    ("bit_set[0..<8; u64]", 0, 7, "u64", 8),
]


def backing_bytes(backing):
    base = backing
    for pre in ("i", "u"):
        if base.startswith(pre):
            digits = "".join(c for c in base[1:] if c.isdigit())
            return int(digits) // 8
    raise ValueError(backing)


# ---------------------------------------------------------------------------
# program generator
# ---------------------------------------------------------------------------

class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.head = []       # top-level declarations
        self.setup = []      # main prologue (never minimized away)
        self.blocks = []     # self-contained `// op` blocks inside main
        self.label = 0
        self.uid = 0

    # -- helpers ------------------------------------------------------------
    def next_label(self):
        n = self.label
        self.label += 1
        return n

    def next_uid(self):
        n = self.uid
        self.uid += 1
        return n

    def emit(self, target, line=""):
        target.append(line)

    # -- element / literal choice ------------------------------------------
    def pick_elem(self, bt):
        rng = self.rng
        if rng.range(3) == 0:
            return rng.choice(bt.elems[:1] + bt.elems[-1:])
        return rng.choice(bt.elems)

    def lit(self, bt, n=None, typed=False):
        rng = self.rng
        if n is None:
            n = rng.range(5)
            if len(bt.elems) <= 3 and rng.range(4) == 0:
                n = len(bt.elems)
        elems = []
        for _ in range(n):
            e = self.pick_elem(bt)
            if e not in elems:
                elems.append(e)
        body = "{%s}" % ", ".join(elems)
        return ("%s%s" % (bt.tname, body)) if typed else body

    # -- program sections ---------------------------------------------------
    def gen_enums(self):
        rng = self.rng
        self.enums = []  # (name, [(member, value)], backing, is_dense)
        names = ["E0", "E1", "E2", "E3"]
        # 1: dense with an explicit small backing
        backing = rng.choice(["u8", "u16", "i8", "i16", "u32"])
        count = 2 + rng.range(4)
        members = [("M%d" % i, i) for i in range(count)]
        self.enums.append((names[0], members, backing, True))
        # 2: sparse with gaps and possibly negative members
        backing = rng.choice(["i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64"])
        lo = -3 if backing.startswith("i") else 0
        vals = sorted(rng.shuffle([0, 2, 5, 7, 9, 12, 20])[:2 + rng.range(3)])
        if lo < 0:
            vals = [lo] + vals
        members = [("S%d" % i, v) for i, v in enumerate(vals)]
        self.enums.append((names[1], members, backing, False))
        # 3: wide (forces a u128-backed bit_set), max value <= 127
        backing = rng.choice(["u16", "i16", "u32"])
        hi = rng.choice([100, 127, 65, 70])
        members = [("W0", 0), ("W1", rng.choice([1, 3, 8])), ("W2", hi)]
        self.enums.append((names[2], members, backing, False))
        # 4: sparse default-backed enum with a gap at 0
        members = [("X", 2), ("Y", 5)]
        self.enums.append((names[3], members, None, False))

        for name, members, backing, _ in self.enums:
            if backing:
                self.emit(self.head, "%s :: enum %s {" % (name, backing))
            else:
                self.emit(self.head, "%s :: enum {" % name)
            for m, v in members:
                self.emit(self.head, "\t%s = %d," % (m, v))
            self.emit(self.head, "}")
        self.emit(self.head)

    def enum_members(self, ename):
        for name, members, _, _ in self.enums:
            if name == ename:
                return members
        raise KeyError(ename)

    def gen_types(self):
        rng = self.rng
        types = []
        hid = 0

        # always the interesting integer edges, each with a random extra
        must = ["bit_set[0..<1]", "bit_set[0..<33]", "bit_set[0..<65]",
                "bit_set[0..<128]", "bit_set[0..<8]"]
        pool = [r for r in INT_RANGES if r[0] not in must]
        chosen = rng.shuffle(pool)[:3]
        for tname, lo, hi, backing, nb in INT_RANGES:
            if tname in must or any(c[0] == tname for c in chosen):
                elems = [str(i) for i in range(lo, hi + 1)]
                types.append(BsType(tname, "t%d" % hid, backing, nb, elems))
                hid += 1
        # enum-backed sets: one per enum (default backing when it fits 128
        # bits, plus explicit endian / signed backings on two of them)
        for name, members, _, _ in self.enums:
            good = [(m, v) for m, v in members if v >= 0]
            if not good:
                continue
            elems = [".%s" % m for m, _ in good]
            full = ["%s.%s" % (name, m) for m, _ in good]
            vals = [v for _, v in members]
            bits = max(vals) - min(vals) + 1  # the set spans min..=max member
            if bits <= 128:
                backing = next(b for n, b in ((8, "u8"), (16, "u16"), (32, "u32"),
                                             (64, "u64"), (128, "u128")) if bits <= n)
                types.append(BsType("bit_set[%s]" % name, "t%d" % hid, backing,
                                    backing_bytes(backing), elems, full, name))
                hid += 1
        # explicit backings: the bit index is the member value there (the
        # lower bound is forced to 0), so only small-valued enums qualify
        for en, bname, backing in ((self.enums[0][0], "u16be", "u16be"),
                                  (self.enums[3][0], "i16", "i16")):
            members = self.enum_members(en)
            good = [(m, v) for m, v in members if 0 <= v < backing_bytes(backing) * 8]
            types.append(BsType("bit_set[%s; %s]" % (en, bname), "t%d" % hid,
                                backing, backing_bytes(backing),
                                [".%s" % m for m, _ in good],
                                ["%s.%s" % (en, m) for m, _ in good], en))
            hid += 1
        # one array-backed (wide) set: the >16-byte representation, its
        # address-based value model and the wide complement path. Appended
        # last so the scalar-backed sites keep their indices.
        types.append(BsType("bit_set[0..<130; [3]u64]", "t%d" % hid, "[3]u64", 24,
                            [str(i) for i in range(130)]))
        hid += 1
        self.types = types

    def gen_helpers(self):
        for bt in self.types:
            self.emit(self.head, "pr_%s :: proc(l: int, v: %s) {" % (bt.hid, bt.tname))
            self.emit(self.head, '\tfmt.printf("L%03d c=%d b=", l, card(v))')
            self.emit(self.head, "\traw := transmute([%d]u8)(v)" % bt.nbytes)
            self.emit(self.head, "\tfor x in raw { fmt.printf(\"%02x\", x) }")
            self.emit(self.head, '\tfmt.printf(" %v\\n", v)')
            self.emit(self.head, "}")
        # conversion round-trip helper: set -> backing -> u8..u128 -> set.
        # Array-backed sets are skipped: their backing is not one integer.
        for bt in self.types:
            if bt.backing.startswith("["):
                continue
            self.emit(self.head, "cv_%s :: proc(l: int, v: %s) {" % (bt.hid, bt.tname))
            self.emit(self.head, "\tw := transmute(%s)v" % bt.backing)
            self.emit(self.head, "\tx8 := u8(w)")
            self.emit(self.head, "\tx16 := u16(w)")
            self.emit(self.head, "\tx32 := u32(w)")
            self.emit(self.head, "\tx64 := u64(w)")
            self.emit(self.head, "\tx128 := u128(w)")
            self.emit(self.head, '\tfmt.printf("L%03d %x %x %x %x %x\\n", l, x8, x16, x32, x64, x128)')
            self.emit(self.head, "\tr8 := transmute(%s)(%s(x8))" % (bt.tname, bt.backing))
            self.emit(self.head, "\tr16 := transmute(%s)(%s(x16))" % (bt.tname, bt.backing))
            self.emit(self.head, "\tr32 := transmute(%s)(%s(x32))" % (bt.tname, bt.backing))
            self.emit(self.head, "\tr64 := transmute(%s)(%s(x64))" % (bt.tname, bt.backing))
            self.emit(self.head, "\tr128 := transmute(%s)(%s(x128))" % (bt.tname, bt.backing))
            self.emit(self.head, '\tfmt.printf("L%03d %v %v %v %v %v\\n", l, r8 == v, r16 == v, r32 == v, r64 == v, r128 == v)')
            self.emit(self.head, "}")
        self.emit(self.head)

    def gen_structs(self):
        self.emit(self.head, "S :: struct {")
        for i, bt in enumerate(self.types):
            self.emit(self.head, "\tf%d: %s," % (i, bt.tname))
        self.emit(self.head, "\tn: int,")
        self.emit(self.head, "}")
        self.emit(self.head)
        self.emit(self.head, "Ssoa :: struct {")
        self.emit(self.head, "\ta: %s," % self.types[0].tname)
        self.emit(self.head, "\tb: %s," % self.types[2].tname)
        self.emit(self.head, "\tn: int,")
        self.emit(self.head, "}")
        self.emit(self.head)
        # by-value struct helper and a pointer helper
        self.emit(self.head, "hs :: proc(s0: S) -> S {")
        self.emit(self.head, "\ts := s0")
        self.emit(self.head, "\ts.f0 |= %s" % self.lit(self.types[0], 2, typed=True))
        self.emit(self.head, "\ts.n += card(s.f1)")
        self.emit(self.head, "\treturn s")
        self.emit(self.head, "}")
        self.emit(self.head, "hp :: proc(p: ^%s) { p^ = ~p^ }" % self.types[1].tname)
        self.emit(self.head)

    def gen_globals(self):
        rng = self.rng
        bt = self.types[0]
        self.emit(self.head, "GK0 :: %s" % self.lit(bt, 2, typed=True))
        self.emit(self.head, "GK1 :: ~GK0")
        self.emit(self.head, "GK2 :: GK0 | %s" % self.lit(bt, 2, typed=True))
        bt = self.types[3]
        self.emit(self.head, "GK3 :: %s" % self.lit(bt, 2, typed=True))
        self.emit(self.head, "GK4 :: GK3 &~ %s" % self.lit(bt, 1, typed=True))
        self.emit(self.head, "GK5 :: GK3 ~ %s" % self.lit(bt, 2, typed=True))
        self.emit(self.head)
        self.distinct_name = "DF"
        self.union_name = "U"
        self.emit(self.head, "DF :: distinct %s" % self.types[0].tname)
        self.emit(self.head, "U :: union { %s, %s, int }" % (
            self.types[0].tname, self.types[2].tname))
        self.emit(self.head)

    def gen_setup(self):
        rng = self.rng
        s = self.setup
        nt = len(self.types)
        # two map-key sites, biased to a wide and an enum-backed set
        wide = [k for k in range(nt) if 8 <= self.types[k].nbytes <= 16]
        enum_sites = [k for k in range(nt) if self.types[k].enum_name]
        picks = []
        if wide:
            picks.append(rng.choice(wide))
        if enum_sites:
            k = rng.choice(enum_sites)
            if k not in picks:
                picks.append(k)
        while len(picks) < 2:
            k = rng.range(nt)
            if k not in picks:
                picks.append(k)
        self.map_sites = picks
        self.emit(s, "\t// setup")
        for i, bt in enumerate(self.types):
            self.emit(s, "\tv%d: %s = %s" % (i, bt.tname, self.lit(bt)))
            self.emit(s, "\tw%d: %s = %s" % (i, bt.tname, self.lit(bt)))
            self.emit(s, "\tarr%d: [4]%s = {%s}" % (
                i, bt.tname, ", ".join(self.lit(bt) for _ in range(4))))
            self.emit(s, "\tsl%d := arr%d[:]" % (i, i))
            self.emit(s, "\tptr%d := &arr%d[2]" % (i, i))
            self.emit(s, "\tfmt.printf(\"T%d size=%%d\\n\", size_of(%s))" % (i, bt.tname))
        self.emit(s, "\tst: S")
        self.emit(s, "\tsoa: #soa[3]Ssoa")
        for i in self.map_sites:
            self.emit(s, "\tm%d := map[%s]int{}" % (i, self.types[i].tname))
        self.emit(s)

    def pr_line(self, bt, expr, label=None):
        return "\tpr_%s(%d, %s)" % (bt.hid, self.next_label() if label is None else label, expr)

    def block(self, lines):
        self.blocks.append(["// op", "{"] + ["\t" + l if not l.startswith("\t") else l for l in lines] + ["}"])

    # -- operation blocks ---------------------------------------------------
    def op_algebra(self, bt, i):
        rng = self.rng
        op = rng.choice(["|", "&", "&~", "+", "-", "~"])
        self.block([
            "\tx := v%d %s w%d" % (i, op, i),
            self.pr_line(bt, "x"),
            self.pr_line(bt, "w%d %s v%d" % (i, op, i)),
        ])

    def op_complement(self, bt, i):
        self.block([
            self.pr_line(bt, "~v%d" % i),
            self.pr_line(bt, "~w%d" % i),
            self.pr_line(bt, "~~v%d" % i),
        ])

    def op_compound(self, bt, i):
        rng = self.rng
        op = rng.choice(["|=", "&=", "&~=", "+=", "-=", "~="])
        e1 = self.pick_elem(bt)
        e2 = self.pick_elem(bt)
        self.block([
            "\tx := v%d" % i,
            "\tx %s w%d" % (op, i),
            "\tx |= {%s}" % e1,
            "\tx &~= {%s}" % e2,
            "\tx -= {%s}" % e1,
            "\tx += {%s}" % e2,
            self.pr_line(bt, "x"),
        ])

    def op_membership(self, bt, i):
        e1 = self.pick_elem(bt)
        e2 = self.pick_elem(bt)
        f1 = bt.full[bt.elems.index(e1)]
        f2 = bt.full[bt.elems.index(e2)]
        self.block([
            '\tfmt.printf("L%03d %%v %%v %%v %%v\\n", %s in v%d, %s not_in v%d, %s in ~v%d, %s in %s{})' % (
                self.next_label(), f1, i, f2, i, f1, i, f1, bt.tname),
        ])

    def op_compare(self, bt, i):
        self.block([
            f'\tfmt.printf("L{self.next_label():03d} %v %v %v %v %v %v\\n", '
            f'v{i} == w{i}, v{i} <= (v{i} | w{i}), v{i} < (v{i} | w{i}), '
            f'(v{i} & w{i}) <= w{i}, v{i} >= w{i}, v{i} > w{i})',
        ])

    def card_label(self, bt):
        """Cardinality lines of endian-backed sets get an `LC` label: the
        reference reports those counts byte-swapped (a documented oracle
        quirk), so the harness drops `LC` lines when classifying against it."""
        label = self.next_label()
        if bt.backing.endswith(("be", "le")):
            return "LC%03d" % label
        return "L%03d" % label

    def op_card(self, bt, i):
        self.block([
            '\tfmt.printf("%s %%d %%d %%d\\n", card(v%d), card(~v%d), card(%s{}))' % (
                self.card_label(bt), i, i, bt.tname),
        ])

    def op_convert(self, bt, i):
        self.block([
            "\tcv_%s(%d, v%d)" % (bt.hid, self.next_label(), i),
            "\tcv_%s(%d, ~w%d)" % (bt.hid, self.next_label(), i),
        ])

    def op_slice_ptr(self, bt, i):
        rng = self.rng
        e = self.pick_elem(bt)
        self.block([
            "\tsl%d[1] = v%d" % (i, i),
            self.pr_line(bt, "sl%d[1]" % i),
            self.pr_line(bt, "arr%d[1]" % i),
            "\tptr%d^ = ptr%d^ ~ {%s}" % (i, i, e),
            self.pr_line(bt, "ptr%d^" % i),
            "\thp(&arr1[0])",
            self.pr_line(self.types[1], "arr1[0]"),
        ])

    def op_struct(self, bt, i):
        self.block([
            "\tst.f%d = v%d" % (i, i),
            "\tst.f%d |= w%d" % (i, i),
            self.pr_line(bt, "st.f%d" % i),
            "\tst = hs(st)",
            self.pr_line(bt, "st.f%d" % i),
            '\tfmt.printf("L%03d %%d\\n", st.n)' % (self.next_label(),),
        ])

    def op_map(self, bt, i):
        e = self.pick_elem(bt)
        self.block([
            "\tm%d[v%d] = 7" % (i, i),
            "\tm%d[w%d] += 1" % (i, i),
            "\ty, ok := m%d[v%d]" % (i, i),
            '\tfmt.printf("L%03d %%d %%v %%d\\n", y, ok, len(m%d))' % (
                self.next_label(), i),
            "\tdk, dv := delete_key(&m%d, v%d)" % (i, i),
            '\tfmt.printf("L%03d %%v %%d %%d\\n", dk == v%d, dv, len(m%d))' % (
                self.next_label(), i, i),
            self.pr_line(bt, "{%s}" % e),
        ])

    def op_enum_array(self, bt, i):
        en = bt.enum_name
        members = self.enum_members(en)
        good = [(m, v) for m, v in members if v >= 0]
        dense = all(v == k for k, (_, v) in enumerate(members))
        m0 = good[0][0]
        m1 = good[-1][0]
        if dense:
            self.block([
                "\tea: [%s]%s" % (en, bt.tname),
                "\tea[.%s] = v%d" % (m0, i),
                "\tea[.%s] |= w%d" % (m1, i),
                self.pr_line(bt, "ea[.%s]" % m0),
                self.pr_line(bt, "ea[.%s]" % m1),
                '\tfmt.printf("L%03d %%d\\n", len(ea))' % (self.next_label(),),
            ])
        else:
            self.block([
                "\tea: #sparse[%s]int" % en,
                "\tea[.%s] = card(v%d)" % (m0, i),
                "\tea[.%s] += 3" % m1,
                '\tfmt.printf("%s %%d %%d\\n", ea[.%s], ea[.%s])' % (
                    self.card_label(bt), m0, m1),
            ])

    def op_enum_value(self, bt, i):
        en = bt.enum_name
        members = self.enum_members(en)
        m, v = self.rng.choice(members)
        m2, v2 = self.rng.choice(members)
        self.block([
            '\tfmt.printf("L%03d %%v %%d %%v\\n", %s.%s, int(%s.%s), %s.%s in v%d)' % (
                self.next_label(), en, m, en, m, en, m2, i),
            '\tfmt.printf("L%03d %%v\\n", %s.%s == %s.%s)' % (
                self.next_label(), en, m, en, m),
            '\tfmt.printf("L%03d %%d\\n", int(%s.%s))' % (
                self.next_label(), en, m),
        ])

    def op_iterate(self, bt, i):
        self.block([
            "\tn := 0",
            "\tsum := 0",
            "\tfor e in v%d {" % i,
            "\t\tn += 1",
            "\t\tsum += int(e)",
            "\t}",
            '\tfmt.printf("L%03d %%d %%d\\n", n, sum)' % (self.next_label(),),
        ])

    def op_any(self, bt, i):
        self.block([
            "\tav: any = v%d" % i,
            '\tfmt.printf("L%03d %%v\\n", av)' % (self.next_label(),),
            "\tif x, ok := av.(%s); ok {" % bt.tname,
            "\t\tpr_%s(%d, x)" % (bt.hid, self.next_label()),
            "\t}",
            "\tswitch x in av {",
            "\tcase %s:" % bt.tname,
            '\t\tfmt.printf("L%03d %%v\\n", x == v%d)' % (self.next_label(), i),
            "\tcase:",
            '\t\tfmt.printf("L%03d other\\n")' % (self.next_label(),),
            "\t}",
        ])

    def op_distinct(self):
        bt = self.types[0]
        dn = self.distinct_name
        self.block([
            "\td: %s = {0}" % dn,
            "\td |= %s{0}" % dn,
            "\td &~= %s{}" % dn,
            "\tbase := %s(d)" % bt.tname,
            self.pr_line(bt, "base"),
            "\tmd := map[%s]int{}" % dn,
            "\tmd[d] = card(base)",
            '\tfmt.printf("L%03d %%d %%v\\n", md[d], d == %s{0})' % (
                self.next_label(), dn),
        ])

    def op_union(self):
        t0, t2 = self.types[0], self.types[2]
        un = self.union_name
        self.block([
            "\tu: %s" % un,
            "\tu = v0",
            "\tif x, ok := u.(%s); ok { pr_%s(%d, x) }" % (t0.tname, t0.hid, self.next_label()),
            "\tu = v2",
            "\t#partial switch x in u {",
            "\tcase %s:" % t2.tname,
            "\t\tpr_%s(%d, x)" % (t2.hid, self.next_label()),
            "\tcase int:",
            '\t\tfmt.printf("L%03d %%d\\n", x)' % (self.next_label(),),
            "\tcase:",
            '\t\tfmt.printf("L%03d other\\n")' % (self.next_label(),),
            "\t}",
        ])

    def op_const(self, bt, i):
        rng = self.rng
        lits = [self.lit(bt, 1 + rng.range(3), typed=True) for _ in range(4)]
        e1 = self.pick_elem(bt)
        f1 = bt.full[bt.elems.index(e1)]
        lab = [self.next_label() for _ in range(12)]
        self.block([
            "{",
            "\tK0 :: %s | %s" % (lits[0], lits[1]),
            "\tK1 :: ~K0",
            "\tK2 :: K0 &~ %s" % lits[2],
            "\tK3 :: K1 ~ K0",
            "\tK4 :: K0 - %s + %s" % (lits[2], lits[3]),
            "\tK7 :: K0 & K1 & %s" % lits[3],
            "\tK5 :: transmute(%s)K2" % bt.backing,
            "\tK6 :: transmute(%s)(K5)" % bt.tname,
            "\tpr_%s(%d, K0)" % (bt.hid, lab[0]),
            "\tpr_%s(%d, K1)" % (bt.hid, lab[1]),
            "\tpr_%s(%d, K2)" % (bt.hid, lab[2]),
            "\tpr_%s(%d, K3)" % (bt.hid, lab[3]),
            "\tpr_%s(%d, K4)" % (bt.hid, lab[4]),
            "\tpr_%s(%d, K7)" % (bt.hid, lab[9]),
            "\tkw := K5",
            '\tfmt.printf("L%03d %%x\\n", u128(kw))' % (lab[5],),
            '\tfmt.printf("L%03d %%v %%v %%v\\n", K0 <= K1, K1 == ~K0, %s in K0)' % (
                lab[6], f1),
            "\trt := %s" % lits[0],
            "\trt |= %s" % lits[1],
            "\tpr_%s(%d, rt)" % (bt.hid, lab[7]),
            '\tfmt.printf("L%03d %%v %%v\\n", rt == K0, K6 == %s)' % (
                lab[8], lits[3]),
            "}",
        ])

    def op_soa(self):
        t0, t2 = self.types[0], self.types[2]
        e = self.pick_elem(t0)
        self.block([
            "\tsoa[1].a = v0",
            "\tsoa[1].b = v2",
            "\tsoa[2].a |= {%s}" % e,
            "\tsoa[1].n += card(soa[2].a)",
            self.pr_line(t0, "soa[1].a"),
            "\tsp := &soa[1].a",
            "\tsp^ = sp^ - v0",
            self.pr_line(t0, "soa[1].a"),
            self.pr_line(t2, "soa[1].b"),
            '\tfmt.printf("L%03d %%d\\n", soa[1].n)' % (self.next_label(),),
        ])

    # -- assembly -----------------------------------------------------------
    def gen(self):
        rng = self.rng
        self.emit(self.head, "// generated by tools/bitset_diff_gen.py --seed %d" % self.seed)
        self.emit(self.head, "#+feature dynamic-literals")
        self.emit(self.head, "package main")
        self.emit(self.head)
        self.emit(self.head, 'import "core:fmt"')
        self.emit(self.head)
        self.gen_enums()
        self.gen_types()
        self.gen_helpers()
        self.gen_structs()
        self.gen_globals()
        self.gen_setup()

        nt = len(self.types)
        # every type gets the core shapes; extras are spread around
        for i, bt in enumerate(self.types):
            self.op_algebra(bt, i)
            self.op_complement(bt, i)
            self.op_compound(bt, i)
            self.op_membership(bt, i)
            self.op_compare(bt, i)
            self.op_card(bt, i)
            self.op_slice_ptr(bt, i)
            self.op_struct(bt, i)
            if bt.enum_name:
                self.op_enum_value(bt, i)
                self.op_enum_array(bt, i)
            if i in self.map_sites:
                self.op_map(bt, i)
            if i < 4:
                self.op_const(bt, i)
            if rng.range(3) == 0 and not bt.backing.startswith("["):
                self.op_convert(bt, i)
        self.op_soa()
        iter_sites = [k for k in range(nt)
                      if not self.types[k].backing.endswith("be")
                      and not self.types[k].backing.startswith("[")]
        if iter_sites:
            k = rng.choice(iter_sites)
            self.op_iterate(self.types[k], k)
        k = rng.choice(iter_sites) if iter_sites else 0
        self.op_any(self.types[k], k)
        self.op_distinct()
        self.op_union()
        rng.shuffle(self.blocks)

        out = list(self.head)
        out.append("main :: proc() {")
        out.extend(self.setup)
        for l in ("GK0", "GK1", "GK2", "GK3", "GK4", "GK5"):
            bt = self.types[0] if l in ("GK0", "GK1", "GK2") else self.types[3]
            out.append("\t" + self.pr_line(bt, l))
        for block in self.blocks:
            out.extend(block)
        out.append("}")
        out.append("")
        return "\n".join(out)


def gen_program(seed):
    return Gen(seed).gen()


# ---------------------------------------------------------------------------
# differential harness
# ---------------------------------------------------------------------------

def strip_card(text):
    """Normalize what the reference reports differently: the `c=<n>` field and
    `LC` lines are cardinalities, and card is byte-swapped there for
    endian-backed bit sets (docs/bitset_diff.md)."""
    import re
    out = []
    for line in re.sub(r"(L\d+) c=\d+", r"\1 c=*", text).splitlines():
        if re.match(r"^LC\d+ ", line):
            continue
        out.append(line)
    return out


def build_and_run_cmd(compiler, src, out, backend, env, build_timeout, run_timeout, oracle=False):
    if oracle:
        cmd = [compiler, "build", src, "-file", "-out:" + out]
    else:
        cmd = [compiler, "build", src, "-o", out, "-no-cache"]
        if backend != "direct":
            cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    return run_cmd([out], run_timeout, env)


def one_seed(seed, opts, workdir):
    src = os.path.join(workdir, "seed_%d.odin" % seed)
    with open(src, "w") as f:
        f.write(gen_program(seed))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    res = {}
    for backend in ("direct", "ssa"):
        out = os.path.join(workdir, "seed_%d_%s" % (seed, backend))
        res[backend] = build_and_run_cmd(opts.odinc, src, out, backend, env,
                                        opts.build_timeout, opts.run_timeout)
    d, s = res["direct"], res["ssa"]
    same = d[0] == s[0] and (d[0] != 0 or d[1] == s[1])
    detail = None
    if not same:
        detail = {"direct": d, "ssa": s}
    if d[0] == "build-fail" and s[0] == "build-fail":
        return (seed, {"invalid": True}, res)
    if d[0] == "timeout" and s[0] == "timeout":
        return (seed, {"timeout": True}, res)
    if opts.oracle and (detail is not None or opts.oracle_always):
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        o = build_and_run_cmd(opts.oracle, src, oout, None, env,
                              opts.build_timeout, opts.run_timeout, oracle=True)
        if detail is None:
            # both backends agree; only report when they disagree with the oracle
            if o[0] == 0 and d[0] == 0:
                diff = first_diff_entries(strip_card(d[1]), strip_card(o[1]))
                if diff is None and d[0] == o[0]:
                    return (seed, None, res)
            elif o[0] == d[0] and d[0] != 0:
                return (seed, None, res)
            detail = {"direct": d, "ssa": s, "oracle": o}
        else:
            detail["oracle"] = o
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="bitset_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    invalid = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, res = fut.result()
            done += 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            if detail.get("invalid"):
                invalid += 1
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, res["direct"][2][-800:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  both backends timed out" % seed)
                continue
            print("seed %d: DIVERGE" % seed)
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d diverged (%d invalid) (work dir %s)" % (
        done, opts.sweep, done - bad, bad - invalid, invalid, keep))
    return 1 if bad else 0


def report_divergence(seed, detail, res, keep):
    d, s = res["direct"], res["ssa"]
    if d[0] != s[0]:
        print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
    else:
        diff = first_diff_entries(d[1].splitlines(), s[1].splitlines())
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    ssa:    %s" % diff)
        else:
            print("  stderr differs: direct=%r ssa=%r" % (d[2][-300:], s[2][-300:]))
    o = detail.get("oracle")
    if o is not None:
        if o[0] != 0:
            print("  oracle: exit %r: %r" % (o[0], o[2][-300:]))
        for name, out in (("direct", d), ("ssa", s)):
            if o[0] == 0 and out[0] == 0:
                do = first_diff_entries(strip_card(out[1]), strip_card(o[1]))
                if do is None:
                    print("  oracle: %s matches the oracle (card ignored)" % name)
                else:
                    print("  oracle: %s differs at line %d:\n    %s: %s\n    oracle: %s" % (
                        name, do[0], name, do[1], do[2]))
            else:
                print("  oracle: %s (exit %r)" % (name, o[0]))
    path = os.path.join(keep, "seed_%d.odin" % seed)
    for name, out in (("direct", d), ("ssa", s), ("oracle", o)):
        if out is not None:
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                f.write(out[1])
    print("  program kept at %s" % path)


# ---------------------------------------------------------------------------
# minimization
# ---------------------------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l == "// op"]
    workdir = tempfile.mkdtemp(prefix="bitset_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def diverges(src_text):
        path = os.path.join(workdir, "min.odin")
        with open(path, "w") as f:
            f.write(src_text)
        res = {}
        for backend in ("direct", "ssa"):
            out = os.path.join(workdir, "min_" + backend)
            res[backend] = build_and_run_cmd(opts.odinc, path, out, backend, env,
                                            opts.build_timeout, opts.run_timeout)
        d, s = res["direct"], res["ssa"]
        if d[0] == "build-fail" or s[0] == "build-fail":
            return False
        return d[0] != s[0] or (d[0] == 0 and d[1] != s[1])

    if not diverges(text):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1

    if starts:
        blocks = []
        for i, st in enumerate(starts):
            end = starts[i + 1] if i + 1 < len(starts) else len(lines)
            blocks.append((st, end))
        prefix = lines[:blocks[0][0]]
        tail = lines[blocks[-1][1]:]

        def rebuild(bs):
            body = []
            for (a, b) in bs:
                body.extend(lines[a:b])
            return "\n".join(prefix + body + tail)

        chunk = max(1, len(blocks) // 2)
        while chunk >= 1:
            i = 0
            removed = False
            while i < len(blocks):
                trial = blocks[:i] + blocks[i + chunk:]
                if trial != blocks and diverges(rebuild(trial)):
                    blocks = trial
                    removed = True
                else:
                    i += chunk
            if not removed:
                chunk //= 2
        final = rebuild(blocks)
    else:
        chunk = max(1, len(lines) // 2)
        while chunk >= 1:
            i = 0
            removed = False
            while i < len(lines):
                trial = lines[:i] + lines[i + chunk:]
                if diverges("\n".join(trial)):
                    lines = trial
                    removed = True
                else:
                    i += chunk
            if not removed:
                chunk //= 2
        final = "\n".join(lines)

    out = opts.out or (opts.minimize + ".min.odin")
    with open(out, "w") as f:
        f.write(final)
    print("minimized program written to %s (%d lines)" % (out, final.count("\n") + 1))
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, help="print the program for this seed")
    ap.add_argument("--out", help="write the generated program here instead of stdout")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=20, help="number of seeds to sweep (default 20)")
    ap.add_argument("--minimize", help="ddmin a diverging program file")
    ap.add_argument("--odinc", default=os.path.join(
        os.path.dirname(HERE), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary used to classify divergences")
    ap.add_argument("--oracle-always", action="store_true",
                    help="also build the oracle when the two odinc backends agree")
    ap.add_argument("--keep", help="directory for generated programs of a sweep")
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--build-timeout", type=float, default=120)
    ap.add_argument("--run-timeout", type=float, default=30)
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)
    if opts.minimize:
        return minimize(opts)
    if opts.sweep is not None:
        return sweep(opts)
    seed = opts.seed if opts.seed is not None else 0
    prog = gen_program(seed)
    if opts.out:
        with open(opts.out, "w") as f:
            f.write(prog)
    else:
        sys.stdout.write(prog)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
