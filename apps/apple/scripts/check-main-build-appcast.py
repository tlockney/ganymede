#!/usr/bin/env python3
"""Checks the rolling `main-build` prerelease's update feed.
apple-main-build.yml runs it after each upload.

- appcast.xml is signed: Sparkle's `sparkle-signatures` comment carries an
  `edSignature`, and the item's enclosure has `sparkle:edSignature`.
- The item's `sparkle:version` is `<release>.<run>`, two numbers, and
  the build `--build` names, when given.
- The enclosure URL is the release's `Ganymede-macOS-<release>.<run>.zip`.
- The release lists that zip, at the enclosure's length, and the rolling
  `Ganymede-macOS.zip` beside it.

Reads GitHub's public API with no token. Usage:

    apps/apple/scripts/check-main-build-appcast.py [--repo owner/name]
        [--build NUMBER] [--appcast FILE] [--assets FILE]

`--appcast` and `--assets` read a saved appcast.xml and a saved
`releases/tags/main-build` JSON instead of fetching them.
"""
import argparse
import json
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
TAG = "main-build"


def fail(message: str) -> None:
    print(f"FAIL: {message}")
    sys.exit(1)


def ok(message: str) -> None:
    print(f"ok: {message}")


def fetch(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "ganymede-appcast-check"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default="tlockney/ganymede")
    parser.add_argument("--build", help="the build number the feed should offer")
    parser.add_argument("--appcast", help="a saved appcast.xml to read instead")
    parser.add_argument("--assets", help="a saved releases/tags/main-build JSON to read instead")
    args = parser.parse_args()

    download = f"https://github.com/{args.repo}/releases/download/{TAG}/"
    if args.appcast:
        with open(args.appcast, "rb") as file:
            raw = file.read()
    else:
        raw = fetch(download + "appcast.xml")
    text = raw.decode("utf-8")

    signatures = re.search(r"<!--\s*sparkle-signatures:\s*(.*?)-->", text, re.S)
    if not signatures or not re.search(r"^edSignature:\s*\S+", signatures.group(1), re.M):
        fail("appcast.xml has no sparkle-signatures comment with an edSignature")
    ok("appcast.xml is signed (sparkle-signatures edSignature)")

    channel = ET.fromstring(raw).find("channel")
    items = channel.findall("item") if channel is not None else []
    if len(items) != 1:
        fail(f"expected one item in the main-build feed, found {len(items)}")
    item = items[0]
    version = item.findtext(f"{{{SPARKLE}}}version") or ""
    if not re.fullmatch(r"[0-9]+\.[0-9]+", version):
        fail(f"sparkle:version {version!r} is not <release>.<run>")
    ok(f"sparkle:version {version} is <release>.<run>")
    if args.build and version != args.build:
        fail(f"the feed offers build {version}, not {args.build}")

    enclosure = item.find("enclosure")
    if enclosure is None:
        fail("the item has no enclosure")
    if not enclosure.get(f"{{{SPARKLE}}}edSignature"):
        fail("the enclosure has no sparkle:edSignature")
    ok("the enclosure has a sparkle:edSignature")
    per_build = f"Ganymede-macOS-{version}.zip"
    url = enclosure.get("url", "")
    if url != download + per_build:
        fail(f"the enclosure URL is {url}, not {download + per_build}")
    ok(f"the enclosure is {per_build}")

    if args.assets:
        with open(args.assets, encoding="utf-8") as file:
            release = json.load(file)
    else:
        release = json.loads(fetch(f"https://api.github.com/repos/{args.repo}/releases/tags/{TAG}"))
    assets = {asset["name"]: asset for asset in release.get("assets", [])}
    if per_build not in assets:
        fail(f"the release doesn't list {per_build}: {sorted(assets)}")
    length = enclosure.get("length", "")
    if str(assets[per_build].get("size")) != length:
        fail(f"{per_build} is {assets[per_build].get('size')} bytes, the enclosure says {length}")
    ok(f"the release lists {per_build} at the enclosure's length ({length} bytes)")
    if "Ganymede-macOS.zip" not in assets:
        fail(f"the release doesn't list Ganymede-macOS.zip: {sorted(assets)}")
    ok("the release lists Ganymede-macOS.zip beside it")
    print("all checks passed")


if __name__ == "__main__":
    main()
