#!/usr/bin/env python3
"""Read or replace ONE scalar in a block-style YAML mapping by dotted path, leaving every other byte of the file untouched.

    yaml_scalar.py get <file> <dotted.path>
    yaml_scalar.py set <file> <dotted.path> <value>

Exit codes: 0 ok; 3 the path was not found (or has no scalar value); 4 the path matches more than once (ambiguous);
2 usage error or an unsupported value. Only plain `key: value` mapping lines are understood (the shape of a Helm values
file); list items are skipped. The edit keeps the line's indentation, quote style and trailing comment. It exists so the
pin step needs no `yq` on the runner and cannot reformat the values file. stdlib only.
"""
import re
import sys

KEY = re.compile(r'^(?P<indent> *)(?P<key>[A-Za-z0-9_.\-]+)(?P<sep>:[ \t]*)(?P<rest>.*?)\r?$')
SAFE_VALUE = re.compile(r'^[A-Za-z0-9._:/@+\-]+$')


def split_value(rest):
    """-> (quote, value, tail) for the text after `key:`; value is None when there is no scalar on the line."""
    if not rest or rest.startswith('#'):
        return None, None, rest
    if rest[0] in '"\'':
        q = rest[0]
        end = rest.find(q, 1)
        if end == -1:
            return None, None, rest
        return q, rest[1:end], rest[end + 1:]
    m = re.search(r'\s#', rest)
    if m:
        value = rest[:m.start()].rstrip()
        return '', value, rest[len(value):]
    return '', rest.rstrip(), ''


def find(lines, path):
    want = path.split('.')
    stack, hits = [], []
    for i, line in enumerate(lines):
        if re.match(r'^---\s*$', line):
            stack = []
            continue
        if re.match(r'^\s*(#|$)', line) or re.match(r'^\s*-(\s|$)', line):
            continue
        m = KEY.match(line)
        if not m:
            continue
        indent = len(m.group('indent'))
        while stack and stack[-1][0] >= indent:
            stack.pop()
        stack.append((indent, m.group('key')))
        if [k for _, k in stack] == want:
            q, value, tail = split_value(m.group('rest'))
            if value is not None:
                hits.append((i, m, q, value, tail))
    return hits


def main(argv):
    if len(argv) < 4 or argv[1] not in ('get', 'set') or (argv[1] == 'set' and len(argv) != 5):
        print(__doc__, file=sys.stderr)
        return 2
    cmd, path_file, dotted = argv[1], argv[2], argv[3]
    with open(path_file, newline='') as f:
        lines = f.read().split('\n')
    hits = find(lines, dotted)
    if not hits:
        print(f"error: {path_file}: no scalar value at '{dotted}'", file=sys.stderr)
        return 3
    if len(hits) > 1:
        print(f"error: {path_file}: '{dotted}' matches {len(hits)} lines", file=sys.stderr)
        return 4
    i, m, q, value, tail = hits[0]
    if cmd == 'get':
        print(value)
        return 0
    new = argv[4]
    if not SAFE_VALUE.match(new):
        print("error: the new value has characters this tool will not write", file=sys.stderr)
        return 2
    cr = '\r' if lines[i].endswith('\r') else ''
    lines[i] = f"{m.group('indent')}{m.group('key')}{m.group('sep')}{q}{new}{q}{tail}{cr}"
    with open(path_file, 'w', newline='') as f:
        f.write('\n'.join(lines))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
