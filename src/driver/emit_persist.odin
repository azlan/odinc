// Persistent emission replay for builds.
//
// The incremental daemon keeps the previous module's emission state in memory
// (x64.Emit_Cache) and replays unchanged procedures after an edit. This file
// persists that state on disk so a fresh `odinc build` process - with no
// daemon running - can resume from it:
//
//     key   = H(compiler fingerprint, backend flags, test flag,
//               source layout identity: package/file paths, included flags,
//               entry files - never file contents)
//     blob  = globals fingerprint + x64.emit_cache_export (replay state,
//               per-procedure checked-content hashes, procedure names)
//
// The key is a bucket, not the program identity. It deliberately excludes file
// contents (and the main skeleton): any text edit - a comment, a body, a
// declaration - must keep the entry reachable, and the entry is validated
// field by field against the freshly checked program before a byte is
// replayed: procedure names index by index, the globals fingerprint, the
// program shape (counts, type table fingerprint, reach sets) and every
// procedure's checked-content hash. An entry that does not match is a full
// emission; the cache can only make a build faster.
//
// Replay is re-validated, never trusted:
//   - the stored program shape must match (procedure/global/type counts, type
//     table fingerprint, reach sets, helper-free emission);
//   - procedure identity is checked name-by-name per index (a reordered or
//     renamed procedure list invalidates the entry);
//   - the globals' static content fingerprint must match (the entry stub's
//     data is replayed, so a changed global initializer must invalidate);
//   - a procedure is re-emitted when its checked-content hash differs.
// Any mismatch falls back to a full emission, so a stale binary is impossible
// by construction: the cache can only make a build faster.

package driver

import "core:fmt"
import "core:time"
import "core:os"
import "core:slice"
import "../packages"
import "../parallel"
import "../checked"
import ir "../ir"
import x64 "../backend/x64"

@(private)
EMIT_PERSIST_MAGIC :: [8]u8{'O', 'D', 'I', 'N', 'E', 'M', '0', '1'}

@(private)
EMIT_PERSIST_VERSION :: u16(1)

// magic(8) + version(2) + flags(2) + key(16) + payload length(8) + globals
// fingerprint(16) = 52. The globals fingerprint is bound by the header so a
// corrupted entry is rejected before the payload is parsed.
@(private)
EMIT_PERSIST_HEADER :: 52

// emit_persist_enabled controls the persistent emission replay ("emit_replay"
// in ODINC_CACHE). On by default whenever the disk cache is enabled
// (ODINC_NO_CACHE unset): the entry is re-validated before any byte is
// replayed and any miss is a full emission, so the cache can only make a
// build faster.
emit_persist_enabled :: proc() -> bool {
	return cache_feature_enabled(.Emit_Replay)
}

// emit_persist_key derives the entry key. The key is a *bucket*, not the
// program identity: it groups entries that could serve each other, and the
// loaded entry is validated field by field against the freshly checked program
// before any byte is replayed (see emit_persist_usable). Source contents are
// deliberately not part of it - a comment or body edit must keep the entry
// reachable - only the compiler, flags and the source layout (package and file
// paths, build-tag inclusion, entry files) that makes two programs different
// programs rather than two versions of one.
emit_persist_key :: proc(compiler_fp: packages.Fingerprint, backend: x64.Backend, regalloc: x64.Regalloc_Mode, passes: ir.Pass_Mode, test_mode: bool, identity_fp: packages.Fingerprint) -> packages.Fingerprint {
	key := compiler_fp
	packages.fingerprint_add_string(&key, "odinc-emit-replay-v2")
	packages.fingerprint_add_u64(&key, u64(backend) + 1)
	packages.fingerprint_add_u64(&key, u64(regalloc) + 1)
	packages.fingerprint_add_u64(&key, u64(passes) + 1)
	flag: [1]u8
	flag[0] = 1 if test_mode else 0
	packages.fingerprint_add_bytes(&key, flag[:])
	packages.fingerprint_add_u64(&key, identity_fp.a)
	packages.fingerprint_add_u64(&key, identity_fp.b)
	return key
}

