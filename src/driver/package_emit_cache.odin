// Driver glue for the package-level emission cache
// (src/backend/x64/pkg_emit_cache.odin, docs/package_emit_cache.md).
//
// The emission cache reuses the per-package interface key, so a package's
// emitted code is shared by every program that sees the same package content
// at the same flattened index with the same dependencies. It is on by
// default (ODINC_PKG_EMIT_CACHE=0 opts out): every replayed procedure is one
// the emitter does not have to run, and any miss falls back to the emitter.

package driver

import "core:os"
import x64 "../backend/x64"

// package_emit_cache_enabled is ODINC_PKG_EMIT_CACHE (on by default; =0 opts
// out). It needs the disk cache: entries live under <cache>/pkgobj.
package_emit_cache_enabled :: proc() -> bool {
	if cache_disabled() {
		return false
	}
	v, ok := os.lookup_env("ODINC_PKG_EMIT_CACHE", context.allocator)
	return !ok || v != "0"
}
