#!/usr/bin/env python3
# Merge an official Odin test directory into a single program, optionally
# emitting only one chunk of its @(test) procs so long suites stay auditable.
#
# Usage: mk_official_test.py [--chunk K N] [--timings FILE] [--manifest FILE] <testdir> <out.odin>
#
# Env:   CHUNK=K/N        same as --chunk K N
#        CHUNK_TIMINGS=F same as --timings FILE
#        MERGE_TRACE=1  print "RUN <test>" to stderr before each test
#        MERGE_TIME=1   print "TIME <test> <ns>" to stderr after each test
#
# --chunk K N (K is 1-based) makes main run only the K-th of N balanced subsets
# of the tests; the rest of the merged program is unchanged. Assignment is
# round-robin over the original test order, or longest-processing-time greedy
# when per-test timings are supplied (FILE lines: "name<TAB>seconds", as
# collected from MERGE_TIME output by tools/official_chunks.sh). In chunk mode
# the assignment is written as TSV (index, chunk, name, seconds) to
# <out>.manifest unless --manifest FILE is given.
#
# Without --chunk/CHUNK the generated file and stdout are unchanged.
import os, re, sys
from pathlib import Path

def die(msg):
    sys.exit('mk_official_test: ' + msg)

chunk = None
timings_file = None
manifest_file = None
pos = []
argv = sys.argv[1:]
i = 0
while i < len(argv):
    a = argv[i]
    if a == '--chunk':
        if i + 2 >= len(argv):
            die('--chunk needs two values: K N')
        chunk = (int(argv[i + 1]), int(argv[i + 2]))
        i += 3
        continue
    if a.startswith('--chunk='):
        k, _, n = a.split('=', 1)[1].partition('/')
        chunk = (int(k), int(n))
        i += 1
        continue
    if a == '--timings':
        timings_file = argv[i + 1]
        i += 2
        continue
    if a.startswith('--timings='):
        timings_file = a.split('=', 1)[1]
        i += 1
        continue
    if a == '--manifest':
        manifest_file = argv[i + 1]
        i += 2
        continue
    if a.startswith('--manifest='):
        manifest_file = a.split('=', 1)[1]
        i += 1
        continue
    if a in ('-h', '--help'):
        print(__doc__ or 'usage: mk_official_test.py [--chunk K N] [--timings FILE] [--manifest FILE] <testdir> <out.odin>')
        sys.exit(0)
    pos.append(a)
    i += 1
if len(pos) != 2:
    die('usage: mk_official_test.py [--chunk K N] [--timings FILE] [--manifest FILE] <testdir> <out.odin>')
if chunk is None and os.environ.get('CHUNK'):
    k, _, n = os.environ['CHUNK'].partition('/')
    chunk = (int(k), int(n))
if timings_file is None:
    timings_file = os.environ.get('CHUNK_TIMINGS') or None
testdir = Path(pos[0])
out = Path(pos[1])
files = sorted(testdir.glob('*.odin'))
if not files:
    sys.exit('no odin files')
# determine package from first file
pkg = None
sources=[]
for f in files:
    txt = f.read_text()
    m = re.search(r'^\s*package\s+([A-Za-z_][A-Za-z0-9_]*)', txt, re.M)
    if not m: continue
    if pkg is None: pkg = m.group(1)
    if m.group(1) != pkg: continue
    # skip files with test main?
    sources.append((f, txt))
imports = []
import_re = re.compile(r'^\s*(?:@\([^\n]*\)\s*)?import\s+.*$', re.M)
def _apply_renames(txt, rm):
    out = []
    # Whole-identifier matches only: a bare substring rename would also rewrite
    # e.g. the `str` inside `string` or inside `big.destr(...)`.
    pat = re.compile(r'(?<![A-Za-z0-9_])(' + '|'.join(re.escape(k) for k in sorted(rm, key=len, reverse=True)) + r')(?![A-Za-z0-9_])')
    def sub(m):
        return rm[m.group(1)]
    return pat.sub(sub, txt)