// emit_persist_identity folds the program's source-layout identity into the
// entry key: the imported graph's structure fingerprint plus the entry
// package's own file paths. File contents are never added, so editing any file
// keeps the entry; adding, removing or renaming files or packages changes it.
emit_persist_identity :: proc(loaded: ^packages.Loaded, main_abs: string, entry_paths: []string) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	if loaded != nil {
		packages.fingerprint_add_u64(&fp, loaded.structure_fp.a)
		packages.fingerprint_add_u64(&fp, loaded.structure_fp.b)
	}
	packages.fingerprint_add_string(&fp, main_abs)
	packages.fingerprint_add_u64(&fp, u64(len(entry_paths)))
	for p in entry_paths {
		packages.fingerprint_add_string(&fp, p)
	}
	return fp
}

@(private)
emit_persist_path :: proc(dir: string, key: packages.Fingerprint) -> string {
	sub := fmt.aprintf("%s/emit", dir)
	defer delete(sub)
	return keyed_path(sub, key, ".bin")
}

// emit_persist_remove discards the entry for `key`. The replay format stores
// the emitter's reachability set and starts every replay from it, so it cannot
// represent a program whose reachability shrank (a procedure or global no
// longer referenced): the stale set would retain dead code with stale offsets.
// Dropping the entry makes the next build emit fully and store a consistent
// one.
emit_persist_remove :: proc(key: packages.Fingerprint) {
	path := emit_persist_path(cache_dir(), key)
	defer delete(path)
	os.remove(path)
}

// Emit_Persist owns one loaded entry: the replay state and the identity data it
// was produced with. `buffer` backs the procedure name strings.
Emit_Persist :: struct {
	cache:  x64.Emit_Cache,
	hashes: []x64.Proc_Hash,
	names:  []string,
	gfp:    x64.Proc_Hash,
	buffer: []u8,
	valid:  bool,
	debug:  bool,
}

@(private)
emit_persist_debug :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_DEBUG_EMIT_REPLAY", context.allocator)
	return ok && v != "" && v != "0"
}

// emit_split_debug reports whether the emission phase split (setup / procedure
// loop / finish / store) is printed with the timings.
emit_split_debug :: proc() -> bool {
	v, ok := os.lookup_env("ODINC_DEBUG_EMIT_SPLIT", context.allocator)
	return ok && v != "" && v != "0"
}

emit_persist_destroy :: proc(e: ^Emit_Persist) {
	delete(e.hashes)
	delete(e.names)
	delete(e.buffer)
	e^ = {}
}

// global_state_fp fingerprints everything about the globals that the replayed
// entry stub embeds: their order, names, types, static values and runtime init
// descriptors. A proc body edit can change a @static local's initializer
// without changing the global count, so this cannot be derived from the shape
// guards alone.
global_state_fp :: proc(program: ^checked.Program) -> x64.Proc_Hash {
	a: u64 = 0xcbf29ce484222325
	b: u64 = 0x9e3779b97f4a7c15
	mix :: proc(a: ^u64, b: ^u64, v: u64) {
		a^ = (a^ ~ v) * 0x100000001b3
		x := (b^ + v + 0x9e3779b97f4a7c15)
		x = x ~ (x >> 30)
		x = x * 0xbf58476d1ce4e5b9
		x = x ~ (x >> 27)
		b^ = x * 0x94d049bb133111eb
	}
	mix_str :: proc(a: ^u64, b: ^u64, s: string) {
		mix(a, b, u64(len(s)))
		for i in 0 ..< len(s) {
			mix(a, b, u64(s[i]))
		}
	}
	mix_bytes :: proc(a: ^u64, b: ^u64, s: []u8) {
		mix(a, b, u64(len(s)))
		for i in 0 ..< len(s) {
			mix(a, b, u64(s[i]))
		}
	}
	mix(&a, &b, u64(len(program.globals)))
	for &g in program.globals {
		mix_str(&a, &b, g.name)
		mix(&a, &b, u64(g.type))
		mix(&a, &b, g.int_value)
		mix(&a, &b, transmute(u64)g.float_value)
		mix(&a, &b, 1 if g.bool_value else 0)
		mix_str(&a, &b, string(g.string_bytes))
		mix(&a, &b, transmute(u64)g.imag_value)
		mix_bytes(&a, &b, g.aggregate_bytes)
		mix(&a, &b, u64(len(g.inits)))
		for &init in g.inits {
			mix(&a, &b, u64(init.kind))
			mix(&a, &b, u64(init.offset))
			mix_bytes(&a, &b, init.bytes)
			mix(&a, &b, u64(init.target))
			mix(&a, &b, u64(init.target_offset))
			mix(&a, &b, u64(init.length))
		}
		mix(&a, &b, 1 if g.zero_initialized else 0)
		mix(&a, &b, 1 if g.is_const else 0)
		mix(&a, &b, 1 if g.is_thread_local else 0)
		mix(&a, &b, 1 if g.is_rodata else 0)
		mix(&a, &b, 1 if g.is_foreign else 0)
		mix_str(&a, &b, g.foreign_link_name)
		mix(&a, &b, 1 if g.is_export else 0)
		mix_str(&a, &b, g.export_name)
		mix(&a, &b, u64(g.align))
		mix(&a, &b, u64(g.pos))
	}
	return x64.Proc_Hash{a = a, b = b}
}

