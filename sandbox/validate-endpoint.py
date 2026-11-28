#!/usr/bin/env python3
"""Validate a model-provider endpoint URL before the entrypoint shim curls it.

Usage: validate-endpoint.py [--no-resolve] URL
Exit 0 if the URL is allowed, 2 if blocked (reason on stderr).

Defence-in-depth against SSRF / confused-deputy via a caller-controlled
OPENAI_API_BASE (see Occitan#40, Caissa#63). Rules, all must pass:

  1. scheme is https, no userinfo, host present
  2. host is not localhost / *.localhost / *.local / *.cluster.local /
     *.svc / *.svc.cluster.local / *.internal
  3. host is not an IP literal in a private, loopback, link-local, reserved,
     multicast or unspecified range (RFC-1918, 127/8, 169.254/16, ::1, fc00::/7 ...)
  4. host is in the allowlist: MODEL_ENDPOINT_ALLOWLIST (comma-separated,
     exact host or parent domain), default DEFAULT_ALLOWLIST below
  5. every address the host resolves to is globally routable
     (skipped with --no-resolve, used by offline tests only)
"""
import ipaddress
import os
import socket
import sys
from urllib.parse import urlsplit

DEFAULT_ALLOWLIST = (
    "api.x.ai,api.openai.com,"
    "generativelanguage.googleapis.com,dashscope.aliyuncs.com"
)
DENY_SUFFIXES = (".localhost", ".local", ".cluster.local", ".svc", ".internal")
DENY_EXACT = ("localhost", "svc", "internal")


def block(msg):
    print("[validate-endpoint] BLOCKED: " + msg, file=sys.stderr)
    sys.exit(2)


def is_public(ip):
    return ip.is_global and not ip.is_multicast


def parse_ip(host):
    try:
        return ipaddress.ip_address(host.strip("[]"))
    except ValueError:
        return None


def main(argv):
    resolve = True
    args = [a for a in argv if a != "--no-resolve"]
    if len(args) != len(argv):
        resolve = False
    if len(args) != 1:
        print("usage: validate-endpoint.py [--no-resolve] URL", file=sys.stderr)
        sys.exit(64)
    url = args[0].strip()

    try:
        parts = urlsplit(url)
        host = (parts.hostname or "").lower().rstrip(".")
        parts.port  # raises ValueError on a malformed port
    except ValueError as e:
        block("unparseable URL (%s)" % e)

    if parts.scheme != "https":
        block("scheme must be https, got %r" % parts.scheme)
    if parts.username is not None or parts.password is not None:
        block("userinfo in URL is not allowed")
    if not host:
        block("URL has no host")

    if host in DENY_EXACT or host.endswith(DENY_SUFFIXES):
        block("host %r is a loopback/cluster-internal name" % host)

    ip = parse_ip(host)
    if ip is not None and not is_public(ip):
        block("host %s is in a private/loopback/reserved range" % ip)
    # Reject numeric-looking hosts that ipaddress doesn't parse (e.g. 2130706433,
    # 0x7f.1, 017700000001) -- resolvers/curl may still treat them as IPv4.
    if ip is None and all(c in "0123456789.xXabcdefABCDEF" for c in host) and any(
        c.isdigit() for c in host
    ) and "." not in host.strip("0123456789"):
        block("host %r looks like an obfuscated IP literal" % host)

    allow = [
        h.strip().lower().rstrip(".")
        for h in os.environ.get("MODEL_ENDPOINT_ALLOWLIST", DEFAULT_ALLOWLIST).split(",")
        if h.strip()
    ]
    if not any(host == a or host.endswith("." + a) for a in allow):
        block("host %r is not in MODEL_ENDPOINT_ALLOWLIST (%s)" % (host, ",".join(allow)))

    if resolve and ip is None:
        try:
            infos = socket.getaddrinfo(host, parts.port or 443, proto=socket.IPPROTO_TCP)
        except OSError as e:
            block("cannot resolve %r (%s); failing closed" % (host, e))
        for info in infos:
            addr = ipaddress.ip_address(info[4][0].split("%")[0])
            if not is_public(addr):
                block("host %r resolves to non-public address %s" % (host, addr))

    sys.exit(0)


if __name__ == "__main__":
    main(sys.argv[1:])
