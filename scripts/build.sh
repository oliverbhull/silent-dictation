#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
bin="$(swift build -c release --show-bin-path)/SilentDictation"
app="$PWD/dist/Silent Dictation.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin" "$app/Contents/MacOS/SilentDictation"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Sources/SilentDictation/Resources/conomo_timing.py "$app/Contents/Resources/conomo_timing.py"

signing_identity="${SILENT_DICTATION_SIGNING_IDENTITY:-}"
if [[ -z "$signing_identity" ]]; then
    # macOS ties ad hoc privacy grants to the binary hash. A Developer ID
    # signature keeps the designated requirement stable across local rebuilds.
    developer_ids="$(security find-identity -v -p codesigning |
        awk '/"Developer ID Application:/ { print $2 }')"
    if [[ -n "$developer_ids" && "$developer_ids" != *$'\n'* ]]; then
        signing_identity="$developer_ids"
    else
        signing_identity="-"
    fi
fi
codesign --force --sign "$signing_identity" "$app"
printf '%s\n' "$app"
