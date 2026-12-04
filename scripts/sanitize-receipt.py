#!/usr/bin/env python3
"""Sanitize hardware receipts before public posting (hostnames, IPs, SSIDs, serials)."""
from __future__ import annotations

import argparse
import re
import socket
import sys
from pathlib import Path

IPV4_PRIVATE_RE = re.compile(
    r"\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}"
    r"|192\.168\.\d{1,3}\.\d{1,3}"
    r"|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})(?:/\d{1,2})?\b"
)
IPV6_RE = re.compile(r"\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{0,4}(?:/\d{1,3})?\b")
MAC_RE = re.compile(r"\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b")
SERIAL_RE = re.compile(r"(?i)\b(serial(?:\s+number)?|ecid|udid)\s*[:=]\s*([A-Za-z0-9_-]{6,})\b")
SSID_LINE_RE = re.compile(r"(?im)^(\s*(?:wlan0|wifi|connected)\b[^\n]*?\bconnected\s+)(\S+)\s*$")
HONEYKRISP_RE = re.compile(r",\s*derived from Honeykrisp\b", re.I)


def sanitize_text(text: str, hostname: str | None = None, replacement_host: str = "mac",
                  extra_ssids: list[str] | None = None) -> str:
    out = text
    if hostname:
        out = re.sub(rf"(?m)(^[A-Z][a-z]{{2}}\s+\d+\s+\d\d:\d\d:\d\d(?:\.\d+)?\s+){re.escape(hostname)}(\s+)",
                     rf"\1{replacement_host}\2", out)
        out = re.sub(rf"\bLinux\s+{re.escape(hostname)}\b", f"Linux {replacement_host}", out)
    out = IPV4_PRIVATE_RE.sub("<redacted-ip>", out)
    out = IPV6_RE.sub("<redacted-ipv6>", out)
    out = MAC_RE.sub("<redacted-mac>", out)
    out = SERIAL_RE.sub(r"\1: <redacted>", out)
    out = SSID_LINE_RE.sub(r"\1<redacted-ssid>", out)
    out = HONEYKRISP_RE.sub("", out)
    for ssid in extra_ssids or []:
        if ssid:
            out = out.replace(ssid, "<redacted-ssid>")
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("input", type=Path, help="Input markdown/log receipt")
    ap.add_argument("-o", "--output", type=Path, help="Output path (defaults to stdout)")
    ap.add_argument("--hostname", default=socket.gethostname(), help="Local hostname to redact")
    ap.add_argument("--replacement-host", default="mac", help="Replacement hostname token")
    ap.add_argument("--ssid", action="append", default=[], help="Extra Wi-Fi SSID to redact")
    args = ap.parse_args(argv)

    cleaned = sanitize_text(
        args.input.read_text(encoding="utf-8", errors="replace"),
        hostname=args.hostname,
        replacement_host=args.replacement_host,
        extra_ssids=args.ssid,
    )
    if args.output:
        args.output.write_text(cleaned, encoding="utf-8")
    else:
        sys.stdout.write(cleaned)
    return 0


if __name__ == "__main__":
    sys.exit(main())
