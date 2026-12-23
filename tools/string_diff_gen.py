#!/usr/bin/env python3
"""Deterministic string / rune / UTF-8 / UTF-16 differential generator for odinc.

Emits small, valid Odin programs that stress string handling end to end:
  * byte strings built from random bytes, valid UTF-8 runes of 1-4 bytes,
    lone continuation bytes, overlong encodings, surrogate halves, truncated
    sequences, embedded NULs and values past U+10FFFF;
  * len/indexing/slicing (arbitrary byte offsets and rune boundaries);
  * iteration `for r, i in s` and `for r in s`, rune counts, validity;
  * utf8.decode_rune / decode_last_rune / string_to_runes / encode_rune;
  * utf16 encode/decode/rune_count/decode_rune_in_string/decode_to_utf8;
  * string comparison and ordering, concatenation;
  * strings.has_prefix/has_suffix/contains/index/index_byte/index_rune,
    split/split_n/join/trim/trim_affix/to_lower/to_upper/fields;
  * cstring conversions (unsafe, cloned and constant), []u8 and [N]u8 to
    string with and without zero terminators;
  * string switches, rune literals and escapes, fmt %v/%q/%s with widths,
  * map[string] and map[rune] hashing/equality (never map iteration order).

The program for a seed is fully deterministic (a local splitmix64 PRNG; no
dependence on Python's random module), so a failed sweep can be re-run with
just its seed.  Every operation prints tagged hex dumps, so the direct and SSA
backends (and the official compiler) can be compared by stdout.

usage:
  tools/string_diff_gen.py --seed 200               # print the program
  tools/string_diff_gen.py --sweep 200 --count 20   # direct vs SSA differential
  tools/string_diff_gen.py --sweep 0 --count 500 --oracle /home/server/code/Odin/odin
  tools/string_diff_gen.py --minimize prog.odin     # ddmin a diverging program

The sweep builds each program with -backend:direct and -backend:ssa
(ODINC_NO_CACHE=1) under a per-build timeout and compares stdout and exit
code; with --oracle the official compiler also builds every program, so each
seed is classified as clean only when all three agree.  With --odin-root (or
ODIN_ROOT in the environment) the generated programs can import core:fmt and
friends.
"""

import argparse
import concurrent.futures
import os
import subprocess
import sys
import tempfile
from string import Template

MASK64 = (1 << 64) - 1

NV = 8  # string values declared per program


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


def sub(tpl, **kw):
    return Template(tpl).substitute(**kw)


# -- byte-string pools ------------------------------------------------------

TRICKY_SEQS = [
    b"\x80",                      # lone continuation byte
    b"\xbf\x80",                  # two continuation bytes
    b"\xc0\xaf",                  # overlong 2-byte '/'
    b"\xc1\xbf",                  # overlong 2-byte
    b"\xe0\x80\xaf",              # overlong 3-byte '/'
    b"\xe0\x9f\xbf",              # overlong 3-byte, max
    b"\xf0\x80\x80\xaf",          # overlong 4-byte '/'
    b"\xf0\x8f\xbf\xbf",          # overlong 4-byte, max
    b"\xed\xa0\x80",              # UTF-16 surrogate half D800
    b"\xed\xbf\xbf",              # surrogate half DFFF
    b"\xed\xa0\xbd\xed\xb8\x80",  # CESU-8 surrogate pair for U+1F600
    b"\xe2\x82",                  # truncated 3-byte sequence
    b"\xf0\x9f\x92",              # truncated 4-byte sequence
    b"\xf4\x8f\xbf\xbf",          # last valid code point U+10FFFF
    b"\xf4\x90\x80\x80",          # past U+10FFFF
    b"\xf5\x80\x80\x80",          # invalid leading byte
    b"\xfe\xff",                  # invalid leading bytes
    b"\xef\xbb\xbf",              # UTF-8 BOM
    b"\xc2\x80",                  # smallest 2-byte
    b"\xe0\xa0\x80",              # smallest 3-byte
    b"\xf0\x90\x80\x80",          # smallest 4-byte
    b"\x00",                      # NUL
    b"\x00\x00",
    b"a\x00b",                    # embedded NUL
    b"\xff\xfe\xfd",
    b"\xed\xa0\x80\xed\xb0\x80",  # two surrogates
]

VALID_RUNE_POOL = [
    0x00, 0x09, 0x0A, 0x0D, 0x20, 0x24, 0x41, 0x5A, 0x61, 0x7E, 0x7F,
    0x80, 0xA9, 0xE9, 0x3B1, 0x7FF, 0x800, 0x9FF, 0x20AC, 0x4E2D,
    0xD7FF, 0xE000, 0xFEFF, 0xFFFD, 0xFFFF, 0x10000, 0x1F4A9, 0x10FFFF,
]

