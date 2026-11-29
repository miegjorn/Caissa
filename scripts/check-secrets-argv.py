#!/usr/bin/env python3
"""Fail if a script, doc, chart or workflow puts a secret in a command line (Caissa#91/#125).

usage: check-secrets-argv.py [ROOT]      (default: the repository root)
Scans scripts/, docs/, deploy/ and .github/ under ROOT. Backslash-newline continuations are joined before matching, so a flag on a
continuation line is seen with its command. Exit 1 and a `file:line: text` list when something is found.

Exempt: comment lines (`#`, `//`); in Markdown only, list bullets whose first word is not a flag and backticked mentions. The offline
tests and this guard name the patterns on purpose and are skipped by exact path. farga-write-token.md is allow-listed by exact path
(its canary runs `curl -H Authorization` inside a pod); remove that entry when the document is reworded.
"""
import os, re, sys

ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DIRS = ["scripts", "docs", "deploy", ".github"]
SKIP = re.compile(r"^(scripts/check-secrets-argv\.py|scripts/helm-check\.sh|scripts/test-[^/]+|docs/proposals/farga-write-token\.md)$")

FLAG = r"(?![A-Za-z-])"
PATTERNS = [
    ("--from-literal", re.compile(r"--from-literal")),
    ("--password", re.compile(r"--password" + FLAG)),
    ("--docker-password", re.compile(r"--docker-password")),
    ("--auth-token", re.compile(r"--auth-token")),
    ("--token", re.compile(r"--token" + FLAG)),
    ("-hmac KEY", re.compile(r"-hmac(\s|=|$)")),
    ("-macopt key", re.compile(r"-macopt\s+(hex)?key:")),
    ("curl -u/--user", re.compile(r"\bcurl\b.*\s(-[A-Za-z]*u|--user)(=|\s)\s*\S")),
    ("curl -H credential", re.compile(r"\bcurl\b.*(-[A-Za-z]*H|--header)[\s=]+[\"']?(Authorization|X-[A-Za-z-]*Token)", re.I)),
    ("set -x / xtrace", re.compile(r"(^|[^A-Za-z_-])set\s+([^#;|&]*\s)?(-[A-Za-z]*x[A-Za-z]*|-o\s+xtrace)")),
    ("bash -x", re.compile(r"\b(bash|sh|zsh)\s+(-\S+\s+)*-[A-Za-z]*x")),
]
SHEBANG_X = re.compile(r"^#!.*\s-[A-Za-z]*x")
COMMENT = re.compile(r"^\s*(#|//)")
BACKTICK = re.compile(r"`[^`]*`")


def logical_lines(path):
    """Yield (first_line_number, text) with backslash-newline continuations joined."""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            raw = fh.read().splitlines()
    except OSError:
        return
    i = 0
    while i < len(raw):
        start, text = i + 1, raw[i]
        while text.rstrip().endswith("\\") and i + 1 < len(raw):
            i += 1
            text = text.rstrip()[:-1] + " " + raw[i].strip()
        yield start, text
        i += 1


def scan(root):
    hits = []
    for d in DIRS:
        for dirpath, _, files in os.walk(os.path.join(root, d)):
            for name in files:
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root)
                if SKIP.match(rel) or "/.git/" in full:
                    continue
                is_md = rel.endswith(".md")
                for n, text in logical_lines(full):
                    if n == 1 and SHEBANG_X.match(text):
                        hits.append((rel, n, "shebang enables xtrace", text))
                        continue
                    if COMMENT.match(text):
                        continue
                    probe = text
                    if is_md:
                        if re.match(r"^\s*[-*]\s+[^-\s]", text):
                            continue
                        probe = BACKTICK.sub("", text)
                    for label, rx in PATTERNS:
                        if rx.search(probe):
                            hits.append((rel, n, label, text.strip()))
                            break
    return hits


if __name__ == "__main__":
    found = scan(ROOT)
    for rel, n, label, text in found:
        print(f"{rel}:{n}: [{label}] {text[:160]}", file=sys.stderr)
    sys.exit(1 if found else 0)
