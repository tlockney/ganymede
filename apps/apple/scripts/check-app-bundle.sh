#!/usr/bin/env bash
# Checks what the Mac or iOS app bundle must carry, whatever its configuration:
# apps.yml runs it on the Debug macOS and iOS Simulator builds its tests ran,
# release-app.sh on the archived Mac Release build before re-signing and
# notarizing it (apple-main-build.yml and release.yml, #549), and release-ios.sh on
# the archived iOS Release build before export (#423). PlistBuddy's own errors
# stay on stderr, so a failure says whether the file or the key is missing.
#
#   apps/apple/scripts/check-app-bundle.sh path/to/Ganymede.app
set -euo pipefail
app=${1:?usage: check-app-bundle.sh path/to/Ganymede.app}
fail() {
  echo "::error::$app: $*" >&2
  exit 1
}
[[ -d "$app" ]] || fail "no app bundle"
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" || true; }

require_glob_file() {
  local msg=$1
  shift
  local match
  for match; do
    [[ -f "$match" ]] && return 0
  done
  fail "$msg"
}

# Bundled web UI, offline cell API reference (#423), kernel host, and offline
# Pyodide runtime (#292, #1068). Shared between macOS (Contents/Resources/web)
# and flat iOS (web) bundles so both stay in sync.
check_web_bundle() {
  local rel=$1
  local web=$app/$rel
  [[ -f "$web/index.html" ]] || fail "$rel/index.html is missing"
  [[ -f "$web/reference.html" ]] || fail "$rel/reference.html is missing"
  [[ -f "$web/reference-index.json" ]] || fail "$rel/reference-index.json is missing"
  [[ -f "$web/kernel.html" ]] || fail "$rel/kernel.html is missing"
  shopt -s nullglob
  require_glob_file "$rel/pyodide/ is missing pyodide.mjs" "$web"/pyodide/pyodide-*/pyodide.mjs
  require_glob_file "$rel/pyodide/ is missing pyodide.asm.wasm" "$web"/pyodide/pyodide-*/pyodide.asm.wasm
  require_glob_file "$rel/pyodide/ is missing pyodide-lock.json" "$web"/pyodide/pyodide-*/pyodide-lock.json
  require_glob_file "$rel/pyodide/ is missing pypi all.json" "$web"/pyodide/pypi-*/all.json
  require_glob_file "$rel/pyodide/ is missing piplite wheel" "$web"/pyodide/pypi-*/piplite-*.whl
  shopt -u nullglob
}

