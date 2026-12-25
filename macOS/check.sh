#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work=${ARCA_WORK:-"$PWD/../../.work/mac"}
mkdir -p "$work/cache14"
work=$(cd "$work" && pwd -P)
swiftc -j 3 -module-cache-path "$work/cache14" -target arm64-apple-macos14 -parse-as-library Sources/{Types,SSH,Store,Recovery,StorageModel,LocalArchive,BackupDownload,Mirror,Notifications}.swift Tests/Checks.swift -o "$work/checks"
"$work/checks" "$1" "$work"
swiftc -j 3 -module-cache-path "$work/cache14" -target arm64-apple-macos14 -parse-as-library Sources/{Types,SSH,Store,Recovery,StorageModel,LocalArchive,BackupDownload,Mirror,Notifications}.swift Tests/Interruption.swift -o "$work/interruptions"
"$work/interruptions" "$work"
swiftc -j 3 -module-cache-path "$work/cache14" -target arm64-apple-macos14 -parse-as-library Sources/{Types,SSH,Store,Recovery,StorageModel,LocalArchive,BackupDownload,Mirror,Notifications}.swift Tests/Storage.swift -o "$work/storage-tests"
"$work/storage-tests" "$1" "$work"
swiftc -j 3 -module-cache-path "$work/cache14" -target arm64-apple-macos14 -parse-as-library Sources/{Types,SSH,Store,Recovery,StorageModel,LocalArchive,BackupDownload,Mirror,Notifications}.swift Tests/Protection.swift -o "$work/protection-tests"
"$work/protection-tests" "$work"
swiftc -j 3 -module-cache-path "$work/cache14" -target arm64-apple-macos14 -parse-as-library Sources/{Types,SSH,Store,Recovery,StorageModel,LocalArchive,BackupDownload,Mirror,Notifications}.swift Tests/DownloadChecks.swift -o "$work/download-tests"
"$work/download-tests" "$work"
