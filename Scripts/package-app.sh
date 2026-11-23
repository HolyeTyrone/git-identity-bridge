#!/bin/bash
set -euo pipefail
task_root=$(cd "$(dirname "$0")/.." && pwd)
task_configuration="${1:-Release}"
"$task_root/Scripts/build-arm64.sh" "$task_configuration"
task_app="$task_root/build/DerivedData/Build/Products/$task_configuration/Git Identity Bridge.app"
mkdir -p "$task_root/dist"
for task_generated_app in "$task_root/dist/Git Identity Bridge.app" "$task_root/dist/GitIdentityBridge.app"; do
    if [ -d "$task_generated_app" ]; then rm -rf "$task_generated_app"; fi
done
/usr/bin/ditto "$task_app" "$task_root/dist/Git Identity Bridge.app"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$task_root/dist/Git Identity Bridge.app" "$task_root/dist/GitIdentityBridge-arm64.zip"
(cd "$task_root/dist" && /usr/bin/shasum -a 256 GitIdentityBridge-arm64.zip > SHA256SUMS.txt)
echo "$task_root/dist/Git Identity Bridge.app"
