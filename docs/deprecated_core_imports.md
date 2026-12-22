# Deprecated `core:` imports of moved packages

`runtime`, `intrinsics` and `builtin` live in the `base` collection in current
Odin checkouts. The official compiler still accepts the old `core:` spelling
(`core:runtime`, `core:intrinsics`, `core:builtin`, and paths below them such as
`core:runtime/foo`) by resolving them against `base`, and prints:

```text
import "core:runtime" has been deprecated in favour of "base:runtime"
```

Under `-vet` that diagnostic is an error instead of a warning. odinc mirrors
this in the package loader (`src/packages/packages.odin`): the collection name
is rewritten by prefix match before the collection lookup, the deprecation is
recorded as a warning, and `-vet` (the only vet check odinc models) promotes it
to an error. This keeps the documented self-build
(`ODIN_ROOT=... odinc build cmd/odinc`) working on checkouts where
`core/runtime` no longer exists.
