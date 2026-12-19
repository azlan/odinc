#!/usr/bin/env python3
# Corpus-wide differential for the interface-pruned build path
# (ODINC_BUILD_IFACE=1 with the package emission store).
#
# usage: ODIN_ROOT=<odin tree> python3 tools/emit_replay_diff.py [suite ...]
# Runs every official suite (or the named ones) as a merged program:
#   e1  pruned build, first run
#   e2  pruned build after a comment-only edit (the entry must replay,
#       or the build retries from source)
#   b2  plain build of the same source, fresh cache (reference)
# Compares the procedure sets (ODINC_SYM_MAP) and run behavior of e2 vs b2.
# Kept as a regression for the strict-replay invariant: sys/posix used to
# SIGILL (missing div_u32/div_u64) when the reach pass was seeded from
# records without proving the closure.
#
# For every official test suite (merged into one program by
# mk_official_test.py):
#   e1 : pruned build, first run (seeds the stores)
#   e2 : pruned build after a comment-only edit (whole-program cache misses;
#        the interface entry may prune, and emission may replay or retry)
#   b2 : plain build of the same source with a fresh cache (reference)
# Compared: run exit status and stdout of e2 vs b2, and the procedure name sets
# from ODINC_SYM_MAP (the pruned program may order them differently).
# Also recorded: interface hits and whether emission retried.
import os, re, shutil, struct, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORK = Path(os.environ.get('EMIT_DIFF_WORK', '/var/tmp/odinc-emit-diff'))
ODIN_ROOT = Path(os.environ.get('ODIN_ROOT', '/home/server/code/Odin'))
ODINC = Path(os.environ.get('ODIN_BIN', str(ROOT / 'bin' / 'odinc')))
MK = ROOT / 'tools' / 'mk_official_test.py'
TIMEOUT = int(os.environ.get('EMIT_DIFF_TIMEOUT', '1800'))
JOBS = int(os.environ.get('EMIT_DIFF_JOBS', '4'))
RUN_TIMEOUT = int(os.environ.get('EMIT_DIFF_RUN_TIMEOUT', '600'))

SUITES = [
    'strings', 'encoding/csv', 'encoding/hex', 'encoding/base32', 'encoding/asn1',
    'encoding/base64', 'encoding/varint', 'encoding/endian', 'encoding/entity',
    'encoding/pem', 'hash', 'time', 'thread', 'sync', 'os', 'mem', 'reflect',
    'fmt', 'net', 'path/filepath', 'text/regex', 'text/scanner', 'testing',
    'math', 'nbio', 'diff', 'http/server', 'odin', 'simd', 'flags',
    'terminal/ansi', 'c/libc', 'archive/tar', 'archive/sevenz', 'archive/zip',
    'slice', 'encoding/json', 'encoding/ini', 'strconv', 'bytes', 'sort',
    'encoding/uuid', 'crypto', 'unicode', 'encoding/cbor', 'container',
    'math/bits', 'math/noise', 'text/edit', 'text/match', 'text/i18n',
    'sys/info', 'sys/posix',
]

def mirror_tree(testdir: Path, dst: Path):
    rel = testdir.relative_to(ODIN_ROOT)
    src = ODIN_ROOT
    cur = dst
    parts = rel.parts
    for i, comp in enumerate(parts):
        cur.mkdir(parents=True, exist_ok=True)
        for entry in src.iterdir():
            if entry.name == comp:
                continue
            link = cur / entry.name
            if not link.exists() and not link.is_symlink():
                link.symlink_to(entry)
        nxt = cur / comp
        if i == len(parts) - 1:
            nxt.mkdir(parents=True, exist_ok=True)
            for entry in src.iterdir():
                if entry.name == comp:
                    continue
                link = nxt / entry.name
                if not link.exists() and not link.is_symlink():
                    link.symlink_to(entry)
            for entry in testdir.iterdir():
                if entry.suffix == '.odin':
                    continue
                link = nxt / entry.name
                if not link.exists() and not link.is_symlink():
                    link.symlink_to(entry)
            return nxt
        src = src / comp
        cur = nxt
    return cur

