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
import os, re, shutil, subprocess, sys, time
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
        env.pop('ODINC_BUILD_IFACE', None)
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
        res['note'] = f'pruned program misses placed procs: -{only_b[:2]}'
        return res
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
