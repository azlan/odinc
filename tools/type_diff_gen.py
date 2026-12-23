#!/usr/bin/env python3
"""Deterministic type-introspection differential generator for odinc.

Each seed produces exactly one Odin program (a local splitmix64 PRNG, no
dependence on Python's random module) that declares a random pool of
composite types - structs with mixed-sized fields and padding, packed and
aligned structs, raw unions, distinct types over distinct types, tagged and
#no_nil unions, fixed and enum-indexed arrays, bit sets over enums, enums with
explicit backing types, pointers / rawptr / uintptr / multi-pointers, slices,
dynamic arrays, maps, #soa arrays, SIMD vectors, matrices, procedure types
(whose params/results are Odin's only tuple types) and a self-recursive
struct - and introspects every one of them:

  - size_of / align_of (compile time),
  - type_info_of(T).size/.align and its type kind (reflect.type_kind),
  - type_info_base (the base type's size/align/kind and whether its id equals
    the type's own id),
  - offset_of every struct field plus the reflect struct-field table
    (name, offset, field size/align) for structs, raw unions and #soa arrays,
  - union variant count, tag offset and tag size,
  - enum member names/values and the zero value,
  - bit-set element/range/underlying/backing,
  - array/map/slice/dynamic/pointer/matrix/procedure variant fields,
  - reflect.typeid_elem,
  - zero-value roundtrips through `any`: a successful assertion back to T,
    equality with a zero value (comparable types), a byte dump of the
    asserted value (small fixed-size types), and a guaranteed-failure
    assertion to another pool type,
  - for union types, one roundtrip per member: assign the member, assert it
    back, and a type switch that prints which case matched.

usage:
  tools/type_diff_gen.py --seed 0                   # print the program
  tools/type_diff_gen.py --sweep 0 --count 500 --jobs 2 \
      --oracle /home/server/code/Odin/odin          # direct/SSA/oracle differential
  tools/type_diff_gen.py --minimize prog.odin       # ddmin a diverging program

The sweep builds every program with -backend:direct and -backend:ssa (odinc,
ODINC_NO_CACHE=1) and with the official compiler, then compares exit code and
stdout of all three.  Numeric type ids are content hashes in odinc and opaque
values in the reference compiler, so the generated program never prints a raw
id: it prints `%v` (the type name), ids of element/base types through the
public reflect helpers (also names), and id equality as booleans.

The one documented odinc/reference difference (docs/any_diff.md, "Documented
odinc/reference difference") is excluded from the comparison on purpose: for a
named aggregate the reference's base type has its own anonymous typeid while
odinc's type table has a single entry whose base carries the same id.  The
generator still prints the base's size/align for those types, just not the
base id, its kind or the id-equality flag.
"""

import argparse
import concurrent.futures
import os
import re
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

    def shuffle(self, seq):
        seq = list(seq)
        for i in range(len(seq) - 1, 0, -1):
            j = self.range(i + 1)
            seq[i], seq[j] = seq[j], seq[i]
        return seq


# (type expression, comparable, size hint)
BASE_TYPES = [
    ("u8", True, 1), ("u16", True, 2), ("u32", True, 4), ("u64", True, 8),
    ("i8", True, 1), ("i16", True, 2), ("i32", True, 4), ("i64", True, 8),
    ("u128", True, 16), ("i128", True, 16),
    ("f32", True, 4), ("f64", True, 8), ("bool", True, 1), ("rune", True, 4),
    ("uintptr", True, 8), ("rawptr", True, 8), ("string", True, 16),
    ("cstring", True, 8), ("complex64", True, 8), ("quaternion128", True, 16),
]
BASE_INFO = {b[0]: (b[1], b[2]) for b in BASE_TYPES}
BASE_EXPRS = [b[0] for b in BASE_TYPES]

# Union members: distinct base types only (never two aliases of one type), so
# the type switch over members has no duplicate case.
UNION_BASE = ["u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64",
              "u128", "f32", "f64", "bool", "rune", "uintptr", "rawptr",
              "string", "cstring", "complex64"]
# #no_nil unions reject nil-able members.
NON_NILABLE = ["u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "u128",
               "f32", "f64", "bool", "rune", "complex64"]

ENUM_BACKINGS = ["u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64"]

SIZE_CAP = 1 << 20