ASCII_TEXTS = [
    b"", b" ", b"  hello world  ", b"Hello, World!", b"a,b,,c", b",",
    b" \t\n\r\v\f ", b"the quick brown fox", b"ABC abc 123", b"ab",
    b"  ", b"\t\t", b"a b  c   d", b"foo_bar-baz", b"Hello",
]

# Odin expressions producing a rune.  Only used where they are valid.
RUNE_LITERALS = [
    "'a'", "'z'", "'0'", "' '", r"'\n'", r"'\t'", r"'\r'", r"'\x00'",
    r"'\xff'", r"'\u20ac'", r"'\u00e9'", r"'\u4e2d'", r"'\U0001F4A9'",
    r"'\U0010FFFF'", r"'\uD800'", r"'\uDFFF'", "'\\''", "'\\\\'",
]

RUNE_VALUES = RUNE_LITERALS + ["0x110000", "-1", "0x10ffff", "0x80", "0x7ff",
                              "0x800", "0xffff", "0xd800", "0x10000"]

# Separators / cutsets used with the strings helpers.
SEP_LITERALS = [r'","', r'""', r'"\x00"', r'"\xff"', r'"\xe2\x82\xac"',
                r'"ab"', r'" "', r'"\n"', r'"--"', r'"\x80"']


def gen_valid_runes(rng, count):
    out = bytearray()
    for _ in range(count):
        r = rng.choice(VALID_RUNE_POOL + [rng.range(0x110000)] * 2)
        if 0xD800 <= r <= 0xDFFF:
            continue
        out += chr(r).encode("utf-8")
    return bytes(out)


def gen_value(rng, prev):
    flavor = rng.range(8)
    if flavor == 0:
        return bytes(rng.range(256) for _ in range(rng.range(25)))
    if flavor == 1:
        return gen_valid_runes(rng, 1 + rng.range(12))
    if flavor == 2:
        return b"".join(rng.choice(TRICKY_SEQS) for _ in range(1 + rng.range(3)))[:32]
    if flavor == 3:
        out = bytearray()
        for _ in range(1 + rng.range(5)):
            if rng.range(3) == 0:
                out += rng.choice(TRICKY_SEQS)
            else:
                out += gen_valid_runes(rng, 1 + rng.range(3))
        return bytes(out[:32])
    if flavor == 4:
        text = rng.choice(ASCII_TEXTS)
        if rng.range(2):
            text += rng.choice(ASCII_TEXTS)
        return text[:32]
    if flavor == 5:
        unit = rng.choice([b"a", b"ab", "\u20ac".encode(), b"\x80", b"\x00",
                           b"\xed\xa0\x80", "\U0001F4A9".encode()])
        return (unit * (1 + rng.range(8)))[:32]
    if flavor == 6 and prev:
        base = rng.choice(prev)
        if rng.range(2) == 0:
            return base[:rng.range(len(base) + 1)]
        return (base + rng.choice(TRICKY_SEQS) + gen_valid_runes(rng, rng.range(3)))[:32]
    out = bytearray(gen_valid_runes(rng, 1 + rng.range(4)))
    for _ in range(1 + rng.range(6)):
        out.insert(rng.range(len(out) + 1), 0)
    return bytes(out[:32])


def odin_str(bs):
    """An Odin string literal with exactly these bytes."""
    out = ['"']
    for b in bs:
        if b == 0x22:
            out.append('\\"')
        elif b == 0x5C:
            out.append('\\\\')
        elif 0x20 <= b <= 0x7E:
            out.append(chr(b))
        else:
            out.append('\\x%02x' % b)
    out.append('"')
    return ''.join(out)


def hex_list(bs):
    return ", ".join("0x%02x" % b for b in bs)


# -- program generator ------------------------------------------------------

