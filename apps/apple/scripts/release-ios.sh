#!/usr/bin/env bash
# Builds the iPad and iPhone app for TestFlight: a Release archive of the
# Ganymede-iOS scheme, signed for App Store distribution, exported as an
# .ipa and uploaded to App Store Connect for internal testing. Run after
# bootstrap.sh. release.yml and apple-testflight.yml run it; it also runs
# on a Mac with the same variables set.
#
#   VERSION                     the app's version (CFBundleShortVersionString)
#   BUILD_NUMBER                CFBundleVersion (default 1); App Store Connect
#                               rejects a number it already has for VERSION
#   APPLE_TEAM_ID               the team
#   APPSTORE_API_KEY_P8         App Store Connect API key, base64
#   APPSTORE_API_KEY_ID
#   APPSTORE_API_ISSUER_ID
#   IOS_CERTIFICATE_P12         Apple Distribution certificate and private
#   IOS_CERTIFICATE_PASSWORD    key, base64, and its password
#   IOS_PROVISIONING_PROFILE    App Store profile for com.ganymede-server.Ganymede,
#                               base64
#   IOS_SHARE_PROFILE           App Store profile for the share extension,
#                               com.ganymede-server.Ganymede.Share, base64 (#449)
#   IOS_WIDGETS_PROFILE         App Store profile for the notebook widget,
#                               com.ganymede-server.Ganymede.Widgets, base64 (#436)
#   UPLOAD                      1 (default) uploads; 0 only exports the .ipa
#
# With the certificate and profile, signing is manual. Without them,
# Xcode signs automatically through the API key, which then needs the
# Admin role (it creates certificates and profiles).
set -euo pipefail
apple=$(cd "$(dirname "$0")/.." && pwd)
build="$apple/build"
upload=${UPLOAD:-1}

missing=()
for name in VERSION APPLE_TEAM_ID APPSTORE_API_KEY_P8 APPSTORE_API_KEY_ID APPSTORE_API_ISSUER_ID; do
  [[ -n "${!name:-}" ]] || missing+=("$name")
done
manual=0
if [[ -n "${IOS_CERTIFICATE_P12:-}${IOS_PROVISIONING_PROFILE:-}" ]]; then
  manual=1
  for name in IOS_CERTIFICATE_P12 IOS_CERTIFICATE_PASSWORD IOS_PROVISIONING_PROFILE IOS_SHARE_PROFILE IOS_WIDGETS_PROFILE; do
    [[ -n "${!name:-}" ]] || missing+=("$name")
  done
