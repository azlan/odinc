// Driver glue for the package-level emission cache
// (src/backend/x64/pkg_emit_cache.odin, docs/package_emit_cache.md).
//
// The emission store is keyed by a stable package identity, not by the
// discovery-order flattened index: records name every package by resolved
// path already, so the same package content is the same emitted code in any
// program that places it at any index. It is on by default ("pkg_emit" in
// ODINC_CACHE): every replayed procedure is one the emitter does not have to
// run, and any miss falls back to the emitter.

package driver

import "core:slice"
import x64 "../backend/x64"
import "../packages"

// PACKAGE_EMIT_FORMAT namespaces the package emission key. Bump it when the
// derivation (what is folded into the key) changes.
PACKAGE_EMIT_FORMAT :: "odinc-pkgobj-v2"

@(private)
Pkg_Dep_Key :: struct {
	path: string,
	key:  x64.Pkg_Key,
}

// package_emit_keys derives one key per loaded package for the package
// emission store (index 0, the main package, is never stored and gets a zero
// key). Unlike the interface key it does not fold in the flattened package
// index: an interface payload embeds "__pkgN$" names, but an emission record
// stores every identity by resolved package path, so its entry stays valid
// when the same package gets a different index in another program (or in
// another run of one whose discovery order changed).
//
// key(P) = H(compiler fingerprint, PACKAGE_EMIT_FORMAT, backend,
//            P.path, P.content fingerprint,
//            (dep.path, key(dep))* sorted by dep.path)
//
// The recursive dependency keys preserve the interface key's invalidation
// property: any change to a package or its transitive imports changes every
// importer's key. A package in an import cycle (or importing one) gets a zero
// key: its content cannot be captured, so it must never hit the store.
package_emit_keys :: proc(loaded: ^packages.Loaded, compiler_fp: packages.Fingerprint, backend: x64.Backend) -> []x64.Pkg_Key {
	n := len(loaded.packages)
	keys := make([]x64.Pkg_Key, n)
	if n == 0 {
		return keys
	}
	done := make([]bool, n)
	defer delete(done)
	dep_keys: [dynamic]Pkg_Dep_Key
	defer delete(dep_keys)
	for _ in 0 ..< n {
		progress := false
		for i in 1 ..< n {
			if done[i] {
				continue
			}
			ready := true
			for d in loaded.packages[i].deps {
				if d < 0 || d >= n || !done[d] {
					ready = false
					break
				}
			}
			if !ready {
				continue
			}
			done[i] = true
			progress = true
			p := &loaded.packages[i]
			if p.path == "" {
				continue // stays zero: no stable identity
			}
			resize(&dep_keys, 0)
			usable := true
			for d in p.deps {
				if keys[d] == {} {
					usable = false
					break
				}
				append(&dep_keys, Pkg_Dep_Key{path = loaded.packages[d].path, key = keys[d]})
			}
			if !usable {
				continue
			}
			slice.sort_by(dep_keys[:], proc(a, b: Pkg_Dep_Key) -> bool { return a.path < b.path })
			key := compiler_fp
			packages.fingerprint_add_string(&key, PACKAGE_EMIT_FORMAT)
			packages.fingerprint_add_u64(&key, u64(backend) + 1)
			packages.fingerprint_add_string(&key, p.path)
			packages.fingerprint_add_u64(&key, p.fp.a)
			packages.fingerprint_add_u64(&key, p.fp.b)
			for d in dep_keys {
				packages.fingerprint_add_string(&key, d.path)
				packages.fingerprint_add_u64(&key, d.key.a)
				packages.fingerprint_add_u64(&key, d.key.b)
			}
			keys[i] = x64.Pkg_Key{a = key.a, b = key.b}
		}
		if !progress {
			break
		}
	}
	return keys
}

// package_emit_cache_enabled is the "pkg_emit" ODINC_CACHE feature (on by
// default). It needs the disk cache: entries live under <cache>/pkgobj.
package_emit_cache_enabled :: proc() -> bool {
	return cache_feature_enabled(.Pkg_Emit)
}
