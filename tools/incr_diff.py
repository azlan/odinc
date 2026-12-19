#!/usr/bin/env python3
# Corpus-wide differential for the DEFAULT incremental configuration.
#
# For every official suite (merged into one program by mk_official_test.py):
#   e1 : first build, disk cache on (seeds the whole-program and emit entries)
#   e2 : build after a comment-only edit (whole-program key changes; the
#        emission entry should replay or fall back safely)
#   b1 : independent reference build of the *same* source as e2, replay off
#   e3 : build after a second comment-only edit (replay again)
#   b2 : independent reference build of the same source as e3
# Compared: e2 vs b1 and e3 vs b2 byte for byte, and e2 vs b1 run behavior.
# A comment can change the output (source-content-dependent synthesized
# names and data), so e2 must not be compared with b2 - they are different
# programs.
#
# Modes (DIFF_MODE):
#   default : nothing forced (emit replay and interface cache are on by default)
#   store   : the pkg_emit ODINC_CACHE feature (per-package emission store in play)
#   nocache : ODINC_NO_CACHE=1 for every build (control: no caches at all)
#
# usage: [ODIN_ROOT=<tree>] [DIFF_MODE=...] [DIFF_JOBS=n] python3 tools/incr_diff.py [suite ...]
import os, sys, re, time, shutil, subprocess
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'tools'))
import emit_replay_diff as E

ODIN_ROOT = Path(os.environ.get('ODIN_ROOT', '/home/server/code/Odin'))
ODINC = Path(os.environ.get('ODIN_BIN', str(ROOT / 'bin' / 'odinc')))
MK = ROOT / 'tools' / 'mk_official_test.py'
MODE = os.environ.get('DIFF_MODE', 'default')
WORK = Path(os.environ.get('DIFF_WORK', f'/var/tmp/odinc-default-diff-{MODE}'))
TIMEOUT = int(os.environ.get('DIFF_TIMEOUT', '1800'))
JOBS = int(os.environ.get('DIFF_JOBS', '4'))
RUN_TIMEOUT = int(os.environ.get('DIFF_RUN_TIMEOUT', '600'))


def build(merged: Path, out: Path, cache: Path, mode: str, replay: bool, sym: Path, timeout: int):
    env = dict(os.environ, ODIN_ROOT=str(ODIN_ROOT), ODINC_CACHE_DIR=str(cache),
               ODINC_NO_INCREMENTAL='1', ODINC_DEBUG_SYM_MAP=str(sym))
    env['ODINC_CACHE'] = 'all,-build_iface'  # pruning is on by default; the reference is plain
    env.pop('ODINC_NO_CACHE', None)
    if not replay:
        env['ODINC_CACHE'] = 'all,-build_iface,-emit_replay'
    if mode == 'store':
        env['ODINC_CACHE'] = 'all,-build_iface'  # package emission store in play
        env['ODINC_DEBUG_PKG_EMIT'] = '1'
    elif mode == 'nocache':
        env['ODINC_NO_CACHE'] = '1'
    return E.run([str(ODINC), 'build', str(merged), '-o', str(out), '-show-timings'], env, timeout)


