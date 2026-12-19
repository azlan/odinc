package x64

import "core:testing"

// Identities stored in the package emission cache name packages by resolved
// path, so the same package at a different flattened index must canonicalize
// to the same string.
@(test)
test_pkg_canon_name_is_program_independent :: proc(t: ^testing.T) {
	c := Pkg_Emit_Cache{}
	c.package_paths = []string{"/main", "/odin/base/runtime"}

	a := pkg_canon_name(&c, "__pkg1$foo")

	other := Pkg_Emit_Cache{}
	other.package_paths = []string{"/main", "/x", "/y", "/odin/base/runtime"}
	b := pkg_canon_name(&other, "__pkg3$foo")

	testing.expect_value(t, a, b)
	testing.expect(t, a != "__pkg1$foo")

	// An unknown index becomes an unresolved sentinel token, which matches no
	// real package path (conservative: never a wrong package, even though the
	// entry key is index-free).
	c.package_paths = c.package_paths[:1]
	kept := pkg_canon_name(&c, "__pkg1$foo")
	testing.expect_value(t, kept, "\x01?unresolved\x02foo")
	_, materialized := pkg_materialize_name(&c, kept)
	testing.expect(t, !materialized)
}

// A stored identity materializes back to the current program's names, and
// fails (never guesses) when the program does not load the package.
@(test)
test_pkg_materialize_name :: proc(t: ^testing.T) {
	c := Pkg_Emit_Cache{}
	c.package_paths = []string{"/main", "/odin/base/runtime"}

	canon := pkg_canon_name(&c, "__pkg1$foo")
	back, ok := pkg_materialize_name(&c, canon)
	testing.expect(t, ok)
	testing.expect_value(t, back, "__pkg1$foo")

	other := Pkg_Emit_Cache{}
	other.package_paths = []string{"/main", "/somewhere/else"}
	_, ok2 := pkg_materialize_name(&other, canon)
	testing.expect(t, !ok2)
}

// Instantiation keys are length-prefixed: canonicalizing must recompute every
// prefix so that keys differing only in package indices become equal.
@(test)
test_pkg_canon_inst_key :: proc(t: ^testing.T) {
	c := Pkg_Emit_Cache{}
	// Index 12 is the same package as index 1, modelling two programs that
	// discovered packages in a different order.
	c.package_paths = []string{"/main", "/odin/base/runtime", "/m", "/f", "/a", "/b", "/c", "/d", "/e", "/g", "/h", "/i", "/odin/base/runtime"}

	// Same template and bound type, named through different indices and so
	// with different length prefixes.
	a := "i1|s17:__pkg1$_ftoa_fast|o0|b1|t20:p:n:__pkg1$Time_Spec|n0|z0|"
	b := "i1|s18:__pkg12$_ftoa_fast|o0|b1|t21:p:n:__pkg12$Time_Spec|n0|z0|"
	ca := pkg_canon_inst_key(&c, a)
	cb := pkg_canon_inst_key(&c, b)
	testing.expect_value(t, ca, cb)

	// Malformed or later-format keys are returned unchanged.
	bad := "i9|s3:abc|"
	testing.expect_value(t, pkg_canon_inst_key(&c, bad), bad)

	// A string bound may contain the field separators; parsing uses lengths.
	with_value := "i1|s11:__pkg1$wrap|o0|b0|n0|z1|1:S=3:a|b|"
	got := pkg_canon_inst_key(&c, with_value)
	_, made_ok := pkg_materialize_name(&c, got)
	testing.expect(t, made_ok)
}
