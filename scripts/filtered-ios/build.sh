#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
out=${1:?Supply an output directory}
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
[[ $(uname -m) == arm64 ]] || { echo "Requires an Apple silicon Mac" >&2; exit 1; }
xcodebuild -version
bash ./bootstrap.sh firefox
args=(-project firefox-ios/Client.xcodeproj -scheme Firefox -configuration Firefox -destination 'generic/platform=iOS' -archivePath "$work/Fennec.xcarchive" -derivedDataPath "$work/DerivedData" -skipMacroValidation)
if [[ -n ${EXPORT_OPTIONS_PLIST:-} ]]; then
    xcodebuild archive "${args[@]}" "${@:2}"
    xcodebuild -exportArchive -archivePath "$work/Fennec.xcarchive" -exportPath "$out" -exportOptionsPlist "$EXPORT_OPTIONS_PLIST"
else
    xcodebuild archive "${args[@]}" CODE_SIGNING_ALLOWED=NO
    mkdir "$work/Payload"
    apps=("$work/Fennec.xcarchive/Products/Applications/"*.app)
    [[ ${#apps[@]} == 1 && -d ${apps[0]} ]]
    ditto "${apps[0]}" "$work/Payload/$(basename "${apps[0]}")"
    ditto -c -k --keepParent "$work/Payload" "$out/Fennec-unsigned.ipa"
    unzip -tq "$out/Fennec-unsigned.ipa"
fi
