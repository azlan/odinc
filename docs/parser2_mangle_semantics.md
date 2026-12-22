# parser2 nested-declaration mangling: exact semantics

Reference for `mangle_nested_decls` (`src/parser2/shared.odin`), the pass that
runs at the end of every procedure-body lowering (`lower_proc_lit`,
`src/parser2/lower_proc.odin`). It renames the declarations found inside a
procedure body and rewrites the references to them, because those
declarations are hoisted to file scope while their names stay block-local in
the source.

This note records the behaviour of the original implementation rule by rule
(it is the specification the fused pass must reproduce), the measured cost,
and the equivalence argument of the fused rewrite.

## Vocabulary

- **Nested declaration**: a declaration inside a procedure body. The lowering
  appends it to one of the `Helper.nested_*` lists and leaves a *marker*
  statement (a `Block` with `nested_kind`/`nested_idx`/`nested_count`) where
  it was written. Kinds: 1 const, 2 struct (incl. bit_field), 3 enum,
  4 union, 5 distinct, 6 bit_set, 7 simd, 8 proc group.
- **Alias**: a nested procedure literal `p :: proc() {...}` is hoisted and
  replaced by `p := Ident("__odinc_nested_N_p")` (a `Var_Decl` whose expr is
  an `Ident` starting with `__odinc_nested_`). A group member declared in the
  same body is also referenced through the alias.
- **Scope**: a body list owning a marker. The collect walk defines the scope
  tree: entering `stmt.body`/`stmt.else_body` of a non-`when` statement makes
  `stmt` the scope of everything inside (recursively); a `switch` case body's
  scope key is the address of the case entry; a `when` body keeps the
  enclosing scope (a `when` does not create a scope); `init`/`post` stay in
  the current scope. Each marker records `scope_key`, the owning stmt (or
  case stmts), and `anc` = the chain of enclosing scope keys.
- **Depth**: nesting level of the scope (`when` does not add depth).

## The algorithm, step by step

```
mangle_nested_decls(helper, body, snap_*):
  0. if no nested_* list grew since its snapshot: return
  1. collect markers of `body` (kind, idx, scope, depth, anc), in body order
  2. sort markers by depth, DESCENDING, with an unstable selection sort
     (equal depths can be reordered relative to each other)
  3. alias_collect: for each alias Var_Decl in the body, find the nested proc
     it names and record {proc, orig alias name, mangled name, scope, anc};
     np_has_scope[proc] = proc has such an alias
  4. for each marker mk in the sorted order:
       orig := declared name of mk's nested decl
       reuse := first processed entry with the SAME scope key and orig
                (groups, kind 8, never reuse)
       if reuse exists:
         set the declaration's name to the reused mangled name  (no rewrites)
       else:
         nested_counter += 1
         mangled := orig & "$nested" & decimal(nested_counter)
         set the declaration's name to mangled
         processed += (scope, orig, mangled)
         if orig != "_":
           C1: rewrite the SCOPE SUBTREE (scope stmt, case list, or whole body)
           C2: for every marker m2 whose scope is mk's scope or nested in it:
               rewrite m2's declaration expressions
           C3: for every proc alias whose scope is mk's scope or nested in it:
               rewrite the proc's signature and body
           C4: for every nested proc WITHOUT an alias in this body:
               rewrite the proc's signature and body
       if mk is a const (kind 1):
         D: for every proc alias visible from mk's scope (alias scope is mk's
            scope or an ancestor), rewrite the const's expression
            alias.orig -> alias.mangled
  5. group member fixups: a group member naming a proc of this batch is
     rewritten through the alias tables (scope-aware, then file-wide map)
  6. sibling proc renames: for each nested proc ni with original name O
     (decoded from __odinc_nested_N_O), rewrite every other nested proc nj's
     body and parameter default expressions O -> ni's full name
  7. hoist_nested_aliases(body): stable partition of every statement list so
     alias Var_Decls come first (linear, already)
```

## What each rewrite touches

`rewrite_stmt_ref_name` / `rewrite_stmts_ref_name` (body references):

| node | fields visited | shadow rules |
| --- | --- | --- |
| Break/Continue/Fallthrough | none | - |
| Expr | expr | - |
| Return | expr, exprs | - |
| Var_Decl | type_expr, expr, exprs (NOT the declared name) | after the stmt: a decl named X shadows the REST of its statement list for rename X |
| Assign | lhs, lhs_list, expr, exprs | - |
| Using | expr | - |
| Defer/Block | body | inherits the incoming shadow flag |
| If | cond, init, post, body, else_body | body/else inherit |
| everything else (For, For_Iter, Switch, When, ...) | type_expr, lhs, lhs_list, expr, exprs, unroll_args, cond, init, post, body, else_body, case values and case bodies | `for x in` names and `switch x {` tag shadow the BODY, else_body and case bodies |

Once a statement in a list is skipped because of shadowing, its whole subtree
is skipped (the walk returns).

`rewrite_expr_ref_name` renames `Ident.name`, and `Call`/`Struct_Literal`
`.name`; it walks left/right/low/high, args, key_exprs and type_expr, and for
most kinds only a subset of those (it mirrors the parser2 node shape).

