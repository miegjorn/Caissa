#!/usr/bin/env python3
"""Fail if a script, doc, chart or workflow puts a secret in a command line (Caissa#91/#125/#143).

usage: check-secrets-argv.py [ROOT]      (default: the repository root)
Scans scripts/, docs/, deploy/ and .github/ under ROOT. Backslash-newline continuations are joined before matching (a comment line
ending in a backslash does not join the next line), so a flag on a continuation line is seen with its command. Exit 1 and a
`file:line: text` list when something is found; exit 2 when ROOT does not exist, a file cannot be read, or a directory is a symlink
(nothing is skipped silently).

Exempt: comment lines (`#`, `//`); in Markdown only, backticked mentions OUTSIDE fenced code blocks. Inside a fenced block everything
is code and is scanned. The offline tests and this guard name the patterns on purpose and are skipped by exact path;
farga-write-token.md is allow-listed by exact path (its canary runs `curl -H Authorization` inside a pod).
"""
import os, re, sys

ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DIRS = ["scripts", "docs", "deploy", ".github"]
SKIP = re.compile(r"^(scripts/check-secrets-argv\.py|scripts/helm-check\.sh|scripts/test-[^/]+|docs/proposals/farga-write-token\.md)$")

END = r"(?![A-Za-z-])"
PATTERNS = [  # linear-time regexes on a single logical line
    ("--from-literal", re.compile(r"--from-literal")),
    ("--password", re.compile(r"--password" + END)),
    ("--docker-password", re.compile(r"--docker-password")),
    ("--auth-token", re.compile(r"--auth-token")),
    ("--token", re.compile(r"--token" + END)),
    # long flags that name a credential and take a value: --github-token=x, --client-secret x, --api-key=x
    ("--*-token/-secret/-password/-api-key", re.compile(r"--[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*-(?:token|secret|password|passwd|api-key|apikey)(?:=|\s+[^\s-])")),
    ("-hmac KEY", re.compile(r"-hmac(\s|=|$)")),
    ("-macopt key", re.compile(r"-macopt\s+(hex)?key:")),
    ("docker login -p", re.compile(r"\bdocker\s+login\b[^|;&]*\s-p(\s|=|$)")),
    ("set -x / xtrace", re.compile(r"(^|[^A-Za-z_-])set\s+([^#;|&]*\s)?(-[A-Za-z]*x[A-Za-z]*|-o\s+xtrace)")),
    ("bash -x", re.compile(r"\b(bash|sh|zsh)(?:\s+-o\s+\w+|\s+-[A-Za-z]+)*\s+-[A-Za-z]*x[A-Za-z]*\b")),
]
CRED_HEADER = re.compile(r"""^["']?(?:authorization|private-token|x-api-key|cookie|proxy-authorization|x-[a-z-]*token)\b""", re.I)
SHEBANG_X = re.compile(r"^#!.*\s-[A-Za-z]*x")
COMMENT = re.compile(r"^\s*(#|//)")
BACKTICK = re.compile(r"`[^`]*`")
FENCE = re.compile(r"^\s*(```|~~~)")


def curl_credential(text):
    """Token-based (linear) check of every curl invocation on the line: -u/--user, or -H/--header carrying a credential header."""
    # command substitutions and subshells glue punctuation to words: `curl, $(curl, (curl -> split them off first
    toks = re.sub(r"[`()]", " ", text).split()
    for i, t in enumerate(toks):
        if t not in ("curl", "/usr/bin/curl") and not t.endswith("/curl"):
            continue
        j = i + 1
        while j < len(toks) and toks[j] not in ("|", ";", "&&", "||", "&"):
            a = toks[j]
            if re.fullmatch(r"-[A-Za-z]*u", a) or re.match(r"^-u\S", a) or a == "--user" or a.startswith("--user="):
                return "curl -u/--user"
            hdr = None
            if re.fullmatch(r"-[A-Za-z]*H", a) or a == "--header":
                hdr = toks[j + 1] if j + 1 < len(toks) else ""
            elif re.match(r"^-H\S", a):
                hdr = a[2:]
            elif a.startswith("--header="):
                hdr = a[len("--header="):]
            if hdr is not None and CRED_HEADER.match(hdr):
                return "curl -H credential header"
            j += 1
    return None


def logical_lines(path):
    """Yield (first_line_number, text, in_fence) with backslash-newline continuations joined (comment lines never join)."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read().splitlines()
    i, fenced = 0, False
    while i < len(raw):
        start, text = i + 1, raw[i]
        if FENCE.match(text):
            fenced = not fenced
        in_fence = fenced
        if not COMMENT.match(text):
            while text.rstrip().endswith("\\") and i + 1 < len(raw):
                i += 1
                text = text.rstrip()[:-1] + " " + raw[i].strip()
        yield start, text, in_fence
        i += 1


def scan(root):
    hits, errors = [], []
    for d in DIRS:
        top = os.path.join(root, d)
        if not os.path.isdir(top):
            continue
        for dirpath, dirs, files in os.walk(top, followlinks=False):
            for sub in list(dirs):
                if os.path.islink(os.path.join(dirpath, sub)):
                    errors.append(f"{os.path.relpath(os.path.join(dirpath, sub), root)}: symlinked directory is not scanned")
                    dirs.remove(sub)
            for name in files:
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root)
                if SKIP.match(rel):
                    continue
                is_md = rel.endswith(".md")
                try:
                    lines = list(logical_lines(full))
                except OSError as e:
                    errors.append(f"{rel}: cannot be read ({e.strerror})")
                    continue
                for n, text, in_fence in lines:
                    if n == 1 and SHEBANG_X.match(text):
                        hits.append((rel, n, "shebang enables xtrace", text))
                        continue
                    if COMMENT.match(text):
                        continue
                    probe = BACKTICK.sub("", text) if (is_md and not in_fence) else text
                    label = next((l for l, rx in PATTERNS if rx.search(probe)), None) or curl_credential(probe)
                    if label:
                        hits.append((rel, n, label, text.strip()))
    return hits, errors


if __name__ == "__main__":
    if not os.path.isdir(ROOT):
        print(f"error: {ROOT} is not a directory", file=sys.stderr)
        sys.exit(2)
    found, errs = scan(ROOT)
    for rel, n, label, text in found:
        print(f"{rel}:{n}: [{label}] {text[:160]}", file=sys.stderr)
    for e in errs:
        print(f"error: {e}", file=sys.stderr)
    sys.exit(2 if errs else (1 if found else 0))
