#!/usr/bin/env bash
# CaySource 纯逻辑自测（需要 Swift 5.10 工具链；Linux 可用，不依赖 UIKit/JavaScriptCore）。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SRC="$ROOT/ios/PanghuReader/CaySource"
SWIFTC="${SWIFTC:-/opt/swift/usr/bin/swiftc}"
"$SWIFTC" -O -o /tmp/cay-selftest \
  "$HERE/LiteStub.swift" \
  "$SRC/CayJSON.swift" "$SRC/CayJSONPath.swift" "$SRC/CaySourceModels.swift" \
  "$SRC/CayHTML.swift" "$SRC/CayRule.swift" "$SRC/CayTemplate.swift" \
  "$SRC/UI/CayCommentPager.swift" \
  "$HERE/main.swift"
exec /tmp/cay-selftest "$HERE/fixtures/comments-demo.cay"