def run(cmd, env, timeout):
    t0 = time.time()
    try:
        r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr, time.time() - t0, False
    except subprocess.TimeoutExpired as ex:
        return 124, ex.stdout or '', ex.stderr or '', time.time() - t0, True

def build(merged: Path, out: Path, cache: Path, prune: bool, sym: Path, timeout):
    env = dict(os.environ, ODIN_ROOT=str(ODIN_ROOT), ODINC_CACHE_DIR=str(cache),
               ODINC_NO_INCREMENTAL='1', ODINC_SYM_MAP=str(sym))
    if prune:
        env['ODINC_BUILD_IFACE'] = '1'
        env['ODINC_PKG_EMIT_CACHE'] = '1'
    else:
        # Interface pruning is on by default: the reference build must opt out.
        env['ODINC_BUILD_IFACE'] = '0'
        env.pop('ODINC_PKG_EMIT_CACHE', None)
    return run([str(ODINC), 'build', str(merged), '-o', str(out), '-show-timings'], env, timeout)

def append_comment(merged: Path, text: str):
    with merged.open('a') as f:
        f.write('\n// ' + text + '\n')

def sym_names(path: Path):
    # Only placed procedures: "offset name", and offset 0 means the procedure
    # was declared but never emitted (the entry stub owns offset 0). A pruned
    # program legitimately lacks the dead declarations of its pruned packages;
    # a procedure that is placed in one mode and not the other still differs.
    if not path.exists():
        return None
    out = []
    for ln in path.read_text().splitlines():
        parts = ln.split(' ', 1)
        if len(parts) == 2 and parts[0] != '0':
            out.append(parts[1])
    return sorted(out)

def text_segment(path: Path):
    """(text base, (p_offset, p_vaddr, p_filesz)) of the segment holding the
    entry point. The module text starts at the entry stub the CRT passes to
    __libc_start_main, found by decoding the lea rdi,[rip+disp] in the stub."""
    data = path.read_bytes()
    e_entry = struct.unpack_from('<Q', data, 0x18)[0]
    e_phoff = struct.unpack_from('<Q', data, 0x20)[0]
    e_phentsize = struct.unpack_from('<H', data, 0x36)[0]
    e_phnum = struct.unpack_from('<H', data, 0x38)[0]
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if struct.unpack_from('<I', data, off)[0] != 1:  # PT_LOAD
            continue
        p_offset = struct.unpack_from('<Q', data, off + 8)[0]
        p_vaddr = struct.unpack_from('<Q', data, off + 16)[0]
        p_filesz = struct.unpack_from('<Q', data, off + 32)[0]
        if not (p_vaddr <= e_entry < p_vaddr + p_filesz):
            continue
        fo = p_offset + (e_entry - p_vaddr)
        for k in range(fo, min(fo + 0x60, len(data) - 7)):
            if data[k] == 0x48 and data[k+1] == 0x8d and data[k+2] == 0x3d:
                disp = struct.unpack_from('<i', data, k + 3)[0]
                return p_vaddr + (k - p_offset) + 7 + disp, (p_offset, p_vaddr, p_filesz)
    return None, None

def sym_offsets(path: Path):
    d = {}
    for ln in path.read_text().splitlines():
        parts = ln.split(' ', 1)
        if len(parts) == 2 and parts[0] != '0':
            d.setdefault(parts[1], int(parts[0]))
    return d

