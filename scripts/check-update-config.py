#!/usr/bin/env python3
"""Reject unsafe Sparkle configuration before building or publishing AI Meter."""

import argparse
import base64
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
UPSTREAM_PUBLIC_KEY = "P6P430nbHLyUB4vnCOxhgSLCiCIgHbTlGMPhrMRxukI="
EXPECTED_FEED = "https://github.com/rossxo-m/ai-meter/releases/latest/download/appcast.xml"


def validate(public_key: str, build_script: str, local_development: bool = False) -> None:
    key = public_key.strip()
    try:
        decoded = base64.b64decode(key, validate=True)
    except ValueError as error:
        raise ValueError("Sparkle public key is not valid base64") from error
    if len(decoded) != 32 or base64.b64encode(decoded).decode() != key:
        raise ValueError("Sparkle public key must encode exactly 32 bytes")
    if key == UPSTREAM_PUBLIC_KEY and not local_development:
        raise ValueError("AI Meter release cannot embed the upstream Codex Meter Sparkle public key")
    feeds = re.findall(r"<key>SUFeedURL</key><string>([^<]*)</string>", build_script)
    if feeds != [EXPECTED_FEED]:
        raise ValueError("AI Meter SUFeedURL must point to its own appcast.xml")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--local-development", action="store_true")
    args = parser.parse_args()
    try:
        validate((ROOT / "Resources/Sparkle-public-key.txt").read_text(),
                 (ROOT / "scripts/build.sh").read_text(), args.local_development)
    except (OSError, ValueError) as error:
        print(f"Update configuration rejected: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
