#!/usr/bin/env python3
"""Deterministic map-operation differential generator for the odinc backends.

Emits small, valid Odin programs that run long operation sequences over maps:
insert/update, lookup with and without comma-ok, delete_key (tombstone reuse),
clear, reserve, len/cap checks, growth rehashes (bulk insert), nested maps,
maps passed by value and by pointer, struct-held maps and iteration that only
computes order-independent digests (sum/xor of per-entry hashes, sorted key
hashes, per-key lookups over a key pool).

Key types: int, u64, string, small structs (8, 12 and 3 bytes - the last
two make the runtime's packed cells carry padding), a distinct type and a
same-size union.  Value types: int, 16- and 24-byte structs, a string, a
slice, a zero-sized struct and u128.

Iteration order of Odin maps is unspecified (the hash seed derives from the
allocation address), so every printed number is order independent: the batch
line carries len/cap plus a sum/xor digest over the entries, and all lookup,
delete and iteration observations are folded into one `obs` word per batch.

The program for a seed is fully deterministic (a local splitmix64 PRNG; no
dependence on Python's random module), so a failed sweep can be re-run with
just its seed.

usage:
  tools/map_diff_gen.py --seed 12                # print the program
  tools/map_diff_gen.py --sweep 0 --count 500     # direct vs SSA differential
  tools/map_diff_gen.py --minimize prog.odin      # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code; with --oracle the official compiler builds the program too, so every
seed is classified against the reference.  Pass --odin-root (or export
ODIN_ROOT) so the generated programs can import core:fmt.
"""

import argparse
import concurrent.futures
import os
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


# -- type categories --------------------------------------------------------
#
# Every category is a (name, Odin type, key/value constructor body) triple.
# The constructors become `key_<name> :: proc(i: int) -> <type>` /
# `val_<name> :: proc(i: int) -> <type>` so ops can mint values from an index,
# and the hash expression is what a digest folds for one key/value variable.

KEY_CATS = {
    "int":  ("int",    "return i * 37 - 11"),
    "u64":  ("u64",    "return u64(i) * 0x9e3779b97f4a7c15"),
    "str":  ("string", "return kstrs[i % len(kstrs)]"),
    "st":   ("MK_S",   "return MK_S{a = u32(i), b = u32(i * 3 + 1)}"),
    "dist": ("MK_D",   "return MK_D(i * 7 + 2)"),
    # Every union member is 8 bytes and the union is filled through a zeroed
    # variable: the map hashes the raw key bytes, so a partially written
    # payload would hash uninitialized padding (nondeterministic even within
    # one binary).
    "uni":  ("MK_U",   "u: MK_U\n\tif i % 3 == 0 {\n\t\tu = u64(i) * 0x100000001\n\t} else {\n\t\tu = MK_S{a = u32(i), b = u32(i * 5 + 1)}\n\t}\n\treturn u"),
    "pad":  ("MK_P",   "return MK_P{a = u32(i), b = u32(i * 3 + 1), c = u32(i * 7 + 2)}"),
    "pad3": ("MK_3",   "return MK_3{a = u8(i), b = u8(i * 3 + 1), c = u8(i * 7 + 2)}"),
}

KEY_ZERO = {
    "int":  "0",
    "u64":  "0",
    "str":  '""',
    "st":   "MK_S{}",
    "dist": "MK_D(0)",
    "uni":  "MK_U{}",
    "pad":  "MK_P{}",
    "pad3": "MK_3{}",
}

KEY_HASH = {
    "int":  lambda k: "dh_u64(u64(%s))" % k,
    "u64":  lambda k: "dh_u64(%s)" % k,
    "str":  lambda k: "dh_str(%s)" % k,
    "st":   lambda k: "dh_u64(u64(%s.a)) ~ dh_u64(u64(%s.b))" % (k, k),
    "dist": lambda k: "dh_u64(u64(%s))" % k,
    "uni":  lambda k: "dh_ku(%s)" % k,
    "pad":  lambda k: "dh_u64(u64(%s.a)) ~ dh_u64(u64(%s.b)) ~ dh_u64(u64(%s.c))" % (k, k, k),
    "pad3": lambda k: "dh_u64(u64(%s.a)) ~ dh_u64(u64(%s.b)) ~ dh_u64(u64(%s.c))" % (k, k, k),
}

VAL_CATS = {
    "int": ("int",    "return i * 13 - 5"),
    "st":  ("MV_S",   "return MV_S{x = i64(i) * -3, y = u16(i), z = u16(i * 7)}"),
    "str": ("string", "return vstrs[i % len(vstrs)]"),
    "sl":  ("[]int",  "return vsl[i % len(vsl)]"),
    "pad": ("MV_P",   "return MV_P{a = i64(i) * -5, b = i64(i) * 11, c = i64(i) + 7}"),
    "unit": ("struct {}", "return struct{}{}"),
    "u128": ("u128",  "return u128(i) * 0x10000000100000001"),
}