bodies=[]
test_procs=[]
def excluded_spans(txt):
    # spans of `when !testing.INLINE { ... }` (and INLINE==false style) blocks:
    # tests inside are not compiled by either compiler in test mode.
    spans = []
    for m in re.finditer(r'when\s+![A-Za-z_][A-Za-z0-9_.]*INLINE[^\n{]*\{', txt):
        depth = 0
        i = m.end() - 1
        start = i
        in_str = False
        while i < len(txt):
            ch = txt[i]
            if in_str:
                if ch == '\\':
                    i += 2
                    continue
                if ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0:
                    spans.append((m.start(), i + 1))
                    break
            i += 1
    # spans of platform-guarded blocks for other OS/arch (linux/amd64 here)
    for m in re.finditer(r'when\s+([^\n{]*)\{', txt):
        cond = m.group(1)
        excl = False
        mm = re.search(r'ODIN_OS\s*==\s*\.(\w+)', cond)
        if mm and mm.group(1) != 'Linux':
            excl = True
        mm = re.search(r'ODIN_OS\s*!=\s*\.(\w+)', cond)
        if mm and mm.group(1) == 'Linux':
            excl = True
        mm = re.search(r'ODIN_ARCH\s*==\s*\.(\w+)', cond)
        if mm and mm.group(1) not in ('amd64',):
            excl = True
        mm = re.search(r'ODIN_ARCH\s*!=\s*\.(\w+)', cond)
        if mm and mm.group(1) == 'amd64':
            excl = True
        if not excl:
            continue
        depth = 0
        i = m.end() - 1
        in_str = False
        while i < len(txt):
            ch = txt[i]
            if in_str:
                if ch == '\\':
                    i += 2
                    continue
                if ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch == '{':
                depth += 1
            elif ch == '}':
                depth -= 1
                if depth == 0:
                    spans.append((m.start(), i + 1))
                    break
            i += 1
    return spans

filtered=[]
# Renaming of top-level names that collide across merged files: each file
# gets its own suffixed copy so the combined package has unique names.
# Leading attributes (`@(private="file") Box :: ...`) must not hide the name.
top_name_re = re.compile(r'^(?:@\([^\n]*\)\s*)*([A-Za-z_][A-Za-z0-9_]*)\s*(?:::|=|:)', re.M)
for _f, _txt in sources:
    pass
_name_files = {}
for _k, (_f, _txt) in enumerate(sources):
    for _m in top_name_re.finditer(_txt):
        _name_files.setdefault(_m.group(1), set()).add(_k)
_rename_maps = []
for _k, (_f, _txt) in enumerate(sources):
    _rm = {}
    for _name, _fs in _name_files.items():
        if len(_fs) > 1 and _k in _fs:
            _rm[_name] = _name + '__pf' + str(_k)
    _rename_maps.append(_rm)
sources = [(f, (lambda t, rm: (t if not rm else _apply_renames(t, rm)))(txt, _rename_maps[k])) for k, (f, txt) in enumerate(sources)]
# #+build tag semantics (mirrors the official parser): comma-separated groups
# are OR'd, tags within a group are AND'd, '!' negates. Evaluated for a
# linux/amd64 host so files for other OS/arch are dropped.
_OS_TAGS = {'windows','darwin','linux','freebsd','openbsd','netbsd','haiku','js','wasi','uefi','orca','android','ios','aix','solaris','illumos','essence'}
_ARCH_TAGS = {'amd64','i386','arm64','arm32','arm','riscv64','wasm32','wasm64','loongarch64','s390x','powerpc64le','amd64p32'}
def _tag_term_matches(term):
    neg = term.startswith('!')
    if neg:
        term = term[1:]
    base, _, sub = term.partition(':')
    base, sub = base.lower(), sub.lower()
    if base == 'ignore':
        return False
    if base == 'bedrock':
        ok = False
    elif base in _OS_TAGS:
        # Host is linux with the default subtarget.
        ok = base == 'linux' and sub in ('', 'default', 'generic')
    elif base in _ARCH_TAGS:
        ok = base == 'amd64'
    else:
        # Unknown/custom tag (e.g. a define): keep the file, best effort.
        return True
    return (not ok) if neg else ok
