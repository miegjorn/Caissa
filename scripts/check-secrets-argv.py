#!/usr/bin/env python3
"""Fail if a script, doc, chart or workflow puts a secret in a command line (Caissa#91/#125/#143).

usage: check-secrets-argv.py [ROOT]      (default: the repository root)
Scans scripts/, docs/, deploy/ and .github/ under ROOT. Backslash-newline continuations are joined before matching (a comment line
ending in a backslash does not join the next line). Each logical line is tokenised ONCE (linear time) on whitespace and on the glue
characters shell, YAML and JSON put around words (quotes, brackets, commas, backticks, parentheses, braces), with the command separators
`; & |` kept as tokens, so `sh -c 'curl -u a:b h'`, `["sh","-c","curl -u x"]`, `foo;curl -u x` and `\\curl -u x` are all seen.

Exit 0 = clean; 1 = a pattern was found; 2 = something could not be scanned (nonexistent root, none of the scanned directories present, an
unreadable file or directory, a symlinked directory): nothing is skipped silently.

Exempt: comment lines (`#`, `//`); in Markdown only, backticked mentions OUTSIDE fenced code blocks (inside a fence everything is code and
is scanned). The offline tests, this guard and the helm-check script name the patterns on purpose and are skipped by exact path;
docs/proposals/farga-write-token.md is allow-listed by exact path (its canary runs `curl -H Authorization` inside a pod).
Known limits: a YAML folded scalar (`>`) that splits one command over several lines is not re-joined.
"""
import os, re, sys

ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DIRS = ["scripts", "docs", "deploy", ".github"]
SKIP = re.compile(r"^(scripts/check-secrets-argv\.py|scripts/helm-check\.sh|scripts/test-[^/]+|docs/proposals/farga-write-token\.md)$")

TOKEN = re.compile(r"[;&|]+|[^\s`()'\"\[\],;&|{}]+")
SEP = re.compile(r"^[;&|]+$")
EXACT_FLAGS = {"--password", "--docker-password", "--auth-token", "--token", "--secret", "--api-key", "--apikey", "--passwd"}
VALUE_SUFFIXES = ("-token", "-secret", "-password", "-passwd", "-api-key", "-apikey")
CRED_HEADER = re.compile(r"^(?:authorization|private-token|x-api-key|cookie|proxy-authorization|x-[a-z-]*token)\b", re.I)
SHEBANG_X = re.compile(r"^#!.*\s-[A-Za-z]*x")
COMMENT = re.compile(r"^\s*(#|//)")
BACKTICK = re.compile(r"`[^`]*`")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})(.*)$")


def base(tok):
    """`\\curl`, `/usr/bin/curl`, `$curl` -> `curl`."""
    return tok.lstrip("\\$").rsplit("/", 1)[-1]


