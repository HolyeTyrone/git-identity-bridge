#!/bin/bash
set -euo pipefail
task_root=$(cd "$(dirname "$0")/.." && pwd)
task_configuration="${1:-Release}"
case "$task_configuration" in Debug|Release) ;; *) echo 'Usage: build-arm64.sh [Debug|Release]' >&2; exit 2 ;; esac
cd "$task_root"
python3 Scripts/generate-project.py
if [ ! -f App/Resources/AppIcon.icns ]; then /usr/bin/swift Scripts/make-icon.swift; fi
/usr/bin/xcodebuild -project GitIdentityBridge.xcodeproj -scheme GitIdentityBridge -configuration "$task_configuration" -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build
task_app="$task_root/build/DerivedData/Build/Products/$task_configuration/Git Identity Bridge.app"
for task_binary in "$task_app/Contents/MacOS/GitIdentityBridge" "$task_app/Contents/Helpers/GitBridgeSSH" "$task_app/Contents/Helpers/GitBridgeAskpass"; do
    task_arch=$(/usr/bin/lipo -archs "$task_binary")
    if [ "$task_arch" != "arm64" ]; then echo "Unexpected architecture: $task_binary ($task_arch)" >&2; exit 1; fi
    /usr/bin/xcrun vtool -show-build "$task_binary"
done
/usr/bin/codesign --verify --deep --strict "$task_app"
echo "$task_app"