class Ty:
    """One declared type of the pool."""

    def __init__(self, name, expr, form, comparable, size_hint, fields=None,
                 members=None, enum_members=None, base_is_named=False,
                 simple=True):
        self.name = name            # "T3"
        self.expr = expr            # declaration RHS text
        self.form = form
        self.comparable = comparable
        self.size_hint = size_hint
        self.fields = fields or []          # struct field names
        self.members = members or []        # union member type expressions
        self.enum_members = enum_members or []  # [(name, value)]
        self.base_is_named = base_is_named  # base chain ends at a named aggregate
        self.simple = simple        # `==` is defined (simple comparison)


class Gen:
    def __init__(self, seed):
        self.seed = seed
        self.rng = Rng(seed)
        self.types = []   # list[Ty]
        self.lines = []

    # -- helpers ------------------------------------------------------------
    def add(self, line=""):
        self.lines.append(line)

    def lookup(self, expr):
        for t in self.types:
            if t.name == expr:
                return t
        return None

    def is_comparable(self, expr):
        if expr in BASE_INFO:
            return BASE_INFO[expr][0]
        t = self.lookup(expr)
        return t.comparable if t else True

    def is_simple(self, expr):
        if expr in BASE_INFO:
            return True
        t = self.lookup(expr)
        return t.simple if t else True

    def size_of_expr(self, expr):
        if expr in BASE_INFO:
            return BASE_INFO[expr][1]
        t = self.lookup(expr)
        return t.size_hint if t else 8

    def pick_expr(self, i):
        """A type expression usable at pool position i (base or earlier type)."""
        if i == 0 or self.rng.range(10) < 6:
            return self.rng.choice(BASE_EXPRS)
        return self.types[self.rng.range(i)].name

    def pick_enum(self):
        cands = [t for t in self.types if t.form == "enum" and
                 all(v >= 0 for _, v in t.enum_members) and
                 max(v for _, v in t.enum_members) <= 63]
        return self.rng.choice(cands) if cands else None

    def pick_dense_enum(self):
        cands = []
        for t in self.types:
            if t.form != "enum":
                continue
            vals = sorted(v for _, v in t.enum_members)
            if vals and vals[0] == 0 and vals == list(range(len(vals))):
                cands.append(t)
        return self.rng.choice(cands) if cands else None

    def pick_struct(self):
        cands = [t for t in self.types if t.form in ("struct", "packed")]
        return self.rng.choice(cands) if cands else None

    # -- type construction ---------------------------------------------------
    def make_type(self, form):
        i = len(self.types)
        name = "T%d" % i
        rng = self.rng
        comparable, size_hint, simple = True, 8, True
        fields, members, enum_members = [], [], []
        base_is_named = False

        if form in ("struct", "packed"):
            n = rng.range(5)  # 0..4 fields; empty structs are legal
            fnames = ["a", "b", "c", "d"][:n]
            ftypes = [self.pick_expr(i) for _ in range(n)]
            attr = ""
            r = rng.range(10)
            if r == 0:
                attr, form = " #packed", "packed"
            elif r == 1:
                attr = " #align(%d)" % rng.choice([2, 4, 8, 16])
            expr = "struct%s { %s }" % (
                attr, ", ".join("%s: %s" % (f, t) for f, t in zip(fnames, ftypes)))
            fields = fnames
            comparable = all(self.is_comparable(t) for t in ftypes)
            simple = all(self.is_simple(t) for t in ftypes)
            size_hint = min(SIZE_CAP, sum(self.size_of_expr(t) for t in ftypes) + 8)
            base_is_named = True
        elif form == "raw_union":
            n = 2 + rng.range(3)
            fnames = ["a", "b", "c", "d"][:n]
            ftypes = [rng.choice(BASE_EXPRS) for _ in range(n)]
            expr = "struct #raw_union { %s }" % ", ".join(
                "%s: %s" % (f, t) for f, t in zip(fnames, ftypes))
            fields = fnames
            comparable = all(self.is_comparable(t) for t in ftypes)
            # The reference rejects `==` on a raw union holding a float/complex
            # member even though the member type itself is comparable.
            simple = all(t in ("u8", "u16", "u32", "u64", "i8", "i16", "i32",
                               "i64", "u128", "i128", "bool", "rune",
                               "uintptr", "rawptr") for t in ftypes)
            size_hint = max(self.size_of_expr(t) for t in ftypes)
            base_is_named = True
        elif form == "enum":
            back = rng.choice(ENUM_BACKINGS)
            signed = back[0] == "i"
            n = 2 + rng.range(5)
            vals = []
            v = rng.range(3) - (2 if signed else 0)
            for _ in range(n):
                vals.append(v)
                v += 1 + rng.range(7)
            names = ["A", "B", "C", "D", "E", "F"][:n]
            enum_members = list(zip(names, vals))
            body = ", ".join("%s = %d" % (nm, vv) for nm, vv in enum_members)
            expr = "enum %s { %s }" % (back, body)
            size_hint = {"u8": 1, "i8": 1, "u16": 2, "i16": 2, "u32": 4,
                         "i32": 4}.get(back, 8)
            base_is_named = True
        elif form == "bitset":
            enum_ty = self.pick_enum() if rng.range(2) == 0 else None
            if enum_ty is not None:
                nbits = max(v for _, v in enum_ty.enum_members) + 1
                expr = "bit_set[%s]" % enum_ty.name
            else:
                nbits = 1 + rng.range(31)
                expr = "bit_set[0..<%d]" % nbits
            if rng.range(4) == 0:
                backs = [b for b in ("u16", "u32", "u64", "u16be", "u32le")
                         if int(re.sub(r"[a-z]", "", b[1:]) or 8) >= nbits]
                if backs:
                    expr = expr[:-1] + "; %s]" % rng.choice(backs)
            size_hint = 8
        elif form == "union":
            no_nil = rng.range(4) == 0
            n = 2 + rng.range(3)
            if no_nil:
                picks = rng.shuffle(NON_NILABLE)[:n]
            else:
                picks = rng.shuffle(UNION_BASE)[:n - 1]
                st = self.pick_struct()
                if st is not None and st.fields and rng.range(2) == 0:
                    picks.append(st.name)
                else:
                    rest = [b for b in UNION_BASE if b not in picks]
                    picks.append(rng.choice(rest))
            members = picks
            expr = "union %s{ %s }" % ("#no_nil " if no_nil else "",
                                      ", ".join(members))
            comparable, simple = False, False
            size_hint = min(SIZE_CAP, max(self.size_of_expr(m) for m in members) + 8)
            base_is_named = True
            if no_nil:
                form = "no_nil_union"
        elif form == "array":
            n = rng.range(5)
            elem = self.pick_expr(i)
            expr = "[%d]%s" % (n, elem)
            comparable = self.is_comparable(elem)
            simple = self.is_simple(elem)
            size_hint = min(SIZE_CAP, n * self.size_of_expr(elem))
        elif form == "earray":
            enum_ty = self.pick_dense_enum()
            if enum_ty is None:
                return self.make_type("array")
            elem = self.pick_expr(i)
            expr = "[%s]%s" % (enum_ty.name, elem)
            comparable = self.is_comparable(elem)
            simple = self.is_simple(elem)
            size_hint = min(SIZE_CAP, 8 * self.size_of_expr(elem))
        elif form == "distinct":
            base = self.pick_expr(i)
            bt = self.lookup(base)
            if bt is not None and bt.form == "simd":
                # The reference rejects `distinct` over a SIMD vector.
                base = rng.choice(BASE_EXPRS)
            expr = "distinct %s" % base
            comparable = self.is_comparable(base)
            size_hint = self.size_of_expr(base)
            t = self.lookup(base)
            if t is not None:
                base_is_named = t.base_is_named
                simple = t.simple
        elif form == "pointer":
            expr = "^%s" % self.pick_expr(i)
            size_hint = 8
        elif form == "multiptr":
            expr = "[^]%s" % self.pick_expr(i)
            size_hint = 8
        elif form == "slice":
            expr = "[]%s" % self.pick_expr(i)
            comparable, simple, size_hint = False, False, 16
        elif form == "dyn":
            expr = "[dynamic]%s" % self.pick_expr(i)
            comparable, simple, size_hint = False, False, 40
        elif form == "fixedcap":
            elem = self.pick_expr(i)
            expr = "[dynamic; %d]%s" % (1 + rng.range(4), elem)
            comparable, simple = False, False
            size_hint = min(SIZE_CAP, 4 * self.size_of_expr(elem) + 32)
        elif form == "map":
            keys = ["u8", "u16", "u32", "u64", "string"] + [
                t.name for t in self.types if t.form == "enum"]
            val = self.pick_expr(i)
            expr = "map[%s]%s" % (rng.choice(keys), val)
            comparable, simple, size_hint = False, False, 32
        elif form == "soa":
            st = self.pick_struct()
            if st is None:
                return self.make_type("struct")
            n = 1 + rng.range(4)
            expr = "#soa [%d]%s" % (n, st.name)
            comparable, simple = False, False
            size_hint = min(SIZE_CAP, n * st.size_hint)
        elif form == "matrix":
            rows, cols = 1 + rng.range(3), 1 + rng.range(3)
            elem = rng.choice(["f32", "f64", "i16", "u8"])
            expr = "matrix[%d, %d]%s" % (rows, cols, elem)
            size_hint = rows * cols * 8
        elif form == "simd":
            n = rng.choice([2, 4, 8])
            elem = rng.choice(["f32", "f64", "i32", "u8"])
            expr = "#simd[%d]%s" % (n, elem)
            size_hint = n * 8
        elif form == "proc":
            expr = rng.choice([
                "proc(a: u8, b: u64) -> (i16, f32)",
                "proc(x: bool)",
                "proc(s: string, p: rawptr) -> (ok: bool, n: int)",
                "proc() -> u128",
            ])
            comparable, simple, size_hint = False, False, 8
            base_is_named = True
        else:
            expr = "u8"

        self.types.append(Ty(name, expr, form, comparable, size_hint, fields,
                             members, enum_members, base_is_named, simple))

    def plan_forms(self, k):
        rng = self.rng
        mandatory = ["struct", "enum", "bitset", "union", "array", "distinct",
                     "pointer"]
        extras_pool = ["struct", "struct", "raw_union", "union", "map",
                       "slice", "dyn", "soa", "matrix", "proc", "simd",
                       "earray", "multiptr", "packed", "fixedcap", "array"]
        forms = mandatory + [rng.choice(extras_pool)
                             for _ in range(k - len(mandatory))]
        return rng.shuffle(forms)

    # -- program emission ----------------------------------------------------
    def emit_program(self):
        self.add("package main")
        self.add()
        self.add('import "core:fmt"')
        self.add('import "core:reflect"')
        self.add()
        for t in self.types:
            self.add("%s :: %s" % (t.name, t.expr))
        self.add("TR :: struct { next: ^TR, v: %s }" % self.types[0].name)
        self.add("UR :: union { ^UR, u8, i32 }")
        self.add()
        self.emit_dump()
        self.add()
        self.emit_main()

    def emit_dump(self):
        self.add("dump :: proc(label: string, T: typeid, check_base: bool) {")
        self.add("\tti := type_info_of(T)")
        self.add("\tif ti == nil {")
        self.add('\t\tfmt.printf("%s NIL\\n", label)')
        self.add("\t\treturn")
        self.add("\t}")
        self.add('\tfmt.printf("%s sz=%v al=%v id=%v kind=%v\\n", label, ti.size, ti.align, ti.id, reflect.type_kind(T))')
        self.add("\tbase := reflect.type_info_base(ti)")
        self.add("\tif check_base {")
        self.add('\t\tfmt.printf("%s base sz=%v al=%v kind=%v same=%v\\n", label, base.size, base.align, reflect.type_kind(base.id), base.id == ti.id)')
        self.add("\t} else {")
        self.add('\t\tfmt.printf("%s base sz=%v al=%v\\n", label, base.size, base.align)')
        self.add("\t}")
        self.add("\t#partial switch v in ti.variant {")
        self.add("\tcase ^reflect.Type_Info_Struct:")
        self.add('\t\tfmt.printf("%s struct fields=%v soa=%v soalen=%v\\n", label, v.field_count, v.soa_kind, v.soa_len)')
        self.add("\t\tfor i in 0 ..< int(v.field_count) {")
        self.add("\t\t\tsf := reflect.struct_field_at(T, i)")
        self.add('\t\t\tfmt.printf("%s f%d %v off=%v sz=%v al=%v\\n", label, i, sf.name, sf.offset, reflect.size_of_typeid(sf.type.id), reflect.align_of_typeid(sf.type.id))')
        self.add("\t\t}")
        self.add("\tcase ^reflect.Type_Info_Union:")
        self.add('\t\tfmt.printf("%s union n=%v tagoff=%v tagsz=%v\\n", label, len(v.variants), v.tag_offset, reflect.size_of_typeid(v.tag_type.id))')
        self.add("\tcase ^reflect.Type_Info_Enum:")
        self.add('\t\tfmt.printf("%s enum base=%v n=%v\\n", label, v.base.id, len(v.names))')
        self.add("\t\tfor nm, i in v.names {")
        self.add('\t\t\tfmt.printf("%s e%d %v=%v\\n", label, i, nm, v.values[i])')
        self.add("\t\t}")
        self.add("\tcase ^reflect.Type_Info_Procedure:")
        self.add('\t\tfmt.printf("%s proc variadic=%v\\n", label, v.variadic)')
        self.add("\t\t#partial switch q in v.params.variant {")
        self.add("\t\tcase ^reflect.Type_Info_Parameters:")
        self.add('\t\t\tfmt.printf("%s params n=%v\\n", label, len(q.types))')
        self.add("\t\t\tfor pt, i in q.types {")
        self.add('\t\t\t\tfmt.printf("%s p%d %v sz=%v\\n", label, i, pt.id, pt.size)')
        self.add("\t\t\t}")
        self.add("\t\t}")
        self.add("\t\t#partial switch q in v.results.variant {")
        self.add("\t\tcase ^reflect.Type_Info_Parameters:")
        self.add('\t\t\tfmt.printf("%s results n=%v\\n", label, len(q.types))')
        self.add("\t\t\tfor rt, i in q.types {")
        self.add('\t\t\t\tfmt.printf("%s r%d %v sz=%v\\n", label, i, rt.id, rt.size)')
        self.add("\t\t\t}")
        self.add("\t\t}")
        self.add("\tcase ^reflect.Type_Info_Bit_Set:")
        self.add('\t\tfmt.printf("%s bset elem=%v under=%v lo=%v hi=%v expl=%v\\n", label, v.elem.id, v.underlying.id, v.lower, v.upper, v.explicit_underlying)')
        self.add("\tcase ^reflect.Type_Info_Array:")
        self.add('\t\tfmt.printf("%s array count=%v elem=%v esz=%v\\n", label, v.count, v.elem.id, v.elem_size)')
        self.add("\tcase ^reflect.Type_Info_Enumerated_Array:")
        self.add('\t\tfmt.printf("%s earray count=%v index=%v min=%v max=%v sparse=%v elem=%v\\n", label, v.count, v.index.id, v.min_value, v.max_value, v.is_sparse, v.elem.id)')
        self.add("\tcase ^reflect.Type_Info_Map:")
        self.add('\t\tfmt.printf("%s map key=%v val=%v\\n", label, v.key.id, v.value.id)')
        self.add("\tcase ^reflect.Type_Info_Slice:")
        self.add('\t\tfmt.printf("%s slice elem=%v esz=%v\\n", label, v.elem.id, v.elem_size)')
        self.add("\tcase ^reflect.Type_Info_Dynamic_Array:")
        self.add('\t\tfmt.printf("%s dyn elem=%v esz=%v\\n", label, v.elem.id, v.elem_size)')
        self.add("\tcase ^reflect.Type_Info_Fixed_Capacity_Dynamic_Array:")
        self.add('\t\tfmt.printf("%s fdyn cap=%v lenoff=%v elem=%v\\n", label, v.capacity, v.len_offset, v.elem.id)')
        self.add("\tcase ^reflect.Type_Info_Pointer:")
        self.add('\t\tfmt.printf("%s ptr elem=%v\\n", label, v.elem.id)')
        self.add("\tcase ^reflect.Type_Info_Multi_Pointer:")
        self.add('\t\tfmt.printf("%s mptr elem=%v\\n", label, v.elem.id)')
        self.add("\tcase ^reflect.Type_Info_Simd_Vector:")
        self.add('\t\tfmt.printf("%s simd count=%v elem=%v esz=%v\\n", label, v.count, v.elem.id, v.elem_size)')
        self.add("\tcase ^reflect.Type_Info_Matrix:")
        self.add('\t\tfmt.printf("%s mat elem=%v esz=%v stride=%v rows=%v cols=%v layout=%v\\n", label, v.elem.id, v.elem_size, v.elem_stride, v.row_count, v.column_count, v.layout)')
        self.add("\tcase ^reflect.Type_Info_Named:")
        self.add('\t\tfmt.printf("%s named name=%v\\n", label, v.name)')
        self.add("\tcase:")
        self.add("\t}")
        self.add('\tfmt.printf("%s elem %v\\n", label, reflect.typeid_elem(T))')
        self.add("}")

    def emit_main(self):
        self.add("main :: proc() {")
        for idx, t in enumerate(self.types):
            self.add("\t// blk %d" % idx)
            check_base = "false" if t.base_is_named else "true"
            self.add('\tdump("%s", %s, %s)' % (t.name, t.name, check_base))
            if t.fields:
                self.add('\tfmt.printf("OF %d %s\\n", %s)' % (
                    idx, " ".join("%s=%%v" % f for f in t.fields),
                    ", ".join("offset_of(%s, %s)" % (t.name, f) for f in t.fields)))
            if t.form == "enum":
                self.add('\tfmt.printf("EM %d %s\\n", %s)' % (
                    idx, " ".join("%s=%%d" % nm for nm, _ in t.enum_members),
                    ", ".join("i64(%s.%s)" % (t.name, nm) for nm, _ in t.enum_members)))
                self.add("\t{")
                self.add("\t\tzv: %s" % t.name)
                self.add('\t\tfmt.printf("EMZ %d %%d\\n", i64(zv))' % idx)
                self.add("\t}")
            # any roundtrip
            other = self.types[(idx + 1 + self.rng.range(len(self.types) - 1))
                               % len(self.types)]
            self.add("\t{")
            self.add("\t\tx: %s" % t.name)
            self.add("\t\ta: any = x")
            self.add("\t\ty, ok := a.(%s)" % t.name)
            self.add('\t\tfmt.printf("AN %d ok=%%v\\n", ok)' % idx)
            if t.simple:
                self.add("\t\tz: %s" % t.name)
                self.add('\t\tfmt.printf("AN %d eq=%%v\\n", y == z)' % idx)
            if t.size_hint <= 64 and t.form != "proc":
                self.add('\t\tfmt.printf("AN %d bytes=%%x\\n", transmute([size_of(%s)]u8)y)' % (idx, t.name))
            self.add("\t\t_, ok2 := a.(%s)" % other.name)
            self.add('\t\tfmt.printf("AN %d wrong=%%v\\n", ok2)' % idx)
            self.add("\t}")
            # union member roundtrips
            if t.form in ("union", "no_nil_union"):
                for mi, member in enumerate(t.members):
                    self.add("\t// blk %d.%d" % (idx, mi))
                    self.add("\t{")
                    self.add("\t\tu: %s" % t.name)
                    self.add("\t\tmv: %s" % member)
                    self.add("\t\tu = mv")
                    self.add("\t\t_, ok := u.(%s)" % member)
                    self.add('\t\tfmt.printf("UN %d %d ok=%%v\\n", ok)' % (idx, mi))
                    self.add("\t\tswitch v in u {")
                    for cj, cm in enumerate(t.members):
                        self.add('\t\tcase %s: fmt.printf("UN %d %d case=%d\\n")' % (cm, idx, mi, cj))
                    self.add('\t\tcase: fmt.printf("UN %d %d case=other\\n")' % (idx, mi))
                    self.add("\t\t}")
                    self.add("\t}")
        self.add("\t// blk rec")
        self.add('\tdump("TR", TR, false)')
        self.add('\tfmt.printf("OF TR next=%v v=%v\\n", offset_of(TR, next), offset_of(TR, v))')
        self.add('\tdump("UR", UR, false)')
        self.add("}")

    def gen(self):
        k = 7 + self.rng.range(4)
        for form in self.plan_forms(k):
            self.make_type(form)
        self.emit_program()
        return "\n".join(self.lines) + "\n"


