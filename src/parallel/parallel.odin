// Small fork-free parallel range helper for the compiler's post-check phases
// (the interface store, the emission-replay content hashes, the session
// export). Workers are plain pthreads with their own context and arena; the
// main thread runs the first range, so `workers - 1` threads are created.
//
// The caller's callback must be safe to run concurrently: read shared state
// only, and write disjoint per-index results. Ranges are contiguous and
// assigned in a fixed order, so the result never depends on scheduling.

package parallel

import "core:os"
import "core:runtime"
import "../arena"

foreign import parallel_libc "system:c"
foreign parallel_libc {
	pthread_create :: proc(thread: ^u64, attr: rawptr, start_routine: proc "c" (rawptr) -> rawptr, arg: rawptr) -> i32 ---
	pthread_join :: proc(thread: u64, retval: rawptr) -> i32 ---
}

@(private)
PARALLEL_MAX_WORKERS :: 7

// parallel_worker_count resolves the worker bound: PARALLEL_MAX_WORKERS by
// default, narrowed by ODINC_PARALLEL_WORKERS (0 runs every parallel phase
// inline, which the store and replay differentials use to compare paths).
worker_count :: proc() -> int {
	n := PARALLEL_MAX_WORKERS
	if v := os.get_env("ODINC_PARALLEL_WORKERS", context.temp_allocator); v != "" {
		parsed := 0
		valid := true
		for ch in v {
			if ch < '0' || ch > '9' {
				valid = false
				break
			}
			parsed = parsed * 10 + int(ch - '0')
		}
		if valid && parsed <= PARALLEL_MAX_WORKERS {
			n = parsed
		}
	}
	return n
}

@(private)
Parallel_Range :: struct {
	fn:     proc(user: rawptr, worker: int, lo: int, hi: int),
	user:   rawptr,
	worker: int,
	lo:     int,
	hi:     int,
}

@(private)
parallel_range_worker :: proc "c" (arg: rawptr) -> rawptr {
	context = runtime.default_context()
	ar := arena.make()
	context.allocator = arena.allocator(&ar)
	defer arena.destroy(&ar)
	job := cast(^Parallel_Range)arg
	job.fn(job.user, job.worker, job.lo, job.hi)
	return nil
}

// for_range runs fn over [0, n) split into at most `workers` contiguous
// ranges (workers <= 1 or n <= 1 runs inline on the calling thread). fn gets
// its worker index (0..<ranges) plus the range, so per-worker state can be
// indexed by it. A range whose thread cannot be created runs on the calling
// thread after its own.
for_range :: proc(n: int, workers: int, fn: proc(user: rawptr, worker: int, lo: int, hi: int), user: rawptr) {
	if n <= 0 {
		return
	}
	wc := workers
	if wc > PARALLEL_MAX_WORKERS {
		wc = PARALLEL_MAX_WORKERS
	}
	if wc > n {
		wc = n
	}
	if wc <= 1 {
		fn(user, 0, 0, n)
		return
	}
	jobs := make([]Parallel_Range, wc)
	defer delete(jobs)
	threads := make([]u64, wc)
	defer delete(threads)
	created := make([]bool, wc)
	defer delete(created)
	for w in 0 ..< wc {
		jobs[w] = Parallel_Range{
			fn     = fn,
			user   = user,
			worker = w,
			lo     = n * w / wc,
			hi     = n * (w + 1) / wc,
		}
	}
	for w in 1 ..< wc {
		if pthread_create(&threads[w], nil, parallel_range_worker, &jobs[w]) == 0 {
			created[w] = true
		}
	}
	jobs[0].fn(jobs[0].user, jobs[0].worker, jobs[0].lo, jobs[0].hi)
	for w in 1 ..< wc {
		if !created[w] {
			jobs[w].fn(jobs[w].user, jobs[w].worker, jobs[w].lo, jobs[w].hi)
		}
	}
	for w in 1 ..< wc {
		if created[w] {
			pthread_join(threads[w], nil)
		}
	}
}