def live_procs(path: Path, sym: Path):
    """Names of procedures reachable from the entry stub in the linked binary.
    Edges are call / rip-relative / pointer references between placed
    procedures; roots are what the entry stub references plus main and the
    global-init wrapper. A procedure that is placed but never reachable (dead
    code kept by the checker's reach, e.g. named by @(deferred_out=...)) is
    not live."""
    base, seg = text_segment(path)
    if base is None:
        return None
    offs = sym_offsets(sym)
    data = path.read_bytes()
    p_offset, p_vaddr, _ = seg
    to_fo = lambda va: p_offset + (va - p_vaddr)
    start_fo = {}
    for n, o in offs.items():
        start_fo[to_fo(base + o)] = n
    starts = sorted(start_fo)
    import bisect
    def containing(fo):
        i = bisect.bisect_right(starts, fo) - 1
        return starts[i] if i >= 0 else None
    edges = {}
    def add(src, dst):
        t = containing(dst)
        if src is not None and t is not None:
            edges.setdefault(src, set()).add(t)
    i = data.find(b'\xe8')
    while i >= 0:
        if i + 5 <= len(data):
            add(containing(i), i + 5 + struct.unpack_from('<i', data, i + 1)[0])
        i = data.find(b'\xe8', i + 1)
    for rex in (0x48, 0x4c):
        for op in (0x8b, 0x8d):
            for modrm in (0x05, 0x0d, 0x15, 0x1d, 0x25, 0x2d, 0x35, 0x3d):
                pat = bytes((rex, op, modrm))
                j = data.find(pat)
                while j >= 0:
                    if j + 7 <= len(data):
                        add(containing(j), j + 7 + struct.unpack_from('<i', data, j + 3)[0])
                    j = data.find(pat, j + 1)
    # Pointer tables: aligned 8-byte words holding a procedure address.
    vset = set(start_fo)
    for k in range(0, len(data) - 8, 8):
        v = struct.unpack_from('<Q', data, k)[0]
        if v in vset:
            add(containing(k), v)
    # Roots: everything the entry stub references, plus main / global init.
    roots = set()
    first = starts[0] if starts else len(data)
    entry_fo = to_fo(base)
    for fo, n in start_fo.items():
        if n in ('main', '__odinc_global_init') or n.endswith('$default_context'):
            roots.add(fo)
    def root_targets(lo, hi):
        i = data.find(b'\xe8', lo)
        while 0 <= i < hi:
            if i + 5 <= len(data):
                t = containing(i + 5 + struct.unpack_from('<i', data, i + 1)[0])
                if t is not None:
                    roots.add(t)
            i = data.find(b'\xe8', i + 1)
        for rex in (0x48, 0x4c):
            for op in (0x8b, 0x8d):
                for modrm in (0x05, 0x0d, 0x15, 0x1d, 0x25, 0x2d, 0x35, 0x3d):
                    pat = bytes((rex, op, modrm))
                    j = data.find(pat, lo)
                    while 0 <= j < hi:
                        if j + 7 <= len(data):
                            t = containing(j + 7 + struct.unpack_from('<i', data, j + 3)[0])
                            if t is not None:
                                roots.add(t)
                        j = data.find(pat, j + 1)
    root_targets(entry_fo, first)
    work = list(roots)
    seen = set(roots)
    while work:
        cur = work.pop()
        for nxt in edges.get(cur, ()):
            if nxt not in seen:
                seen.add(nxt)
                work.append(nxt)
    return {start_fo[fo] for fo in seen if fo in start_fo}

