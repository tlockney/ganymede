#!/usr/bin/env bash
# Tests check-main-build-appcast.py on a made-up feed and asset list: the
# good pair passes, and each broken one fails with its own message.
#
# Usage: apps/apple/scripts/test-check-main-build-appcast.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0

cat > "$work/appcast.xml" << 'XML'
<?xml version="1.0" encoding="utf-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
  <channel>
    <item>
      <sparkle:version>47.7</sparkle:version>
      <enclosure url="https://github.com/o/r/releases/download/main-build/Ganymede-macOS-47.7.zip" length="10" type="application/octet-stream" sparkle:edSignature="zip-signature"></enclosure>
    </item>
  </channel>
</rss><!-- sparkle-signatures:
edSignature: feed-signature
length: 1
-->
XML
cat > "$work/release.json" << 'JSON'
{"assets": [{"name": "Ganymede-macOS-47.7.zip", "size": 10}, {"name": "Ganymede-macOS.zip", "size": 10}]}
JSON

# check <name> <expected text> <sed for the feed> <sed for the assets> [build]
check() {
  local output status=0
  sed "$3" "$work/appcast.xml" > "$work/a.xml"
  sed "$4" "$work/release.json" > "$work/r.json"
  output=$(python3 "$here/check-main-build-appcast.py" --repo o/r --build "${5:-47.7}" \
    --appcast "$work/a.xml" --assets "$work/r.json" 2>&1) || status=$?
  if [[ "$output" == *"$2"* ]] && { [[ "$1" == good && "$status" == 0 ]] || [[ "$1" != good && "$status" == 1 ]]; }; then
    echo "ok: $1"
  else
    printf 'FAIL: %s (exit %s, expected "%s")\n%s\n' "$1" "$status" "$2" "$output"
    failed=1
  fi
}

check good "all checks passed" '' ''
check another-build "the feed offers build 47.7, not 47.8" '' '' 47.8
check unsigned-feed "no sparkle-signatures comment" '/^edSignature:/d' ''
check unsigned-enclosure "the enclosure has no sparkle:edSignature" 's/ sparkle:edSignature="[^"]*"//' ''
check release-build-number "is not <release>.<run>" 's/<sparkle:version>47.7/<sparkle:version>47/' ''
check rolling-zip-enclosure "the enclosure URL is" 's/macOS-47.7.zip/macOS.zip/' ''
check missing-zip "the release doesn't list Ganymede-macOS-47.7.zip" '' 's/macOS-47.7/macOS-47.6/'
check wrong-length "the enclosure says 11" 's/length="10"/length="11"/' ''
check missing-rolling-zip "the release doesn't list Ganymede-macOS.zip" '' 's/macOS\.zip/other.zip/'

exit "$failed"
