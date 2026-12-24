#!/bin/bash
# 将下载的 nodejs-mobile iOS 切片与 NodeHost 整理到 Vendor/NodeMobile
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
SRC="${NODE_MOBILE_XCFRAMEWORK:-$ROOT_DIR/build/NodeMobile/NodeMobile.xcframework}"
SLICE="${NODE_MOBILE_SLICE:-ios-arm64}"
DEST="${NODE_RUNTIME_OUT:-$ROOT_DIR/Vendor/NodeMobile}"
FW="$SRC/$SLICE/NodeMobile.framework"
if [[ ! -f "$FW/NodeMobile" ]]; then
  echo "❌ 未找到 $FW/NodeMobile，请先运行 scripts/fetch_node_mobile.sh" >&2
  exit 1
fi
rm -rf "$DEST"
mkdir -p "$DEST"
rsync -a --exclude Headers --exclude Modules --exclude '*.swiftmodule' --exclude '_CodeSignature' "$FW/" "$DEST/NodeMobile.framework/"
if [[ -f "$ROOT_DIR/build/NodeMobile/LICENSE.node" ]]; then
  cp "$ROOT_DIR/build/NodeMobile/LICENSE.node" "$DEST/LICENSE.node"
fi
cat > "$DEST/runtime-version" <<'VER'
node-mobile-26.13.0-tvbox.2
VER
du -sh "$DEST"