def suite_one(rel):
    name = rel.replace('/', '_')
    wd = WORK / name
    shutil.rmtree(wd, ignore_errors=True)
    wd.mkdir(parents=True)
    testdir = ODIN_ROOT / 'tests' / 'core' / rel
    res = {'suite': rel, 'status': 'FAIL', 'note': '', 'secs': '', 'replay': ''}
    if not testdir.is_dir():
        res['note'] = 'missing official test dir'
        return res
    src = E.mirror_tree(testdir, wd / 'tree')
    merged = src / 'merged.odin'
    gen = subprocess.run(['python3', str(MK), str(testdir), str(merged)], capture_output=True, text=True)
    if gen.returncode != 0:
        res['note'] = 'merge failed: ' + gen.stderr.strip()[:120]
        return res
    t0 = time.time()
    cache = wd / 'cache_e'
    rc1, so1, se1, dt1, to1 = build(merged, wd / 'e1', cache, MODE, True, wd / 'sym_e1', TIMEOUT)
    E.append_comment(merged, 'diff round 1')
    rc2, so2, se2, dt2, to2 = build(merged, wd / 'e2', cache, MODE, True, wd / 'sym_e2', TIMEOUT)
    # Reference for e2: a full build of the *same* source. A comment can
    # change the program's output (source-content-dependent synthesized names
    # and data), so b2 (two comments) is not a valid reference for e2.
    rc5, so5, se5, dt5, to5 = build(merged, wd / 'b1', wd / 'cache_b1', MODE, False, wd / 'sym_b1', TIMEOUT)
    E.append_comment(merged, 'diff round 2')
    rc3, so3, se3, dt3, to3 = build(merged, wd / 'e3', cache, MODE, True, wd / 'sym_e3', TIMEOUT)
    rc4, so4, se4, dt4, to4 = build(merged, wd / 'b2', wd / 'cache_b', MODE, False, wd / 'sym_b2', TIMEOUT)
    res['secs'] = f'{dt1:.1f}/{dt2:.1f}/{dt5:.1f}/{dt3:.1f}/{dt4:.1f}'
    m = re.search(r'proc\(s\) replayed', se3)
    if MODE == 'store':
        m2 = re.search(r'(\d+) proc\(s\) replayed \((\d+) specialization', se3)
        res['replay'] = f'{m2.group(1)}p/{m2.group(2)}s' if m2 else '0'
    else:
        m3 = re.search(r'emit replay \(([^)]*)\)', se3)
        res['replay'] = m3.group(1) if m3 else ('replay' if 'emit replay' in se3 else '-')
    if to1 or to2 or to3 or to4 or to5:
        res['note'] = 'timeout'
        return res
    if rc2 != rc5 or rc3 != rc4:
        res['note'] = f'exit code e2={rc2} b1={rc5} e3={rc3} b2={rc4}'
        return res
    if rc2 != 0:
        res['status'] = 'PASS(fail-equal)'
        res['note'] = 'all modes reject the merged program'
        return res
    e2b, e3b, b2b, b1b = (wd / 'e2').read_bytes(), (wd / 'e3').read_bytes(), (wd / 'b2').read_bytes(), (wd / 'b1').read_bytes()
    if e2b != b1b or e3b != b2b:
        res['note'] = f'bytes differ: e2={len(e2b)} b1={len(b1b)} e3={len(e3b)} b2={len(b2b)}'
        return res
    r1 = E.run([str(wd / 'e2')], {}, RUN_TIMEOUT)
    r2 = E.run([str(wd / 'b1')], {}, RUN_TIMEOUT)
    if r1[0] != r2[0] or r1[1] != r2[1]:
        res['note'] = f'run differs: rc {r1[0]}/{r2[0]}'
        return res
    res['status'] = 'PASS'
    res['note'] = f'run rc={r1[0]} bytes={len(b1b)}'
    return res


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    only = sys.argv[1:]
    suites = [s for s in E.SUITES if not only or s in only]
    t0 = time.time()
    rows = []
    with ThreadPoolExecutor(max_workers=JOBS) as ex:
        futs = [ex.submit(suite_one, s) for s in suites]
        for fut in futs:
            try:
                r = fut.result()
            except Exception as ex:
                r = {'suite': '?', 'status': 'ERROR', 'note': str(ex)[:160], 'secs': '', 'replay': ''}
            rows.append(r)
            print(f"{r['status']:16} {r['suite']:24} replay={r.get('replay','-'):12} secs={r.get('secs',''):22} {r.get('note','')}", flush=True)
    rows.sort(key=lambda r: r['suite'])
    out = WORK / 'differential_table.tsv'
    with out.open('w') as f:
        f.write('suite\tstatus\treplay\tsecs(e1/e2/b1/e3/b2)\tnote\n')
        for r in rows:
            f.write(f"{r['suite']}\t{r['status']}\t{r.get('replay','-')}\t{r.get('secs','')}\t{r.get('note','')}\n")
    bad = [r for r in rows if not r['status'].startswith('PASS')]
    print(f'\n{len(rows)-len(bad)}/{len(rows)} suites agree, {len(bad)} diverge, {time.time()-t0:.0f}s')
    print('table:', out)
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
