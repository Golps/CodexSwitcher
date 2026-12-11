#!/bin/bash
# Hosted, disposable Apple Silicon runner only. No release signing key here.
set -euo pipefail
[[ "$RUNNER_ENVIRONMENT" == github-hosted && "$RUNNER_OS" == macOS && "$(uname -m)" == arm64 ]]
repo="$PWD"
scratch="$(mktemp -d "$RUNNER_TEMP/switcher.XXXXXXXX")"
cd "$scratch"
scratch="$(pwd -P)"
export CODEX_HOME="$scratch/test-home"
export TRIAL_APP="$scratch/Applications/Codex Switcher.app"
mkdir "$CODEX_HOME" Applications old
cp "$repo/build/CodexSwitcher.dmg" candidate.dmg
digest="$(shasum -a 256 candidate.dmg | awk '{print $1}')"

# Resolve the public baseline once. Never guess a tag or silently fall back
# to testing a fresh install when an old asset or its source is unavailable.
previous="$(jq -er '.tag_name' "$RUNNER_TEMP/baseline.json")"
[[ "$previous" =~ ^v[0-9]+(\.[0-9]+)*$ ]]
checksum="$(jq -er '[.assets[] | select(.name == "CodexSwitcher.dmg")] | select(length == 1) | .[0].digest' "$RUNNER_TEMP/baseline.json")"
[[ "$checksum" =~ ^sha256:[0-9a-f]{64}$ ]]
export PREVIOUS_VERSION="${previous#v}"
CANDIDATE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$repo/Resources/Info.plist")"
export CANDIDATE_VERSION
[[ "$CANDIDATE_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]
echo "Testing $previous -> v$CANDIDATE_VERSION"
git -C "$repo" archive "refs/tags/$previous" Sources | tar -xf - -C old
curl -fsSL --retry 3 "https://github.com/$GITHUB_REPOSITORY/releases/download/$previous/CodexSwitcher.dmg" -o previous.dmg
echo "${checksum#sha256:}  previous.dmg" | shasum -a 256 -c -

extract() {
    local name="$1" version="$2" destination="$3" mount="$scratch/mount-$1"
    hdiutil verify "$name.dmg" >/dev/null
    hdiutil attach "$name.dmg" -nobrowse -readonly -noautoopen -mountpoint "$mount" >/dev/null
    local app="$mount/Codex Switcher.app"
    codesign --verify --strict --deep "$app"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == "$version" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == com.golps.codex-switcher ]]
    codesign -d --extract-certificates "$app"
    mv codesign0 "leaf-$name"
    ditto "$app" "$destination"
    hdiutil detach "$mount" >/dev/null
}
extract previous "$PREVIOUS_VERSION" "$TRIAL_APP"
extract candidate "$CANDIDATE_VERSION" "$scratch/expected.app"
cmp leaf-previous leaf-candidate
echo "PASS both signed images, versions, app identifiers and matching certificates"

# Compile each store separately, preserving its own serialization and identity code.
xcrun swiftc -parse-as-library -enable-testing -whole-module-optimization -emit-module -emit-object -module-name Previous old/Sources/{AccountStore,AuthFile,CodexConfig}.swift -o Previous.o
xcrun swiftc -parse-as-library -enable-testing -whole-module-optimization -emit-module -emit-object -module-name Next "$repo"/Sources/{AccountStore,AuthFile,CodexConfig}.swift -o Next.o
xcrun swiftc -parse-as-library -I . Previous.o Next.o "$repo/Tests/Upgrade/VaultProbe.swift" -o vault-probe
codesign --force -s - ./vault-probe

# Preserve the real signed bundles. Redirect only the two external inputs in
# a temporary copy of the old updater. Fail closed if the source changes.
python3 - <<'PY'
from pathlib import Path
source = Path("old/Sources/Updater.swift").read_text()
for original, fixture, expected in [
    ("Bundle.main", "UpdateProbe.installed", 2),
    (r'URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!', "UpdateProbe.latest", 1),
]:
    if source.count(original) != expected:
        raise SystemExit("Review the previous updater's test inputs before releasing")
    source = source.replace(original, fixture)
Path("Updater.swift").write_text(source)
PY
xcrun swiftc -parse-as-library Updater.swift "$repo/Tests/Upgrade/UpdateProbe.swift" -o update-probe

kc="$scratch/fixture.keychain-db"
password="$(uuidgen)"
security create-keychain -p "$password" "$kc"
security unlock-keychain -p "$password" "$kc"
security list-keychains -d user -s "$kc"
security default-keychain -d user -s "$kc"
./vault-probe seed
python3 "$repo/Tests/Upgrade/feed.py" &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for i in {1..50}; do
    [[ -s origin ]] && break
    sleep 0.1
done
FEED="$(cat origin)"
export FEED
./update-probe
diff -qr "$TRIAL_APP/Contents" "$scratch/expected.app/Contents"
codesign --verify --deep --strict "$TRIAL_APP"
echo "PASS exact signed candidate installed in place"
running() {
    ps -axo comm= | grep -Fx "$TRIAL_APP/Contents/MacOS/CodexSwitcher" >/dev/null
}
for i in {1..30}; do
    running && break
    sleep 1
done
running || { echo "Candidate did not relaunch"; exit 1; }
./vault-probe verify
running || { echo "Candidate exited after relaunch"; exit 1; }
echo "PASS automatic relaunch at the original installation path"
echo "$digest  candidate.dmg" | shasum -a 256 -c -
echo "digest=$digest" >> "$GITHUB_OUTPUT"
echo "baseline=$previous" >> "$GITHUB_OUTPUT"
echo "Verified $previous → v$CANDIDATE_VERSION with all four synthetic logins. DMG SHA-256 $digest" >> "$GITHUB_STEP_SUMMARY"
