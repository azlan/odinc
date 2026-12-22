package driver

// Garbage collection for the disk cache (docs/incremental_plan.md, M8.230).
//
// Every entry in <cache>/ embeds the compiler fingerprint in its key: the
// whole-program images, manifests and validation stamps at the top level, the
// per-package interface blobs and prune manifests (iface/, iface/m/), the
// package emission store (pkgobj/), the checker session (session/) and the
// emission replay (emit/). A compiler update therefore makes every existing
// entry unreachable, but nothing ever removed them: the cache grew without
// bound (multi-GB on a developer machine).
//
// cache_gc_maybe runs once per process at cache open. It keeps a short LRU of
// recently used compiler fingerprints in <cache>/gc.state:
//   - an entry for a fingerprint that falls out of the LRU is swept: entries
//     cannot be attributed to one fingerprint from their hashed names, so all
//     entries older than the grace window go together (they are dead for the
//     new compiler anyway),
//   - at most once per GC_INTERVAL_SEC it enforces a size budget
//     (ODINC_CACHE_MAX_MB, default 2048, 0 = no budget) by evicting the
//     least-recently-modified entries,
//   - files modified within GC_MIN_AGE_SEC are never deleted: they are the
//     in-flight writes of concurrent builds,
//   - a sweep is skipped entirely while a live incremental daemon holds its
//     shared lock on <cache>/.daemon.lock (daemons keep entries in use).
//
// <cache>/.gc.lock serializes collectors between processes. Every deletion is
// of an entry file (32 hex digits + .bin/.man/.val/.lock/tmp suffix), never of
// an unknown file, and package emission entries are only removed while their
// side lock file is not held by a writer. Writes are atomic renames, so a
// reader that loses its file mid-read is unaffected.
//
// ODINC_CACHE=...,-gc opts out (ODINC_NO_CACHE disables everything).

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:sys/linux"
import "../packages"

@(private)
GC_STATE_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'G', 'C', '0', '1'}

@(private)
GC_STATE_VERSION :: u32(1)

// magic(8) + version(4) + count(4) + last sweep unix seconds(8) + count * 16
@(private)
GC_STATE_HEADER :: 24

// Compiler fingerprints remembered as "recently used". Alternating between a
// few compilers (a stable install plus a dev build) must not make each of them
// wipe the other's entries; a fingerprint only falls out after this many newer
// ones appeared.
@(private)
GC_MAX_RECENT_FP :: 4

@(private)
GC_MIN_AGE_SEC :: 10 * 60

@(private)
GC_INTERVAL_SEC :: 60 * 60

@(private)
GC_MAX_BYTES_DEFAULT :: u64(2048) * 1024 * 1024

@(private)
Cache_Gc_State :: struct {
	// Newest first.
	recent:  [GC_MAX_RECENT_FP]packages.Fingerprint,
	count:   int,
	last_gc: i64,
}

@(private)
gc_now :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

@(private)
gc_state_path :: proc(dir: string) -> string {
	return fmt.aprintf("%s/gc.state", dir)
}

@(private)
gc_state_read :: proc(dir: string) -> (st: Cache_Gc_State, ok: bool) {
	path := gc_state_path(dir)
	defer delete(path)
	buf, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return
	}
	defer delete(buf)
	if len(buf) < GC_STATE_HEADER {
		return
	}
	magic := GC_STATE_MAGIC
	for i in 0 ..< 8 {
		if buf[i] != magic[i] {
			return
		}
	}
	if read_u32_le(buf, 8) != GC_STATE_VERSION {
		return
	}
	count := int(read_u32_le(buf, 12))
	if count < 0 || count > GC_MAX_RECENT_FP || len(buf) != GC_STATE_HEADER + count * 16 {
		return
	}
	st.count = count
	st.last_gc = i64(read_u64_le(buf, 16))
	for i in 0 ..< count {
		st.recent[i].a = read_u64_le(buf, GC_STATE_HEADER + i * 16)
		st.recent[i].b = read_u64_le(buf, GC_STATE_HEADER + i * 16 + 8)
	}
	ok = true
	return
}