def _build_line_matches(line):
    for group in line.split(','):
        terms = group.split()
        if terms and all(_tag_term_matches(t) for t in terms):
            return True
    return False
for f, txt in sources:
    # skip files excluded by #+build for this platform (linux/amd64)
    tags = re.findall(r'^\s*#\+build\s+(.+?)\s*$', txt, re.M)
    if tags and not all(_build_line_matches(t) for t in tags):
        continue
    filtered.append((f, txt))
sources = filtered
for f, txt in sources:
    # capture test proc names by scanning @(test...) followed by name :: proc
    excl = excluded_spans(txt)
    def in_excluded(pos):
        return any(a <= pos < b for a, b in excl)
    for m in re.finditer(r'(?:@\s*\(\s*[^\)]*\btest\b[^\)]*\)|@test\b)\s*\n\s*([A-Za-z_][A-Za-z0-9_]*)\s*::\s*proc', txt):
        if in_excluded(m.start()):
            continue
        test_procs.append(m.group(1))
    # hoist #+... file tags before package line
    def collect_tag(m):
        line = m.group(0).strip()
        if line.startswith('#+build'):
            return ''
        # #+private only restricts visibility across files of a package; the
        # merged harness is a single file, so it is meaningless (and would
        # hide `main`).
        if re.match(r'#\+private\b', line):
            return ''
        imports.append(line)
        return ''
    txt = re.sub(r'^\s*#\+.*$', collect_tag, txt, flags=re.M)
    # remove package line
    txt2 = re.sub(r'^\s*package\s+[A-Za-z_][A-Za-z0-9_]*\s*$', '', txt, count=1, flags=re.M)
    # extract imports lines (could span? usually one line). `@(private)` on an
    # import is legal in a library package but rejected in package main, which
    # the merged harness always is - and in a single merged file it is
    # meaningless, so drop it.
    def collect_imp(m):
        line = m.group(0).strip()
        def clean_attr(attr):
            parts = [p.strip() for p in attr.group(1).split(',') if p.strip() and p.strip() != 'private']
            return '@(' + ', '.join(parts) + ')' if parts else ''
        line = re.sub(r'@\(([^)]*)\)', clean_attr, line)
        imports.append(line)
        return ''
    txt2 = import_re.sub(collect_imp, txt2)
    bodies.append(f'// ---- {f.name} ----\n' + txt2)
# dedupe imports by exact string (whitespace-normalized: official test files
# align their import lines with different padding), but if core:fmt/os missing
# add aliases
seen=set(); imp_lines=[]
for im in imports:
    key = ' '.join(im.split())
    if key not in seen:
        seen.add(key); imp_lines.append(im)
def has_import(path):
    return any(re.search(r'import\s+(?:[A-Za-z_][A-Za-z0-9_]*\s+)?"'+re.escape(path)+'"', im) for im in imp_lines)
if not has_import('core:fmt'):
    imp_lines.append('import "core:fmt"')
if not has_import('core:os'):
    imp_lines.append('import "core:os"')
if os.environ.get('MERGE_TIME') == '1' and not has_import('core:time'):
    imp_lines.append('import "core:time"')
tags=[im for im in imp_lines if im.startswith('#+')]
imps=[im for im in imp_lines if not im.startswith('#+')]
out_parts = tags + ['package main\n'] + imps + ['\n'] + bodies
def read_timings(path):
    times = {}
    if not path or not os.path.exists(path):
        return times
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        parts = line.split('\t') if '\t' in line else line.split()
        if len(parts) < 2:
            continue
        try:
            times[parts[0]] = float(parts[1])
        except ValueError:
            continue
    return times

