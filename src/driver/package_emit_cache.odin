// Driver glue for the package-level emission cache
// (src/backend/x64/pkg_emit_cache.odin, docs/package_emit_cache.md).
//
// The emission cache reuses the per-package interface key, so a package's
// emitted code is shared by every program that sees the same package content
// at the same flattened index with the same dependencies. It is off by
// default: builds still need bodies for everything and this cache is only a
// first validated slice.

package driver

import "core:os"
import x64 "../backend/x64"

// package_emit_cache_enabled is ODINC_PKG_EMIT_CACHE=1 (off by default). It
// needs the disk cache: entries live under <cache>/pkgobj.
package_emit_cache_enabled :: proc() -> bool {
	if cache_disabled() {
		return false
	}
	v, ok := os.lookup_env("ODINC_PKG_EMIT_CACHE", context.allocator)
	return ok && v != "" && v != "0"
}