// emit_persist_load reads the entry for `key`. Any read or format problem is a
// miss (valid stays false).
emit_persist_load :: proc(key: packages.Fingerprint) -> Emit_Persist {
	e: Emit_Persist
	e.debug = emit_persist_debug()
	path := emit_persist_path(cache_dir(), key)
	defer delete(path)
	buf, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		if e.debug { fmt.eprintfln("emit replay: no entry at %s", path) }
		return e
	}
	if len(buf) < EMIT_PERSIST_HEADER {
		delete(buf)
		return e
	}
	magic := EMIT_PERSIST_MAGIC
	for i in 0 ..< 8 {
		if buf[i] != magic[i] {
			delete(buf)
			return e
		}
	}
	ver := u16(buf[8]) | u16(buf[9]) << 8
	if ver != EMIT_PERSIST_VERSION {
		delete(buf)
		return e
	}
	if read_u64_le(buf, 12) != key.a || read_u64_le(buf, 20) != key.b {
		delete(buf)
		return e
	}
	plen := read_u64_le(buf, 28)
	if plen != u64(len(buf) - EMIT_PERSIST_HEADER) {
		delete(buf)
		return e
	}
	gfp := x64.Proc_Hash{a = read_u64_le(buf, 36), b = read_u64_le(buf, 44)}
	hashes: []x64.Proc_Hash
	names: []string
	t_imp0 := time.tick_now()
	if !x64.emit_cache_import(buf[EMIT_PERSIST_HEADER:], &e.cache, &hashes, &names) {
		delete(hashes)
		delete(names)
		delete(buf)
		return e
	}
	if e.debug {
		fmt.eprintfln("emit replay load: %d bytes, import %.1f ms", len(buf), time.duration_milliseconds(time.tick_diff(t_imp0, time.tick_now())))
		fmt.eprintfln("emit replay load: text %d, rodata %d, data %d, relocs %d, ranges %d, call %d, ti %d", len(e.cache.text), len(e.cache.rodata), len(e.cache.data), len(e.cache.relocations), len(e.cache.proc_ranges), len(e.cache.call_fixups), len(e.cache.ti_fixups))
	}
	e.hashes = hashes
	e.names = names
	e.gfp = gfp
	e.buffer = buf
	e.valid = true
	return e
}

// Proc_Hash_Memo caches checked-content hashes for one run: a procedure is
// hashed at most once even though both validation and saving need its hash.
Proc_Hash_Memo :: struct {
	hashes: []x64.Proc_Hash,
	done:   []bool,
}

proc_hash_memo_init :: proc(program: ^checked.Program) -> Proc_Hash_Memo {
	return Proc_Hash_Memo{hashes = make([]x64.Proc_Hash, len(program.procs)), done = make([]bool, len(program.procs))}
}

