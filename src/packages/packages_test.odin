package packages

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "../arena"
import "../diag"

// The runtime, intrinsics and builtin packages moved from 'core' to 'base';
// the official compiler still accepts the old spelling and warns.
@(test)
test_deprecated_core_import_alias :: proc(t: ^testing.T) {
	aliases := [?]struct {
		collection, file: string,
		want:              string,
		deprecated:        bool,
	}{
		{"core", "runtime", "base", true},
		{"core", "runtime/foo", "base", true},
		{"core", "intrinsics", "base", true},
		{"core", "builtin", "base", true},
		{"core", "fmt", "", false},
		{"base", "runtime", "", false},
		{"vendor", "runtime", "", false},
	}
	for a in aliases {
		got, deprecated := deprecated_core_collection_alias(a.collection, a.file)
		testing.expect_value(t, got, a.want)
		testing.expect_value(t, deprecated, a.deprecated)
	}

	root := fmt.aprintf("/tmp/odinc-packages-alias-%d", os.get_pid())
	defer delete(root)
	defer os.remove_all(root)
	rt_dir, _ := os.join_path({root, "base", "runtime"}, context.allocator)
	defer delete(rt_dir)
	if err := os.make_directory_all(rt_dir); err != nil {
		testing.fail_now(t, "cannot create test directory")
	}
	rt_file, _ := os.join_path({rt_dir, "runtime.odin"}, context.allocator)
	defer delete(rt_file)
	if err := os.write_entire_file(rt_file, "package runtime\n"); err != nil {
		testing.fail_now(t, "cannot write test file")
	}

	// The alias goes through the collection table, so drive it with ODIN_ROOT.
	old_root, had_root := os.lookup_env("ODIN_ROOT", context.allocator)
	if had_root {
		defer os.set_env("ODIN_ROOT", old_root)
		defer delete(old_root)
	} else {
		defer os.unset_env("ODIN_ROOT")
	}
	if err := os.set_env("ODIN_ROOT", root); err != nil {
		testing.fail_now(t, "cannot set ODIN_ROOT")
	}

	// The loader allocates from context.allocator (an arena per compilation in
	// real use); scope the test the same way so the child allocations are
	// reclaimed together.
	ar := arena.make()
	old_alloc := context.allocator
	context.allocator = arena.allocator(&ar)
	diags: diag.List
	defer {
		diag.destroy(&diags)
		context.allocator = old_alloc
		arena.destroy(&ar)
	}
	ctx := Load_Context{diags = &diags}

	target, ok := resolve_import_target(&ctx, nil, root, "core:runtime", 0)
	defer destroy_resolved_target(&target)
	testing.expect(t, ok, "core:runtime must resolve through the base alias")
	testing.expect(t, strings.has_suffix(target.dir, "/base/runtime"), "core:runtime resolves to base/runtime")
	testing.expect_value(t, len(diags.items), 1)
	if len(diags.items) == 1 {
		testing.expect_value(t, diags.items[0].severity, diag.Severity.Warning)
		testing.expect_value(t, diags.items[0].message, `import "core:runtime" has been deprecated in favour of "base:runtime"`)
	}

	// -vet promotes the deprecation to an error, like the official compiler.
	set_vet_deprecated(true)
	defer set_vet_deprecated(false)
	diag.destroy(&diags)
	target_vet, ok_vet := resolve_import_target(&ctx, nil, root, "core:runtime", 0)
	defer destroy_resolved_target(&target_vet)
	testing.expect(t, ok_vet, "core:runtime still resolves under -vet")
	testing.expect_value(t, len(diags.items), 1)
	if len(diags.items) == 1 {
		testing.expect_value(t, diags.items[0].severity, diag.Severity.Error)
	}
}
