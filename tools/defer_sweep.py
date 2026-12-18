#!/usr/bin/env python3
"""Approximate sweep for the M8.11 pattern: defer disposing-call(x) ... x rebound later in the same scope.

Odin evaluates deferred operands at scope exit, so `defer delete(x); ...; x = new_slice` frees the
NEW slice and leaks the old one. This script finds the block enclosing each `defer` (brace matching,
strings/comments ignored), then looks for a *rebinding* of the deferred expression (whole variable
or field), e.g. `x = ...`, `x += ...`, `fn.insts = out`. Element writes (`x[i] = v`) and
`append(&x, ...)` only mutate contents and are not reported; taking `&x` after the defer is a WARN.
`defer { ... }` blocks are handled: every argument of a disposing call inside the block is tracked.
"""
import re, sys, os

DISPOSE = re.compile(r'\b(delete|free|destroy|close|unload|clear|shrink|deinit|destroy_\w+)\s*\(', re.I)


def strip_code(line):
    out = list(line)
    i = 0
    while i < len(line):
        ch = line[i]
        if ch == '/' and i + 1 < len(line) and line[i + 1] == '/':
            for k in range(i, len(line)):
                out[k] = ' '
            break
        if ch in '"\'':
            q = ch
            i += 1
            while i < len(line):
                if line[i] == '\\':
                    out[i] = ' '
                    i += 1
                    if i < len(line):
                        out[i] = ' '
                elif line[i] == q:
                    break
                else:
                    out[i] = ' '
                i += 1
        elif ch == '`':
            i += 1
            while i < len(line) and line[i] != '`':
                out[i] = ' '
                i += 1
        i += 1
    return ''.join(out)


def deferred_exprs(expr):
    m = re.search(r'\(([^()]*(?:\([^()]*\)[^()]*)*)\)', expr)
    inner = m.group(1) if m else expr
    out = []
    depth = 0
    cur = ''
    for ch in inner + ',':
        if ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth -= 1
        if ch == ',' and depth == 0:
            e = cur.strip()
            if e:
                e = re.sub(r'^&\s*', '', e)
                out.append(e)
            cur = ''
        else:
            cur += ch
    return out


def brace_matches(lines):
    """open_line -> close_line for every brace pair, plus the stack of unclosed opens."""
    close_of = {}
    stack = []
    for i, line in enumerate(lines):
        for ch in strip_code(line):
            if ch == '{':
                stack.append(i)
            elif ch == '}' and stack:
                close_of[stack.pop()] = i
    return close_of


def enclosing_open(lines, defer_line, defer_col, close_of):
    """Line of the '{' that opens the block containing the defer token (char-precise on its line)."""
    stack = []
    for k in range(defer_line + 1):
        code = strip_code(lines[k])
        limit = defer_col if k == defer_line else len(code)
        for ch in code[:limit]:
            if ch == '{':
                stack.append(k)
            elif ch == '}' and stack:
                stack.pop()
    return stack[-1] if stack else None


def main(paths):
    hits = []
    for path in paths:
        try:
            lines = open(path, encoding='utf-8', errors='replace').read().splitlines()
        except OSError:
            continue
        close_of = brace_matches(lines)
        for i, line in enumerate(lines):
            code = strip_code(line)
            m = re.search(r'\bdefer\b(.*)', code)
            if not m:
                continue
            expr = m.group(1)
            block_defer = expr.strip().startswith('{')
            if block_defer:
                j0 = close_of.get(i, len(lines) - 1)
                exprs = []
                for k in range(i, j0 + 1):
                    sc = strip_code(lines[k])
                    for dm in DISPOSE.finditer(sc):
                        rest = sc[dm.end():]
                        exprs += deferred_exprs('(' + rest.split(')')[0] + ')')
                if not exprs:
                    continue
                start = j0 + 1
            else:
                if not DISPOSE.search(expr):
                    continue
                exprs = deferred_exprs(expr)
                if not exprs:
                    continue
                start = i + 1
            defer_col = line.find('defer')
            eo = enclosing_open(lines, i, defer_col, close_of)
            end = close_of.get(eo, len(lines) - 1) if eo is not None else len(lines) - 1
            for j in range(start, end + 1):
                nxt = strip_code(lines[j])
                for e in exprs:
                    n = re.escape(e)
                    rebind = rf'(?<![\w.]){n}\s*(?:=(?!=)|\+=|-=|\*=|/=|%=|&=|\|=|\^=|<<=|>>=)'
                    addr = rf'&\s*{n}\b'
                    if re.search(rebind, nxt):
                        hits.append(('BUG ', path, i + 1, j + 1, e, lines[i].strip(), lines[j].strip()))
                    elif re.search(addr, nxt):
                        hits.append(('WARN', path, i + 1, j + 1, e, lines[i].strip(), lines[j].strip()))
    seen = set()
    for h in hits:
        key = (h[0], h[1], h[2], h[4])
        if key in seen:
            continue
        seen.add(key)
        print(f'{h[0]} {h[1]}:{h[2]}  expr={h[4]!r} touched at :{h[3]}')
        print(f'    defer: {h[5]}')
        print(f'    later: {h[6]}')
    print(f'\n{len(seen)} unique hit(s)', file=sys.stderr)


if __name__ == '__main__':
    args = sys.argv[1:]
    files = []
    for a in args:
        if os.path.isdir(a):
            for root, _, fs in os.walk(a):
                files += [os.path.join(root, f) for f in fs if f.endswith('.odin')]
        else:
            files.append(a)
    main(files)
