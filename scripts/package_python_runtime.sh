#!/bin/bash
# 打包 build/ApplePython/iphoneos 为可被 build_plugin.sh / CI 使用的 ApplePython-ios.tar.gz
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

SRC="${APPLE_PYTHON_BUILD_DIR:-$ROOT_DIR/build/ApplePython/iphoneos}"
OUT_DIR="${OUTPUT_ROOT:-$ROOT_DIR/dist}"
mkdir -p "$OUT_DIR"

if [[ ! -d "$SRC/Frameworks/Python.framework" || ! -d "$SRC/python" || ! -d "$SRC/PythonHost" ]]; then
  echo "❌ 未找到 ApplePython 构建产物：$SRC" >&2
  exit 1
fi

# 版本标识（用于插件内 python-runtime-version）
if [[ ! -f "$SRC/runtime-version" ]]; then
  echo "python-3.14-b13-1" > "$SRC/runtime-version"
fi

# 附带 CPython / Python-Apple-support 许可文件（若上游归档提供）
for candidate in \
  "$ROOT_DIR/Config/Python/LICENSE.python" \
  "$ROOT_DIR/build/apple-python/iOS-3.14-b13/LICENSE" \
  "$ROOT_DIR/build/apple-python/iOS-3.14-b13/Python.xcframework/LICENSE" \
  "$ROOT_DIR/build/apple-python/iOS-3.14-b13/Python.xcframework/ios-arm64/Python.framework/LICENSE"; do
  if [[ -f "$candidate" ]]; then
    cp "$candidate" "$SRC/LICENSE.python"
    break
  fi
done

TAR="$OUT_DIR/ApplePython-ios.tar.gz"
rm -f "$TAR"
echo "📦 打包 ApplePython 运行时：$TAR"
tar --exclude='__pycache__' --exclude='*.pyc' -czf "$TAR" -C "$SRC" .
shasum -a 256 "$TAR" > "$OUT_DIR/ApplePython-ios.tar.gz.sha256"
ls -lh "$TAR"
cat "$OUT_DIR/ApplePython-ios.tar.gz.sha256"
