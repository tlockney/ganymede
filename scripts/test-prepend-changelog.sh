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
tag='' prepend='' strip='' range=''
while [[ $# -gt 0 ]]; do
  case $1 in
    --tag) tag=$2; shift ;;
    --prepend) prepend=$2; shift ;;
    --strip) strip=$2; shift ;;
    v*..v*) range=$1 ;;
  esac
  shift
done
if [[ -n "$range" ]]; then
  # The last release's pull requests, #3 merged after its branch was cut.
  [[ "$range $tag" == 'v0.1.0..v0.2.0 v0.2.0' ]] || exit 1
  link=https://github.com/tlockney/ganymede/pull
  printf '\n\n## [0.2.0] - 2025-02-01\n\n- Late \\n fix (#9) ([#3](%s/3))\n- Second change ([#31](%s/31))\n- Undo [#31](%s/31) ([#4](%s/4))\n\n' "$link" "$link" "$link" "$link"
  exit 0
fi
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

# A repository whose last release is v0.2.0. Nothing is late yet: the
# changelog has both links.
git init -q
commit() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
commit one && git tag v0.1.0
commit two && git tag v0.2.0
commit three && git tag -f main-build > /dev/null

link=https://github.com/tlockney/ganymede/pull
printf '%s\n' '# Changelog' '' 'Generated.' '' \
  '## [0.3.0-rc.1] - 2025-03-01' '' '- Trial' '' \
  '## [0.2.0] - 2025-02-01' '' '- Pick up cdp-kernel 0.2.0' \
  "- Late fix, reworded by hand ([#3]($link/3))" "- Second change ([#31]($link/31))" "- Undo [#31]($link/31) ([#4]($link/4))" '' \
  '## [0.1.0] - 2025-01-01' '' '- Pick up cdp-kernel 0.1.0' \
  '- First change ([#3](https://github.com/tlockney/ganymede-ui/pull/3))' '' > original.md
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

# A pull request in the last tag that the changelog lacks goes on top of
# that release's section, once, as it is; a dry run only names it.
late="- Late \\n fix (#9) ([#3]($link/3))"
grep -v 'Late fix' original.md > late.md
cp late.md CHANGELOG.md
DRY_RUN=true "$here/prepend-changelog.sh" CHANGELOG.md 0.3.0 > /dev/null 2> err
grep -qF -- "$late" err || fail "dry run doesn't name the late pull request"
cmp late.md CHANGELOG.md || fail "dry run added the late pull request"
"$here/prepend-changelog.sh" CHANGELOG.md 0.3.0 2> /dev/null
[[ $(grep -cF -- "$late" CHANGELOG.md) == 1 ]] || fail "late pull request not added once"
[[ $(grep -A2 '^## \[0.2.0\]' CHANGELOG.md | tail -n 1) == "$late" ]] || fail "late pull request in the wrong place"
grep -vF -- "$late" CHANGELOG.md > rest.md
grep -v 'Late fix' expected.md | diff - rest.md || fail "adding it changed something else"
cp CHANGELOG.md once.md
"$here/prepend-changelog.sh" CHANGELOG.md 0.3.0 2> /dev/null
diff once.md CHANGELOG.md || fail "a rerun after adding it changed the file"

# So is one whose title links a pull request the changelog has.
grep -v 'Undo' original.md > late.md
cp late.md CHANGELOG.md
"$here/prepend-changelog.sh" CHANGELOG.md 0.3.0 -c other.toml 2> /dev/null
grep -qF "([#4]($link/4))" CHANGELOG.md || fail "a title with a link hides a late pull request"
grep -qx 'cliff -c other.toml --tag v0.2.0 --strip header v0.1.0..v0.2.0\|-c other.toml --tag v0.2.0 --strip header v0.1.0..v0.2.0' "$CALLS" ||
  fail "arguments not passed on when looking for late pull requests"

# A changelog without the last release's section gets only the new one.
sed '/^## \[0.2.0\]/,/^$/d; /^- /d' original.md > late.md
cp late.md CHANGELOG.md
"$here/prepend-changelog.sh" CHANGELOG.md 0.3.0 2> err
[[ ! -s err ]] || fail "names late pull requests with no section to add them to"
cp expected.md CHANGELOG.md

# Missing arguments fail, and change nothing.
! "$here/prepend-changelog.sh" 2> /dev/null || fail "no arguments accepted"
! "$here/prepend-changelog.sh" CHANGELOG.md 2> /dev/null || fail "no version accepted"
diff expected.md CHANGELOG.md || fail "a failed call changed the file"

echo "prepend-changelog.sh: all cases passed"