def gen_program(seed):
    return Gen(seed).gen()


# -- differential harness ---------------------------------------------------

def run_cmd(cmd, timeout, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=timeout, env=env)
        return (p.returncode, p.stdout.decode("utf-8", "replace"),
                p.stderr.decode("utf-8", "replace"))
    except subprocess.TimeoutExpired:
        return ("timeout", "", "")


def build_and_run(compile_cmd, out, env, build_timeout, run_timeout):
    code, stdout, stderr = run_cmd(compile_cmd, build_timeout, env)
    if code != 0:
        return ("build-fail", code, stdout + stderr)
    code, stdout, stderr = run_cmd([out], run_timeout, env)
    return (code, stdout, stderr)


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
        cmd = [opts.odinc, "build", src, "-o", out, "-no-cache"]
        if backend != "direct":
            cmd.append("-backend:" + backend)
        res[backend] = build_and_run(cmd, out, env, opts.build_timeout,
                                    opts.run_timeout)
    if opts.oracle:
        out = os.path.join(workdir, "seed_%d_oracle" % seed)
        cmd = [opts.oracle, "build", src, "-file", "-out:" + out]
        res["oracle"] = build_and_run(cmd, out, env, opts.build_timeout,
                                     opts.run_timeout)
    return (seed, res)