@(private)
gc_state_write :: proc(dir: string, st: Cache_Gc_State) {
	path := gc_state_path(dir)
	defer delete(path)
	buf := make([]u8, GC_STATE_HEADER + st.count * 16)
	defer delete(buf)
	magic := GC_STATE_MAGIC
	for i in 0 ..< 8 {
		buf[i] = magic[i]
	}
	write_u32_le(buf, 8, GC_STATE_VERSION)
	write_u32_le(buf, 12, u32(st.count))
	write_u64_le(buf, 16, u64(max(st.last_gc, 0)))
	for i in 0 ..< st.count {
		write_u64_le(buf, GC_STATE_HEADER + i * 16, st.recent[i].a)
		write_u64_le(buf, GC_STATE_HEADER + i * 16 + 8, st.recent[i].b)
	}
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	defer delete(tmp)
	if err := os.write_entire_file(tmp, buf, os.Permissions_Read_All + {.Write_User}); err != nil {
		os.remove(tmp)
		return
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
	}
}

@(private)
gc_recent_has :: proc(st: ^Cache_Gc_State, fp: packages.Fingerprint) -> bool {
	for i in 0 ..< st.count {
		if st.recent[i] == fp {
			return true
		}
	}
	return false
}

// gc_recent_push moves fp to the front of the LRU. evicted reports that the
// list was full, so the caller cannot attribute the cache entries to the
// remaining fingerprints anymore and should sweep.
@(private)
gc_recent_push :: proc(st: ^Cache_Gc_State, fp: packages.Fingerprint) -> (evicted: bool) {
	pos := -1
	for i in 0 ..< st.count {
		if st.recent[i] == fp {
			pos = i
			break
		}
	}
	if pos >= 0 {
		for i := pos; i > 0; i -= 1 {
			st.recent[i] = st.recent[i - 1]
		}
		st.recent[0] = fp
		return false
	}
	if st.count == GC_MAX_RECENT_FP {
		evicted = true
		st.count -= 1
	}
	for i := st.count; i > 0; i -= 1 {
		st.recent[i] = st.recent[i - 1]
	}
	st.recent[0] = fp
	st.count += 1
	if evicted {
		st.count = 1
	}
	return
}

// gc_max_bytes reads ODINC_CACHE_MAX_MB (0 disables the size budget).
@(private)
gc_max_bytes :: proc() -> u64 {
	v, ok := os.lookup_env("ODINC_CACHE_MAX_MB", context.allocator)
	if !ok || v == "" {
		return GC_MAX_BYTES_DEFAULT
	}
	defer delete(v)
	mb, parse_ok := strconv.parse_u64(v)
	if !parse_ok {
		return GC_MAX_BYTES_DEFAULT
	}
	return mb * 1024 * 1024
}

@(private)
gc_debug :: proc() -> bool {
	if v, ok := os.lookup_env("ODINC_DEBUG_CACHE_GC", context.allocator); ok && v != "" && v != "0" {
		return true
	}
	return false
}

// gc_lock_file opens path and takes an fcntl lock of the given kind. The lock
// lives as long as the returned file (POSIX locks are released on close or
// process exit), so callers keep it open for the critical section. nil means
// the lock could not be taken: another process holds it.
@(private)
gc_lock_file :: proc(path: string, kind: linux.FLock_Type, blocking: bool) -> ^os.File {
	f, err := os.open(path, {.Read, .Write, .Create}, os.Permissions_Read_All + {.Write_User})
	if err != nil {
		return nil
	}
	fl := linux.FLock{type = kind, whence = .SET}
	errno: linux.Errno
	if blocking {
		errno = linux.fcntl_setlkw(linux.Fd(os.fd(f)), linux.F_SETLKW, &fl)
	} else {
		errno = linux.fcntl_setlk(linux.Fd(os.fd(f)), linux.F_SETLK, &fl)
	}
	if errno != .NONE {
		os.close(f)
		return nil
	}
	return f
}

// cache_gc_lock_try takes the collector lock (non-blocking): nil when another
// process is already collecting.
@(private)
cache_gc_lock_try :: proc(dir: string) -> ^os.File {
	path := fmt.aprintf("%s/.gc.lock", dir)
	defer delete(path)
	return gc_lock_file(path, .WRLCK, false)
}

// cache_daemon_lock_shared is held by an incremental daemon for its lifetime.
// Best effort: when a collector holds the exclusive side, the daemon runs
// without the lock rather than stalling its spawn.
cache_daemon_lock_shared :: proc() -> ^os.File {
	dir := cache_dir()
	path := fmt.aprintf("%s/.daemon.lock", dir)
	defer delete(path)
	return gc_lock_file(path, .RDLCK, false)
}