proc_hash_memo_destroy :: proc(m: ^Proc_Hash_Memo) {
	delete(m.hashes)
	delete(m.done)
	m^ = {}
}

@(private)
Emit_Hash_Job :: struct {
	memo:    ^Proc_Hash_Memo,
	program: ^checked.Program,
	hashes:  []x64.Proc_Hash,
	reach:   []bool,
}

@(private)
emit_hash_range :: proc(user: rawptr, worker: int, lo: int, hi: int) {
	job := cast(^Emit_Hash_Job)user
	for i in lo ..< hi {
		if job.reach != nil && i < len(job.reach) && !job.reach[i] {
			continue
		}
		job.hashes[i] = proc_hash_memo_get(job.memo, job.program, i)
	}
}

@(private)
proc_hash_memo_get :: proc(m: ^Proc_Hash_Memo, program: ^checked.Program, i: int) -> x64.Proc_Hash {
	if !m.done[i] {
		m.hashes[i] = x64.proc_content_hash(&program.procs[i])
		m.done[i] = true
	}
	return m.hashes[i]
}

// emit_persist_save stores the current replay state for `key`. The passed
// cache is the one refreshed by this build (replay or full emission), so the
// next body edit resumes from here.
emit_persist_save :: proc(key: packages.Fingerprint, cache: ^x64.Emit_Cache, program: ^checked.Program, memo: ^Proc_Hash_Memo) {
	hashes := make([]x64.Proc_Hash, len(program.procs))
	defer delete(hashes)
	names := make([]string, len(program.procs))
	defer delete(names)
	for &p, i in program.procs {
		names[i] = p.name
	}
	// Hashing is pure per procedure (a walk of its checked tree into a local
	// hasher) and writes only its own hash slot, so the reachable ones run on
	// workers. Procedures that are not reachable are never replayed, so their
	// hash is never compared: skip hashing them.
	hash_job := Emit_Hash_Job{memo = memo, program = program, hashes = hashes, reach = cache.reach}
	parallel.for_range(len(program.procs), parallel.worker_count(), emit_hash_range, &hash_job)

	gfp := global_state_fp(program)
	t_exp0 := time.tick_now()
	payload := x64.emit_cache_export(cache, hashes, names)
	defer delete(payload)
	t_exp1 := time.tick_now()
	full := make([]u8, EMIT_PERSIST_HEADER + len(payload))
	magic := EMIT_PERSIST_MAGIC
	for i in 0 ..< 8 {
		full[i] = magic[i]
	}
	full[8] = u8(EMIT_PERSIST_VERSION)
	full[9] = u8(EMIT_PERSIST_VERSION >> 8)
	full[10] = 0
	full[11] = 0
	write_u64_le(full, 12, key.a)
	write_u64_le(full, 20, key.b)
	write_u64_le(full, 28, u64(len(payload)))
	write_u64_le(full, 36, gfp.a)
	write_u64_le(full, 44, gfp.b)
	copy(full[EMIT_PERSIST_HEADER:], payload)
	dir := cache_dir()
	path := emit_persist_path(dir, key)
	defer delete(path)
	sub := fmt.aprintf("%s/emit", dir)
	defer delete(sub)
	os.make_directory_all(sub)
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	defer delete(tmp)
	if err := os.write_entire_file(tmp, full, os.Permissions_Read_All + {.Write_User}); err != nil {
		os.remove(tmp)
		return
	}
	if err := os.rename(tmp, path); err != nil {
		os.remove(tmp)
	}
	if emit_persist_debug() {
		fmt.eprintfln("emit replay save: export %.1f ms, write %.1f ms, %d bytes", time.duration_milliseconds(time.tick_diff(t_exp0, t_exp1)), time.duration_milliseconds(time.tick_diff(t_exp1, time.tick_now())), len(full))
	}
	emit_persist_trim(sub)
}

// Limits on the store: entries older than two weeks go, and at most this many
// are kept (each is up to a few MB). Trimming runs after a save, so the entry
// just written always survives.
@(private)
EMIT_PERSIST_MAX_ENTRIES :: 16

