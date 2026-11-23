#!/bin/bash
set -euo pipefail
task_config=debug
if [ "${CONFIGURATION:-Debug}" = "Release" ]; then task_config=release; fi
task_source_root="${SRCROOT:?}"
task_package="$task_source_root/Packages/GitBridgeCore"
for task_product in GitBridgeSSH GitBridgeAskpass; do
    env -u SDKROOT -u SWIFT_EXEC -u SWIFT_DRIVER_SWIFT_FRONTEND_EXEC /usr/bin/swift build --package-path "$task_package" --configuration "$task_config" --arch arm64 --product "$task_product"
done
task_binary_path=$(env -u SDKROOT -u SWIFT_EXEC -u SWIFT_DRIVER_SWIFT_FRONTEND_EXEC /usr/bin/swift build --package-path "$task_package" --configuration "$task_config" --arch arm64 --show-bin-path)
task_destination="${TARGET_BUILD_DIR:?}/${CONTENTS_FOLDER_PATH:?}/Helpers"
mkdir -p "$task_destination"
for task_product in GitBridgeSSH GitBridgeAskpass; do
    install -m 755 "$task_binary_path/$task_product" "$task_destination/$task_product"
    /usr/bin/codesign --force --sign - --timestamp=none "$task_destination/$task_product"
done