def suite_one(rel):
    name = rel.replace('/', '_')
    wd = WORK / name
    shutil.rmtree(wd, ignore_errors=True)
    wd.mkdir(parents=True)
    testdir = ODIN_ROOT / 'tests' / 'core' / rel
    res = {'suite': rel, 'status': 'FAIL', 'note': '', 'prune': '-', 'retry': '-', 'secs': ''}
    if not testdir.is_dir():
        res['note'] = 'missing official test dir'
        return res
    src = mirror_tree(testdir, wd / 'tree')
    merged = src / 'merged.odin'
    gen = subprocess.run(['python3', str(MK), str(testdir), str(merged)], capture_output=True, text=True)
    if gen.returncode != 0:
        res['note'] = 'merge failed: ' + gen.stderr.strip()[:120]
        return res
    t0 = time.time()
    rc1, so1, se1, dt1, to1 = build(merged, wd / 'e1', wd / 'cache_e', True, wd / 'sym_e1', TIMEOUT)
    append_comment(merged, 'diff round 1')
    rc2, so2, se2, dt2, to2 = build(merged, wd / 'e2', wd / 'cache_e', True, wd / 'sym_e2', TIMEOUT)
    rc3, so3, se3, dt3, to3 = build(merged, wd / 'b2', wd / 'cache_b', False, wd / 'sym_b2', TIMEOUT)
    res['secs'] = f'{dt1:.1f}/{dt2:.1f}/{dt3:.1f}'
    m = re.search(r'interface load [\d.]+ ms \((\d+) hit\)', se2)
    res['prune'] = m.group(1) if m else '0'
    # A retried attempt runs sema twice (the pruned attempt, then the source
    # retry); the driver's "retrying from source" line itself is debug-gated.
    res['retry'] = 'retry' if se2.count('timings: sema ') > 1 else '-'
    if to1 or to2 or to3:
        res['note'] = 'timeout'
        return res
    if rc2 != rc3:
        res['note'] = f'exit code {rc2} vs {rc3}'
        return res
    if rc2 != 0:
        res['status'] = 'PASS(fail-equal)'
        res['note'] = 'both modes reject the merged program'
        return res
    n2, nb = sym_names(wd / 'sym_e2'), sym_names(wd / 'sym_b2')
    if n2 is None or nb is None:
        res['note'] = 'missing symbol map'
        return res
    # One-sided comparison: a pruned program may place *more* procedures than
    # the reference (interface records seed a conservative reach set), which is
    # safe. A procedure placed in the reference but not in the pruned program
    # is the dangerous direction (a replayed body depended on something the
    # strict closure missed) and fails.
    only_e = sorted(set(n2) - set(nb))
    only_b = sorted(set(nb) - set(n2))
    if only_b:
        # A placed procedure may be dead code (the checker's reach marks procs
        # named by metadata such as @(deferred_out=...)); the pruned program
        # then legitimately omits it. Only a procedure the reference binary
        # actually references is a hole in the strict closure.
        live_set = live_procs(wd / 'b2', wd / 'sym_b2') or set()
        live = [n for n in only_b if n in live_set]
        if live:
            res['note'] = f'pruned program misses referenced procs: -{live[:2]}'
            return res
        res['note'] = f'{len(only_b)} dead placement difference(s)'
    if only_e:
        res['note'] = f'extra placed procs (safe): +{only_e[:2]}'
    r1 = run([str(wd / 'e2')], {}, RUN_TIMEOUT)
    r2 = run([str(wd / 'b2')], {}, RUN_TIMEOUT)
    if r1[0] != r2[0] or r1[1] != r2[1]:
        res['note'] = f'run differs: rc {r1[0]}/{r2[0]}'
        return res
    res['status'] = 'PASS'
    res['note'] = f'run rc={r1[0]}'
    return res

def main():
    WORK.mkdir(parents=True, exist_ok=True)
    only = sys.argv[1:]
    suites = [s for s in SUITES if not only or s in only]
    t0 = time.time()
    rows = []
    with ThreadPoolExecutor(max_workers=JOBS) as ex:
        futs = [ex.submit(suite_one, s) for s in suites]
        for fut in futs:
            try:
                r = fut.result()
            except Exception as ex:
                r = {'suite': '?', 'status': 'ERROR', 'note': str(ex)[:160], 'prune': '-', 'retry': '-', 'secs': ''}
            rows.append(r)
            print(f"{r['status']:16} {r['suite']:24} prune={r.get('prune','-'):4} retry={r.get('retry','-'):6} secs={r.get('secs',''):18} {r.get('note','')}", flush=True)
    rows.sort(key=lambda r: r['suite'])
    out = WORK / 'differential_table.tsv'
    with out.open('w') as f:
        f.write('suite\tstatus\tpruned_packages\tretried\tsecs(e1/e2/b2)\tnote\n')
        for r in rows:
            f.write(f"{r['suite']}\t{r['status']}\t{r.get('prune','-')}\t{r.get('retry','-')}\t{r.get('secs','')}\t{r.get('note','')}\n")
    bad = [r for r in rows if not r['status'].startswith('PASS')]
    print(f'\n{len(rows)-len(bad)}/{len(rows)} suites agree, {len(bad)} diverge, {time.time()-t0:.0f}s')
    print('table:', out)
    return 1 if bad else 0

if __name__ == '__main__':
    sys.exit(main())