def chunk_assignment(tests, n, times):
    # With timings: longest-processing-time greedy. Without: round-robin, which
    # balances the test count. Members of a chunk keep the original test order.
    members = [[] for _ in range(n)]
    loads = [0.0] * n
    if times:
        known = sorted(times[t] for t in tests if t in times)
        # Tests without a measurement are assumed cheap: a partial timings file
        # must still spread the measured heavy tests instead of drowning them.
        fallback = min(known) if known else 0.01
        order = sorted(range(len(tests)), key=lambda ix: (-times.get(tests[ix], fallback), ix))
        for ix in order:
            c = min(range(n), key=lambda c: loads[c])
            members[c].append(ix)
            loads[c] += times.get(tests[ix], fallback)
        for c in range(n):
            members[c].sort()
    else:
        for ix in range(len(tests)):
            members[ix % n].append(ix)
    return members, loads

selected = test_procs
if chunk is not None:
    k, n = chunk
    if n < 1 or k < 1 or k > n:
        die(f'bad chunk {k}/{n}: need 1 <= K <= N')
    times = read_timings(timings_file)
    members, loads = chunk_assignment(test_procs, n, times)
    selected = [test_procs[ix] for ix in members[k - 1]]
    mpath = Path(manifest_file) if manifest_file else Path(str(out) + '.manifest')
    mlines = [f'# chunks: {n}', '# idx\tchunk\ttest\tseconds']
    for c in range(n):
        for ix in members[c]:
            t = test_procs[ix]
            mlines.append(f'{ix}\t{c + 1}\t{t}\t{times[t]:.6f}' if t in times else f'{ix}\t{c + 1}\t{t}\t')
    mpath.write_text('\n'.join(mlines) + '\n')

# The merged harness has no testing signal handler, so a fault kills the whole
# binary with no output. MERGE_TRACE=1 prints each test name to stderr before it
# runs, which makes the last line identify the crashing test.
trace = os.environ.get('MERGE_TRACE') == '1'
timed = os.environ.get('MERGE_TIME') == '1'
main_lines = ['\nmain :: proc() {',
              '\tfailed := 0']
for tp in selected:
    if trace:
        main_lines += [f'\tfmt.eprintln("RUN {tp}")']
    if timed:
        main_lines += [
            '\t{',
            '\t\tt: testing.T',
            '\t\t__start := time.now()',
            f'\t\t{tp}(&t)',
            f'\t\tfmt.eprintln("TIME {tp}", i64(time.since(__start)))',
            f'\t\tif t.error_count != 0 {{ fmt.println("FAILTEST {tp}", t.error_count); failed += 1 }}',
            '\t}']
    else:
        main_lines += [
            '\t{',
            '\t\tt: testing.T',
            f'\t\t{tp}(&t)',
            f'\t\tif t.error_count != 0 {{ fmt.println("FAILTEST {tp}", t.error_count); failed += 1 }}',
            '\t}']
main_lines += ['\tif failed != 0 {',
              '\t\tfmt.println("FAILED", failed, "of", ' + str(len(selected)) + ')',
              '\t\tos.exit(1)',
              '\t}',
              '\tfmt.println("PASSED", ' + str(len(selected)) + ')',
              '}']
# MERGE_NO_MAIN=1 keeps the merged sources only: used for test directories
# that declare their own `main` and are built/run like a program.
if os.environ.get('MERGE_NO_MAIN') != '1':
    out_parts.append('\n'.join(main_lines)+'\n')
out.write_text('\n'.join(out_parts))
if chunk is None:
    print(f'{testdir}: files={len(sources)} tests={len(test_procs)} imports={len(imp_lines)}')
else:
    print(f'{testdir}: chunk {k}/{n} tests={len(selected)}/{len(test_procs)} est={loads[k - 1]:.1f}s imports={len(imp_lines)}')
