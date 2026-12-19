#!/usr/bin/env python3
"""Differential generator for defer/scope bookkeeping in odinc.

Composes small deterministic Odin programs from scope-forming constructs
(nested blocks, if/else, when, for-range, for-index, for-in-string, for-in-map,
switch with fallthrough, labeled and unlabeled break/continue, return, defers at
every level, defer blocks with nested defers, multiple defers, defers whose
operands are evaluated at scope exit) and compares odinc against the official
Odin compiler by program stdout.

Every side effect appends one digit to a global trace and adds it to a global
counter, so both the number and the order of executed defers are observable:

    mark(k):  trace[tlen] = '0' + k;  tlen += 1;  n += int(k)

A divergence is minimized by deleting AST nodes (and the subtrees they carry)
while the outputs keep differing, then reported with both outputs.

Usage:
    tools/defer_scope_diff.py --count 600 --seed 1 --jobs 8
    tools/defer_scope_diff.py --count 1 --seed 1 --keep /var/tmp/x --minimize

Environment: ODIN_ROOT must point at an Odin checkout that has core:.
--oracle defaults to $ODIN_ROOT/odin, --odinc to bin/odinc next to this script.
All produced binaries live under --work (default /var/tmp/defer_scope_diff) and
are removed after each program unless it diverged.
"""
import argparse
import os
import random
import shutil
import subprocess
import sys
from concurrent.futures import ProcessPoolExecutor

# --- AST -------------------------------------------------------------------
# A program is a tree of dicts. Every node renders to Odin statements.
# Block-like nodes carry nested blocks; the minimizer deletes any child node.

def block(stmts=None):
    return {'kind': 'block', 'stmts': stmts or []}


def gen_block(rng, ctx, depth, lo=0, hi=3):
    b = block()
    count = rng.randint(lo, hi if depth < ctx.max_depth else 1)
    for _ in range(count):
        s = gen_stmt(rng, ctx, depth)
        if s is None:
            continue
        b['stmts'].append(s)
        if terminates(s):
            break  # no unreachable statements
    return b


def maybe_probe_var(rng, body, expr):
    # Read the loop variable in a deterministic, printable way so a wrong
    # value or stale slot shows up in the trace.
    if rng.random() < 0.5:
        body['stmts'].insert(0, {'kind': 'mark_expr', 'expr': expr})


def terminates(s):
    k = s['kind']
    if k in ('break', 'continue', 'return', 'fallthrough'):
        return True
    if k == 'block':
        stmts = s['stmts'] if 'stmts' in s else s['body']['stmts']
        if stmts:
            return terminates(stmts[-1])
    if k == 'when':
        # Only the active branch is checked, so its termination is known.
        if s['cond']:
            if s['body']['stmts']:
                return terminates(s['body']['stmts'][-1])
        elif s['els'] is not None and s['els']['stmts']:
            return terminates(s['els']['stmts'][-1])
    return False


class Ctx:
    def __init__(self, max_depth):
        self.max_depth = max_depth
        self.loop_depth = 0          # enclosing loops (unlabeled break/continue)
        self.breakable_depth = 0     # enclosing loops + switches (unlabeled break)
        self.loop_labels = []        # labels of enclosing loops (labeled continue)
        self.breakable_labels = []   # labels of enclosing breakables (labeled break)
        self.label_n = 0
        self.var_n = 0
        # Inside a `defer { ... }` body: or_return/or_break/or_continue are
        # rejected by the oracle, and only the defer body's own loops may be
        # targets (outer labels are hidden by gen_defer_loop).
        self.in_defer = False
        # The body being generated belongs to a proc with named multi-results:
        # `or_return` is legal and `return` takes values.
        self.multi_return = False

    def new_label(self):
        self.label_n += 1
        return 'L%d' % self.label_n

    def new_var(self):
        self.var_n += 1
        return 'v%d' % self.var_n