def agree(a, b):
    if a[0] != b[0]:
        return False
    return a[0] != 0 or a[1] == b[1]


def first_diff_lines(a, b):
    la, lb = a.splitlines(), b.splitlines()
    for i in range(min(len(la), len(lb))):
        if la[i] != lb[i]:
            return i, la[i], lb[i]
    if len(la) != len(lb):
        i = min(len(la), len(lb))
        return i, (la[i] if i < len(la) else "<missing>"), (lb[i] if i < len(lb) else "<missing>")
    return None


def describe(a, b):
    if a[0] != b[0]:
        return "exit codes %r vs %r (stderr %r / %r)" % (
            a[0], b[0], a[2][-300:], b[2][-300:])
    d = first_diff_lines(a[1], b[1])
    if d:
        return "first stdout diff at line %d:\n    A: %s\n    B: %s" % d
    return "stderr differs %r vs %r" % (a[2][-300:], b[2][-300:])


def sweep(opts):
    keep = opts.keep or tempfile.mkdtemp(prefix="type_diff_",
                                        dir=os.environ.get("TMPDIR", "/var/tmp"))
    os.makedirs(keep, exist_ok=True)
    bad = 0
    done = 0
    invalid = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as ex:
        futs = [ex.submit(one_seed, seed, opts, keep)
                for seed in range(opts.sweep, opts.sweep + opts.count)]
        for fut in concurrent.futures.as_completed(futs):
            seed, res = fut.result()
            done += 1
            d, s = res["direct"], res["ssa"]
            o = res.get("oracle")
            if d[0] == "build-fail" and s[0] == "build-fail" and (o is None or o[0] == "build-fail"):
                invalid += 1
                print("seed %d: INVALID (no compiler builds it): %r" % (seed, d[2][-400:]))
                continue
            problems = []
            if not agree(d, s):
                problems.append(("direct", d, "ssa", s))
            if o is not None:
                if not agree(d, o):
                    problems.append(("direct", d, "oracle", o))
                elif not agree(s, o):
                    problems.append(("ssa", s, "oracle", o))
            if not problems:
                if opts.verbose:
                    print("seed %d: ok" % seed)
                continue
            bad += 1
            print("seed %d: DIVERGE" % seed)
            for na, a, nb, b in problems:
                print("  %s vs %s: %s" % (na, nb, describe(a, b)))
            for name, out in res.items():
                with open(os.path.join(keep, "seed_%d.%s.out" % (seed, name)), "w") as f:
                    f.write(out[1] if out[0] == 0 else "exit %r\n%s" % (out[0], out[2]))
            print("  program kept at %s" % os.path.join(keep, "seed_%d.odin" % seed))
    print("%d seeds run from %d: %d clean, %d diverged, %d invalid (work dir %s)" % (
        done, opts.sweep, done - bad - invalid, bad, invalid, keep))
    return 1 if bad else 0