if [[ ! -d "$app/Contents" && -f "$app/Info.plist" ]]; then
  # Flat iOS/iPadOS app bundle (Ganymede-iOS).
  check_web_bundle web
  # Share extension (#449) and notebook widget extension (#436).
  plugins=$app/PlugIns
  for ext in GanymedeShare:com.apple.share-services GanymedeWidgets:com.apple.widgetkit-extension; do
    name=${ext%%:*}
    point=${ext#*:}
    [[ "$(plist "$plugins/$name.appex/Info.plist" NSExtension:NSExtensionPointIdentifier)" == "$point" ]] ||
      fail "$name.appex is missing or isn't a $point extension"
  done
  [[ -f "$plugins/GanymedeWidgets.appex/runner/engine.js" ]] ||
    fail "GanymedeWidgets.appex has no runner/engine.js"
  echo "iOS app bundle checks passed: $app"
  exit 0
fi

check_web_bundle Contents/Resources/web

# Finder can open notebooks with it (#130).
[[ "$(plist "$app/Contents/Info.plist" UTImportedTypeDeclarations:0:UTTypeIdentifier)" == org.jupyter.ipynb ]] ||
  fail "UTImportedTypeDeclarations doesn't declare org.jupyter.ipynb"
# Quick Look preview and thumbnails (#135), the share sheet's Run a
# Notebook (#449) and the notebook widget (#436).
plugins=$app/Contents/PlugIns
for ext in GanymedeQuickLook:com.apple.quicklook.preview GanymedeThumbnail:com.apple.quicklook.thumbnail GanymedeShare:com.apple.share-services GanymedeWidgets:com.apple.widgetkit-extension; do
  name=${ext%%:*}
  point=${ext#*:}
  [[ "$(plist "$plugins/$name.appex/Contents/Info.plist" NSExtension:NSExtensionPointIdentifier)" == "$point" ]] ||
    fail "$name.appex is missing or isn't a $point extension"
done
# The Quick Look preview's page (#135).
[[ -f "$plugins/GanymedeQuickLook.appex/Contents/Resources/quicklook/preview.html" ]] ||
  fail "GanymedeQuickLook.appex has no quicklook/preview.html"
[[ ! -e "$plugins/GanymedeQuickLook.appex/Contents/Resources/quicklook/pyodide" ]] ||
  fail "GanymedeQuickLook.appex must not bundle pyodide/"
# The widget extension's headless runner engine (#494).
[[ -f "$plugins/GanymedeWidgets.appex/Contents/Resources/runner/engine.js" ]] ||
  fail "GanymedeWidgets.appex has no runner/engine.js"
# The command line tool Settings links (#686), bundled only when
# bootstrap.sh had one: then it must run.
cli=$app/Contents/Helpers/ganymede
if [[ -e "$cli" ]]; then
  [[ -x "$cli" ]] || fail "Contents/Helpers/ganymede isn't executable"
  "$cli" --version > /dev/null || fail "Contents/Helpers/ganymede --version fails"
fi
# The background server LaunchAgent plist (#912), registered by Settings › General.
agent=$app/Contents/Library/LaunchAgents/com.ganymede-server.Ganymede.server.plist
[[ -f "$agent" ]] || fail "Contents/Library/LaunchAgents/com.ganymede-server.Ganymede.server.plist is missing"
plutil -lint "$agent" > /dev/null || fail "LaunchAgent plist is not valid"
[[ "$(plist "$agent" Label)" == com.ganymede-server.Ganymede.server ]] ||
  fail "LaunchAgent Label is not com.ganymede-server.Ganymede.server"
[[ "$(plist "$agent" BundleProgram)" == Contents/Helpers/ganymede ]] ||
  fail "LaunchAgent BundleProgram is not Contents/Helpers/ganymede"
[[ "$(plist "$agent" ProgramArguments:0)" == ganymede && "$(plist "$agent" ProgramArguments:1)" == serve ]] ||
  fail "LaunchAgent ProgramArguments do not start with ganymede serve"
[[ "$(plist "$agent" ProgramArguments:2)" == --own-server ]] ||
  fail "LaunchAgent ProgramArguments missing --own-server"
[[ "$(plist "$agent" ProgramArguments:3)" == --port && "$(plist "$agent" ProgramArguments:4)" == 0 ]] ||
  fail "LaunchAgent ProgramArguments missing --port 0"
[[ "$(plist "$agent" ProgramArguments:5)" == --path-from-login-shell ]] ||
  fail "LaunchAgent ProgramArguments missing --path-from-login-shell"
[[ "$(plist "$agent" ProgramArguments:6)" == --log-file && "$(plist "$agent" ProgramArguments:7)" == "~/Library/Logs/Ganymede/server.log" ]] ||
  fail "LaunchAgent ProgramArguments missing --log-file ~/Library/Logs/Ganymede/server.log"
[[ "$(plist "$agent" ProgramArguments:8)" == --role && "$(plist "$agent" ProgramArguments:9)" == background ]] ||
  fail "LaunchAgent ProgramArguments missing --role background"
if [[ -x "$cli" ]]; then
  serve_help=$("$cli" serve --help) || fail "Contents/Helpers/ganymede serve --help fails"
  for flag in --own-server --port --path-from-login-shell --log-file --role; do
    grep -q -- "$flag" <<< "$serve_help" ||
      fail "Contents/Helpers/ganymede serve --help does not list LaunchAgent flag $flag"
  done
fi
[[ "$(plist "$agent" RunAtLoad)" == true ]] || fail "LaunchAgent RunAtLoad is not true"
[[ "$(plist "$agent" KeepAlive)" == true ]] || fail "LaunchAgent KeepAlive is not true"
[[ "$(plist "$agent" ProcessType)" == Interactive ]] || fail "LaunchAgent ProcessType is not Interactive"

# The persistent menu bar helper app and its LaunchAgent plist (#1092).
menubar_app=$app/Contents/Helpers/GanymedeMenuBar.app
[[ -d "$menubar_app" ]] || fail "Contents/Helpers/GanymedeMenuBar.app is missing"
[[ -x "$menubar_app/Contents/MacOS/GanymedeMenuBar" ]] ||
  fail "Contents/Helpers/GanymedeMenuBar.app/Contents/MacOS/GanymedeMenuBar isn't executable"
menubar_info=$menubar_app/Contents/Info.plist
[[ "$(plist "$menubar_info" CFBundleIdentifier)" == com.ganymede-server.Ganymede.MenuBar ]] ||
  fail "GanymedeMenuBar CFBundleIdentifier is not com.ganymede-server.Ganymede.MenuBar"
[[ "$(plist "$menubar_info" LSUIElement)" == true ]] ||
  fail "GanymedeMenuBar LSUIElement is not true"
[[ "$(plist "$menubar_info" NSSupportsAutomaticTermination)" == false ]] ||
  fail "GanymedeMenuBar NSSupportsAutomaticTermination is not false"
[[ "$(plist "$menubar_info" NSSupportsSuddenTermination)" == false ]] ||
  fail "GanymedeMenuBar NSSupportsSuddenTermination is not false"

menubar_agent=$app/Contents/Library/LaunchAgents/com.ganymede-server.Ganymede.menubar.plist
[[ -f "$menubar_agent" ]] || fail "Contents/Library/LaunchAgents/com.ganymede-server.Ganymede.menubar.plist is missing"
plutil -lint "$menubar_agent" > /dev/null || fail "Menu bar LaunchAgent plist is not valid"
[[ "$(plist "$menubar_agent" Label)" == com.ganymede-server.Ganymede.menubar ]] ||
  fail "Menu bar LaunchAgent Label is not com.ganymede-server.Ganymede.menubar"
[[ "$(plist "$menubar_agent" BundleProgram)" == Contents/Helpers/GanymedeMenuBar.app/Contents/MacOS/GanymedeMenuBar ]] ||
  fail "Menu bar LaunchAgent BundleProgram is not Contents/Helpers/GanymedeMenuBar.app/Contents/MacOS/GanymedeMenuBar"
[[ "$(plist "$menubar_agent" RunAtLoad)" == true ]] ||
  fail "Menu bar LaunchAgent RunAtLoad is not true"
[[ "$(plist "$menubar_agent" KeepAlive)" == true ]] ||
  fail "Menu bar LaunchAgent KeepAlive is not true"
[[ "$(plist "$menubar_agent" LimitLoadToSessionType)" == Aqua ]] ||
  fail "Menu bar LaunchAgent LimitLoadToSessionType is not Aqua"
[[ "$(plist "$menubar_agent" ProcessType)" == Interactive ]] ||
  fail "Menu bar LaunchAgent ProcessType is not Interactive"
echo "app bundle checks passed: $app"