CONDS = ['n % 2 == 0', 'n < 3', 'n % 3 != 1', 'true', 'n >= 0']


def gen_defer_body(rng, ctx, depth):
    """Body of a `defer { ... }`: marks, nested defers and a bounded loop with
    its own break/continue, all executed when the deferred block runs."""
    saved_in_defer = ctx.in_defer
    ctx.in_defer = True
    inner = block()
    for _ in range(rng.randint(1, 3)):
        r = rng.random()
        if r < 0.2 and depth < 2:
            inner['stmts'].append(gen_kind('defer_block', rng, ctx, depth + 1))
        elif r < 0.4:
            inner['stmts'].append(gen_defer_loop(rng, ctx, depth))
        else:
            inner['stmts'].append(gen_kind(rng.choice(['mark', 'defer_k']), rng, ctx, depth))
    ctx.in_defer = saved_in_defer
    # The oracle rejects labelled break/continue inside a defer body; the
    # unlabeled forms target the same (innermost) loop.
    for x in walk_nodes(inner):
        if x.get('kind') in ('break', 'continue'):
            x['label'] = None
    return inner


def gen_defer_loop(rng, ctx, depth):
    # A defer body is a fresh scope for labels: hide the enclosing loops so
    # the body only ever targets this loop.
    saved_loop_labels = ctx.loop_labels
    saved_breakable_labels = ctx.breakable_labels
    ctx.loop_labels = []
    ctx.breakable_labels = []
    loop = gen_kind(rng.choice(['for_index', 'for_string']), rng, ctx, depth)
    ctx.loop_labels = saved_loop_labels
    ctx.breakable_labels = saved_breakable_labels
    body = loop['body']
    if not terminates(body) and rng.random() < 0.7:
        body['stmts'].append({'kind': rng.choice(['break', 'continue']), 'label': None})
    return loop


def gen_coll_loop(rng, ctx, depth, kind):
    label = ctx.new_label() if rng.random() < 0.4 else None
    var = ctx.new_var()
    ivar = ctx.new_var() if kind == 'for_slice' else None
    ctx.loop_depth += 1
    ctx.breakable_depth += 1
    if label:
        ctx.loop_labels.append(label)
        ctx.breakable_labels.append(label)
    body = gen_block(rng, ctx, depth + 1, lo=1)
    if label:
        ctx.loop_labels.pop()
        ctx.breakable_labels.pop()
    ctx.loop_depth -= 1
    ctx.breakable_depth -= 1
    maybe_probe_var(rng, body, var)
    return {'kind': kind, 'label': label, 'var': var, 'ivar': ivar, 'body': body}


def gen_stmt(rng, ctx, depth):
    choices = [
        ('mark', 5),
        ('defer_k', 5),
        ('defer_expr', 1),
        ('defer_block', 1),
        ('block', 3 if depth < ctx.max_depth else 1),
        ('if', 3 if depth < ctx.max_depth else 1),
        ('when', 1 if depth < ctx.max_depth else 0),
        ('for_range', 2 if depth < ctx.max_depth else 0),
        ('for_index', 2 if depth < ctx.max_depth else 0),
        ('for_string', 2 if depth < ctx.max_depth else 0),
        ('for_map', 2 if depth < ctx.max_depth else 0),
        ('for_array', 2 if depth < ctx.max_depth else 0),
        ('for_slice', 2 if depth < ctx.max_depth else 0),
        ('switch', 2 if depth < ctx.max_depth else 0),
        ('if_init', 2 if depth < ctx.max_depth else 0),
        ('or_else', 2),
    ]
    if ctx.breakable_depth > 0 or ctx.breakable_labels:
        choices.append(('break', 3))
    if ctx.loop_depth > 0 or ctx.loop_labels:
        choices.append(('continue', 3))
    if not ctx.in_defer:
        if ctx.breakable_depth > 0:
            choices.append(('or_break', 1))
        if ctx.loop_depth > 0:
            choices.append(('or_continue', 1))
    if ctx.multi_return and not ctx.in_defer:
        choices.append(('or_return', 2))
    if depth >= 1 and not ctx.in_defer:
        choices.append(('return', 1))
    kinds, weights = zip(*[(k, w) for k, w in choices if w > 0])
    kind = rng.choices(kinds, weights)[0]
    return gen_kind(kind, rng, ctx, depth)


