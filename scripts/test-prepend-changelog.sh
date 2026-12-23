#!/usr/bin/env bash
# Tests scripts/prepend-changelog.sh with a stub `git-cliff` on PATH, since
# CI has none (#1236). The stub does what git-cliff 2.14 does with this
# repository's configurations: with --prepend it writes the header, the new
# section and then the file with its header taken off, which leaves two
# blank lines before the older section.
#
# Usage: scripts/test-prepend-changelog.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cd "$work"

cat > "$work/bin/git-cliff" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
# git runs this as `git-cliff cliff ...` or `git-cliff ...`.
[[ "$1" == cliff ]] && shift
tag='' prepend='' strip=''
while [[ $# -gt 0 ]]; do
  case $1 in
    --tag) tag=$2; shift ;;
    --prepend) prepend=$2; shift ;;
    --strip) strip=$2; shift ;;
  esac
  shift
done
header=$'# Changelog\n\nGenerated.'
section() { printf '\n\n## [%s] - 2026-01-01\n\n- New change\n\n' "${tag#v}"; }
if [[ -n "$prepend" ]]; then
  old=$(cat "$prepend"; echo .)
  old=${old%.}
  { printf '%s' "$header"; section; printf '%s' "${old#"$header"}"; } > "$prepend"
else
  [[ "$strip" == header ]] || printf '%s' "$header"
  section
fi
STUB
chmod +x "$work/bin/git-cliff"
export PATH="$work/bin:$PATH" CALLS="$work/calls"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

printf '%s\n' '# Changelog' '' 'Generated.' '' \
  '## [0.2.0] - 2025-02-01' '' '- Pick up cdp-kernel 0.2.0' '- Second change' '' \
  '## [0.1.0] - 2025-01-01' '' '- Pick up cdp-kernel 0.1.0' '- First change' '' > original.md
printf '%s\n' '# Changelog' '' 'Generated.' '' \
  '## [0.3.0] - 2026-01-01' '' '- New change' '' > expected.md
sed -n '/^## /,$p' original.md >> expected.md

# A dry run prints the section and writes nothing.
cp original.md CHANGELOG.md
out=$(DRY_RUN=true "$here/prepend-changelog.sh" CHANGELOG.md 0.3.0)
grep -q '^## \[0.3.0\]' <<< "$out" || fail "dry run doesn't print the section"
! grep -q '^# Changelog' <<< "$out" || fail "dry run prints the header"
cmp original.md CHANGELOG.md || fail "dry run changed the file"
! grep -q -- --prepend "$CALLS" || fail "dry run passed --prepend"

# The section goes on top; the header and older sections stay byte for byte.
DRY_RUN=false "$here/prepend-changelog.sh" CHANGELOG.md 0.3.0 -c other.toml
diff expected.md CHANGELOG.md || fail "unexpected file after prepending"
[[ $(grep -c '^# Changelog' CHANGELOG.md) == 1 ]] || fail "header not there once"
grep -q -- '-c other.toml --unreleased --tag v0.3.0' "$CALLS" || fail "arguments not passed on"

# A rerun leaves one section and the file as it was.
"$here/prepend-changelog.sh" CHANGELOG.md 0.3.0
diff expected.md CHANGELOG.md || fail "a rerun changed the file"

# Missing arguments fail, and change nothing.
! "$here/prepend-changelog.sh" 2> /dev/null || fail "no arguments accepted"
! "$here/prepend-changelog.sh" CHANGELOG.md 2> /dev/null || fail "no version accepted"
diff expected.md CHANGELOG.md || fail "a failed call changed the file"

echo "prepend-changelog.sh: all cases passed"
