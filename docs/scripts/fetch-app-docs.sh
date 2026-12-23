#!/bin/sh
# Copies the apps' docs (apps/web/docs/*.md, all but the dev log, and the
# images in apps/web/docs/images/) into docs/ganymede-ui/, which VitePress
# renders under /docs/ganymede-ui/: the path they had while the apps lived
# in that repository, so published links keep working. The copy is not
# committed; edit the pages in apps/web/docs/.
#
#   npm run fetch-ui
set -eu

docs=$(cd "$(dirname "$0")/.." && pwd)
out="$docs/ganymede-ui"
src="$docs/../apps/web/docs"

rm -rf "$out"
mkdir -p "$out"
for f in "$src"/*.md; do
  [ "$(basename "$f")" = notes.md ] && continue
  cp "$f" "$out/"
  echo "  $(basename "$f")"
done
if [ -d "$src/images" ]; then
  cp -R "$src/images" "$out/images"
  echo "  images/"
fi