def gen_kind(kind, rng, ctx, depth):
    if kind == 'mark':
        return {'kind': 'mark', 'k': rng.randint(1, 9)}
    if kind == 'defer_k':
        return {'kind': 'defer_k', 'k': rng.randint(1, 9)}
    if kind == 'defer_expr':
        return {'kind': 'defer_expr'}
    if kind == 'defer_block':
        # Nested defers inside a deferred block run LIFO when the block runs;
        # loops in the block push their own break/continue targets.
        return {'kind': 'defer_block', 'body': gen_defer_body(rng, ctx, depth)}
    if kind == 'block':
        label = ctx.new_label() if rng.random() < 0.3 else None
        if label:
            ctx.breakable_labels.append(label)
        body = gen_block(rng, ctx, depth + 1)
        if label:
            ctx.breakable_labels.pop()
        return {'kind': 'block', 'label': label, 'body': body}
    if kind == 'if':
        label = ctx.new_label() if rng.random() < 0.2 else None
        if label:
            ctx.breakable_labels.append(label)
        then = gen_block(rng, ctx, depth + 1)
        els = gen_block(rng, ctx, depth + 1) if rng.random() < 0.5 else None
        if label:
            ctx.breakable_labels.pop()
        return {'kind': 'if', 'cond': rng.choice(CONDS),
                'label': label, 'then': then, 'els': els}
    if kind == 'when':
        # `when` opens no defer scope: defers in the active branch belong to
        # the enclosing one. Both branches are parsed; only one is checked.
        return {'kind': 'when', 'cond': rng.random() < 0.5,
                'body': gen_block(rng, ctx, depth + 1),
                'els': gen_block(rng, ctx, depth + 1) if rng.random() < 0.6 else None}
    if kind == 'for_range':
        label = ctx.new_label() if rng.random() < 0.3 else None
        var = ctx.new_var()
        ctx.loop_depth += 1
        ctx.breakable_depth += 1
        if label:
            ctx.loop_labels.append(label)
            ctx.breakable_labels.append(label)
        body = gen_block(rng, ctx, depth + 1, lo=1)
        if label:
            ctx.loop_labels.pop()
            ctx.breakable_labels.pop()
        ctx.loop_depth -= 1
        ctx.breakable_depth -= 1
        maybe_probe_var(rng, body, var)
        return {'kind': 'for_range', 'label': label, 'var': var, 'body': body}
    if kind == 'for_index':
        label = ctx.new_label() if rng.random() < 0.3 else None
        var = ctx.new_var()
        ctx.loop_depth += 1
        ctx.breakable_depth += 1
        if label:
            ctx.loop_labels.append(label)
            ctx.breakable_labels.append(label)
        body = gen_block(rng, ctx, depth + 1, lo=1)
        if label:
            ctx.loop_labels.pop()
            ctx.breakable_labels.pop()
        ctx.loop_depth -= 1
        ctx.breakable_depth -= 1
        maybe_probe_var(rng, body, var)
        return {'kind': 'for_index', 'label': label, 'var': var, 'body': body}
    if kind == 'for_string':
        label = ctx.new_label() if rng.random() < 0.3 else None
        cvar = ctx.new_var()
        ctx.loop_depth += 1
        ctx.breakable_depth += 1
        if label:
            ctx.loop_labels.append(label)
            ctx.breakable_labels.append(label)
        body = gen_block(rng, ctx, depth + 1, lo=1)
        if label:
            ctx.loop_labels.pop()
            ctx.breakable_labels.pop()
        ctx.loop_depth -= 1
        ctx.breakable_depth -= 1
        maybe_probe_var(rng, body, 'int(%s)' % cvar)
        return {'kind': 'for_string', 'label': label, 'var': cvar, 'body': body}
    if kind == 'for_map':
        label = ctx.new_label() if rng.random() < 0.3 else None
        kvar, vvar = ctx.new_var(), ctx.new_var()
        ctx.loop_depth += 1
        ctx.breakable_depth += 1
        if label:
            ctx.loop_labels.append(label)
            ctx.breakable_labels.append(label)
        body = gen_block(rng, ctx, depth + 1, lo=1)
        if label:
            ctx.loop_labels.pop()
            ctx.breakable_labels.pop()
        ctx.loop_depth -= 1
        ctx.breakable_depth -= 1
        return {'kind': 'for_map', 'label': label, 'kvar': kvar, 'vvar': vvar, 'body': body}
    if kind == 'switch':
        label = ctx.new_label() if rng.random() < 0.3 else None
        if label:
            ctx.breakable_labels.append(label)
        ctx.breakable_depth += 1
        cases = []
        ncases = rng.randint(1, 2)
        for _ in range(ncases):
            cases.append(gen_block(rng, ctx, depth + 1))
        has_default = rng.random() < 0.7
        if has_default:
            cases.append(gen_block(rng, ctx, depth + 1))
        # fallthrough: only from a non-last case whose body does not terminate
        fall = [False] * len(cases)
        for i in range(len(cases) - 1):
            if rng.random() < 0.25 and not terminates(cases[i]):
                fall[i] = True
        ctx.breakable_depth -= 1
        if label:
            ctx.breakable_labels.pop()
        return {'kind': 'switch', 'label': label, 'cases': cases,
                'has_default': has_default, 'fall': fall}
    if kind == 'if_init':
        # `if v := ...; cond`: the bound variable is in scope in both branches.
        v = ctx.new_var()
        return {'kind': 'if_init', 'var': v,
                'then': gen_block(rng, ctx, depth + 1),
                'els': gen_block(rng, ctx, depth + 1) if rng.random() < 0.5 else None}
    if kind == 'for_array':
        return gen_coll_loop(rng, ctx, depth, 'for_array')
    if kind == 'for_slice':
        return gen_coll_loop(rng, ctx, depth, 'for_slice')
    if kind == 'or_else':
        v = ctx.new_var()
        return {'kind': 'or_else', 'var': v, 'cond': rng.choice(CONDS), 'fallback': rng.randint(1, 9)}
    if kind == 'or_break':
        label = rng.choice(ctx.loop_labels) if ctx.loop_labels and rng.random() < 0.3 else None
        return {'kind': 'or_break', 'var': ctx.new_var(), 'cond': rng.choice(CONDS), 'label': label}
    if kind == 'or_continue':
        label = rng.choice(ctx.loop_labels) if ctx.loop_labels and rng.random() < 0.3 else None
        return {'kind': 'or_continue', 'var': ctx.new_var(), 'cond': rng.choice(CONDS), 'label': label}
    if kind == 'or_return':
        return {'kind': 'or_return', 'var': ctx.new_var(), 'cond': rng.choice(CONDS)}
    if kind == 'break':
        label = None
        if ctx.breakable_labels and (ctx.breakable_depth == 0 or rng.random() < 0.5):
            label = rng.choice(ctx.breakable_labels)
        return {'kind': 'break', 'label': label}
    if kind == 'continue':
        label = None
        if ctx.loop_labels and (ctx.loop_depth == 0 or rng.random() < 0.5):
            label = rng.choice(ctx.loop_labels)
        return {'kind': 'continue', 'label': label}
    if kind == 'return':
        return {'kind': 'return', 'multi': ctx.multi_return}
    raise AssertionError(kind)