def line_hit(text):
    """Return a label if the logical line puts a credential on a command line. One linear pass over the tokens."""
    toks = TOKEN.findall(text)
    n = len(toks)
    if "--from-literal" in text:
        return "--from-literal"
    mode, shell_flags = None, False   # mode: None | "curl" | "login" | "set" | "shell"
    expect_hdr = False
    i = 0
    while i < n:
        t = toks[i]
        if SEP.match(t):
            mode, expect_hdr = None, False
            i += 1
            continue
        # long credential flags are checked wherever they appear (any command, YAML args, arrays)
        if t.startswith("--"):
            flag = t.split("=", 1)[0]
            has_eq = "=" in t
            if flag in EXACT_FLAGS:
                return flag
            if flag.endswith(VALUE_SUFFIXES) and (has_eq or (i + 1 < n and not SEP.match(toks[i + 1]) and not toks[i + 1].startswith("-"))):
                return flag + " <value>"
            # YAML list form: `- --client-secret` with its value on the next line (`- $(X)`)
            if flag.endswith(VALUE_SUFFIXES) and not has_eq and i == n - 1 and text.lstrip().startswith("- "):
                return flag + " (value on the next line)"
        name = base(t)
        if mode is None:
            if name == "curl":
                mode = "curl"
            elif name == "login" and i > 0 and base(toks[i - 1]) in ("docker", "podman", "buildah", "skopeo"):
                mode = "login"
            elif name == "set":
                mode = "set"
            elif name in ("bash", "sh", "zsh", "dash"):
                mode = "shell"
            i += 1
            continue
        if mode == "curl":
            if expect_hdr and t == "$":      # `-H $'Authorization: …'`: the `$` of the ANSI-C quote is split off the header word
                i += 1
                continue
            if expect_hdr:
                expect_hdr = False
                if CRED_HEADER.match(t.lstrip("$")):
                    return "curl -H credential header"
            if t == "--user" or t.startswith("--user=") or re.fullmatch(r"-[A-Za-z]*u", t) or re.match(r"^-u\S", t):
                return "curl -u/--user"
            if t == "--header" or re.fullmatch(r"-[A-Za-z]*H", t):
                expect_hdr = True
            elif re.match(r"^-H\S", t) and CRED_HEADER.match(t[2:].lstrip("$")):
                return "curl -H credential header"
            elif t.startswith("--header=") and CRED_HEADER.match(t[len("--header="):].lstrip("$")):
                return "curl -H credential header"
        elif mode == "login":
            if t == "-p" or re.match(r"^-p\S", t) and not t.startswith("--"):
                return "docker/podman login -p"
        elif mode == "set":
            if re.fullmatch(r"-[A-Za-z]*x[A-Za-z]*", t):
                return "set -x"
            if t == "-o" and i + 1 < n and toks[i + 1] == "xtrace":
                return "set -o xtrace"
        elif mode == "shell":
            if re.fullmatch(r"-[A-Za-z]*x[A-Za-z]*", t):
                return "shell -x"
            if t == "-o" and i + 1 < n and toks[i + 1] == "xtrace":
                return "shell -o xtrace"
            if t == "-o":
                i += 1                      # `-o pipefail`: skip the option name
            elif not t.startswith("-"):
                mode = None                  # first non-flag argument (the script or -c payload): stop looking for shell flags,
                continue                     # and look at this very token as the start of a new command (`sh -c 'curl …'`)
        i += 1
    # -hmac KEY / -macopt key: (single-word flags, no mode needed)
    for i, t in enumerate(toks):
        if t == "-hmac" or t.startswith("-hmac="):
            return "-hmac KEY"
        if t == "-macopt" and i + 1 < n and re.match(r"^(hex)?key:", toks[i + 1]):
            return "-macopt key"
    return None


def logical_lines(path):
    """Yield (first_line_number, text, in_fence) with continuations joined (comment lines never join); fences tracked properly."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read().splitlines()
    i, fence = 0, None   # fence: (char, length) while inside a fenced block
    while i < len(raw):
        start, text = i + 1, raw[i]
        m = FENCE.match(text)
        if m:
            ch, ln, rest = m.group(1)[0], len(m.group(1)), m.group(2).strip()
            if fence is None:
                fence = (ch, ln)
            elif ch == fence[0] and ln >= fence[1] and not rest:
                fence = None
        in_fence = fence is not None
        if not COMMENT.match(text):
            while text.rstrip().endswith("\\") and i + 1 < len(raw):
                i += 1
                text = text.rstrip()[:-1] + " " + raw[i].strip()
        yield start, text, in_fence
        i += 1


def scan(root):
    hits, errors = [], []
    present = [d for d in DIRS if os.path.isdir(os.path.join(root, d))]
    if not present:
        errors.append(f"none of {', '.join(DIRS)} exists under {root}: nothing was scanned")
    def onerror(e):
        errors.append(f"{os.path.relpath(e.filename, root) if e.filename else '?'}: cannot be listed ({e.strerror})")
    for d in present:
        for dirpath, dirs, files in os.walk(os.path.join(root, d), followlinks=False, onerror=onerror):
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
                    label = line_hit(probe)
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
