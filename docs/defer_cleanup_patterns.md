# Deferred cleanup and ownership

Odin evaluates a deferred call's **arguments at scope exit**, not when `defer` is
written. `defer f(x)` is therefore `at exit: f(x_as_it_is_then)`, and a deferred
block `defer { f(x) }` likewise reads the final values of everything it mentions.

This bit the SSA backend once (M8.11): a peephole pass wrote

```odin
out := make([dynamic]M_Instr, 0, len(fn.insts))
defer delete(fn.insts)          // reads fn.insts AT EXIT
...
fn.insts = out                 // ... which is now `out`
```

so the pass freed the slice it had just produced and every later encoder read
freed MIR, while the original slice leaked.

## Rules of thumb

- **Value argument (`delete(x)`, `free(x)`, `close(fd)`):** the deferred call
  disposes the *final* value of `x`. If `x` is rebound in the scope, the old
  value leaks and the new one is disposed (possibly while someone else owns it).
  Capture the original (`old := x; defer delete(old)`) or free at the rebind
  site (`delete(x); x = new`).
- **Pointer argument (`destroy(&x)`, `deinit(&x)`):** the call operates on `x`
  itself at exit, so it is correct when `x` starts zero and is assigned once
  (the final value is the only owner). It is still wrong if `x` is rebound from
  a non-zero owner, or if the final value is handed off to something that
  outlives the scope.
- **Ownership transfer:** zero the local after handing it off
  (`session.out = x; x = {}`), so the deferred cleanup sees an empty value.
  Reassigning `x = {}` without transferring first leaks.
- **Defer blocks** follow the same rules for every variable they mention; a
  block declared before fields are initialized is fine only if each field is
  assigned once from zero.
- A deliberate `delete(x); x = nil` before exit is not a bug: the deferred
  `delete` then sees `nil` and does nothing. Do not "fix" such guards.

`tools/defer_sweep.py <dirs...>` approximates this sweep: it brace-matches each
`defer` to its enclosing block and reports rebinding of a deferred expression
(BUG) or address-taking after the defer (WARN). Struct literals (`field = field`)
and fills through a pointer (`append(&x, ...)`) show up as noise and need manual
review.
