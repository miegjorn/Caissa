#!/usr/bin/env python3
"""Fail if a script, doc, chart or workflow puts a secret in a command line (Caissa#91/#125/#143).

usage: check-secrets-argv.py [ROOT]      (default: the repository root)
Scans scripts/, docs/, deploy/ and .github/ under ROOT. Backslash-newline continuations are joined before matching (a comment line
ending in a backslash does not join the next line). Each logical line is tokenised ONCE (linear time: only bounded repetitions and single passes, no nested quantifiers; the timing fixtures enforce it) on whitespace and on the glue
characters shell, YAML and JSON put around words (quotes, brackets, commas, backticks, parentheses, braces), with the command separators
`; & |` kept as tokens, so `sh -c 'curl -u a:b h'`, `["sh","-c","curl -u x"]`, `foo;curl -u x` and `\\curl -u x` are all seen.

Exit 0 = clean; 1 = a pattern was found; 2 = something could not be scanned (nonexistent root, none of the scanned directories present, an
unreadable file or directory, a symlinked directory): nothing is skipped silently.

Two layers, flagged if EITHER flags (the second can only add detections):
  1. `legacy_hit`: the regexes of the guard merged in #134, kept verbatim for lines up to LEGACY_MAX characters (they backtrack on huge lines);
  2. `line_hit`: the linear tokenised pass above (quote-aware: a `;`, `&` or `|` inside quotes does not end a command; redirects such as
     `2>&1` and `&>/dev/null` are not separators).

Exempt: comment lines (`#`, `//`); in Markdown only, backticked mentions OUTSIDE fenced code blocks (inside a fence everything is code and
is scanned). The offline tests, this guard and the helm-check script name the patterns on purpose and are skipped by exact path;
docs/proposals/farga-write-token.md is allow-listed by exact path (its canary runs `curl -H Authorization` inside a pod).
Known limits (accepted, not bugs): on lines over LEGACY_MAX characters only layer 2 runs, so a few odd shapes are lost (`curl.sh -u`,
`curl-wrapper -u`, `--password_file`, `--auth-token-file`, `--token2`, `foo--password=1`, `Authorizationx:`, `X-Api-Tokens:`); unbalanced
double-backtick Markdown; `$CURL -u a:b h` (a variable as the command) is missed by both layers. Documented false positives: long flags
that REFERENCE a secret by name and are followed by a name (`--image-pull-secret`, `--tls-secret`, `--existing-secret`, `--pull-secret`,
`--ca-secret`, `--registry-secret`), `openssl x509 -hmac_sha1`-style words, and `grep -n 'curl -u' f` / `echo 'curl -u' …` (the pattern text
itself); allow-list a file by exact path in SKIP if one appears. Also: a YAML folded scalar (`>`) that splits one command over several lines is not re-joined; a YAML list that puts `curl` and its
`-u` on separate `- ` items is not tied together (the long credential flags are caught per item).
"""
import os, re, sys

ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DIRS = ["scripts", "docs", "deploy", ".github", "sandbox"]
SKIP = re.compile(r"^(scripts/check-secrets-argv\.py|scripts/helm-check\.sh|scripts/test-[^/]+|scripts/fixtures/secrets-argv/.*|docs/proposals/farga-write-token\.md)$")
LEGACY_MAX = 4000

REDIRECT = re.compile(r"\d{0,3}[<>]&\d{0,3}-?|&>>?")           # 2>&1, >&2, &>/dev/null: the `&` is not a command separator
TOKEN = re.compile(r"[;&|]+|[^\s`()'\"\[\],;&|{}]+")
SEP = re.compile(r"^[;&|]+$")
# `--secret` is deliberately NOT here: `docker buildx build --secret id=npm,src=…` and `podman run --secret name` are the SAFE mechanism.
EXACT_FLAGS = {"--password", "--docker-password", "--auth-token", "--token", "--api-key", "--apikey", "--passwd", "--oauth2-bearer", "--proxy-user"}
# boolean-looking prefixes: `--ask-vault-password x.yml`, `--no-password x`, `--generate-token yes` take no secret value
BOOLEAN_PREFIX = re.compile(r"^--(ask|no|generate|prompt|use|with|without|skip|disable|enable|show|print|list|dump)-")
VALUE_SUFFIXES = ("-token", "-secret", "-password", "-passwd", "-api-key", "-apikey")
CRED_HEADER = re.compile(r"^(?:authorization|private-token|x-api-key|cookie|proxy-authorization|x-[a-z-]*token)\b", re.I)
F = r"(?![A-Za-z-])"
LEGACY = [   # verbatim from the guard merged in #134
    ("--from-literal", re.compile(r"--from-literal")),
    ("--password", re.compile(r"--password" + F)),
    ("--docker-password", re.compile(r"--docker-password")),
    ("--auth-token", re.compile(r"--auth-token")),
    ("--token", re.compile(r"--token" + F)),
    ("-hmac KEY", re.compile(r"-hmac(\s|=|$)")),
    ("-macopt key", re.compile(r"-macopt\s+(hex)?key:")),
    ("curl -u/--user", re.compile(r"\bcurl\b.*\s(-[A-Za-z]*u|--user)(=|\s)\s*\S")),
    ("curl -H credential", re.compile(r"\bcurl\b.*(-[A-Za-z]*H|--header)[\s=]+[\"']?(Authorization|X-[A-Za-z-]*Token)", re.I)),
    ("set -x / xtrace", re.compile(r"(^|[^A-Za-z_-])set\s+([^#;|&]*\s)?(-[A-Za-z]*x[A-Za-z]*|-o\s+xtrace)")),
    ("bash -x", re.compile(r"\b(bash|sh|zsh)\s+(-\S+\s+)*-[A-Za-z]*x")),
]


