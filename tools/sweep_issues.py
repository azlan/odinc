#!/usr/bin/env python3
"""Sweep the official tests/issues corpus against odinc.

Usage: sweep_issues.py [options] [dir ...]

Every directory of $ODIN_ROOT/tests/issues is classified:

  * ordinary directories are merged into one `package main` program with
    tools/mk_official_test.py; odinc and the oracle build and run the same
    merged source and the results are compared (the method documented in
    docs/langtest_sweep.md);
  * multi-package scenario directories (no top-level .odin files) run a
    per-directory recipe that mirrors the matching block of the official
    tests/issues/run.sh. Each recipe is executed against odinc; with
    --oracle the same recipe also runs against the reference compiler as a
    self-check of the harness. The recipe records every step, so a failure
    names the step and its output instead of silently skipping the directory.

Classifications printed as TSV (name, mode, classification, detail):

  PASS              every recipe step / merged run matched the expectation
  PASS(both reject) odinc and the oracle both reject the merged source
  ORACLE_FAIL       odinc accepts, the oracle rejects
  OUR_BUILD_FAIL    odinc rejects, the oracle accepts
  DIFF              both built, the runs differ
  FAIL              a recipe step odinc executed failed
  BLOCKED           a recipe step needs an odinc feature that does not exist
                    (the detail names it; docs/langtest_sweep.md explains)
  SKIP              nothing to run (e.g. all sources are Windows-only)

Options:
  --odin-root PATH  Odin distribution used for the oracle and the corpus
                    (default: $ODIN_ROOT or /home/server/code/Odin)
  --odinc PATH      compiler under test (default: <repo>/bin/odinc)
  --work PATH       scratch directory (default: $TMPDIR/odinc_sweep)
  --rebuild         discard cached merges and binaries
  --oracle          also run each recipe with the oracle
  --no-oracle       never invoke the oracle for ordinary directories either
                    (not useful for classification; kept for debugging)
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_ODIN_ROOT = '/home/server/code/Odin'
MK_OFFICIAL = REPO_ROOT / 'tools' / 'mk_official_test.py'

RECIPE_DIRS = (
    'test_issue_4273',
    'test_paths_identity',
    'test_paths_needed',
    'test_paths_sandbox',
)


class Ctx:
    def __init__(self, args):
        self.odin_root = Path(args.odin_root)
        self.oracle = self.odin_root / 'odin'
        self.odinc = Path(args.odinc)
        self.work = Path(args.work)
        self.rebuild = args.rebuild
        self.oracle_always = args.oracle
        self.no_oracle = args.no_oracle
        self.env = dict(os.environ, ODIN_ROOT=str(self.odin_root),
                        ODINC_NO_CACHE='1', TMPDIR=str(self.work))
        for k in ('ODINC_CACHE', 'ODINC_DEBUG_FULL_CHECK'):
            self.env.pop(k, None)
        self.work.mkdir(parents=True, exist_ok=True)

    def run(self, cmd, cwd=None, timeout=240):
        try:
            p = subprocess.run([str(c) for c in cmd], capture_output=True,
                               text=True, timeout=timeout, env=self.env,
                               cwd=None if cwd is None else str(cwd))
            return p.returncode, p.stdout + p.stderr
        except subprocess.TimeoutExpired:
            return 124, 'TIMEOUT'
        except FileNotFoundError as e:
            return 127, str(e)


class RecipeFail(Exception):
    pass


class RecipeBlocked(Exception):
    pass


class Steps:
    """Collects recipe steps; raises on the first failing or blocked step."""

    def __init__(self, ctx, name):
        self.ctx = ctx
        self.name = name
        self.done = []

    def run(self, label, cmd, cwd=None, timeout=240):
        rc, out = self.ctx.run(cmd, cwd=cwd, timeout=timeout)
        self.done.append((label, rc))
        return rc, out

    def require_rc(self, label, rc, out, want=0):
        if rc != want:
            raise RecipeFail('%s: exit %d (want %d): %s' %
                             (label, rc, want, first_line(out)))
        return out

    def require_text(self, label, got, want):
        if got != want:
            raise RecipeFail('%s: got %r, want %r' % (label, got, want))

    def blocked(self, label, reason):
        raise RecipeBlocked('%s: %s' % (label, reason))


def first_line(out):
    for line in out.splitlines():
        if line.strip():
            return line.strip()[:220]
    return ''


def error_lines(out):
    return [l for l in out.splitlines() if 'Error:' in l or 'error:' in l]


def count_contains(out, needle):
    return sum(1 for l in out.splitlines() if needle in l)


def count_contains_ci(out, needle):
    n = needle.lower()
    return sum(1 for l in out.splitlines() if n in l.lower())


def pkg_target(root, rel, main_file, oracle):
    """The official driver builds a package directory; odinc takes one file."""
    return rel if oracle else '%s/%s' % (rel, main_file)


# --- recipes ------------------------------------------------------------------
# Each mirrors one block of $ODIN_ROOT/tests/issues/run.sh. They operate in a
# copy of the official directory (the checkout is never modified) and use the
# same assertions as run.sh.

def recipe_paths_identity(ctx, steps, oracle):
    """run.sh: ``rm -rf identity`` block (test_paths_identity)."""
    wd = ctx.work / 'recipe_paths_identity'
    shutil.rmtree(wd, ignore_errors=True)
    shutil.copytree(ctx.odin_root / 'tests/issues/test_paths_identity', wd / 'identity')
    (wd / 'identity' / 'alias').symlink_to('pkg')

    # Symlinked package directory: identity/main imports "../pkg" and
    # "../alias" (a symlink to pkg); both must be the same package.
    tgt = pkg_target(str(wd), 'identity/main', 'main.odin', oracle)
    rc, out = steps.run('build identity/main', [ctx.oracle if oracle else ctx.odinc,
                                               'build', tgt, '-out:identity_main'], cwd=wd)
    steps.require_rc('build identity/main', rc, out)
    rc, out = steps.run('run identity_main', ['./identity_main'], cwd=wd)
    steps.require_rc('run identity_main', rc, out)

    # #load_directory through a directory holding a symlinked regular file.
    files = wd / 'identity' / 'loaddir' / 'files'
    files.mkdir(parents=True, exist_ok=True)
    (files / 'b.txt').write_text('b\n')
    (files / 'a.txt').write_text('a\n')
    (wd / 'identity' / 'loaddir' / 'z_target.txt').write_text('z\n')
    (files / 'c_link.txt').symlink_to('../z_target.txt')
    tgt = pkg_target(str(wd), 'identity/loaddir', 'loaddir.odin', oracle)
    rc, out = steps.run('build identity/loaddir', [ctx.oracle if oracle else ctx.odinc,
                                                  'build', tgt, '-out:identity_loaddir'], cwd=wd)
    steps.require_rc('build identity/loaddir', rc, out)
    rc, out = steps.run('run identity_loaddir', ['./identity_loaddir'], cwd=wd)
    steps.require_rc('run identity_loaddir', rc, out)
    steps.require_text('identity_loaddir output', out.strip(), 'a.txt\nb.txt\nc_link.txt')

    # A source file reached through a symlink imports relative to the reached
    # (spelled) package directory, not the file's real location.
    (wd / 'identity' / 'r4' / 'd').mkdir(parents=True)
    (wd / 'identity' / 'r4' / 'src').mkdir(parents=True)
    shutil.move(str(wd / 'identity/reached/f.odin'), str(wd / 'identity/r4/src/f.odin'))
    shutil.copytree(wd / 'identity/helper', wd / 'identity/r4/d/helper')
    (wd / 'identity/r4/d/f.odin').symlink_to('../src/f.odin')
    tgt = pkg_target(str(wd), 'identity/r4/d', 'f.odin', oracle)
    rc, out = steps.run('build identity/r4/d', [ctx.oracle if oracle else ctx.odinc,
                                               'build', tgt, '-out:identity_reached'], cwd=wd)
    steps.require_rc('build identity/r4/d', rc, out)
    rc, out = steps.run('run identity_reached', ['./identity_reached'], cwd=wd)
    steps.require_rc('run identity_reached', rc, out)
    return 'identity, loaddir and reached-path builds'


def recipe_paths_needed(ctx, steps, oracle):
    """run.sh: ``rm -rf needed`` block (test_paths_needed)."""
    wd = ctx.work / 'recipe_paths_needed'
    shutil.rmtree(wd, ignore_errors=True)
    needed = wd / 'needed'
    needed.mkdir(parents=True)
    shutil.copytree(ctx.odin_root / 'tests/issues/test_paths_needed/lib', needed / 'lib')
    shutil.copytree(ctx.odin_root / 'tests/issues/test_paths_needed/app', needed / 'app')

    if not oracle:
        # The recipe's first step is a shared-library build. odinc has no
        # -build-mode:dll, so the directory has nothing odinc can run yet.
        rc, out = steps.run('build needed/lib (dll)',
                            [ctx.odinc, 'build', 'lib/lib.odin',
                             '-build-mode:dll', '-out:lib/libtpneeded.so'], cwd=needed)
        if rc != 0:
            steps.blocked('build needed/lib (dll)',
                          'odinc cannot build a shared library (no -build-mode:dll): '
                          + first_line(out))
        rc, out = steps.run('build needed/app', [ctx.odinc, 'build', 'app/app.odin',
                                                 '-out:lib/app'], cwd=needed)
        steps.require_rc('build needed/app', rc, out)
        rc, out = steps.run('run needed/lib/app', ['./lib/app'], cwd=needed)
        steps.require_rc('run needed/lib/app', rc, out)
    else:
        rc, out = steps.run('build needed/lib (dll)',
                            [ctx.oracle, 'build', 'needed/lib',
                             '-build-mode:dll', '-out:needed/lib/libtpneeded.so'], cwd=wd)
        steps.require_rc('build needed/lib (dll)', rc, out)
        rc, out = steps.run('build needed/app', [ctx.oracle, 'build', 'needed/app',
                                                 '-out:needed/lib/app'], cwd=wd)
        steps.require_rc('build needed/app', rc, out)
        rc, out = steps.run('run needed/lib/app', ['./needed/lib/app'], cwd=wd)
        steps.require_rc('run needed/lib/app', rc, out)

    rc, out = steps.run('readelf -d', ['readelf', '-d', 'lib/app'], cwd=needed)
    steps.require_rc('readelf -d', rc, out)
    n = count_contains(out, '[libtpneeded.so]')
    steps.require_text('DT_NEEDED count', n, 1)
    return 'DT_NEEDED names libtpneeded.so once'


def recipe_issue_4273(ctx, steps, oracle):
    """run.sh: ``rm -rf issue_4273`` block (test_issue_4273)."""
    wd = ctx.work / 'recipe_issue_4273'
    shutil.rmtree(wd, ignore_errors=True)
    shutil.copytree(ctx.odin_root / 'tests/issues/test_issue_4273', wd / 'issue_4273')
    lib = wd / 'issue_4273/lib'

    if not oracle:
        rc, out = steps.run('build issue_4273/lib (dll, separate modules)',
                            [ctx.odinc, 'build', 'lib/lib.odin', '-use-separate-modules',
                             '-build-mode:dll', '-out:lib/libissue4273.so'], cwd=wd / 'issue_4273')
        if rc != 0:
            steps.blocked('build issue_4273/lib (dll, separate modules)',
                          'odinc cannot build a shared library with separate modules: '
                          + first_line(out))
        rc, out = steps.run('build issue_4273/app',
                            [ctx.odinc, 'build', 'app/app.odin', '-use-separate-modules',
                             '-out:lib/app'], cwd=wd / 'issue_4273')
        steps.require_rc('build issue_4273/app', rc, out)
    else:
        rc, out = steps.run('build issue_4273/lib (dll, separate modules)',
                            [ctx.oracle, 'build', 'issue_4273/lib', '-use-separate-modules',
                             '-build-mode:dll', '-out:issue_4273/lib/libissue4273.so'], cwd=wd)
        steps.require_rc('build issue_4273/lib (dll, separate modules)', rc, out)
        rc, out = steps.run('build issue_4273/app',
                            [ctx.oracle, 'build', 'issue_4273/app', '-use-separate-modules',
                             '-out:issue_4273/lib/app'], cwd=wd)
        steps.require_rc('build issue_4273/app', rc, out)

    rc, out = steps.run('run issue_4273/lib/app', ['./lib/app'], cwd=wd / 'issue_4273')
    steps.require_rc('run issue_4273/lib/app', rc, out)
    rc, out = steps.run('readelf --dyn-syms',
                        ['readelf', '--dyn-syms', '-W', 'lib/libissue4273.so', 'lib/app'],
                        cwd=wd / 'issue_4273')
    steps.require_rc('readelf --dyn-syms', rc, out)
    n = count_contains(out, '::')
    steps.require_text('exported :: symbols', n, 0)
    return 'no Odin :: symbols in the shared library or the executable'


def recipe_paths_sandbox(ctx, steps, oracle):
    """run.sh: ``SB=../test_paths_sandbox`` block (test_paths_sandbox)."""
    sb = ctx.odin_root / 'tests/issues/test_paths_sandbox'
    c = ctx.oracle if oracle else ctx.odinc
    common = ['-no-entry-point']

    def check(label, path, extra=(), want_rc=None):
        rc, out = steps.run(label, [c, 'check', path] + common + list(extra),
                            cwd=ctx.work)
        if want_rc is not None:
            steps.require_rc(label, rc, out, want_rc)
        return out

    def target(path, main_file):
        if oracle:
            return str(path)
        return str(path / main_file)

    # The exact diagnostic counts of run.sh. A check with errors exits 1.
    load_out = check('check load (sandboxed)', target(sb / 'load', 'load.odin'),
                     ['-sandbox-root:%s/load' % sb, '-collection:foo=%s/coll' % sb],
                     want_rc=1)
    foreign_out = check('check foreign (sandboxed)', target(sb / 'foreign', 'foreign.odin'),
                        ['-sandbox-root:%s/foreign' % sb], want_rc=1)
    roots_out = check('check roots (sandboxed)', target(sb / 'roots', 'roots.odin'),
                      ['-sandbox-root:%s/roots' % sb], want_rc=1)
    main_out = check('check roots (wrong sandbox)', target(sb / 'roots', 'roots.odin'),
                     ['-sandbox-root:%s' % (ctx.odin_root / 'tests/issues/test_issue_6165')],
                     want_rc=1)

    checks = [
        ('LOAD outside', count_contains(load_out, 'is outside every -sandbox-root'), 8),
        ('LOAD NUL', count_contains(load_out, 'it contains a NUL byte'), 1),
        ('LOAD collection', count_contains(load_out, 'collection and every -sandbox-root'), 2),
        ('LOAD errors', count_contains_ci(load_out, 'error:'), 11),
        ('FOREIGN name', count_contains(foreign_out, 'must be a name, not a path'), 2),
        ('FOREIGN outside', count_contains(foreign_out, 'is outside every -sandbox-root'), 1),
        ('ROOTS outside', count_contains(roots_out, 'is outside every -sandbox-root'), 2),
        ('MAIN package', count_contains(main_out, 'The main package'), 1),
    ]
    bad = ['%s=%d(want %d)' % (label, got, want) for label, got, want in checks if got != want]
    if bad:
        raise RecipeFail('diagnostic counts: ' + ', '.join(bad))

    # Clean checks (no sandbox flags, then two roots wide enough).
    for label, path, main_file, extra in [
        ('check foreign clean', sb / 'foreign', 'foreign.odin', []),
        ('check roots clean', sb / 'roots', 'roots.odin', []),
        ('check roots two roots', sb / 'roots', 'roots.odin',
         ['-sandbox-root:%s/roots' % sb, '-sandbox-root:%s' % (sb / '..' / '..' / '..')]),
    ]:
        check(label, target(path, main_file), extra, want_rc=0)

    # A sandbox root reached through a symlink inside itself.
    link = ctx.work / 'sb_link'
    shutil.rmtree(link, ignore_errors=True)
    (link / 'root').mkdir(parents=True)
    (link / 'root' / 'x.txt').write_text('ok\n')
    (link / 'root' / 'up').symlink_to(str(link))
    (link / 'root' / 'main.odin').write_text(
        'package sb_link\n\nA :: #load("up/root/x.txt", string)\n'
        'B :: #exists("up/root/missing.txt")\n\n'
        '#assert(A == "ok\\n")\n#assert(!B)\n')
    check('check symlinked root',
          'sb_link/root' if oracle else 'sb_link/root/main.odin',
          ['-sandbox-root:sb_link/root'], want_rc=0)
    return 'sandbox diagnostic counts, clean checks and symlinked root'


RECIPES = {
    'test_issue_4273': recipe_issue_4273,
    'test_paths_identity': recipe_paths_identity,
    'test_paths_needed': recipe_paths_needed,
    'test_paths_sandbox': recipe_paths_sandbox,
}


def sweep_recipe(ctx, name):
    fn = RECIPES[name]
    oracle_wanted = ctx.oracle_always and not ctx.no_oracle and ctx.oracle.exists()
    for oracle in ([False, True] if oracle_wanted else [False]):
        steps = Steps(ctx, name)
        tag = 'oracle' if oracle else 'odinc'
        try:
            detail = fn(ctx, steps, oracle)
            print('%s\trecipe:%s\tPASS\t%s' % (name, tag, detail), flush=True)
        except RecipeBlocked as e:
            print('%s\trecipe:%s\tBLOCKED\t%s' % (name, tag, e), flush=True)
        except RecipeFail as e:
            print('%s\trecipe:%s\tFAIL\t%s' % (name, tag, e), flush=True)
    return


# --- ordinary merged directories ---------------------------------------------

def sweep_one(ctx, name):
    src_dir = ctx.odin_root / 'tests/issues' / name
    odin_files = sorted(src_dir.glob('*.odin'))
    if not odin_files:
        return (name, '-', 'SKIP', 'no top-level .odin files')
    wd = ctx.work / name
    src = wd / 'src'
    if ctx.rebuild or not src.exists():
        shutil.rmtree(wd, ignore_errors=True)
        shutil.copytree(src_dir, src)
    # The merge tool writes a synthetic main even when every file was
    # filtered; remember that outcome so a reused work dir stays SKIP.
    filtered_marker = wd / 'filtered'
    if filtered_marker.exists():
        return (name, '-', 'SKIP', 'all files filtered for linux/amd64')
    merged = src / 'merged.odin'
    if ctx.rebuild or not merged.exists():
        txt = '\n'.join(f.read_text() for f in odin_files)
        no_main = re.search(r'^\s*main\s*::\s*proc', txt, re.M) is not None
        menv = dict(ctx.env)
        if no_main:
            menv['MERGE_NO_MAIN'] = '1'
        p = subprocess.run([sys.executable, str(MK_OFFICIAL), str(src_dir), str(merged)],
                           capture_output=True, text=True, env=menv)
        if p.returncode != 0:
            return (name, '-', 'SKIP', 'merge failed: ' + p.stderr.strip()[:150])
        if 'files=0' in p.stdout:
            merged.unlink(missing_ok=True)
            filtered_marker.write_text('')
            return (name, '-', 'SKIP', 'all files filtered for linux/amd64')
    mtxt = merged.read_text()
    no_main = 'main :: proc() {\n\tfailed := 0' not in mtxt
    mode = 'prog' if no_main else ('test' if 'testing.T' in mtxt else 'check')

    od_bin = wd / 'odinc_bin'
    or_bin = wd / 'oracle_bin'
    if mode == 'check':
        od_rc, od_out = ctx.run([ctx.odinc, 'check', merged], cwd=src)
        or_rc, or_out = ctx.run([ctx.oracle, 'build', merged, '-file',
                                 '-out:' + str(or_bin)], cwd=src)
        if od_rc == 0 and or_rc == 0:
            return (name, mode, 'PASS', 'both accept')
        if od_rc != 0 and or_rc != 0:
            return (name, mode, 'PASS(both reject)', '-')
        if od_rc == 0 and or_rc != 0:
            return (name, mode, 'ORACLE_FAIL', first_line(or_out))
        return (name, mode, 'OUR_BUILD_FAIL', first_line(od_out))
    if ctx.rebuild or not (od_bin.exists() and or_bin.exists()):
        od_rc, od_out = ctx.run([ctx.odinc, 'build', merged, '-out:' + str(od_bin)], cwd=src)
        or_rc, or_out = ctx.run([ctx.oracle, 'build', merged, '-file',
                                 '-out:' + str(or_bin)], cwd=src)
        (wd / 'odinc_build.log').write_text(od_out)
        (wd / 'oracle_build.log').write_text(or_out)
    else:
        od_out = (wd / 'odinc_build.log').read_text()
        or_out = (wd / 'oracle_build.log').read_text()
        od_rc = 0 if od_bin.exists() else 1
        or_rc = 0 if or_bin.exists() else 1
    if od_rc != 0 and or_rc != 0:
        return (name, mode, 'PASS(both reject)', '-')
    if od_rc != 0:
        return (name, mode, 'OUR_BUILD_FAIL', first_line(od_out))
    if or_rc != 0:
        return (name, mode, 'ORACLE_FAIL', first_line(or_out))
    od_run, _ = ctx.run([od_bin], timeout=120, cwd=src)
    or_run, _ = ctx.run([or_bin], timeout=120, cwd=src)
    if od_run == or_run:
        return (name, mode, 'PASS', 'exit %d' % od_run)
    return (name, mode, 'DIFF', 'exit odinc=%d oracle=%d' % (od_run, or_run))


def all_dirs(ctx):
    root = ctx.odin_root / 'tests/issues'
    return sorted(p.name for p in root.iterdir()
                  if p.is_dir() and not p.name.startswith('.') and p.name != 'build')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('dirs', nargs='*')
    ap.add_argument('--odin-root', default=os.environ.get('ODIN_ROOT', DEFAULT_ODIN_ROOT))
    ap.add_argument('--odinc', default=str(REPO_ROOT / 'bin/odinc'))
    ap.add_argument('--work', default=os.path.join(os.environ.get('TMPDIR', '/tmp'),
                                                  'odinc_sweep'))
    ap.add_argument('--rebuild', action='store_true')
    ap.add_argument('--oracle', action='store_true',
                    help='also run recipe directories with the oracle')
    ap.add_argument('--no-oracle', action='store_true', help=argparse.SUPPRESS)
    args = ap.parse_args()
    ctx = Ctx(args)
    names = args.dirs or all_dirs(ctx)
    for name in names:
        if name in RECIPES:
            sweep_recipe(ctx, name)
        else:
            print('\t'.join(str(x) for x in sweep_one(ctx, name)), flush=True)


if __name__ == '__main__':
    main()