`rewrite_type_ref_name` renames, on a `Named` node: `name` (only when
`pkg == ""`), `array_len_name`, `bitset_underlying`, then recurses into
`type_args` and RETURNS (a named type's `elem` is not visited); for
Pointer/Slice/Multi_Pointer only `elem`; otherwise it walks elem, key_elem,
array_index_type, bitset lower/upper exprs, type_args, proc params/returns,
anon fields/variants, array_len_expr, const_expr.

## Per-rule state and order (what the fused pass must reproduce)

| rule | region | order | shadow | state |
| --- | --- | --- | --- | --- |
| C1 | body | marker order = deepest scope first | yes, from each scope root | scope stack per name |
| C2 | declaration exprs | marker order | none | scope containment |
| C3 | proc sig+body (proc has alias) | marker order | param-name shadow as initial flag | scope containment |
| C4 | proc sig+body (proc has no alias) | marker order | param-name shadow | none (always) |
| D | const expr | marker order, after C2 of the same marker | none | alias scope is ancestor of const scope |
| F | proc body + param defaults | ni order, after all markers | param-name shadow | none |

Cross-cutting facts used by the fusion:

1. A mangled name is `orig & "$nested" & digits`. Odin identifiers cannot
   contain `$`, so a rename result never matches another rename's source
   name. Renames of different `orig` are therefore independent, and for one
   `orig` the FIRST rename applied to an occurrence is final.
2. For C1, renames of one `orig` apply innermost scope first (markers are
   sorted deepest first). If the innermost rename's walk is shadowed at an
   occurrence, every enclosing rename's walk is shadowed there too (a
   shadowing declaration on the path sets the flag for every walk that
   reaches it). So one resolution suffices: the innermost active scope for
   the name, renamed only if no shadowing decl lies between its scope root
   and the occurrence.
3. A list owns its shadow state: a shadowing decl in list L affects the rest
   of L and everything nested under later statements of L, and nothing else.
   A walk that *starts* at L (a scope rooted at L) ignores L's own decls: it
   starts fresh inside L. That is why the shadow state is modelled per walk
   root, not globally.
4. C2/D/F renames have no shadow rules of their own beyond the initial
   parameter flag of proc bodies; for a fixed region the first rename (by the
   order above) wins, which is exactly "smallest priority".

## Measured cost

`perf stat -e instructions:u`, cold (`ODINC_NO_CACHE=1`), minimal build:
`odinc check tests/src/bst.odin` = 1.022 B instructions (median). Callgrind on
a `-debug -o:speed` build of the same check: 418.8 M Ir total, of which the
mangle/rewrite family is ~3% (dominated by rewrite_expr_ref_name'2 0.89% +
rewrite_expr_ref_name 0.37% + stmt/stmts ~0.6%).

Synthetic nesting (constant indentation so the text stays linear in K, one
nested const per block level or one nested proc per block level,
K = 8/16/32/64), minimal build, instructions:u, before -> after this pass:

| K | 8 | 16 | 32 | 64 |
| --- | ---: | ---: | ---: | ---: |
| nested consts | 2.62 M -> 2.63 M | 3.88 M -> 3.55 M | 8.54 M -> 5.53 M | 32.00 M -> 10.25 M |
| nested procs | 2.56 M -> 2.63 M | 3.51 M -> 3.71 M | 5.70 M -> 6.41 M | 11.29 M -> 13.97 M |

The const curve was quadratic (3.75x from 32 to 64) because C1 re-walks the
whole subtree once per scope rename; it is now 1.85x per doubling, close to
the linear 2x minus the fixed baseline. The proc case trades a slightly worse
constant (13.97 M vs 11.29 M at K=64) for a design that does not re-walk each
proc body P^2 times: its remaining superlinear term is the per-proc rename
setup (one entry per visible marker). bst, the real-code target, is within
0.4% of the old pass (1.0255 B vs 1.0223 B instructions:u, median of 7).

## The fused pass

`mangle_nested_decls` keeps steps 0-3 (collection, sort, alias collection),
and the name-assignment loop's ORDER (same counter increments, same reuse
search), but the loop only records rename events instead of rewriting:

- `body_events`: (orig, mangled, scope key, priority) from C1.
- `decl_events`: per (kind, idx) region, from C2 (scope = mk's scope) and D
  (scope = alias scope), with priority = 2*marker_order + phase.
- `proc_events`: per nested proc, from C3/C4 and F, consolidated per orig to
  the smallest priority (same shadow flag for one orig), split into a
  signature map (C3/C4 only) and a body map (C3/C4 + F).

Then each region is walked ONCE:

- the body walk mirrors `rewrite_stmt_ref_name` field by field, maintaining
  the scope stack (same scope tree as collect), a per-name stack of active
  renames, and a per-name stack of shadow tokens (pushed by a Var_Decl in a
  list after the statement, by `for` names / `switch` tag for the body lists,
  popped with the list). An occurrence resolves to the innermost active
  rename unless a token newer than the rename's activation applies and was not
  pushed in the rename's own root list.
- marker statements trigger their declaration region: the visible C2/D events
  are the active scope stack; the smallest priority wins per name.
- each nested proc is walked once with its consolidated maps.

Equivalence: rules 1-4 above make the old sequence of per-declaration walks
equal to one resolution per occurrence, and each region walk uses the same
field coverage and visit order as the old rewrite functions, so every
assignment the old passes made is made once with the same final value.