# --- Rendering -------------------------------------------------------------

def render_block(b, ind):
    out = []
    for s in b['stmts']:
        out += render_stmt(s, ind)
    return out


def render_stmt(s, ind):
    t = '\t' * ind
    k = s['kind']
    if k == 'mark':
        return ['%smark(%d)' % (t, s['k'])]
    if k == 'mark_expr':
        return ['%smark(u8(%s %% 8))' % (t, s['expr'])]
    if k == 'defer_k':
        return ['%sdefer mark(%d)' % (t, s['k'])]
    if k == 'defer_expr':
        return ['%sdefer mark(u8(n %% 10))' % t]
    if k == 'defer_block':
        out = ['%sdefer {' % t]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'block':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%s{' % (t, lab)]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'if':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sif %s {' % (t, lab, s['cond'])]
        out += render_block(s['then'], ind + 1)
        if s['els'] is not None:
            out.append('%s} else {' % t)
            out += render_block(s['els'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'when':
        out = ['%swhen %s {' % (t, 'true' if s['cond'] else 'false')]
        out += render_block(s['body'], ind + 1)
        if s['els'] is not None:
            out.append('%s} else {' % t)
            out += render_block(s['els'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'for_range':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sfor %s in 0..<3 {' % (t, lab, s['var'])]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'for_index':
        lab = '%s: ' % s['label'] if s['label'] else ''
        v = s['var']
        out = ['%s%sfor %s := 0; %s < 3; %s += 1 {' % (t, lab, v, v, v)]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'for_string':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sfor %s in "ab" {' % (t, lab, s['var'])]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'for_map':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sfor %s, %s in m {' % (t, lab, s['kvar'], s['vvar'])]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'switch':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sswitch n %% 3 {' % (t, lab)]
        vals = ['0', '1', '2']
        for i, case in enumerate(s['cases']):
            if s['has_default'] and i == len(s['cases']) - 1:
                out.append('%scase:' % t)
            else:
                out.append('%scase %s:' % (t, vals[i % 3]))
            body = render_block(case, ind + 1)
            if s['fall'][i]:
                out += body
                out.append('%s\tfallthrough' % t)
            else:
                if not body:
                    body = ['%s\tbreak' % t]
                out += body
        out.append('%s}' % t)
        return out
    if k == 'if_init':
        v = s['var']
        out = ['%sif %s := n %% 3; %s == 0 {' % (t, v, v)]
        out += render_block(s['then'], ind + 1)
        if s['els'] is not None:
            out.append('%s} else {' % t)
            out += render_block(s['els'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'for_array':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sfor %s in arr {' % (t, lab, s['var'])]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k == 'for_slice':
        lab = '%s: ' % s['label'] if s['label'] else ''
        out = ['%s%sfor %s, %s in sl {' % (t, lab, s['var'], s['ivar'])]
        out += render_block(s['body'], ind + 1)
        out.append('%s}' % t)
        return out
    if k in ('or_else', 'or_break', 'or_continue', 'or_return'):
        v = s['var']
        if k == 'or_else':
            out = ['%s%s := fallible(%s) or_else %d' % (t, v, s['cond'], s['fallback'])]
        elif k == 'or_return':
            out = ['%s%s := fallible(%s) or_return' % (t, v, s['cond'])]
        else:
            kw = 'or_break' if k == 'or_break' else 'or_continue'
            lab = ' ' + s['label'] if s.get('label') else ''
            out = ['%s%s := fallible(%s) %s%s' % (t, v, s['cond'], kw, lab)]
        out.append('%smark(u8(%s %% 8))' % (t, v))
        return out
    if k == 'break':
        return ['%sbreak%s' % (t, ' ' + s['label'] if s['label'] else '')]
    if k == 'continue':
        return ['%scontinue%s' % (t, ' ' + s['label'] if s['label'] else '')]
    if k == 'return':
        return ['%sreturn 1, true' % t] if s.get('multi') else ['%sreturn' % t]
    if k == 'fallthrough':
        return ['%sfallthrough' % t]
    raise AssertionError(k)


def tree_uses(node, kinds):
    for x in walk_nodes(node):
        if x.get('kind') in kinds:
            return True
    return False


def render_proc_body(lines, tree, ind):
    if tree_uses(tree, ('for_array',)):
        lines.append('\tarr := [3]int{1, 2, 3}')
    if tree_uses(tree, ('for_slice',)):
        lines.append('\tsl := []int{4, 5, 6}')
    lines += render_block(tree, ind)
    return lines


def render_program(prog):
    sub = prog['sub']
    run = prog['run']
    lines = [
        'package main',
        '',
        'import "core:fmt"',
        '',
        'n: int',
        'tlen: int',
        'trace: [4096]u8',
        '',
        'mark :: proc(k: u8) {',
        '\ttrace[tlen] = \'0\' + k',
        '\ttlen += 1',
        '\tn += int(k)',
        '}',
        '',
        'fallible :: proc(b: bool) -> (int, bool) {',
        '\tif b { return 5, true }',
        '\treturn 0, false',
        '}',
        '',
        'sub :: proc() -> (res: int, ok: bool) {',
    ]
    if tree_uses(sub, ('for_map',)):
        lines += ['\tm := make(map[int]int)', '\tm[1] = 10', '\tm[2] = 20']
    render_proc_body(lines, sub, 1)
    # Only a direct trailing `return` makes appended code an error; unreachable
    # returns after if/when/block are accepted by the oracle.
    if not (sub['stmts'] and sub['stmts'][-1]['kind'] == 'return'):
        lines.append('\treturn 1, true')
    lines += [
        '}',
        '',
        'run :: proc() {',
        '\tm := make(map[int]int)',
        '\tm[1] = 10',
        '\tm[2] = 20',
        '\tv_sub, ok_sub := sub()',
        '\tmark(ok_sub ? 1 : 2)',
        '\tmark(u8(v_sub % 8))',
    ]
    render_proc_body(lines, run, 1)
    lines += [
        '}',
        '',
        'main :: proc() {',
        '\trun()',
        '\tfmt.println(n)',
        '\tfmt.println(string(trace[:tlen]))',
        '}',
    ]
    return '\n'.join(lines) + '\n'


def gen_program(seed):
    rng = random.Random(seed)
    ctx = Ctx(max_depth=rng.randint(2, 4))
    run = gen_block(rng, ctx, 0, lo=2, hi=5)
    # The second proc has named multi-results: or_return is legal there and
    # `return` takes values.
    ctx.multi_return = True
    sub = gen_block(rng, ctx, 0, lo=1, hi=3)
    return {'kind': 'program', 'run': run, 'sub': sub}


# --- Running ---------------------------------------------------------------

class Cfg:
    odinc = ''
    oracle = ''
    odin_root = ''
    work = ''
    timeout = 10
    extra_args = ()


def run_one(args):
    idx, seed, cfg_values = args
    Cfg.odinc, Cfg.oracle, Cfg.odin_root, Cfg.work, Cfg.timeout, Cfg.extra_args = cfg_values
    src = render_program(gen_program(seed))
    return idx, seed, src, run_source(Cfg, idx, seed, src, keep=False)


def run_source(cfg, idx, seed, src, keep):
    d = os.path.join(cfg.work, 'p%05d' % idx)
    if os.path.isdir(d):
        shutil.rmtree(d)
    os.makedirs(d)
    src_path = os.path.join(d, 'main.odin')
    with open(src_path, 'w') as f:
        f.write(src)
    env = dict(os.environ)
    env['ODIN_ROOT'] = cfg.odin_root
    env['ODINC_NO_CACHE'] = '1'
    res = {'seed': seed, 'src': src_path}
    for name, cmd in (('odinc', [cfg.odinc, 'build', src_path, '-file', '-out:' + os.path.join(d, 'odinc_bin')] + list(cfg.extra_args)),
                      ('oracle', [cfg.oracle, 'build', src_path, '-file', '-out:' + os.path.join(d, 'oracle_bin')])):
        try:
            cp = subprocess.run(cmd, cwd=d, env=env, capture_output=True, text=True, timeout=120)
        except subprocess.TimeoutExpired:
            res[name + '_out'] = None
            res[name + '_err'] = 'COMPILE TIMEOUT'
            continue
        if cp.returncode != 0:
            res[name + '_out'] = None
            res[name + '_err'] = (cp.stdout + cp.stderr)[:2000]
            continue
        binary = os.path.join(d, name + '_bin')
        try:
            rp = subprocess.run([binary], cwd=d, capture_output=True, text=True, timeout=cfg.timeout)
            res[name + '_out'] = rp.stdout
            res[name + '_rc'] = rp.returncode
            res[name + '_err'] = rp.stderr[:500]
        except subprocess.TimeoutExpired:
            res[name + '_out'] = None
            res[name + '_err'] = 'RUN TIMEOUT'
    if res.get('oracle_out') is None:
        res['status'] = 'invalid'
    elif (res.get('odinc_out'), res.get('odinc_rc')) != (res.get('oracle_out'), res.get('oracle_rc')):
        res['status'] = 'diverged'
    else:
        res['status'] = 'clean'
    res['diverges'] = res['status'] == 'diverged'
    res['dir'] = d
    if not keep and not res['diverges']:
        shutil.rmtree(d)
        res['dir'] = None
    elif not res['diverges']:
        shutil.rmtree(d)
        res['dir'] = None
    return res


# --- Minimizing ------------------------------------------------------------

def slots(node):
    """Yield (container, key, child) for every removable child of node."""
    k = node['kind']
    if k == 'program':
        yield ('dict', node, 'run', node['run'])
        yield ('dict', node, 'sub', node['sub'])
    elif k == 'block':
        if 'stmts' in node:
            for i, s in enumerate(node['stmts']):
                yield ('list', node['stmts'], i, s)
        else:
            yield ('dict', node, 'body', node['body'])
    elif k == 'if':
        yield ('dict', node, 'then', node['then'])
        if node['els'] is not None:
            yield ('dict', node, 'els', node['els'])
    elif k == 'if_init':
        yield ('dict', node, 'then', node['then'])
        if node['els'] is not None:
            yield ('dict', node, 'els', node['els'])
    elif k == 'when':
        yield ('dict', node, 'body', node['body'])
        if node['els'] is not None:
            yield ('dict', node, 'els', node['els'])
    elif k in ('for_range', 'for_index', 'for_string', 'for_map', 'for_array', 'for_slice', 'defer_block'):
        yield ('dict', node, 'body', node['body'])
    elif k == 'switch':
        for i, c in enumerate(node['cases']):
            yield ('list', node['cases'], i, c)


def find_parent(root, target):
    for child in walk_nodes(root):
        for slot in slots(child):
            if slot[3] is target:
                return slot
    return None


def walk_nodes(node):
    yield node
    for slot in slots(node):
        yield from walk_nodes(slot[3])


def minimize(cfg, seed, src, diverges_fn, max_rounds=6):
    """Delete AST nodes while the program keeps diverging."""
    best = src
    for _ in range(max_rounds):
        tree = gen_program(seed)
        # try deleting nodes in a deterministic order, restoring the tree each time
        improved = False
        candidates = list(walk_nodes(tree))
        for target in candidates:
            slot = find_parent(tree, target)
            if slot is None:
                continue  # root or already removed
            kind, cont, key, child = slot
            if kind == 'dict' and key in ('run', 'sub'):
                continue
            if kind == 'list':
                saved = cont[key]
                del cont[key]
            else:
                saved = cont[key]
                cont[key] = block() if key in ('then', 'body', 'els') else None
            cand_src = render_program(tree)
            if diverges_fn(cand_src):
                best = cand_src
                improved = True
            else:
                if kind == 'list':
                    cont.insert(key, saved)
                else:
                    cont[key] = saved
        if not improved:
            break
    return best


# --- Main ------------------------------------------------------------------

def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('--count', type=int, default=500)
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--jobs', type=int, default=8)
    ap.add_argument('--work', default='/var/tmp/defer_scope_diff')
    ap.add_argument('--odinc', default=os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'bin', 'odinc'))
    ap.add_argument('--oracle', default=None)
    ap.add_argument('--odin-root', default=os.environ.get('ODIN_ROOT', '/home/server/code/Odin'))
    ap.add_argument('--minimize', action='store_true', default=True)
    ap.add_argument('--no-minimize', dest='minimize', action='store_false')
    ap.add_argument('--keep', default=None, help='copy minimized diverging programs here')
    ap.add_argument('--backend', choices=('direct', 'ssa'), default='direct')
    args = ap.parse_args(argv)
    Cfg.odinc = args.odinc
    Cfg.oracle = args.oracle or os.path.join(args.odin_root, 'odin')
    Cfg.odin_root = args.odin_root
    Cfg.work = args.work
    Cfg.extra_args = ['-backend:ssa'] if args.backend == 'ssa' else []
    if os.path.isdir(args.work):
        shutil.rmtree(args.work)
    os.makedirs(args.work)

    cfg_values = (Cfg.odinc, Cfg.oracle, Cfg.odin_root, Cfg.work, Cfg.timeout, tuple(Cfg.extra_args))
    jobs = [(i, args.seed * 1000003 + i, cfg_values) for i in range(args.count)]
    results = []
    with ProcessPoolExecutor(max_workers=args.jobs) as ex:
        for r in ex.map(run_one, jobs, chunksize=1):
            results.append(r)
            if r[3]['diverges']:
                sys.stderr.write('DIVERGE p%05d seed=%d\n' % (r[0], r[1]))
    diverged = [(i, s, src, res) for i, s, src, res in results if res['status'] == 'diverged']
    invalid = [(i, s, src, res) for i, s, src, res in results if res['status'] == 'invalid']
    print('ran %d programs: %d diverged, %d invalid, %d clean' % (len(results), len(diverged), len(invalid), len(results) - len(diverged) - len(invalid)))
    for i, s, src, res in invalid[:10]:
        print('INVALID p%05d: %s' % (i, (res.get('oracle_err') or '')[:300].replace('\n', ' | ')))
        with open(os.path.join(args.work, 'invalid_%05d.odin' % i), 'w') as f:
            f.write(src)
    seen = set()
    for i, s, src, res in diverged:
        print('\n=== divergence p%05d seed=%d (odinc=%r oracle=%r)' % (
            i, s, (res.get('odinc_out') or res.get('odinc_err') or '')[:100],
            (res.get('oracle_out') or res.get('oracle_err') or '')[:100]))
        final = src
        if args.minimize:
            def still_diverges(cand, seed=s, idx=i):
                r = run_source(Cfg, idx, seed, cand, keep=True)
                return r['status'] == 'diverged'
            final = minimize(Cfg, s, src, still_diverges)
        key = final
        if key in seen:
            print('(duplicate of an earlier minimized case)')
            continue
        seen.add(key)
        print('--- minimized (%d lines) ---' % final.count('\n'))
        print(final)
        if args.keep:
            os.makedirs(args.keep, exist_ok=True)
            with open(os.path.join(args.keep, 'min_%05d.odin' % i), 'w') as f:
                f.write(final)
            r = run_source(Cfg, i, s, final, keep=True)
            with open(os.path.join(args.keep, 'min_%05d.out' % i), 'w') as f:
                f.write('odinc: %r\noracle: %r\n' % (r.get('odinc_out'), r.get('oracle_out')))
    if args.keep:
        print('\nkept minimized cases in %s' % args.keep)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
