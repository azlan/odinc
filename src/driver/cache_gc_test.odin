package driver

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "../packages"

// The cache collector is policy over plain files: these cases pin the naming
// filter (only the cache's own entry files are ever deleted), the fingerprint
// LRU state, the grace window (in-flight writes survive), the fingerprint
// sweep and the size-budget eviction order.

@(private)
gc_test_root :: proc(t: ^testing.T, name: string) -> string {
	dir := fmt.aprintf("/tmp/odinc-gc-test-%s-%d", name, os.get_pid())
	if os.exists(dir) {
		gc_test_remove_tree(dir)
	}
	if err := os.make_directory_all(dir); err != nil {
		testing.fail_now(t, "cannot create test directory")
	}
	return dir
}

@(private)
gc_test_remove_tree :: proc(dir: string) {
	fis, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	for fi in fis {
		if fi.type == .Directory {
			gc_test_remove_tree(fi.fullpath)
		} else {
			os.remove(fi.fullpath)
		}
	}
	os.remove(dir)
}

@(private)
gc_test_file :: proc(t: ^testing.T, dir, name: string, size: int, age_seconds: i64) -> string {
	path := fmt.aprintf("%s/%s", dir, name)
	data := make([]u8, size)
	defer delete(data)
	for i in 0 ..< size {
		data[i] = u8('a' + i % 26)
	}
	if err := os.write_entire_file(path, data, os.Permissions_Read_All + {.Write_User}); err != nil {
		testing.fail_now(t, "cannot write test file")
	}
	if age_seconds != 0 {
		now := time.now()
		tm := time.time_add(now, -time.Duration(age_seconds) * time.Second)
		os.chtimes(path, tm, tm)
	}
	return path
}

@(private)
gc_test_name :: proc(i: int, suffix: string) -> string {
	// A valid entry name: 32 lowercase hex digits + suffix.
	return fmt.aprintf("%08x%08x%08x%08x%s", u32(i + 1), u32(0xdeadbeef), u32(0x12345678), u32(i * 2654435761), suffix)
}

@(test)
test_cache_gc_entry_kind :: proc(t: ^testing.T) {
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.bin"), Gc_Entry_Kind.Entry)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.man"), Gc_Entry_Kind.Entry)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.val"), Gc_Entry_Kind.Entry)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.bin.lock"), Gc_Entry_Kind.Lock)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.bin.tmp.4242"), Gc_Entry_Kind.Temp)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.man.tmp.4242"), Gc_Entry_Kind.Temp)
	// Anything else in the directory is not ours to delete.
	testing.expect_value(t, gc_entry_kind("gc.state"), Gc_Entry_Kind.Other)
	testing.expect_value(t, gc_entry_kind(".daemon.lock"), Gc_Entry_Kind.Other)
	testing.expect_value(t, gc_entry_kind("notes.txt"), Gc_Entry_Kind.Other)
	testing.expect_value(t, gc_entry_kind("0123456789ABCDEF0123456789abcdef.bin"), Gc_Entry_Kind.Other)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcde.bin"), Gc_Entry_Kind.Other)
	testing.expect_value(t, gc_entry_kind("0123456789abcdef0123456789abcdef.tmp"), Gc_Entry_Kind.Other)
}

@(test)
test_cache_gc_state_roundtrip :: proc(t: ^testing.T) {
	dir := gc_test_root(t, "state")
	defer {
		gc_test_remove_tree(dir)
		delete(dir)
	}
	fp1 := packages.Fingerprint{a = 1, b = 2}
	fp2 := packages.Fingerprint{a = 3, b = 4}
	fp3 := packages.Fingerprint{a = 5, b = 6}
	st: Cache_Gc_State
	st.last_gc = 12345
	testing.expect(t, !gc_recent_push(&st, fp1), "first push must not evict")
	testing.expect(t, !gc_recent_push(&st, fp2), "second push must not evict")
	gc_state_write(dir, st)
	back, ok := gc_state_read(dir)
	testing.expect(t, ok, "state must round-trip")
	testing.expect_value(t, back.count, 2)
	testing.expect_value(t, back.last_gc, i64(12345))
	testing.expect(t, gc_recent_has(&back, fp1) && gc_recent_has(&back, fp2), "both fingerprints must be remembered")
	testing.expect(t, !gc_recent_has(&back, fp3), "unused fingerprint must not be remembered")
	// Re-using a remembered fingerprint moves it to the front without evicting.
	testing.expect(t, !gc_recent_push(&back, fp1), "a remembered push must not evict")
	testing.expect(t, back.recent[0] == fp1, "remembered fingerprint must move to the front")
	// Filling the list: the last push that overflows reports the eviction.
	for i in 0 ..< GC_MAX_RECENT_FP - 2 {
		testing.expect(t, !gc_recent_push(&back, packages.Fingerprint{a = u64(100 + i), b = 0}), "push below capacity must not evict")
	}
	testing.expect(t, gc_recent_push(&back, packages.Fingerprint{a = 999, b = 0}), "a push over capacity must report the eviction")
	testing.expect_value(t, back.count, 1)
	testing.expect(t, back.recent[0] == packages.Fingerprint{a = 999, b = 0}, "only the current fingerprint survives an eviction")
	// A missing or corrupt state is "no state", not an error.
	os.remove(fmt.aprintf("%s/gc.state", dir))
	if _, gone := gc_state_read(dir); gone {
		testing.fail_now(t, "missing state must read as absent")
	}
}