class Gen:
    def __init__(self, seed):
        self.rng = Rng(seed)
        self.lines = []
        self.op = 0
        self.vals = []

    # -- emission helpers ----------------------------------------------
    def next_op(self):
        o = self.op
        self.op += 1
        return o

    def block(self, *lines):
        self.lines.append("// op")
        for ln in lines:
            # Templates are raw strings (they carry Odin's own \n escapes), so
            # leading nested-indent markers stay literal: turn them into tabs.
            n = 0
            while ln.startswith("\\t", n):
                n += 2
            if n:
                ln = "\t" * (n // 2) + ln[n:]
            self.lines.append("\t" + ln if ln else ln)

    def pick_idx(self):
        return self.rng.range(len(self.vals))

    def pick_nonempty(self):
        cand = [i for i, v in enumerate(self.vals) if v]
        if not cand:
            return None
        return self.rng.choice(cand)

    def sep_expr(self, k):
        kind = self.rng.range(3)
        if kind == 0:
            return self.rng.choice(SEP_LITERALS)
        if kind == 1:
            return "s%d" % self.rng.range(NV)
        n = len(self.vals[k])
        a = self.rng.range(n + 1)
        b = a + self.rng.range(n - a + 1)
        return "s%d[%d:%d]" % (k, a, b)

    # -- ops ------------------------------------------------------------
    def op_len(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(sub(r'fmt.printf("len$o:%d\n", len(s$k))', o=o, k=k))

    def op_index(self):
        k = self.pick_nonempty()
        if k is None:
            return self.op_len()
        a = self.rng.range(len(self.vals[k]))
        o = self.next_op()
        self.block(sub(r'fmt.printf("idx$o:%02x/%d\n", s$k[$a], $a)', o=o, k=k, a=a))

    def op_slice(self):
        k = self.pick_idx()
        n = len(self.vals[k])
        a = self.rng.range(n + 1)
        b = a + self.rng.range(n - a + 1)
        o = self.next_op()
        self.block(sub(r'dump("sl$o", s$k[$a:$b])', o=o, k=k, a=a, b=b))

    def op_rune_slice(self):
        k = self.pick_idx()
        i1 = self.rng.range(7)
        i2 = i1 + self.rng.range(7 - i1)
        o = self.next_op()
        self.block(
            sub(r'a$o, b$o := 0, len(s$k)', o=o, k=k),
            sub(r'c$o := 0', o=o),
            sub(r'for r, i in s$k {', k=k),
            sub(r'\tif c$o == $i1 {', o=o, i1=i1),
            sub(r'\t\ta$o = i', o=o),
            r'\t}',
            sub(r'\tif c$o == $i2 {', o=o, i2=i2),
            sub(r'\t\tb$o = i', o=o),
            r'\t}',
            sub(r'\tc$o += 1', o=o),
            r'}',
            sub(r'dump("rsl$o", s$k[a$o:b$o])', o=o, k=k),
        )

    def op_iter(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'fmt.printf("it$o:")', o=o),
            sub(r'for r, i in s$k {', k=k),
            r'\tfmt.printf(" %d/%08x", i, u32(r))',
            r'}',
            r'fmt.printf("\n")',
        )

    def op_iter_rune_only(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'n$o := 0', o=o),
            sub(r'for r in s$k {', k=k),
            sub(r'\tfmt.printf("ir$o:%d/%08x\n", n$o, u32(r))', o=o),
            sub(r'\tn$o += 1', o=o),
            r'}',
        )

    def op_rune_count(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(sub(
            r'fmt.printf("rc$o:%d %d %d %v\n", utf8.rune_count(s$k), '
            r'strings.rune_count(s$k), len(s$k), utf8.valid_string(s$k))',
            o=o, k=k))

    def op_decode(self):
        k = self.pick_idx()
        n = len(self.vals[k])
        a = self.rng.range(n + 1)
        o = self.next_op()
        self.block(
            sub(r'r$o, w$o := utf8.decode_rune(s$k[$a:])', o=o, k=k, a=a),
            sub(r'fmt.printf("dec$o:%08x %d\n", u32(r$o), w$o)', o=o),
        )

    def op_decode_last(self):
        k = self.pick_idx()
        n = len(self.vals[k])
        a = self.rng.range(n + 1)
        o = self.next_op()
        self.block(
            sub(r'r$o, w$o := utf8.decode_last_rune(s$k[:$a])', o=o, k=k, a=a),
            sub(r'fmt.printf("decl$o:%08x %d\n", u32(r$o), w$o)', o=o),
        )

    def op_encode(self):
        o = self.next_op()
        ex = self.rng.choice(RUNE_VALUES)
        self.block(
            sub(r'b$o, n$o := utf8.encode_rune($ex)', o=o, ex=ex),
            sub(r'fmt.printf("enc$o:%d", n$o)', o=o),
            sub(r'for i in 0..<n$o {', o=o),
            sub(r'\tfmt.printf(" %02x", b$o[i])', o=o),
            r'}',
            r'fmt.printf("\n")',
        )

    def op_runes(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'rs$o := utf8.string_to_runes(s$k)', o=o, k=k),
            sub(r'fmt.printf("rs$o:%d", len(rs$o))', o=o),
            sub(r'for r in rs$o {', o=o),
            r'\tfmt.printf(" %08x", u32(r))',
            r'}',
            r'fmt.printf("\n")',
        )

    def op_utf16_encode(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'ub$o: [64]u16', o=o),
            sub(r'unb$o := utf16.encode_string(ub$o[:], s$k)', o=o, k=k),
            sub(r'fmt.printf("u16$o:%d", unb$o)', o=o),
            sub(r'for i in 0..<unb$o {', o=o),
            sub(r'\tfmt.printf(" %04x", ub$o[i])', o=o),
            r'}',
            r'fmt.printf("\n")',
        )

    def op_utf16_decode(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'ub$o: [64]u16', o=o),
            sub(r'unb$o := utf16.encode_string(ub$o[:], s$k)', o=o, k=k),
            sub(r'rr$o: [64]rune', o=o),
            sub(r'dn$o := utf16.decode(rr$o[:], ub$o[:unb$o])', o=o),
            sub(r'fmt.printf("u16d$o:%d/%d", unb$o, dn$o)', o=o),
            sub(r'for i in 0..<dn$o {', o=o),
            sub(r'\tfmt.printf(" %08x", u32(rr$o[i]))', o=o),
            r'}',
            r'fmt.printf("\n")',
        )

    def op_utf16_rune_count(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'ub$o: [64]u16', o=o),
            sub(r'unb$o := utf16.encode_string(ub$o[:], s$k)', o=o, k=k),
            sub(r'sb$o := string16(ub$o[:unb$o])', o=o),
            sub(r'fmt.printf("u16rc$o:%d %d", utf16.rune_count(ub$o[:unb$o]), '
                r'utf16.rune_count(sb$o))', o=o),
            sub(r'r$o, w$o := utf16.decode_rune_in_string(sb$o)', o=o),
            sub(r'fmt.printf(" %08x %d\n", u32(r$o), w$o)', o=o),
        )

    def op_utf16_to_utf8(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'ub$o: [64]u16', o=o),
            sub(r'unb$o := utf16.encode_string(ub$o[:], s$k)', o=o, k=k),
            sub(r'out$o: [128]u8', o=o),
            sub(r'on$o := utf16.decode_to_utf8(out$o[:], ub$o[:unb$o])', o=o),
            sub(r'dump("u2s$o", string(out$o[:on$o]))', o=o),
        )

    def op_compare(self):
        k = self.pick_idx()
        j = self.pick_idx()
        o = self.next_op()
        self.block(sub(
            r'fmt.printf("cmp$o:%v %v %v %v %v %v\n", s$k == s$j, s$k != s$j, '
            r's$k < s$j, s$k <= s$j, s$k > s$j, s$k >= s$j)', o=o, k=k, j=j))

    def op_concat(self):
        k = self.pick_idx()
        j = self.pick_idx()
        m = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'cat$o := strings.concatenate([]string{s$k, s$j})', o=o, k=k, j=j),
            sub(r'dump("cat$o", cat$o)', o=o),
            sub(r'fmt.printf("catn$o:%d %d\n", len(cat$o), '
                r'len(strings.concatenate([]string{s$k, s$j, s$m})))', o=o, k=k, j=j, m=m),
            sub(r'dump("catc$o", $lit + $lit2)', o=o,
                lit=odin_str(self.vals[k][:1]), lit2=odin_str(self.vals[j][:1])),
        )

    def op_has(self):
        k = self.pick_idx()
        j = self.pick_idx()
        n = len(self.vals[k])
        kind = self.rng.range(4)
        if kind == 0:
            needle = "s%d" % j
        elif kind == 1:
            needle = self.rng.choice([r'""', r'"ab"', r'"\xff"', r'"\xe2\x82\xac"',
                                      r'"\x00"', r'" "'])
        elif kind == 2:
            a = self.rng.range(n + 1)
            b = a + self.rng.range(n - a + 1)
            needle = "s%d[%d:%d]" % (k, a, b)
        else:
            needle = "s%d" % k
        o = self.next_op()
        self.block(sub(
            r'fmt.printf("hs$o:%v %v %v %d\n", strings.has_prefix(s$k, $needle), '
            r'strings.has_suffix(s$k, $needle), strings.contains(s$k, $needle), '
            r'strings.index(s$k, $needle))', o=o, k=k, needle=needle))

    def op_split(self):
        k = self.pick_idx()
        sep = self.sep_expr(k)
        o = self.next_op()
        self.block(
            sub(r'ps$o := strings.split(s$k, $sep)', o=o, k=k, sep=sep),
            sub(r'fmt.printf("sp$o:%d\n", len(ps$o))', o=o),
            sub(r'for p in ps$o {', o=o),
            sub(r'\tdump("spp$o", p)', o=o),
            r'}',
        )

    def op_split_n(self):
        k = self.pick_idx()
        sep = self.sep_expr(k)
        n = self.rng.range(5)
        o = self.next_op()
        self.block(
            sub(r'ps$o := strings.split_n(s$k, $sep, $n)', o=o, k=k, sep=sep, n=n),
            sub(r'fmt.printf("spn$o:%d\n", len(ps$o))', o=o),
            sub(r'for p in ps$o {', o=o),
            sub(r'\tdump("spnp$o", p)', o=o),
            r'}',
        )

    def op_join(self):
        k = self.pick_idx()
        j = self.pick_idx()
        m = self.pick_idx()
        sep = self.rng.choice(SEP_LITERALS)
        o = self.next_op()
        self.block(sub(
            r'dump("join$o", strings.join([]string{s$k, s$j, s$m}, $sep))',
            o=o, k=k, j=j, m=m, sep=sep))

    def op_trim(self):
        k = self.pick_idx()
        cut = self.rng.choice(SEP_LITERALS + ["s%d" % self.pick_idx()])
        o = self.next_op()
        self.block(
            sub(r'dump("tr$o", strings.trim(s$k, $cut))', o=o, k=k, cut=cut),
            sub(r'dump("trl$o", strings.trim_left(s$k, $cut))', o=o, k=k, cut=cut),
            sub(r'dump("trr$o", strings.trim_right(s$k, $cut))', o=o, k=k, cut=cut),
            sub(r'dump("trs$o", strings.trim_space(s$k))', o=o, k=k),
        )

    def op_trim_affix(self):
        k = self.pick_idx()
        j = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'dump("tpf$o", strings.trim_prefix(s$k, s$j))', o=o, k=k, j=j),
            sub(r'dump("tsf$o", strings.trim_suffix(s$k, s$j))', o=o, k=k, j=j),
        )

    def op_case(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'dump("low$o", strings.to_lower(s$k))', o=o, k=k),
            sub(r'dump("up$o", strings.to_upper(s$k))', o=o, k=k),
        )

    def op_fields(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'fs$o := strings.fields(s$k)', o=o, k=k),
            sub(r'fmt.printf("fld$o:%d\n", len(fs$o))', o=o),
            sub(r'for p in fs$o {', o=o),
            sub(r'\tdump("fldp$o", p)', o=o),
            r'}',
        )

    def op_cstring(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'cs$o := strings.unsafe_string_to_cstring(s$k)', o=o, k=k),
            sub(r'fmt.printf("cs$o:%v\n", cs$o == nil)', o=o),
            sub(r'dump("css$o", string(cs$o))', o=o),
        )

    def op_cstring_clone(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'cl$o, _ := strings.clone_to_cstring(s$k)', o=o, k=k),
            sub(r'dump("cl$o", string(cl$o))', o=o),
        )

    def op_cstring_lit(self):
        val = self.rng.choice(self.vals)
        o = self.next_op()
        self.block(
            sub(r'csl$o: cstring = $lit', o=o, lit=odin_str(val)),
            sub(r'dump("csl$o", string(csl$o))', o=o),
        )

    def op_bytes_to_string(self):
        o = self.next_op()
        n = 1 + self.rng.range(10)
        data = bytes(self.rng.range(256) for _ in range(n))
        if self.rng.range(2):
            data += b"\x00"
        if self.rng.range(4) == 0:
            data = b"\x00" * n
        self.block(
            sub(r'bb$o := []u8{$elems}', o=o, elems=hex_list(data)),
            sub(r'dump("b2s$o", string(bb$o))', o=o),
            sub(r'fmt.printf("b2c$o:%d\n", len(bb$o))', o=o),
        )
        m = 1 + self.rng.range(12)
        arr = bytes(self.rng.range(256) for _ in range(m))
        if self.rng.range(2):
            pos = self.rng.range(m)
            arr = arr[:pos] + b"\x00" + arr[pos + 1:]
        cut = self.rng.range(m + 1)
        self.block(
            sub(r'arr$o := [$m]u8{$elems}', o=o, m=m, elems=hex_list(arr)),
            sub(r'dump("a2s$o", string(arr$o[:]))', o=o),
            sub(r'dump("a2s2$o", string(arr$o[:$cut]))', o=o, cut=cut),
            sub(r'fmt.printf("a2cap$o:%d\n", cap(arr$o))', o=o),
        )

    def op_switch(self):
        k = self.pick_idx()
        j = self.pick_idx()
        o = self.next_op()
        kind = self.rng.range(3)
        n = len(self.vals[k])
        if kind == 0:
            tag = "s%d" % k
            match = self.vals[k]
        elif kind == 1:
            a = self.rng.range(n + 1)
            b = a + self.rng.range(n - a + 1)
            tag = "s%d[%d:%d]" % (k, a, b)
            match = self.vals[k][a:b]
        else:
            # `+` on strings is constant-only in Odin, so concatenate at runtime.
            tag = "sw%d" % o
            match = self.vals[k] + self.vals[j]
            self.block(sub(r'sw$o := strings.concatenate([]string{s$k, s$j})',
                           o=o, k=k, j=j))
        pool = [match, self.vals[j], self.vals[self.rng.range(NV)],
                self.vals[k][:n // 2], b"ab", b"", b"\x00", b"\xff"]
        lits = []
        for cand in pool:
            lit = odin_str(cand)
            if lit not in lits:
                lits.append(lit)
        while len(lits) < 3:
            lits.append(odin_str(bytes([self.rng.range(256)])))
        self.block(
            sub(r'switch $tag {', tag=tag),
            sub(r'case $l1:', l1=lits[0]),
            sub(r'\tfmt.println("sw$o:1")', o=o),
            sub(r'case $l2, $l3:', l2=lits[1], l3=lits[2]),
            sub(r'\tfmt.println("sw$o:2")', o=o),
            r'case:',
            sub(r'\tfmt.println("sw$o:0")', o=o),
            r'}',
        )

    def op_rune_literals(self):
        o = self.next_op()
        ex = [self.rng.choice(RUNE_LITERALS) for _ in range(4)]
        self.block(sub(
            r'fmt.printf("rl$o:%08x %08x %08x %08x\n", u32($e0), u32($e1), '
            r'u32($e2), u32($e3))', o=o, e0=ex[0], e1=ex[1], e2=ex[2], e3=ex[3]))

    def op_fmt(self):
        k = self.pick_idx()
        j = self.pick_idx()
        r1 = self.rng.choice(RUNE_LITERALS)
        r2 = self.rng.choice(RUNE_LITERALS)
        o = self.next_op()
        self.block(
            sub(r'fmt.printf("fm$o:%v|%q|%s|%v|%q\n", s$k, s$k, s$j, $r1, $r2)',
                o=o, k=k, j=j, r1=r1, r2=r2),
            sub(r'fmt.printf("fm2$o:[%5s][%-5s][%.2s][%08x][%v]\n", s$k, s$k, s$k, '
                r'u32($r1), s$k == s$j)', o=o, k=k, j=j, r1=r1),
        )

    def op_map(self):
        k = self.pick_idx()
        j = self.pick_idx()
        a = self.rng.range(1000)
        b = self.rng.range(1000)
        o = self.next_op()
        self.block(
            sub(r'm$o := make(map[string]int)', o=o),
            sub(r'm$o[s$k] = $a', o=o, k=k, a=a),
            sub(r'm$o[s$j] += $b', o=o, j=j, b=b),
            sub(r'tb$o := make([]u8, len(s$k))', o=o, k=k),
            sub(r'for i in 0..<len(s$k) { tb$o[i] = s$k[i] }', o=o, k=k),
            sub(r't$o := string(tb$o)', o=o),
            sub(r'v$o, ok$o := m$o[t$o]', o=o),
            sub(r'fmt.printf("map$o:%d %v %d %v\n", v$o, ok$o, len(m$o), t$o == s$k)',
                o=o, k=k),
            sub(r'm$o[s$k] = m$o[s$k] + 1', o=o, k=k),
            sub(r'fmt.printf("map2$o:%d %d\n", m$o[s$k], len(m$o))', o=o, k=k),
            sub(r'delete(m$o)', o=o),
            sub(r'fmt.printf("map3$o:%d\n", len(m$o))', o=o),
        )

    def op_map_rune(self):
        k = self.pick_idx()
        o = self.next_op()
        self.block(
            sub(r'mr$o := make(map[rune]int)', o=o),
            sub(r'for r in s$k { mr$o[r] += 1 }', o=o, k=k),
            sub(r'for r in s$k {', o=o, k=k),
            sub(r'\tfmt.printf("mr$o:%08x=%d\n", u32(r), mr$o[r])', o=o),
            r'}',
        )

    def op_index_byte(self):
        k = self.pick_idx()
        nonempty = self.pick_nonempty()
        by = self.rng.choice(["'a'", "0", "255", r"'\n'", r"'\x80'"])
        if nonempty is not None and self.rng.range(3) == 0:
            j = nonempty
            by = "s%d[%d]" % (j, self.rng.range(len(self.vals[j])))
        o = self.next_op()
        self.block(sub(
            r'fmt.printf("ib$o:%d %d\n", strings.index_byte(s$k, $by), '
            r'strings.last_index_byte(s$k, $by))', o=o, k=k, by=by))

    def op_index_rune(self):
        k = self.pick_idx()
        r = self.rng.choice(RUNE_LITERALS)
        o = self.next_op()
        self.block(sub(
            r'fmt.printf("ir$o:%v %d %d\n", strings.contains_rune(s$k, $r), '
            r'strings.index_rune(s$k, $r), strings.last_index_rune(s$k, $r))',
            o=o, k=k, r=r))

    def op_rune_at(self):
        k = self.pick_idx()
        n = len(self.vals[k])
        p = self.rng.range(6)
        o = self.next_op()
        if n == 0:
            self.block(sub(
                r'fmt.printf("ra$o:%08x %d\n", u32(utf8.rune_at_pos(s$k, $p)), utf8.rune_offset(s$k, $p))',
                o=o, k=k, p=p))
            return
        a = self.rng.range(n)
        self.block(sub(
            r'fmt.printf("ra$o:%08x %08x %d %d\n", u32(utf8.rune_at_pos(s$k, $p)), '
            r'u32(utf8.rune_at(s$k, $a)), utf8.rune_offset(s$k, $p), utf8.rune_size(rune(s$k[$a])))',
            o=o, k=k, p=p, a=a))

    # -- driver ---------------------------------------------------------
    OPS = ("op_len op_index op_slice op_rune_slice op_iter op_iter_rune_only "
           "op_rune_count op_decode op_decode_last op_encode op_runes "
           "op_utf16_encode op_utf16_decode op_utf16_rune_count op_utf16_to_utf8 "
           "op_compare op_concat op_has op_split op_split_n op_join op_trim "
           "op_trim_affix op_case op_fields op_cstring op_cstring_clone "
           "op_cstring_lit op_bytes_to_string op_switch op_rune_literals op_fmt "
           "op_map op_map_rune op_index_byte op_index_rune op_rune_at").split()

    def gen(self):
        rng = self.rng
        for _ in range(NV):
            self.vals.append(gen_value(rng, self.vals))
        # Mandatory prologue: length, iteration, runes, UTF-16 round trip.
        for fn in ("op_len", "op_iter", "op_runes", "op_utf16_decode"):
            getattr(self, fn)()
        for _ in range(44 + rng.range(15)):
            getattr(self, rng.choice(self.OPS))()
        header = [
            "package main",
            "",
            'import "core:fmt"',
            'import "core:strings"',
            'import "core:unicode/utf8"',
            'import "core:unicode/utf16"',
            "",
            "dump :: proc(tag: string, s: string) {",
            '\tfmt.printf("%s:", tag)',
            "\tfor i in 0 ..< len(s) {",
            '\t\tfmt.printf("%02x", s[i])',
            "\t}",
            '\tfmt.printf("\\n")',
            "}",
            "",
            "main :: proc() {",
        ]
        pre = []
        for i, v in enumerate(self.vals):
            pre.append("// op")
            pre.append('\ts%d := %s' % (i, odin_str(v)))
        return "\n".join(header + pre + self.lines + ["}", ""])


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


def same_result(a, b):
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
    detail = {}
    if d[0] == "build-fail" and s[0] == "build-fail":
        return (seed, {"invalid": True}, res)
    if d[0] == "timeout" or s[0] == "timeout":
        return (seed, {"timeout": True}, res)
    ds_same = same_result(d, s)
    if opts.oracle:
        oout = os.path.join(workdir, "seed_%d_oracle" % seed)
        code, so, se = run_cmd([opts.oracle, "build", src, "-file", "-out:" + oout],
                              opts.build_timeout, env)
        if code == 0:
            detail["oracle"] = run_cmd([oout], opts.run_timeout, env)
        else:
            detail["oracle"] = ("build-fail", code, (so + se)[-2000:])
        o = detail["oracle"]
        do_same = same_result(d, o)
        so_same = same_result(s, o)
        if ds_same and do_same:
            return (seed, None, res)
        if not ds_same:
            detail["kind"] = "DIVERGE"
        elif o[0] == "build-fail":
            detail["kind"] = "ORACLE_REJECTS"
        else:
            detail["kind"] = "ORACLE_DIFF"
        detail.update({"direct": d, "ssa": s})
        return (seed, detail, res)
    if ds_same:
        return (seed, None, res)
    detail.update({"direct": d, "ssa": s, "kind": "DIVERGE"})
    return (seed, detail, res)


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="string_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    kinds = {}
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
                kinds["INVALID"] = kinds.get("INVALID", 0) + 1
                print("seed %d: INVALID  both backends failed to build: %r" % (
                    seed, res["direct"][2][-500:]))
                print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
                continue
            if detail.get("timeout"):
                kinds["TIMEOUT"] = kinds.get("TIMEOUT", 0) + 1
                print("seed %d: TIMEOUT" % seed)
                continue
            kind = detail.get("kind", "DIVERGE")
            kinds[kind] = kinds.get(kind, 0) + 1
            print("seed %d: %s" % (seed, kind))
            report_divergence(seed, detail, res, keep)
    print("%d seeds run from %d: %d clean, %d not clean %r (work dir %s)" % (
        done, opts.sweep, done - bad, bad, kinds, keep))
    return 1 if bad else 0


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def report_divergence(seed, detail, res, keep):
    d, s = detail.get("direct", res["direct"]), detail.get("ssa", res["ssa"])
    if d[0] != s[0]:
        print("  exit codes direct=%r ssa=%r" % (d[0], s[0]))
    else:
        diff = first_diff_lines(d[1], s[1])
        if diff:
            print("  first stdout diff at line %d:\n    direct: %s\n    ssa:    %s" % diff)
        else:
            print("  stderr differs: direct=%r ssa=%r" % (d[2][-300:], s[2][-300:]))
    o = detail.get("oracle")
    if o is not None:
        for name, out in (("direct", d), ("ssa", s)):
            if o[0] == 0 and out[0] == 0:
                do = first_diff_lines(out[1], o[1])
                if do is None:
                    print("  oracle: %s matches the oracle" % name)
                else:
                    print("  oracle: %s differs at line %d:\n    %s: %s\n    oracle: %s" % (
                        name, do[0], name, do[1], do[2]))
            else:
                print("  oracle: %s (exit %r)" % (name, o[0]))
    path = os.path.join(keep, "seed_%d.odin" % seed)
    for name, out in (("direct", d), ("ssa", s), ("oracle", o)):
        if out is not None and isinstance(out[1], str):
            with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                f.write(out[1])
    print("  program kept at %s" % path)


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    starts = [i for i, l in enumerate(lines) if l == "// op"]
    workdir = tempfile.mkdtemp(prefix="string_min_",
                              dir=os.environ.get("TMPDIR", "/var/tmp"))
    env = dict(os.environ)
    env["ODINC_NO_CACHE"] = "1"
    if opts.odin_root:
        env["ODIN_ROOT"] = opts.odin_root

    def diverges(src_text):
        path = os.path.join(workdir, "min.odin")
        with open(path, "w") as f:
            f.write(src_text)
        d = build_and_run(opts.odinc, path, os.path.join(workdir, "min_direct"),
                          "direct", env, opts.build_timeout, opts.run_timeout)
        if d[0] == "build-fail":
            return False
        if opts.minimize_vs_oracle:
            if not opts.oracle:
                print("--minimize-vs-oracle needs --oracle")
                return False
            oout = os.path.join(workdir, "min_oracle")
            code, so, se = run_cmd([opts.oracle, "build", path, "-file", "-out:" + oout],
                                  opts.build_timeout, env)
            if code != 0:
                return False
            o = run_cmd([oout], opts.run_timeout, env)
            return not same_result(d, o)
        s = build_and_run(opts.odinc, path, os.path.join(workdir, "min_ssa"),
                          "ssa", env, opts.build_timeout, opts.run_timeout)
        if s[0] == "build-fail":
            return False
        return not same_result(d, s)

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


# -- CLI --------------------------------------------------------------------

def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--seed", type=int, help="print the program for this seed")
    ap.add_argument("--out", help="write the program to this file")
    ap.add_argument("--sweep", type=int, help="first seed of a differential sweep")
    ap.add_argument("--count", type=int, default=100, help="seeds to sweep")
    ap.add_argument("--jobs", type=int, default=2, help="parallel builds")
    ap.add_argument("--odinc", default=os.environ.get("ODINC_BIN", "bin/odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary to compare against")
    ap.add_argument("--keep", help="directory for generated/kept programs")
    ap.add_argument("--build-timeout", type=float, default=60)
    ap.add_argument("--run-timeout", type=float, default=20)
    ap.add_argument("--minimize", help="ddmin this program while it diverges")
    ap.add_argument("--minimize-vs-oracle", action="store_true",
                    help="minimize while direct output differs from the oracle")
    ap.add_argument("--verbose", action="store_true")
    opts = ap.parse_args(argv)

    if opts.seed is not None:
        prog = gen_program(opts.seed)
        if opts.out:
            with open(opts.out, "w") as f:
                f.write(prog)
            print("wrote %s" % opts.out)
        else:
            sys.stdout.write(prog)
        return 0
    if opts.sweep is not None:
        return sweep(opts)
    if opts.minimize:
        return minimize(opts)
    ap.print_help()
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