# -- minimization -----------------------------------------------------------

def minimize(opts):
    text = open(opts.minimize).read()
    lines = text.split("\n")
    workdir = tempfile.mkdtemp(prefix="type_min_",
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
            cmd = [opts.odinc, "build", path, "-o", out, "-no-cache"]
            if backend != "direct":
                cmd.append("-backend:" + backend)
            res[backend] = build_and_run(cmd, out, env, opts.build_timeout,
                                        opts.run_timeout)
        if opts.oracle:
            out = os.path.join(workdir, "min_oracle")
            cmd = [opts.oracle, "build", path, "-file", "-out:" + out]
            res["oracle"] = build_and_run(cmd, out, env, opts.build_timeout,
                                         opts.run_timeout)
        d, s = res["direct"], res["ssa"]
        if d[0] == "build-fail" or s[0] == "build-fail":
            return False
        if not agree(d, s):
            return True
        o = res.get("oracle")
        if o is not None and o[0] != "build-fail" and not agree(d, o):
            return True
        return False

    if not diverges(text):
        print("the program does not diverge (or does not build): nothing to minimize")
        return 1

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
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "odinc"))
    ap.add_argument("--odin-root", default=os.environ.get("ODIN_ROOT"))
    ap.add_argument("--oracle", help="official odin binary used for the differential")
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