// gc_daemon_lock_try takes the daemon lock exclusively: nil while any live
// daemon holds its shared side.
@(private)
gc_daemon_lock_try :: proc(dir: string) -> ^os.File {
	path := fmt.aprintf("%s/.daemon.lock", dir)
	defer delete(path)
	return gc_lock_file(path, .WRLCK, false)
}

// Gc_Entry_Kind classifies a cache file name. Only names the cache itself
// writes are ever deleted: 32 lowercase hex digits (one fingerprint) followed
// by an entry suffix.
@(private)
Gc_Entry_Kind :: enum {
	Other,
	Entry, // .bin / .man / .val
	Lock,  // .bin.lock (package emission side lock)
	Temp,  // .bin.tmp.<pid> and friends: an in-flight atomic write
}

@(private)
gc_entry_kind :: proc(name: string) -> Gc_Entry_Kind {
	if len(name) < 32 {
		return .Other
	}
	for i in 0 ..< 32 {
		c := name[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return .Other
		}
	}
	rest := name[32:]
	switch {
	case rest == ".bin" || rest == ".man" || rest == ".val":
		return .Entry
	case rest == ".bin.lock":
		return .Lock
	case strings.has_prefix(rest, ".bin.tmp."),
	     strings.has_prefix(rest, ".man.tmp."),
	     strings.has_prefix(rest, ".val.tmp."):
		return .Temp
	}
	return .Other
}

@(private)
Gc_Candidate :: struct {
	path:  string,
	size:  u64,
	mtime: i64,
}

@(private)
Gc_Ctx :: struct {
	now:        i64,
	min_age:    i64,
	max_bytes:  u64,
	wipe:       bool,
	collect:    bool,
	total:      u64,
	deleted:    int,
	candidates: [dynamic]Gc_Candidate,
}

// gc_remove_entry removes one entry by directory and base name. A package
// emission entry has a side lock file: a writer holding it is doing a
// read-merge-write, so the entry must stay. The lock is acquired before the
// removal and the lock file is removed together with its entry (a future
// writer creates a fresh one).
@(private)
gc_remove_entry :: proc(dir, name: string) -> bool {
	path := fmt.aprintf("%s/%s", dir, name)
	defer delete(path)
	lock_path := fmt.aprintf("%s.lock", path)
	defer delete(lock_path)
	lock: ^os.File = nil
	if os.exists(lock_path) {
		lock = gc_lock_file(lock_path, .WRLCK, false)
		if lock == nil {
			return false
		}
	}
	defer if lock != nil {
		os.close(lock)
	}
	if os.remove(path) != nil {
		return false
	}
	if lock != nil {
		os.remove(lock_path)
	}
	return true
}

@(private)
gc_remove_path :: proc(path: string) -> bool {
	i := strings.last_index_byte(path, '/')
	if i < 0 {
		return false
	}
	return gc_remove_entry(path[:i], path[i + 1:])
}

// gc_consider_file accounts one regular file of the walk: in-flight temp files
// and entries are handled here, orphan locks after the directory listing (they
// need the sibling entry's decision first).
@(private)
gc_consider_file :: proc(dir: string, fi: os.File_Info, ctx: ^Gc_Ctx) {
	kind := gc_entry_kind(fi.name)
	if kind == .Other || kind == .Lock {
		return
	}
	mtime := time.to_unix_seconds(fi.modification_time)
	age := ctx.now - mtime
	size := u64(fi.size)
	if kind == .Temp {
		if age > ctx.min_age {
			if os.remove(fi.fullpath) == nil {
				ctx.deleted += 1
			}
		}
		return
	}
	if age <= ctx.min_age {
		// Possibly in flight in another process: never a victim.
		ctx.total += size
		return
	}
	if ctx.wipe {
		if gc_remove_entry(dir, fi.name) {
			ctx.deleted += 1
			return
		}
		// A busy lock keeps the entry for now; it still counts in the total.
	}
	ctx.total += size
	if ctx.collect {
		append(&ctx.candidates, Gc_Candidate{path = strings.clone(fi.fullpath, context.allocator), size = size, mtime = mtime})
	}
}

