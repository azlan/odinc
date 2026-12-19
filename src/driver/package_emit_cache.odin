// Driver glue for the package-level emission cache
// (src/backend/x64/pkg_emit_cache.odin, docs/package_emit_cache.md).
//
// The emission cache reuses the per-package interface key, so a package's
// emitted code is shared by every program that sees the same package content
// at the same flattened index with the same dependencies. It is on by
// default ("pkg_emit" in ODINC_CACHE): every replayed procedure is one
// the emitter does not have to run, and any miss falls back to the emitter.

package driver

import x64 "../backend/x64"

// package_emit_cache_enabled is the "pkg_emit" ODINC_CACHE feature (on by
// default). It needs the disk cache: entries live under <cache>/pkgobj.
package_emit_cache_enabled :: proc() -> bool {
	return cache_feature_enabled(.Pkg_Emit)
}