def legacy_hit(text):
    if len(text) > LEGACY_MAX:
        return None
    return next((l for l, rx in LEGACY if rx.search(text)), None)


SHEBANG_X = re.compile(r"^#!.*\s-[A-Za-z]*x")
COMMENT = re.compile(r"^\s*(#|//)")
BACKTICK_RUN = re.compile(r"`+")
NEGATION = re.compile(r"\b(never|not|don't|do not|avoid|without|instead of|must not)\b", re.I)
FENCE = re.compile(r"^\s*(`{3,}|~{3,})(.*)$")


def short_cluster(tok):
    """`-sSL` -> `sSL` (letters only, one dash); otherwise None. No regex: linear."""
    return tok[1:] if len(tok) > 1 and tok[0] == "-" and tok[1] != "-" and tok[1:].isalpha() else None


def strip_code_spans(text):
    """Remove Markdown code spans (`x`, ``x``): a run of N backticks closes at the next run of exactly N. Linear (next-run table)."""
    runs = [(m.start(), m.end()) for m in BACKTICK_RUN.finditer(text)]
    if not runs:
        return text
    nxt, last = [None] * len(runs), {}
    for idx in range(len(runs) - 1, -1, -1):          # next run of the same length, right to left
        k = runs[idx][1] - runs[idx][0]
        nxt[idx] = last.get(k)
        last[k] = idx
    out, pos, idx = [], 0, 0
    while idx < len(runs):
        j = nxt[idx]
        if j is None:
            idx += 1
            continue
        out.append(text[pos:runs[idx][0]])
        pos = runs[j][1]
        idx = j + 1
    out.append(text[pos:])
    return "".join(out)


def is_curl(tok):
    """`curl`, `\\curl`, `/usr/bin/curl`, `$curl`, and the word inside `${CURL:-curl}` / `"${CURL_BIN:-curl}"`."""
    return re.search(r"(^|[/:=-])curl$", tok.lstrip("\\$")) is not None


def base(tok):
    return tok.lstrip("\\$").rsplit("/", 1)[-1]


def quote_mask(text):
    """For each character: is it inside single or double quotes (a `;`/`&`/`|` there is data, not a command separator)."""
    mask, single, double = [], False, False
    for ch in text:
        mask.append(single or double)
        if ch == "'" and not double:
            single = not single
        elif ch == '"' and not single:
            double = not double
    return mask


def flag_hit(flag, has_eq, nxt, last, text):
    """Is `flag` (a `--long` word, `has_eq` if it had `=value`, `nxt` the next token or None) a credential flag?"""
    if flag in EXACT_FLAGS:
        return flag
    if flag == "--secret":              # names or id=… of a secret mounted by the runtime: the safe mechanism, never the value
        return None
    if flag.endswith(VALUE_SUFFIXES) and not BOOLEAN_PREFIX.match(flag):
        if has_eq or (nxt is not None and not SEP.match(nxt) and not nxt.startswith("-")):
            return flag + " <value>"
        # YAML list form: `- --client-secret` with its value on the next line (`- $(X)`)
        if last and not has_eq and text.lstrip().startswith("- "):
            return flag + " (value on the next line)"
    return None