fi
if ((${#missing[@]})); then
  echo "::error::not set: ${missing[*]} (repository secrets, docs/releasing.md)" >&2
  exit 1
fi

work=$(mktemp -d)
keychain="$work/signing.keychain-db"
profiles="$HOME/Library/MobileDevice/Provisioning Profiles"
installed=()
cleanup() {
  [[ -f "$keychain" ]] && security delete-keychain "$keychain" || true
  ((${#installed[@]})) && rm -f "${installed[@]}"
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "::error::$*" >&2
  exit 1
}

key="$work/AuthKey_$APPSTORE_API_KEY_ID.p8"
echo "$APPSTORE_API_KEY_P8" | base64 --decode > "$key"
auth=(-authenticationKeyPath "$key" -authenticationKeyID "$APPSTORE_API_KEY_ID"
  -authenticationKeyIssuerID "$APPSTORE_API_ISSUER_ID")
bundle_id=com.ganymede-server.Ganymede
share_id=$bundle_id.Share
widgets_id=$bundle_id.Widgets
app_group=group.com.ganymede-server.Ganymede

if ((manual)); then
  # The certificate goes into a keychain of its own, as in release-app.sh.
  password=$(uuidgen)
  echo "$IOS_CERTIFICATE_P12" | base64 --decode > "$work/cert.p12"
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings -lut 3600 "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$work/cert.p12" -k "$keychain" -P "$IOS_CERTIFICATE_PASSWORD" \
    -T /usr/bin/codesign -T /usr/bin/security
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" > /dev/null
  # shellcheck disable=SC2046 # the existing list, one path per word
  security list-keychains -d user -s "$keychain" $(security list-keychains -d user | tr -d '"')
  rm "$work/cert.p12"
  security find-identity -v -p codesigning "$keychain" | grep -q "Apple Distribution" ||
    fail "IOS_CERTIFICATE_P12 holds no \"Apple Distribution\" identity"

  # Xcode finds a profile by its UUID in this folder. Check what each
  # is for, so a wrong profile fails here and not deep in xcodebuild.
  # Sets `uuid`.
  install_profile() {
    local name=$1 id=$2 file="$work/$1.mobileprovision" plist="$work/$1.plist" app_id expires
    echo "${!name}" | base64 --decode > "$file"
    security cms -D -i "$file" > "$plist"
    uuid=$(plutil -extract UUID raw "$plist")
    app_id=$(plutil -extract Entitlements.application-identifier raw "$plist")
    [[ "$app_id" == "$APPLE_TEAM_ID.$id" ]] ||
      fail "$name is for $app_id, not $APPLE_TEAM_ID.$id"
    if plutil -extract ProvisionedDevices raw "$plist" > /dev/null 2>&1; then
      fail "$name lists devices: it is a development or ad hoc profile, not App Store"
    fi
    # The app and its extensions share an App Group (#449).
    /usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.security.application-groups' "$plist" 2> /dev/null |
      grep -qxE "[[:space:]]*${app_group//./\\.}" ||
      fail "$name doesn't include the App Group $app_group: turn it on for $id and regenerate the profile"
    expires=$(plutil -extract ExpirationDate raw "$plist")
    echo "$name: $uuid ($(plutil -extract Name raw "$plist")), expires $expires"
    mkdir -p "$profiles"
    installed+=("$profiles/$uuid.mobileprovision")
    cp "$file" "$profiles/$uuid.mobileprovision"
  }
  install_profile IOS_PROVISIONING_PROFILE "$bundle_id"
  app_profile=$uuid
  install_profile IOS_SHARE_PROFILE "$share_id"
  share_profile=$uuid
  install_profile IOS_WIDGETS_PROFILE "$widgets_id"
  widgets_profile=$uuid

  signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Distribution"
    GANYMEDE_IOS_PROFILE="$app_profile" GANYMEDE_IOS_SHARE_PROFILE="$share_profile"
    GANYMEDE_IOS_WIDGETS_PROFILE="$widgets_profile")
  export_signing="<key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>provisioningProfiles</key><dict>
    <key>$bundle_id</key><string>$app_profile</string>
    <key>$share_id</key><string>$share_profile</string>
    <key>$widgets_id</key><string>$widgets_profile</string>
  </dict>"
else
  echo "No IOS_CERTIFICATE_P12: signing automatically with the API key"
  signing=(CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates "${auth[@]}")
  export_signing="<key>signingStyle</key><string>automatic</string>"
fi

archive="$build/Ganymede-iOS.xcarchive"
rm -rf "$archive"
xcodebuild archive -project "$apple/Ganymede.xcodeproj" -scheme Ganymede-iOS \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$archive" -derivedDataPath "$build/DerivedData-iOS" \
  -skipPackagePluginValidation -onlyUsePackageVersionsFromResolvedFile \
  DEVELOPMENT_TEAM="$APPLE_TEAM_ID" "${signing[@]}" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="${BUILD_NUMBER:-1}"

# Symbols for crash reports (#318).
"$apple/scripts/sentry-dsyms.sh" "$archive"

app="$archive/Products/Applications/Ganymede.app"
plist="$app/Info.plist"
shown=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
[[ "$shown" == "$VERSION" ]] || fail "CFBundleShortVersionString is $shown, not $VERSION"
# actool records an iOS app icon under CFBundleIcons, not the top-level
# CFBundleIconName a Mac app has.
/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$plist" > /dev/null ||
  fail "the app has no icon (CFBundleIcons), which App Store Connect rejects"
[[ -d "$app/PlugIns/GanymedeShare.appex" ]] ||
  fail "the share extension isn't in the app (#449)"
[[ -d "$app/PlugIns/GanymedeWidgets.appex" ]] ||
  fail "the notebook widget isn't in the app (#436)"
"$apple/scripts/check-app-bundle.sh" "$archive/Products/Applications/Ganymede.app"

# App-private Keychain items omitting kSecAttrAccessGroup write to
# keychain-access-groups:0, so the app's own application-identifier must come
# first before the shared ganymede.device group (#1041).
app_entitlements="$work/app-entitlements.plist"
codesign -d --entitlements - --xml "$app" > "$app_entitlements" 2> /dev/null ||
  fail "couldn't read entitlements from $app"
app_id=$(/usr/libexec/PlistBuddy -c 'Print :application-identifier' "$app_entitlements" 2> /dev/null || true)
[[ "$app_id" == ?*."$bundle_id" ]] ||
  fail "application-identifier is '$app_id', expected ?*.$bundle_id"
app_prefix=${app_id%"$bundle_id"}
[[ "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$app_entitlements" 2> /dev/null || true)" == "$app_id" ]] ||
  fail "keychain-access-groups:0 is not $app_id (#1041)"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$app_entitlements" 2> /dev/null || true)" == "${app_prefix}ganymede.device" ]] ||
  fail "keychain-access-groups:1 is not ${app_prefix}ganymede.device (#1041)"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :GanymedeKeychainGroup' "$plist" 2> /dev/null || true)" == "${app_prefix}ganymede.device" ]] ||
  fail "GanymedeKeychainGroup is not ${app_prefix}ganymede.device (#1041)"
for ext in GanymedeShare GanymedeWidgets; do
  ext_appex="$app/PlugIns/$ext.appex"
  ext_entitlements="$work/$ext-entitlements.plist"
  codesign -d --entitlements - --xml "$ext_appex" > "$ext_entitlements" 2> /dev/null ||
    fail "couldn't read entitlements from $ext.appex"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:0' "$ext_entitlements" 2> /dev/null || true)" == "${app_prefix}ganymede.device" ]] ||
    fail "$ext.appex keychain-access-groups:0 is not ${app_prefix}ganymede.device (#1041)"
  if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups' "$ext_entitlements" 2> /dev/null |
    grep -qxE "[[:space:]]*${app_id//./\\.}"; then
    fail "$ext.appex must not include the app's private keychain group $app_id (#1041)"
  fi
  if /usr/libexec/PlistBuddy -c 'Print :keychain-access-groups:1' "$ext_entitlements" > /dev/null 2>&1; then
    fail "$ext.appex must only list ${app_prefix}ganymede.device in keychain-access-groups (#1041, #1065)"
  fi
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :GanymedeKeychainGroup' "$ext_appex/Info.plist" 2> /dev/null || true)" == "${app_prefix}ganymede.device" ]] ||
    fail "$ext.appex GanymedeKeychainGroup is not ${app_prefix}ganymede.device (#1041, #1065)"
done

# Export re-signs for App Store distribution. With destination `upload`
# it also sends the build to App Store Connect, which processes it for
# TestFlight; internal testing only, since external testing needs App
# Review (#188).
if ((upload)); then destination=upload; else destination="export"; fi
cat > "$work/ExportOptions.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$destination</string>
  <key>teamID</key><string>$APPLE_TEAM_ID</string>
  $export_signing
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>testFlightInternalTestingOnly</key><true/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
EOF
plutil -lint "$work/ExportOptions.plist"
export_dir="$build/Ganymede-iOS-export"
rm -rf "$export_dir"
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$export_dir" \
  -exportOptionsPlist "$work/ExportOptions.plist" -allowProvisioningUpdates "${auth[@]}"

if ((upload)); then
  echo "Uploaded $VERSION (${BUILD_NUMBER:-1}). App Store Connect processes it for TestFlight in a few minutes."
else
  ipa="$build/Ganymede-iOS-$VERSION.ipa"
  mv "$export_dir/Ganymede.ipa" "$ipa"
  echo "Exported $ipa (not uploaded)"
fi