@(private)
EMIT_PERSIST_MAX_AGE :: 14 * 24 * time.Hour

@(private)
Emit_Entry :: struct {
	path:  string,
	mtime: time.Time,
}

// emit_persist_trim evicts stale entries. The store is content-addressed and
// unbounded otherwise: one entry per (compiler, flags, program identity) and
// each is a full module state.
@(private)
emit_persist_trim :: proc(sub: string) {
	fis, err := os.read_all_directory_by_path(sub, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(fis, context.allocator)
	entries := make([dynamic]Emit_Entry, 0, len(fis))
	defer delete(entries)
	for fi in fis {
		if fi.type != .Regular || len(fi.name) < 4 || fi.name[len(fi.name) - 4:] != ".bin" {
			continue
		}
		append(&entries, Emit_Entry{path = fi.fullpath, mtime = fi.modification_time})
	}
	now := time.now()
	kept := make([dynamic]Emit_Entry, 0, len(entries))
	defer delete(kept)
	for e in entries {
		if time.since(e.mtime) > EMIT_PERSIST_MAX_AGE {
			os.remove(e.path)
		} else {
			append(&kept, e)
		}
	}
	if len(kept) <= EMIT_PERSIST_MAX_ENTRIES {
		return
	}
	slice.sort_by(kept[:], proc(a, b: Emit_Entry) -> bool {
		// Oldest first (time.diff(start, end) is end - start).
		return time.diff(b.mtime, a.mtime) < 0
	})
	for i in 0 ..< len(kept) - EMIT_PERSIST_MAX_ENTRIES {
		os.remove(kept[i].path)
	}
}

// emit_persist_usable validates a loaded entry against the checked program and
// returns the procedures that must be re-emitted. ok is false when the entry
// cannot be trusted (identity or shape mismatch) and must not be replayed.
emit_persist_usable :: proc(e: ^Emit_Persist, program: ^checked.Program, backend: x64.Backend, memo: ^Proc_Hash_Memo) -> (changed: []int, ok: bool) {
	if !e.valid {
		if e.debug { fmt.eprintln("emit replay: no valid entry") }
		return nil, false
	}
	if e.debug {
		fmt.eprintfln("emit replay: loaded entry, %d proc(s), %d hash(es)", len(program.procs), len(e.hashes))
	}
	if len(e.names) != len(program.procs) || len(e.hashes) != len(program.procs) {
		if e.debug { fmt.eprintln("emit replay: procedure count mismatch") }
		return nil, false
	}
	for &p, i in program.procs {
		if e.names[i] != p.name {
			if e.debug { fmt.eprintfln("emit replay: name mismatch at %d: %q vs %q", i, e.names[i], p.name) }
			return nil, false
		}
	}
	if e.gfp != global_state_fp(program) {
		if e.debug { fmt.eprintln("emit replay: globals fingerprint mismatch") }
		return nil, false
	}
	freestanding := x64.emit_program_freestanding(program)
	if !x64.emit_cache_compatible(&e.cache, program, freestanding, backend, true) {
		if e.debug { fmt.eprintln("emit replay: cached state is not compatible with the program shape") }
		return nil, false
	}
	// The changed list decides how much may be reused. A pure replay (nothing
	// changed) can reuse a module that contains shared helper code: with no
	// procedure re-emitted every byte comes from the entry and the finalize
	// passes are seeded from it. A partial replay re-emits the changed
	// procedures and replays the rest; the backend reuses cached helper state
	// only where the text it points into is replayed byte for byte and falls
	// back to a full emission when the changed procedures move it.
	dyn := make([dynamic]int, 0, 8)
	for &p, i in program.procs {
		if !e.cache.reach[i] {
			continue
		}
		if proc_hash_memo_get(memo, program, i) != e.hashes[i] {
			append(&dyn, i)
		}
	}
	if e.debug {
		fmt.eprintfln("emit replay: %d of %d proc(s) changed", len(dyn), len(program.procs))
	}
	return dyn[:], true
}
