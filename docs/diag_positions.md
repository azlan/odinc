# Diagnostic file/position attribution

A diagnostic must point at the exact `file:line:col` the reference compiler
blames. This note describes the position model, the attribution machinery, the
differential harness that measures it and the remaining classified gaps.

## Position model

Positions are `int` byte offsets **within one source file**. Every file starts
at offset 0, so the same number means different places in different files, and
an offset alone cannot be rendered as a location: the file identity is part of
the position's meaning.

Until this work, `diag.Item` carried only `pos` (plus an optional explicit
`file`/`line`/`col` for loader diagnostics), and `report_diagnostic` mapped the
offset against the entry file. Any checker diagnostic from an imported package
(or from a second entry file) was therefore printed with the main file's path
and a line/column computed from an offset into a different text - wrong file,
wrong line, wrong column. `docs/selfcheck_packages.md` recorded this as a
known leftover.

## Fix

The file identity now travels with the diagnostic:

- `diag.Item` gained `source_id` (and `note_source_id` for the `at ...` note
  line). `diag.List` gained an ambient `source_id` that `add`/`add_message`/
  `add_note`/`add_warning` stamp into every item, plus a `Source_Map`: an array
  of `{path, text}` indexed by source id, owned by the list and freed by
  `diag.destroy`.
- The package loader already numbers every parsed file (`source_id` on
  declarations, used for nested-declaration ownership): entry files are
  `1..len(entry.files)` (the first entry file is 1), imported files follow in
  discovery order. `merge_into_main` builds the source map with the same
  numbering (path cloned, text borrowed from the load), and the driver fills
  the entry files' entries - the loader never reads those.
- The checker sets the ambient id from the declaration it is checking:
  `check_apd_body` (every procedure body), `instantiate_generic` (a template
  body instantiated from elsewhere), `resolve_const` (a constant's own
  evaluation, including nested constants), the unused-constant validation and
  `const_decl_type_id`, `layout_struct` and top-level name registration. Nested
  checks save and restore it, so an instantiation inside a body is attributed
  to the template's file and the caller resumes with its own.
- `report_diagnostic` resolves `source_id` through the map; the main file is
  the fallback only when a position carries no identity (loader errors before
  the merge, diagnostics from a check that never loaded packages).

`diag.clear` (items only, keep the map) exists because the build path discards
a failed session-resume attempt's diagnostics and keeps checking the same
program.

## Differential harness

`tools/diag_positions.py` generates 19 small packages (2-4 files, most with
one imported local package) containing deliberate errors at known positions:
undeclared identifier, type mismatch, wrong argument count/type, invalid field
access, duplicate declaration, invalid union case, bad array length, division
by zero in a constant, plus multi-error variants. Each case runs

- the oracle: `odin check main.odin -file` (or `odin check .` for directory
  entries),
- odinc: `odinc check main.odin` (or `odinc check .`),

and compares the reported `{file, line, col, message-class}` sets - not the
message text. Mismatch classes: `wrong-file`, `wrong-line`, `wrong-col`,
`missing`, `extra` (and `class` when both blame the same position with a
differently-worded diagnostic, informational). `-v` prints both raw outputs,
`-k` filters by case name, `--keep` keeps the scratch tree.

## Before/after

| case | before | after |
| --- | --- | --- |
| imported_undeclared | `main.odin:4:15` (oracle `lib/lib.odin:4:12`) | match |
| imported_second_file | `main.odin:4:18` (oracle `lib/b.odin:4:12`) | match |
| imported_local_call | `main.odin:6:1` (oracle `lib/lib.odin:6:12`) | match |
| imported_mismatch | `main.odin:4:5` (oracle `lib/lib.odin:3:12`) | same file, return keyword vs expression |
| imported_field | field error not reported (body unreached after a failed call) | same |
| imported_arg_count | col 16 (paren) vs oracle col 9 (callee) | same |
| imported_array_len | `main.odin:2:13` (oracle `lib/lib.odin:3:7`) | `lib/lib.odin:3:6` |
| imported_div_zero | `main.odin:3:4` + cascade (oracle `lib/lib.odin:3:6`, `3:11`) | `lib/lib.odin:3:1` + message shape |
| imported_dup_decl | `main.odin:2:7` (oracle `lib/lib.odin:3:1`) | `lib/lib.odin:3:1` |
| imported_struct_field_type | `main.odin:3:8` (oracle `lib/lib.odin:3:8`) | `lib/lib.odin:3:8` |
| imported_const_undeclared | `main.odin:2:5` (oracle `lib/lib.odin:2:6`) | `lib/lib.odin:2:6` |
| imported_dup_proc | not reported | not reported |
| entry_second_file_const | `main.odin:2:6` (oracle `consts.odin:2:6`) | `consts.odin:2:6` |
| multi_errors | lib errors mapped to `main.odin` | all files correct |
| multi_errors_entry | `second.odin` error mapped to `main.odin` | `second.odin:3:12` |

`entry_second_file` (a directory entry, error in the second entry file) used
to "match" by accident: the fallback file was the first entry file in
directory order, which happened to be the error's file. It still matches, now
because of the source id.

Every case that previously printed the wrong file now prints the oracle's file.

## Classified leftovers (baseline of the harness)

These are not file-attribution bugs; the harness records them as known so a
new class still fails:

- **Reachability**: the oracle checks the body of a procedure whose call
  already failed to type-check (`imported_field`); odinc only checks reached
  procedures after a successful call resolution. Missing diagnostic.
- **Proc-group duplicates**: two procedures with identical signatures in one
  group are not diagnosed at all (`imported_dup_proc`); the oracle reports a
  redeclaration.
- **Position choice within the right file**: the return-type mismatch is
  reported at the `return` keyword (oracle: the expression), a bad argument
  count at the call paren (oracle: the callee name), and a field error one
  column off.
- **Message shape**: division by zero reports the constant wrapper instead of
  the value expression; an undeclared constant says `'missing' is not a
  constant` instead of `Undeclared name`.
- **Cascades**: odinc reports an extra "constant 'K' is not a compile-time
  constant" after an undeclared name, and an extra undeclared identifier when
  a failed declaration did not introduce its name (the oracle keeps it in
  scope).

## Gaps

- Diagnostics from a check that does not load packages (a re-check served by
  the incremental session) have no source map and fall back to the main file.
  In practice the daemon only prints messages on success; a failed daemon check
  falls back to the full path, which has the map.
- `note_source_id` is the ambient id at the note's site, so a redeclaration
  note whose two declarations are in different files can name the primary's
  file for the note. The harness does not cover it; the note positions of
  cross-file proc-group members are the only reachable case today.
