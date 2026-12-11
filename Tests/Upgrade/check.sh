#!/bin/bash
set -euo pipefail
[[ "$RUNNER_ENVIRONMENT" == github-hosted && "$RUNNER_OS" == macOS && "$(uname -m)" == arm64 ]]
repo="$PWD"
cd "$RUNNER_TEMP"
scratch="$(mktemp -d "$RUNNER_TEMP/switcher.XXXXXXXX")"
cd "$scratch"
scratch="$(pwd -P)"
export CODEX_HOME="$scratch/test-home"
export TRIAL_APP="$scratch/Applications/Codex Switcher.app"
mkdir "$CODEX_HOME" Applications old next
git -C "$repo" archive 197228499d1e57ffcd16f096a8af2de7fcfb6d02 Sources Resources/Info.plist | tar -xf - -C old
git -C "$repo" archive b203d72a41bf4c89d347aec11f1d763b962bb21c Sources Resources/Info.plist | tar -xf - -C next

check_image() {
    local version="$1" checksum="$2" image="$1.dmg" mount="$scratch/mount-$1"
    curl -fsSL --retry 2 "https://github.com/Golps/CodexSwitcher/releases/download/v$version/CodexSwitcher.dmg" -o "$image"
    echo "$checksum  $image" | shasum -a 256 -c -
    hdiutil verify "$image" >/dev/null
    hdiutil attach "$image" -nobrowse -readonly -noautoopen -mountpoint "$mount" >/dev/null
    local app="$mount/Codex Switcher.app"
    codesign --verify --strict --deep "$app"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == "$version" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == com.golps.codex-switcher ]]
    (cd "$scratch"; codesign -d --extract-certificates "$app"; mv codesign0 "leaf-$version")
    if [[ "$version" == "1.0.2" ]]; then
        ditto "$app" "$TRIAL_APP"
    else
        ditto "$app" "$scratch/expected.app"
    fi
    hdiutil detach "$mount" >/dev/null
    echo "PASS public v$version digest, disk image, identifier, version and code signature"
}
check_image 1.0.2 b30bbaf68abd0948289893143c17cbce6612f7fde2d078980edd5bc2feec8644
check_image 1.0.3 6cd85820511aec0cfdeda30a6e9979dd705f6d9018dcb732dc8a6dea3c839597
cmp leaf-1.0.2 leaf-1.0.3
echo "PASS same signing certificate in both public releases"

xcrun swiftc -parse-as-library -enable-testing -whole-module-optimization -emit-module -emit-object -module-name Previous old/Sources/{AccountStore,AuthFile}.swift -o Previous.o
xcrun swiftc -parse-as-library -enable-testing -whole-module-optimization -emit-module -emit-object -module-name Next next/Sources/{AccountStore,AuthFile,CodexConfig}.swift -o Next.o
xcrun swiftc -parse-as-library -I . Previous.o Next.o "$repo/Tests/Upgrade/VaultProbe.swift" -o vault-probe
codesign --force -s - ./vault-probe

# Use the exact old updater without the menu or any OpenAI networking.
xcrun swiftc -parse-as-library old/Sources/Updater.swift "$repo/Tests/Upgrade/UpdateProbe.swift" -o update-probe
mv update-probe "$TRIAL_APP/Contents/MacOS/CodexSwitcher"
codesign --force -s - "$TRIAL_APP"

# Isolate synthetic data in a fresh disposable keychain on the hosted VM.
kc="$scratch/fixture.keychain-db"
password="$(uuidgen)"
security create-keychain -p "$password" "$kc"
security unlock-keychain -p "$password" "$kc"
security list-keychains -d user -s "$kc"
security default-keychain -d user -s "$kc"
./vault-probe seed
"$TRIAL_APP/Contents/MacOS/CodexSwitcher"
diff -qr "$TRIAL_APP/Contents" "$scratch/expected.app/Contents"
codesign --verify --deep --strict "$TRIAL_APP"
echo "PASS app replaced in place with the exact signed v1.0.3 bundle"
for n in {1..30}; do
    if ps -axo comm= | grep -F -q "$TRIAL_APP/Contents/MacOS/CodexSwitcher"; then
        echo "PASS automatic relaunch at the original installation path"
        break
    fi
    sleep 1
done
./vault-probe verify
ps -axo comm= | grep -F "$TRIAL_APP/Contents/MacOS/CodexSwitcher" >/dev/null
echo "PASS replacement process still running"