VAL_HASH = {
    "int": lambda v: "dh_u64(u64(%s))" % v,
    "st":  lambda v: "dh_vs(%s)" % v,
    "str": lambda v: "dh_str(%s)" % v,
    "sl":  lambda v: "dh_sl(%s)" % v,
    "pad": lambda v: "dh_u64(u64(%s.a)) ~ dh_u64(u64(%s.b)) ~ dh_u64(u64(%s.c))" % (v, v, v),
    "unit": lambda v: "0",
    "u128": lambda v: "u64(%s) ~ (u64(%s >> 64) << 1)" % (v, v),
}

KPOOL = 20      # per-map key pool used by pool lookups
STR_KEYS = 320  # kstrs entries (bulk inserts go up to 300)
STR_VALS = 64


class MapObj:
    """One map variable of the generated program."""

    def __init__(self, gen, name, kc, vc=None, nested=False):
        self.gen = gen
        self.name = name
        self.kc = kc
        self.vc = vc
        self.nested = nested
        self.kpool = "kpool_" + name
        self.dig = "dig_" + name

    @property
    def typ(self):
        if self.nested:
            return "map[%s]map[int]int" % KEY_CATS[self.kc][0]
        return "map[%s]%s" % (KEY_CATS[self.kc][0], VAL_CATS[self.vc][0])

    def khash(self, k):
        return KEY_HASH[self.kc](k)

    def vhash(self, v):
        if self.nested:
            return "dh_mii(%s)" % v
        return VAL_HASH[self.vc](v)

    def key(self, i):
        return "key_%s(%s)" % (self.kc, i)

    def val(self, i):
        if self.nested:
            return "map[int]int{%s %% 7 = %s * 3 + 1}" % (i, i)
        return "val_%s(%s)" % (self.vc, i)


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.lines = []
        self.tmp = 0
        self.used_keys = []
        self.used_vals = []
        self.maps = []

    # -- emission helpers ---------------------------------------------------
    def add(self, line=""):
        self.lines.append(line)

    def next_tmp(self):
        n = self.tmp
        self.tmp += 1
        return "t%d" % n

    def use_key(self, cat):
        if cat not in self.used_keys:
            self.used_keys.append(cat)

    def use_val(self, cat):
        if cat not in self.used_vals:
            self.used_vals.append(cat)

    # -- program ------------------------------------------------------------
    def gen(self):
        rng = self.rng
        self.add("// generated by tools/map_diff_gen.py --seed %d" % self.seed)
        self.add("#+feature dynamic-literals")
        self.add("package main")
        self.add("")
        self.add('import "core:fmt"')
        self.add("")
        self.emit_prelude()
        self.emit_globals()

        # three maps: two flat ones with random key/value categories and one
        # map of maps.
        kc1 = rng.choice(list(KEY_CATS))
        vc1 = rng.choice(list(VAL_CATS))
        kc2 = rng.choice(list(KEY_CATS))
        vc2 = rng.choice(list(VAL_CATS))
        kc3 = rng.choice(list(KEY_CATS))
        m1 = MapObj(self, "m1", kc1, vc1)
        m2 = MapObj(self, "m2", kc2, vc2)
        mm = MapObj(self, "mm", kc3, nested=True)
        self.maps = [m1, m2, mm]
        for mo in self.maps:
            if mo.nested:
                self.use_key(mo.kc)
            else:
                self.use_key(mo.kc)
                self.use_val(mo.vc)

        self.emit_key_val_procs()
        for mo in self.maps:
            self.emit_map_procs(mo)
        for mo in self.maps:
            self.add("H_%s :: struct { m: %s, tag: int }" % (mo.name, mo.typ))

        self.add("main :: proc() {")
        self.emit_main_setup()
        nbatches = 7 + rng.range(5)
        for b in range(nbatches):
            self.emit_batch(b)
        self.emit_final()
        self.add("}")
        return "\n".join(self.lines) + "\n"

    def emit_prelude(self):
        self.add("MK_S :: struct { a: u32, b: u32 }")
        self.add("MV_S :: struct { x: i64, y: u16, z: u16 }")
        self.add("MK_D :: distinct u64")
        self.add("MK_P :: struct { a: u32, b: u32, c: u32 }")
        self.add("MV_P :: struct { a: i64, b: i64, c: i64 }")
        self.add("MK_3 :: struct { a: u8, b: u8, c: u8 }")
        self.add("MK_U :: union { u64, MK_S }")
        self.add("")
        self.add("dh_u64 :: proc(x: u64) -> u64 { return x * 0x9e3779b97f4a7c15 ~ (x >> 29) }")
        self.add("dh_str :: proc(s: string) -> u64 {")
        self.add("\th := u64(0xcbf29ce484222325)")
        self.add("\tfor c in s { h = (h ~ u64(c)) * 0x100000001b3 }")
        self.add("\treturn h")
        self.add("}")
        self.add("dh_ku :: proc(k: MK_U) -> u64 {")
        self.add("\tswitch v in k {")
        self.add("\tcase u64: return dh_u64(v)")
        self.add("\tcase MK_S: return dh_u64(u64(v.a)) ~ dh_u64(u64(v.b))")
        self.add("\tcase: return 0")
        self.add("\t}")
        self.add("}")
        self.add("dh_vs :: proc(v: MV_S) -> u64 {")
        self.add("\treturn dh_u64(u64(v.x)) ~ dh_u64(u64(v.y)) ~ dh_u64(u64(v.z))")
        self.add("}")
        self.add("dh_sl :: proc(v: []int) -> u64 {")
        self.add("\th := u64(0)")
        self.add("\tfor e in v { h = h ~ dh_u64(u64(e)) }")
        self.add("\treturn h")
        self.add("}")
        self.add("dh_mii :: proc(m: map[int]int) -> u64 {")
        self.add("\ts, x: u64")
        self.add("\tfor k, v in m {")
        self.add("\t\th := dh_u64(u64(k)) ~ dh_u64(u64(v))")
        self.add("\t\ts += h")
        self.add("\t\tx ~= h")
        self.add("\t}")
        self.add("\treturn s ~ (x << 32)")
        self.add("}")
        self.add("")

    def emit_key_val_procs(self):
        for cat in self.used_keys:
            typ, body = KEY_CATS[cat]
            self.add("key_%s :: proc(i: int) -> %s {" % (cat, typ))
            for line in body.split("\n"):
                self.add("\t" + line)
            self.add("}")
        for cat in self.used_vals:
            typ, body = VAL_CATS[cat]
            self.add("val_%s :: proc(i: int) -> %s {" % (cat, typ))
            for line in body.split("\n"):
                self.add("\t" + line)
            self.add("}")
        if self.used_keys or self.used_vals:
            self.add("")

    def emit_map_procs(self, mo):
        # order-independent digest over all entries
        self.add("%s :: proc(m: %s) -> u64 {" % (mo.dig, mo.typ))
        self.add("\ts, x: u64")
        if mo.nested:
            self.add("\tfor k, inner in m {")
            self.add("\t\tih: u64")
            self.add("\t\tfor ik, iv in inner {")
            self.add("\t\t\tih += dh_u64(u64(ik)) ~ dh_u64(u64(iv))")
            self.add("\t\t}")
            self.add("\t\th := %s ~ ih ~ dh_u64(u64(len(inner)))" % mo.khash("k"))
        else:
            self.add("\tfor k, v in m {")
            self.add("\t\th := %s ~ %s" % (mo.khash("k"), mo.vhash("v")))
        self.add("\t\ts += h")
        self.add("\t\tx ~= h")
        self.add("\t}")
        self.add("\treturn s ~ (x << 32)")
        self.add("}")
        # by-value helper: digests through a copied header, reads only
        self.add("byval_%s :: proc(m: %s) -> u64 {" % (mo.name, mo.typ))
        self.add("\th := dh_u64(u64(len(m))) ~ dh_u64(u64(cap(m)))")
        if mo.nested:
            self.add("\tfor k, inner in m { h ~= %s ~ dh_mii(inner) }" % mo.khash("k"))
            self.add("\tif inner, ok := m[%s]; ok {" % mo.key(3))
            self.add("\t\th ~= dh_mii(inner)")
            self.add("\t} else {")
            self.add("\t\th ~= 0x52")
            self.add("\t}")
        else:
            self.add("\tfor k, v in m { h ~= %s ~ %s }" % (mo.khash("k"), mo.vhash("v")))
            self.add("\tif v, ok := m[%s]; ok {" % mo.key(3))
            self.add("\t\th ~= %s ~ 0x51" % mo.vhash("v"))
            self.add("\t} else {")
            self.add("\t\th ~= 0x52")
            self.add("\t}")
        self.add("\treturn h")
        self.add("}")
        # by-pointer helper: mutates through the pointer, then digests
        self.add("byptr_%s :: proc(m: ^%s) -> u64 {" % (mo.name, mo.typ))
        if mo.nested:
            self.add("\tinner := make(map[int]int)")
            self.add("\tinner[1] = 2")
            self.add("\tm^[%s] = inner" % mo.key(9))
            self.add("\tif p := &m^[%s]; p != nil { p^[3] = 4 }" % mo.key(9))
        else:
            self.add("\tm^[%s] = %s" % (mo.key(5), mo.val(5)))
            self.add("\tdelete_key(m, %s)" % mo.key(6))
            self.add("\treserve(m, 64)")
        self.add("\treturn %s(m^) ~ dh_u64(u64(len(m^)))" % mo.dig)
        self.add("}")
        # generic map helpers: the same operations through a polymorphic param
        self.add("gfind_%s :: proc(m: $M/map[$K]$V, k: K) -> (V, bool) {" % mo.name)
        self.add("\tv, ok := m[k]")
        self.add("\treturn v, ok")
        self.add("}")
        self.add("glen_%s :: proc(m: $M/map[$K]$V) -> int { return len(m) }" % mo.name)
        self.add("gmap_%s :: proc(m: %s) -> %s { return m }" % (mo.name, mo.typ, mo.typ))
        self.add("D_%s :: distinct %s" % (mo.name, mo.typ))
        self.add("")

    def emit_globals(self):
        self.add("kstrs := [%d]string{" % STR_KEYS)
        for i in range(0, STR_KEYS, 16):
            self.add("\t" + ", ".join('"k%d"' % j for j in range(i, min(i + 16, STR_KEYS))) + ",")
        self.add("}")
        self.add("vstrs := [%d]string{" % STR_VALS)
        for i in range(0, STR_VALS, 16):
            self.add("\t" + ", ".join('"v%d"' % j for j in range(i, min(i + 16, STR_VALS))) + ",")
        self.add("}")
        self.add("vsa: [8][4]int")
        self.add("vsl: [8][]int")
        self.add("")

    def emit_main_setup(self):
        rng = self.rng
        self.add("\tobs: u64")
        self.add("\tfor i in 0 ..< len(vsa) {")
        self.add("\t\tfor j in 0 ..< len(vsa[i]) { vsa[i][j] = i * 10 + j }")
        self.add("\t\tvsl[i] = vsa[i][:]")
        self.add("\t}")
        for mo in self.maps:
            if mo.nested:
                self.add("\t%s: %s" % (mo.name, mo.typ))
            else:
                init = rng.range(3)
                if init == 0:
                    self.add("\t%s: %s" % (mo.name, mo.typ))
                elif init == 1:
                    entries = ", ".join("%s = %s" % (mo.key(i), mo.val(i))
                                        for i in range(1 + rng.range(3)))
                    self.add("\t%s := %s{%s}" % (mo.name, mo.typ, entries))
                else:
                    self.add("\t%s := make(%s, %d)" % (mo.name, mo.typ, rng.choice([0, 1, 8, 64])))
            self.add("\t%s: [%d]%s" % (mo.kpool, KPOOL, KEY_CATS[mo.kc][0]))
            self.add("\tfor i in 0 ..< len(%s) { %s[i] = key_%s(i * 3) }" % (mo.kpool, mo.kpool, mo.kc))
        self.add("")

    # -- batches ------------------------------------------------------------
    def emit_batch(self, b):
        rng = self.rng
        mo = rng.choice(self.maps)
        self.add("")
        self.add("\t// batch %d: %s" % (b, mo.name))
        self.add("\tobs = 0")
        for _ in range(3 + rng.range(4)):
            self.add("\t// op")
            self.random_op(mo)
        self.add('\tfmt.printf("B{idx:03d} {name} len=%d cap=%d dig=%016x obs=%016x\\n", '
                 'len({name}), cap({name}), {dig}({name}), obs)'.format(
                     idx=b, name=mo.name, dig=mo.dig))

    def emit_final(self):
        parts = []
        args = []
        for mo in self.maps:
            parts.append("%s(%s)" % (mo.dig, mo.name))
            args.append("len(%s)" % mo.name)
        self.add("")
        n = len(self.maps)
        fmtargs = " ".join(["%016x"] * n) + " " + " ".join(["%d"] * n)
        call = ", ".join(parts + args)
        self.add('\tfmt.printf("FINAL %s\\n", %s)' % (fmtargs, call))
        self.add("\tdelete(%s)" % self.maps[0].name)
        self.add("\tdelete(%s)" % self.maps[1].name)
        self.add("\tdelete(%s)" % self.maps[2].name)
        self.add('\tfmt.printf("DONE\\n")')

    # -- operations ---------------------------------------------------------
    def random_op(self, mo):
        rng = self.rng
        menu = ["set", "set", "set_from", "get_ok", "get_ok", "get", "in", "del", "del",
                "clear", "reserve", "lencap", "bulk", "churn", "reinsert", "iter_keys",
                "iter_vals", "sorted", "pool", "byval", "byptr", "header", "literal",
                "generic", "field", "arrmap", "mapentry", "callmap",
                "distinct"]
        if mo.kc != "uni":
            menu += ["zerokey"]
        if not mo.nested:
            if mo.vc == "int":
                menu += ["compound", "compound"]
            if mo.kc == "str":
                menu += ["str_alias", "str_alias"]
        else:
            menu += ["n_set", "n_set", "n_get", "n_read", "n_del", "n_ptr", "n_ptr",
                     "n_clear", "n_iter", "n_lencap"]
        op = rng.choice(menu)
        getattr(self, "op_" + op)(mo)

    def op_set(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        v = mo.val(rng.range(60))
        self.add("\t{")
        self.add("\t\t%s[%s] = %s" % (mo.name, k, v))
        self.add("\t\tobs ~= %s ~ %s" % (mo.vhash("%s[%s]" % (mo.name, k)), mo.khash(k)))
        self.add("\t}")

    def op_set_from(self, mo):
        rng = self.rng
        k1 = mo.key(rng.range(40))
        k2 = mo.key(rng.range(40))
        self.add("\t{")
        self.add("\t\t%s[%s] = %s[%s]" % (mo.name, k1, mo.name, k2))
        self.add("\t\tobs ~= %s ~ %s" % (mo.vhash("%s[%s]" % (mo.name, k1)), mo.khash(k1)))
        self.add("\t}")

    def op_get_ok(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        t = self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s, ok%s := %s[%s]" % (t, t, mo.name, k))
        self.add("\t\tobs ~= %s ~ u64(ok%s) * 0x100 ~ %s" % (mo.vhash(t), t, mo.khash(k)))
        self.add("\t}")

    def op_get(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        t = self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s := %s[%s]" % (t, mo.name, k))
        self.add("\t\tobs ~= %s ~ %s" % (mo.vhash(t), mo.khash(k)))
        self.add("\t}")

    def op_in(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        self.add("\tobs ~= u64(%s in %s) * 0x1000" % (k, mo.name))

    def op_del(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        dk, dv = self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s, %s := delete_key(&%s, %s)" % (dk, dv, mo.name, k))
        self.add("\t\tobs ~= %s ~ %s ~ u64(%s in %s) * 0x10000" % (
            mo.khash(dk), mo.vhash(dv), k, mo.name))
        self.add("\t}")

    def op_clear(self, mo):
        self.add("\t{")
        self.add("\t\tclear(&%s)" % mo.name)
        self.add("\t\tobs ~= u64(len(%s)) ~ (u64(cap(%s)) << 32)" % (mo.name, mo.name))
        self.add("\t}")

    def op_reserve(self, mo):
        rng = self.rng
        n = rng.choice([0, 1, 5, 16, 100, 257])
        self.add("\t{")
        self.add("\t\treserve(&%s, %d)" % (mo.name, n))
        self.add("\t\tobs ~= u64(cap(%s)) ~ (u64(len(%s)) << 40)" % (mo.name, mo.name))
        self.add("\t}")

    def op_lencap(self, mo):
        self.add("\tobs ~= u64(len(%s)) ~ (u64(cap(%s)) << 32) ~ u64(%s != nil) * 0x80" % (mo.name, mo.name, mo.name))

    def op_bulk(self, mo):
        n = self.rng.choice([5, 12, 40, 130, 260])
        self.add("\t{")
        self.add("\t\tfor i in 0 ..< %d { %s[%s] = %s }" % (
            n, mo.name, mo.key("i"), mo.val("i")))
        self.add("\t\tobs ~= u64(len(%s)) ~ (u64(cap(%s)) << 32) ~ %s(%s)" % (
            mo.name, mo.name, mo.dig, mo.name))
        self.add("\t}")

    def op_churn(self, mo):
        n = self.rng.choice([9, 50, 120])
        self.add("\t{")
        self.add("\t\tfor i in 0 ..< %d { %s[%s] = %s }" % (n, mo.name, mo.key("i"), mo.val("i")))
        self.add("\t\tfor i in 0 ..< %d { delete_key(&%s, %s) }" % (n, mo.name, mo.key("i")))
        self.add("\t\tobs ~= u64(len(%s)) ~ (u64(cap(%s)) << 32)" % (mo.name, mo.name))
        self.add("\t\tfor i in 0 ..< %d { %s[%s] = %s }" % (
            n, mo.name, mo.key("i"), mo.val("i + 7")))
        self.add("\t\tobs ~= %s(%s) ~ u64(len(%s))" % (mo.dig, mo.name, mo.name))
        self.add("\t}")

    def op_reinsert(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        self.add("\t{")
        self.add("\t\t%s[%s] = %s" % (mo.name, k, mo.val(rng.range(60))))
        self.add("\t\tdelete_key(&%s, %s)" % (mo.name, k))
        self.add("\t\t%s[%s] = %s" % (mo.name, k, mo.val(rng.range(60))))
        self.add("\t\tobs ~= %s ~ %s" % (mo.vhash("%s[%s]" % (mo.name, k)), mo.khash(k)))
        self.add("\t}")

    def op_compound(self, mo):
        rng = self.rng
        k = mo.key(rng.range(60))
        op, c = rng.choice([("+=", "3"), ("-=", "5"), ("~=", "0xff"), ("*=", "2"),
                            ("|=", "0x10"), ("&=", "0x7f"), ("+=", "0")])
        self.add("\t{")
        self.add("\t\t%s[%s] %s %s" % (mo.name, k, op, c))
        self.add("\t\tobs ~= %s ~ %s" % (mo.vhash("%s[%s]" % (mo.name, k)), mo.khash(k)))
        self.add("\t}")

    def op_iter_keys(self, mo):
        self.add("\t{")
        self.add("\t\tfor k in %s { obs ~= %s }" % (mo.name, mo.khash("k")))
        self.add("\t\tobs ~= u64(len(%s))" % mo.name)
        self.add("\t}")

    def op_iter_vals(self, mo):
        self.add("\tfor _, v in %s { obs ~= %s }" % (mo.name, mo.vhash("v")))

    def op_sorted(self, mo):
        ks = self.next_tmp()
        i, j = self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s := make([dynamic]u64)" % ks)
        self.add("\t\tfor k in %s { append(&%s, %s) }" % (mo.name, ks, mo.khash("k")))
        self.add("\t\tfor %s := 1; %s < len(%s); %s += 1 {" % (i, i, ks, i))
        self.add("\t\t\t%s := %s" % (j, i))
        self.add("\t\t\tfor %s > 0 && %s[%s] < %s[%s - 1] {" % (j, ks, j, ks, j))
        self.add("\t\t\t\t%s[%s], %s[%s - 1] = %s[%s - 1], %s[%s]" % (ks, j, ks, j, ks, j, ks, j))
        self.add("\t\t\t\t%s -= 1" % j)
        self.add("\t\t\t}")
        self.add("\t\t}")
        self.add("\t\tif len(%s) > 0 {" % ks)
        self.add("\t\t\tobs ~= %s[0] ~ %s[len(%s) - 1] ~ u64(len(%s))" % (ks, ks, ks, ks))
        self.add("\t\t}")
        self.add("\t\tdelete(%s)" % ks)
        self.add("\t}")

    def op_pool(self, mo):
        k, v, ok = self.next_tmp(), self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\tfor kk in %s {" % mo.kpool)
        self.add("\t\t\t%s, %s := %s[kk]" % (v, ok, mo.name))
        self.add("\t\t\tif %s {" % ok)
        self.add("\t\t\t\tobs ~= %s ~ %s" % (mo.vhash(v), mo.khash("kk")))
        self.add("\t\t\t} else {")
        self.add("\t\t\t\tobs ~= 0xBAD")
        self.add("\t\t\t}")
        self.add("\t\t}")
        self.add("\t}")

    def op_byval(self, mo):
        self.add("\tobs ~= byval_%s(%s)" % (mo.name, mo.name))

    def op_byptr(self, mo):
        self.add("\tobs ~= byptr_%s(&%s)" % (mo.name, mo.name))

    def op_header(self, mo):
        # A header copy aliases the storage; mutating through it would leave
        # one header's len stale, and a later growth would drop entries in
        # iteration order - nondeterministic under both compilers. Reads only.
        rng = self.rng
        k = mo.key(rng.range(40))
        c = self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s := %s" % (c, mo.name))
        self.add("\t\tobs ~= u64(len(%s)) ~ (u64(len(%s)) << 8) ~ (u64(cap(%s)) << 16)" % (
            c, mo.name, c))
        self.add("\t\t%s ~= %s" % ("obs", mo.vhash("%s[%s]" % (c, k))))
        self.add("\t}")

    def op_literal(self, mo):
        rng = self.rng
        lm = self.next_tmp()
        entries = ", ".join("%s = %s" % (mo.key(rng.range(40)), mo.val(rng.range(40)))
                            for _ in range(1 + rng.range(4)))
        self.add("\t{")
        self.add("\t\t%s := %s{%s}" % (lm, mo.typ, entries))
        self.add("\t\tobs ~= %s(%s) ~ u64(len(%s)) ~ (u64(cap(%s)) << 32)" % (
            mo.dig, lm, lm, lm))
        self.add("\t}")

    def op_field(self, mo):
        rng = self.rng
        hh = self.next_tmp()
        k = mo.key(rng.range(40))
        self.add("\t{")
        self.add("\t\t%s: H_%s" % (hh, mo.name))
        self.add("\t\t%s.m[%s] = %s" % (hh, k, mo.val(rng.range(40))))
        self.add("\t\tobs ~= %s ~ u64(len(%s.m)) ~ %s(&%s.m)" % (
            mo.vhash("%s.m[%s]" % (hh, k)), hh, "byptr_" + mo.name, hh))
        self.add("\t\tfor kk, vv in %s.m { obs ~= %s ~ %s }" % (hh, mo.khash("kk"), mo.vhash("vv")))
        self.add("\t}")

    def op_arrmap(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        self.add("\t{")
        self.add("\t\tams: [2]%s" % mo.typ)
        self.add("\t\tams[0][%s] = %s" % (k, mo.val(rng.range(40))))
        self.add("\t\tams[1] = ams[0]")
        self.add("\t\tobs ~= %s ~ u64(len(ams[0])) ~ u64(len(ams[1]))" % (
            mo.vhash("ams[0][%s]" % k)))
        self.add("\t}")

    def op_zerokey(self, mo):
        # A zero union key is a runtime landmine: its hash carries the
        # tombstone bit, so iteration skips it while lookup still matches.
        z = KEY_ZERO[mo.kc]
        self.add("\t{")
        self.add("\t\t%s[%s] = %s" % (mo.name, z, mo.val(1)))
        self.add("\t\tobs ~= %s ~ %s ~ u64(%s in %s) * 0x40" % (
            mo.vhash("%s[%s]" % (mo.name, z)), mo.khash(z), z, mo.name))
        self.add("\t}")

    def op_mapentry(self, mo):
        rng = self.rng
        kp, vp, just = self.next_tmp(), self.next_tmp(), self.next_tmp()
        k = mo.key(rng.range(40))
        self.add("\t{")
        self.add("\t\t%s, %s, %s, _ := map_entry(&%s, %s)" % (kp, vp, just, mo.name, k))
        self.add("\t\tobs ~= u64(%s) ~ %s ~ %s" % (just, mo.vhash("%s^" % vp), mo.khash("%s^" % kp)))
        self.add("\t\t%s^ = %s" % (vp, mo.val(rng.range(40))))
        self.add("\t\tobs ~= %s" % mo.vhash("%s[%s]" % (mo.name, k)))
        self.add("\t}")

    def op_callmap(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        self.add("\t{")
        self.add("\t\tt := gmap_%s(%s)" % (mo.name, mo.name))
        self.add("\t\tobs ~= %s ~ u64(len(t)) ~ (u64(cap(t)) << 32)" % mo.vhash("t[%s]" % k))
        self.add("\t\tobs ~= %s" % mo.vhash("gmap_%s(%s)[%s]" % (mo.name, mo.name, k)))
        self.add("\t\tfor kk, vv in t { obs ~= %s ~ %s }" % (
            mo.khash("kk"), mo.vhash("vv")))
        self.add("\t}")

    def op_distinct(self, mo):
        rng = self.rng
        d = self.next_tmp()
        k = mo.key(rng.range(40))
        self.add("\t{")
        self.add("\t\t%s: D_%s" % (d, mo.name))
        self.add("\t\t%s[%s] = %s" % (d, k, mo.val(rng.range(40))))
        self.add("\t\tobs ~= %s ~ u64(len(%s)) ~ (u64(cap(%s)) << 32)" % (
            mo.vhash("%s[%s]" % (d, k)), d, d))
        self.add("\t\tif vv, ok := %s[%s]; ok { obs ~= %s ~ 0x9 } else { obs ~= 0xa }" % (
            d, k, mo.vhash("vv")))
        self.add("\t\tdelete_key(&%s, %s)" % (d, k))
        self.add("\t\tobs ~= u64(len(%s))" % d)
        self.add("\t}")

    def op_generic(self, mo):
        v, ok = self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s, %s := gfind_%s(%s, %s)" % (v, ok, mo.name, mo.name, mo.key(2)))
        self.add("\t\tobs ~= %s ~ u64(%s) * 0x10 ~ u64(glen_%s(%s))" % (
            mo.vhash(v), ok, mo.name, mo.name))
        self.add("\t}")

    def op_str_alias(self, mo):
        rng = self.rng
        n = rng.range(64)
        self.add("\t{")
        self.add('\t\t%s[fmt.tprintf("k%%d", %d)] = %s' % (mo.name, n, mo.val(rng.range(40))))
        self.add("\t\tobs ~= %s ~ %s" % (mo.vhash("%s[kstrs[%d]]" % (mo.name, n)),
                                        mo.khash("kstrs[%d]" % n)))
        self.add("\t}")

    # -- nested-map operations ---------------------------------------------
    def op_n_set(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        j1, j2 = rng.range(7), rng.range(7)
        inner = self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s := make(map[int]int)" % inner)
        self.add("\t\t%s[%d] = %d" % (inner, j1, 100 + j1))
        self.add("\t\t%s[%s] = %s" % (mo.name, k, inner))
        self.add("\t\tobs ~= dh_mii(%s[%s]) ~ dh_mii(%s) ~ u64(len(%s))" % (
            mo.name, k, inner, mo.name))
        self.add("\t\tp := &%s[%s]" % (mo.name, k))
        self.add("\t\tif p != nil { p^[%d] = %d }" % (j2, 200 + j2))
        self.add("\t\tobs ~= dh_mii(%s[%s]) ~ u64(len(%s[%s]))" % (mo.name, k, mo.name, k))
        self.add("\t}")

    def op_n_get(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        inner, ok = self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\tif %s, %s := %s[%s]; %s {" % (inner, ok, mo.name, k, ok))
        self.add("\t\t\tobs ~= dh_mii(%s) ~ 0x100" % inner)
        self.add("\t\t} else {")
        self.add("\t\t\tobs ~= 0x200")
        self.add("\t\t}")
        self.add("\t}")

    def op_n_read(self, mo):
        rng = self.rng
        # A chained read on a missing outer key crashes the reference
        # compiler (it dereferences the nil result of &mm[k]), so guard it.
        k = mo.key(rng.range(40))
        j = rng.range(7)
        inner, ok = self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\tif %s, %s := %s[%s]; %s {" % (inner, ok, mo.name, k, ok))
        self.add("\t\t\tobs ~= dh_u64(u64(%s[%d])) ~ 1" % (inner, j))
        self.add("\t\t} else {")
        self.add("\t\t\tobs ~= 2")
        self.add("\t\t}")
        self.add("\t}")

    def op_n_del(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        dk, dv = self.next_tmp(), self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s, %s := delete_key(&%s, %s)" % (dk, dv, mo.name, k))
        self.add("\t\tobs ~= %s ~ dh_mii(%s)" % (mo.khash(dk), dv))
        self.add("\t}")

    def op_n_ptr(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        j = rng.range(7)
        p = self.next_tmp()
        self.add("\t{")
        self.add("\t\t%s := &%s[%s]" % (p, mo.name, k))
        self.add("\t\tif %s != nil {" % p)
        self.add("\t\t\t%s^[%d] = %d" % (p, j, 300 + j))
        self.add("\t\t\treserve(%s, 9)" % p)
        self.add("\t\t\tobs ~= dh_mii(%s^) ~ u64(len(%s^)) ~ (u64(cap(%s^)) << 32)" % (p, p, p))
        self.add("\t\t\tclear(%s)" % p)
        self.add("\t\t}")
        self.add("\t\tobs ~= u64(len(%s[%s]))" % (mo.name, k))
        self.add("\t}")

    def op_n_clear(self, mo):
        self.add("\t{")
        self.add("\t\tclear(&%s)" % mo.name)
        self.add("\t\tobs ~= u64(len(%s)) ~ (u64(cap(%s)) << 32)" % (mo.name, mo.name))
        self.add("\t}")

    def op_n_iter(self, mo):
        self.add("\t{")
        self.add("\t\tfor k, inner in %s { obs ~= %s ~ dh_mii(inner) }" % (
            mo.name, mo.khash("k")))
        self.add("\t\tfor k in %s { obs ~= %s }" % (mo.name, mo.khash("k")))
        self.add("\t}")

    def op_n_lencap(self, mo):
        rng = self.rng
        k = mo.key(rng.range(40))
        self.add("\tobs ~= u64(len(%s)) ~ (u64(cap(%s)) << 32) ~ u64(len(%s[%s])) ~ (u64(cap(%s[%s])) << 48)" % (
            mo.name, mo.name, mo.name, k, mo.name, k))


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return "timeout", "", ""


def build_and_run(odinc, src, out, backend, env, build_timeout, run_timeout):
    cmd = [odinc, "build", src, "-o", out, "-no-cache"]
    if backend != "direct":
        cmd.append("-backend:" + backend)
    code, stdout, stderr = run_cmd(cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


def agree(a, b):
    return a[0] == b[0] and (a[0] != 0 or a[1] == b[1])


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
        res[backend] = build_and_run(opts.odinc, src, out, backend, env,
                                     opts.build_timeout, opts.run_timeout)
    d, s = res["direct"], res["ssa"]
    detail = {"direct": d, "ssa": s}
    bad = False
    if not agree(d, s):
        bad = True
        detail["d-vs-s"] = True
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                              opts.build_timeout, env)
        if code == 0:
            o = run_cmd([oout], opts.run_timeout, env)
        else:
            o = ("build-fail", code, (so + se)[-2000:])
        detail["oracle"] = o
        if not agree(d, o):
            bad = True
            detail["d-vs-o"] = True
        if not agree(s, o):
            bad = True
            detail["s-vs-o"] = True
    if not bad:
        if d[0] == "build-fail":
            return (seed, {"invalid": True}, detail)
        if d[0] == "timeout":
            return (seed, {"timeout": True}, detail)
        return (seed, None, detail)
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="map_diff_", dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, detail, extra = fut.result()
            done += 1
            if detail is None:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            if detail.get("invalid"):
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, extra["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                print("seed %d: TIMEOUT  both backends timed out" % seed)
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            flaky = self_inconsistent(seed, opts, keep)
            if flaky:
                print("seed %d: FLAKY (nondeterministic program: %s differs between runs)" % (
                    seed, ", ".join(flaky)))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            print("seed %d: DIVERGE %s" % (seed, " ".join(
                k for k in ("d-vs-s", "d-vs-o", "s-vs-o") if detail.get(k))))
            report_divergence(seed, detail, keep)
    print("%d seeds run from %d: %d clean, %d diverged (work dir %s)" % (
        done, opts.sweep, done - bad, bad, keep))
    return 1 if bad else 0


def self_inconsistent(seed, opts, keep):
    """Re-run each kept binary: a program whose own output changes between
    runs is exercising undefined behaviour (aliased headers, uninit padding),
    not a compiler difference."""
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root
    flaky = []
    for name in ("direct", "ssa", "oracle"):
        path = os.path.join(keep, "seed_%d_%s" % (seed, name))
        if not os.path.exists(path):
            continue
        outs = {run_cmd([path], opts.run_timeout, env)[1] for _ in range(2)}
        if len(outs) > 1:
            flaky.append(name)
    return flaky


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def report_divergence(seed, detail, keep):
    for pair in (("d-vs-s", "direct", "ssa"), ("d-vs-o", "direct", "oracle"),
                 ("s-vs-o", "ssa", "oracle")):
        if not detail.get(pair[0]):
            continue
        a, b = detail[pair[1]], detail[pair[2]]
        if a[0] != b[0]:
            print("  %s vs %s: exit codes %r vs %r" % (pair[1], pair[2], a[0], b[0]))
        else:
            diff = first_diff_lines(a[1], b[1])
            if diff:
                print("  %s vs %s: first stdout diff at line %d:\n    %s: %s\n    %s: %s" % (
                    pair[1], pair[2], diff[0], pair[1], diff[1], pair[2], diff[2]))
            else:
                print("  %s vs %s: stderr differs: %r vs %r" % (
                    pair[1], pair[2], a[2][-300:], b[2][-300:]))
    for name, out in (("direct", detail.get("direct")), ("ssa", detail.get("ssa")),
                      ("oracle", detail.get("oracle"))):
        if out is not None:
            body = out[1] if isinstance(out[1], str) else str(out[2])
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                f.write(body)
    print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l.strip() == "// op"]
    workdir = tempfile.mkdtemp(prefix="map_min_", dir=os.environ.get("TMPDIR", "/var/tmp"))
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
            res[backend] = build_and_run(opts.odinc, path, out, backend, env,
                                        opts.build_timeout, opts.run_timeout)
        d, s = res["direct"], res["ssa"]
        if d[0] == "build-fail" or s[0] == "build-fail":
            return False
        return not agree(d, s)

    if not diverges(text):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1

    blocks = []
    for i, st in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else len(lines)
        blocks.append((st, end))
    prefix = lines[:blocks[0][0]] if blocks else []
    tail = lines[blocks[-1][1]:] if blocks else lines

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
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary used to classify divergences")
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
