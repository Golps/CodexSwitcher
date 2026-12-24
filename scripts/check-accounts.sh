#!/bin/bash
# Compile production account handling against an in-memory vault and mock app.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export CODEX_HOME="$scratch/home"
xcrun swiftc -parse-as-library -D ACCOUNT_TESTS -target arm64-apple-macos13.0 \
    -module-cache-path "$scratch/modules" -o "$scratch/check-accounts" \
    Sources/{AccountStore,AppModel,AuthFile,CodexConfig,CodexProcesses,Updater,Usage,WebSignIn}.swift \
    Tests/AccountRegression.swift
"$scratch/check-accounts"