@(test)
test_cache_gc_sweep_wipe :: proc(t: ^testing.T) {
	dir := gc_test_root(t, "wipe")
	defer {
		gc_test_remove_tree(dir)
		delete(dir)
	}
	pkgobj := fmt.aprintf("%s/pkgobj", dir)
	iface := fmt.aprintf("%s/iface/m", dir)
	os.make_directory_all(pkgobj)
	os.make_directory_all(iface)

	old_bin := gc_test_file(t, dir, gc_test_name(1, ".bin"), 1000, 3600)
	old_man := gc_test_file(t, dir, gc_test_name(2, ".man"), 500, 3600)
	old_iface := gc_test_file(t, iface, gc_test_name(3, ".bin"), 700, 3600)
	fresh_bin := gc_test_file(t, dir, gc_test_name(4, ".bin"), 900, 0)
	// In-flight writes: a fresh temp file must survive, a stale one must not.
	fresh_tmp := gc_test_file(t, dir, gc_test_name(5, ".bin.tmp.111"), 100, 0)
	old_tmp := gc_test_file(t, dir, gc_test_name(6, ".bin.tmp.222"), 100, 3600)
	// Not an entry: never deleted, whatever its age.
	unrelated := gc_test_file(t, dir, "notes.txt", 100, 3600)
	// A package emission entry with its side lock: both go.
	old_pkg := gc_test_file(t, pkgobj, gc_test_name(7, ".bin"), 800, 3600)
	old_pkg_lock := gc_test_file(t, pkgobj, gc_test_name(7, ".bin.lock"), 0, 3600)
	// An orphan lock (its entry is gone) goes too.
	orphan_lock := gc_test_file(t, pkgobj, gc_test_name(8, ".bin.lock"), 0, 3600)

	deleted, total := cache_gc_sweep(dir, 0, GC_MIN_AGE_SEC, true)
	testing.expect(t, !os.exists(old_bin), "old image entry must be swept")
	testing.expect(t, !os.exists(old_man), "old manifest must be swept")
	testing.expect(t, !os.exists(old_iface), "old interface entry must be swept")
	testing.expect(t, os.exists(fresh_bin), "an entry within the grace window must survive")
	testing.expect(t, os.exists(fresh_tmp), "a fresh in-flight write must survive")
	testing.expect(t, !os.exists(old_tmp), "a stale in-flight write must be swept")
	testing.expect(t, os.exists(unrelated), "a file that is not a cache entry must never be deleted")
	testing.expect(t, !os.exists(old_pkg), "an old package entry must be swept")
	testing.expect(t, !os.exists(old_pkg_lock), "its side lock goes with it")
	testing.expect(t, !os.exists(orphan_lock), "an orphan lock must be swept")
	testing.expect_value(t, total, u64(900))
	testing.expect_value(t, deleted, 5)
}

@(test)
test_cache_gc_sweep_budget :: proc(t: ^testing.T) {
	dir := gc_test_root(t, "budget")
	defer {
		gc_test_remove_tree(dir)
		delete(dir)
	}
	// Five old 1000-byte entries, each older than the previous one, plus one
	// fresh entry that is never a victim.
	paths: [5]string
	for i in 0 ..< 5 {
		paths[i] = gc_test_file(t, dir, gc_test_name(i, ".bin"), 1000, i64(3000 + i * 60))
	}
	fresh := gc_test_file(t, dir, gc_test_name(9, ".bin"), 1000, 0)

	// Budget: room for the fresh entry plus two old ones.
	_, total := cache_gc_sweep(dir, 3 * 1000, GC_MIN_AGE_SEC, false)
	testing.expect(t, os.exists(fresh), "the fresh entry must survive the budget")
	testing.expect(t, !os.exists(paths[4]), "the oldest entry must go first")
	testing.expect(t, !os.exists(paths[3]), "then the next oldest")
	testing.expect(t, os.exists(paths[0]), "the newest old entries stay while under budget")
	testing.expect(t, total <= 3 * 1000, "the sweep must reach the budget")

	// A budget smaller than the protected files still deletes nothing within
	// the grace window.
	_, total = cache_gc_sweep(dir, 1, GC_MIN_AGE_SEC, false)
	testing.expect(t, os.exists(fresh), "the fresh entry is never evicted")
	testing.expect(t, total >= 1000, "protected bytes still count in the total")
}

@(test)
test_cache_gc_sweeps_entry_with_lock :: proc(t: ^testing.T) {
	dir := gc_test_root(t, "lock")
	defer {
		gc_test_remove_tree(dir)
		delete(dir)
	}
	pkgobj := fmt.aprintf("%s/pkgobj", dir)
	os.make_directory_all(pkgobj)
	entry := gc_test_file(t, pkgobj, gc_test_name(11, ".bin"), 1000, 3600)
	lock := gc_test_file(t, pkgobj, gc_test_name(11, ".bin.lock"), 0, 3600)

	// No writer holds the side lock: entry and lock are removed together.
	// (With a writer holding it, gc_remove_entry leaves both alone; fcntl
	// locks are per process, so that case cannot be staged in-process.)
	deleted, _ := cache_gc_sweep(dir, 0, GC_MIN_AGE_SEC, true)
	testing.expect(t, !os.exists(entry), "an unlocked package entry must be swept")
	testing.expect(t, !os.exists(lock), "its side lock must go with it")
	testing.expect_value(t, deleted, 1)
}