def line_hit(text):
    """Return a label if the logical line puts a credential on a command line. One linear pass over the tokens."""
    if "--from-literal" in text:
        return "--from-literal"
    text = REDIRECT.sub(" ", text)
    mask = quote_mask(text)
    toks = [(m.group(0), mask[m.start()]) for m in TOKEN.finditer(text)]
    n = len(toks)
    mode = None                      # None | "curl" | "login" | "set" | "shell"
    expect_hdr = False
    i = 0
    while i < n:
        t, quoted = toks[i]
        if SEP.match(t) and not quoted:
            mode, expect_hdr = None, False
            i += 1
            continue
        if SEP.match(t):             # a separator character inside quotes is just data
            i += 1
            continue
        nxt = toks[i + 1][0] if i + 1 < n else None
        # long credential flags are checked wherever they appear (any command, YAML args, arrays, VAR=--flag=value, --x=--flag=value)
        pieces = t.split("=")
        for k, piece in enumerate(pieces):
            if piece.startswith("--") and len(piece) > 2:
                has_eq = k + 1 < len(pieces)
                hit = flag_hit(piece, has_eq, nxt if k == len(pieces) - 1 else pieces[k + 1], i == n - 1 and k == len(pieces) - 1, text)
                if hit:
                    return hit
        if mode is None:
            if is_curl(t):
                mode = "curl"
            elif base(t) == "login" and i > 0 and (base(toks[i - 1][0]) in ("docker", "podman", "buildah", "skopeo", "registry")):
                mode = "login"
            elif base(t) == "set":
                mode = "set"
            elif base(t) in ("bash", "sh", "zsh", "dash"):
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
            c = short_cluster(t)
            if t == "--user" or t.startswith("--user=") or (c is not None and c.endswith("u")) or re.match(r"^-u\S", t):
                return "curl -u/--user"
            if t in ("--oauth2-bearer", "--proxy-user") or t.startswith(("--oauth2-bearer=", "--proxy-user=")):
                return "curl credential flag"
            if t == "--header" or (c is not None and c.endswith("H")):
                expect_hdr = True
            elif t == "--header=":                                  # --header="Authorization: …": the value is the next token
                expect_hdr = True
            elif re.match(r"^-H\S", t) and CRED_HEADER.match(t[2:].lstrip("$")):
                return "curl -H credential header"
            elif t.startswith("--header=") and CRED_HEADER.match(t[len("--header="):].lstrip("$")):
                return "curl -H credential header"
        elif mode == "login":
            if t == "-p" or (re.match(r"^-p\S", t) and not t.startswith("--")):
                return "docker/podman/helm login -p"
        elif mode == "set":
            c = short_cluster(t)
            if c is not None and "x" in c:
                return "set -x"
            if t == "-o" and nxt == "xtrace":
                return "set -o xtrace"
        elif mode == "shell":
            c = short_cluster(t)
            if c is not None and "x" in c:
                return "shell -x"
            if t == "-o" and nxt == "xtrace":
                return "shell -o xtrace"
            if t == "-o":
                i += 1                      # `-o pipefail`: skip the option name
            elif not t.startswith("-"):
                mode = None                  # first non-flag argument (the script or -c payload): stop looking for shell flags,
                continue                     # and look at this very token as the start of a new command (`sh -c 'curl …'`)
        i += 1
    # -hmac KEY / -hmacKEY / -macopt key: (single-word flags, no mode needed)
    for i, (t, _) in enumerate(toks):
        if t.startswith("-hmac") and not t.startswith("--"):
            return "-hmac KEY"
        if t == "-macopt" and i + 1 < n and re.match(r"^(hex)?key:", toks[i + 1][0]):
            return "-macopt key"
    return None


def any_hit(text):
    """Union of the two layers: the legacy regexes and the tokenised pass."""
    return legacy_hit(text) or line_hit(text)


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
                if m.group(1) in rest:       # ```code``` opened and closed on one line: not a fence
                    pass
                else:
                    fence = (ch, ln)
            elif ch == fence[0] and ln >= fence[1] and not rest:
                fence = None
        in_fence = fence is not None
        if not COMMENT.match(text):
            parts = [text]
            while parts[-1].rstrip().endswith("\\") and i + 1 < len(raw):
                parts[-1] = parts[-1].rstrip()[:-1]
                i += 1
                parts.append(raw[i].strip())
            text = " ".join(parts)      # joined once: no quadratic string building on long continuation chains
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
            if ".git" in dirs:
                dirs.remove(".git")
            for sub in list(dirs):
                if os.path.islink(os.path.join(dirpath, sub)):
                    errors.append(f"{os.path.relpath(os.path.join(dirpath, sub), root)}: symlinked directory is not scanned")
                    dirs.remove(sub)
            for name in files:
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root)
                if SKIP.match(rel):
                    continue
                if not os.path.isfile(full) or os.path.islink(full) and not os.path.exists(full):
                    print(f"note: {rel}: not a regular file (FIFO, socket, device or dangling link); skipped", file=sys.stderr)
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
                    if is_md and not in_fence and re.match(r"^\s*[-*]\s+[^-\s]", text) and NEGATION.search(text):
                        continue            # a prose bullet that says "never use X": mentions are not uses (unbackticked, negated)
                    probe = strip_code_spans(text) if (is_md and not in_fence) else text
                    label = any_hit(probe)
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