// gc_consider_locks removes lock files whose entry is already gone and which
// no writer holds.
@(private)
gc_consider_locks :: proc(dir: string, fis: []os.File_Info, ctx: ^Gc_Ctx) {
	for fi in fis {
		if fi.type != .Regular || gc_entry_kind(fi.name) != .Lock {
			continue
		}
		if ctx.now - time.to_unix_seconds(fi.modification_time) <= ctx.min_age {
			continue
		}
		bin := fi.fullpath[:len(fi.fullpath) - len(".lock")]
		if os.exists(bin) {
			continue
		}
		lock := gc_lock_file(fi.fullpath, .WRLCK, false)
		if lock == nil {
			continue
		}
		os.remove(fi.fullpath)
		os.close(lock)
	}
}

@(private)
gc_walk :: proc(dir: string, ctx: ^Gc_Ctx) {
	fis, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	for fi in fis {
		switch fi.type {
		case .Directory:
			gc_walk(fi.fullpath, ctx)
		case .Regular:
			gc_consider_file(dir, fi, ctx)
		case .Undetermined, .Symlink, .Named_Pipe, .Socket, .Block_Device, .Character_Device:
			// Not cache entries.
		}
	}
	gc_consider_locks(dir, fis, ctx)
}

// cache_gc_sweep walks dir and reclaims space. In wipe mode every entry older
// than min_age goes first (they belong to an evicted compiler fingerprint);
// then, while the total exceeds max_bytes, the least-recently-modified
// remaining entries are evicted. Entries within min_age are never victims.
// The caller holds the collector lock and the daemon lock.
@(private)
cache_gc_sweep :: proc(dir: string, max_bytes: u64, min_age: i64, wipe: bool) -> (deleted: int, total: u64) {
	ctx := Gc_Ctx{
		now       = gc_now(),
		min_age   = min_age,
		max_bytes = max_bytes,
		wipe      = wipe,
		collect   = max_bytes > 0,
	}
	defer {
		for c in ctx.candidates {
			delete(c.path)
		}
		delete(ctx.candidates)
	}
	gc_walk(dir, &ctx)
	if ctx.collect && ctx.total > ctx.max_bytes {
		slice.sort_by(ctx.candidates[:], proc(a, b: Gc_Candidate) -> bool {
			// Oldest first.
			return a.mtime < b.mtime
		})
		for c in ctx.candidates {
			if ctx.total <= ctx.max_bytes {
				break
			}
			if gc_remove_path(c.path) {
				ctx.total -= c.size
				ctx.deleted += 1
			}
		}
	}
	return ctx.deleted, ctx.total
}

@(private)
cache_gc_ran: bool

// cache_gc_maybe is the cache-open hook: one cheap state read per process, and
// a sweep only when the compiler fingerprint set changed or the size check is
// due. Every path is best effort - a cache that cannot be collected is still a
// valid cache.
cache_gc_maybe :: proc(compiler_fp: packages.Fingerprint) {
	if cache_gc_ran {
		return
	}
	cache_gc_ran = true
	if !cache_feature_enabled(.Gc) {
		return
	}
	dir := cache_dir()
	defer delete(dir)
	max_bytes := gc_max_bytes()
	now := gc_now()
	st, ok := gc_state_read(dir)
	if ok && gc_recent_has(&st, compiler_fp) && now - st.last_gc < GC_INTERVAL_SEC {
		return
	}
	// The cache directory may not exist yet on the very first run: create it
	// so the fingerprint is recorded from the start (the build itself is
	// about to write entries there anyway).
	os.make_directory_all(dir)
	lock := cache_gc_lock_try(dir)
	if lock == nil {
		return
	}
	defer os.close(lock)
	// Another process may have collected and updated the state meanwhile.
	st, ok = gc_state_read(dir)
	changed := !ok || !gc_recent_has(&st, compiler_fp)
	size_due := max_bytes > 0 && now - st.last_gc >= GC_INTERVAL_SEC
	if !changed && !size_due {
		return
	}
	wipe := false
	if changed {
		wipe = gc_recent_push(&st, compiler_fp)
	}
	if !wipe && !size_due {
		gc_state_write(dir, st)
		return
	}
	daemon := gc_daemon_lock_try(dir)
	if daemon == nil {
		// A live daemon keeps entries in use: leave the state untouched so a
		// later process retries the sweep with the same decision.
		return
	}
	deleted, total := cache_gc_sweep(dir, max_bytes, GC_MIN_AGE_SEC, wipe)
	os.close(daemon)
	st.last_gc = now
	gc_state_write(dir, st)
	if gc_debug() {
		fmt.eprintfln("cache gc: sweep%s, %d file(s) removed, %d MB left", " (fingerprint change)" if wipe else "", deleted, total / (1024 * 1024))
	}
}
