#!/bin/bash
#
# 拉取并校验 ApplePython-ios.tar.gz 到 Vendor/ApplePython/iphoneos
#
# 用法：
#   ./scripts/fetch_python_runtime.sh                         # 拉取最新包含 ApplePython-ios.tar.gz 的 Release
#   ./scripts/fetch_python_runtime.sh --tag python-v1.0.0     # 拉取指定 Release tag
#   ./scripts/fetch_python_runtime.sh --archive /path/to/ApplePython-ios.tar.gz
#

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

REPO="${GITHUB_REPO:-oilycn/Gnoix-TvboxRuntimePlugin}"
TAG=""
LOCAL_ARCHIVE=""
OUT_DIR="${APPLE_PYTHON_OUT:-$ROOT_DIR/Vendor/ApplePython}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="$2"; shift 2 ;;
    --archive) LOCAL_ARCHIVE="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    -h|--help) sed -n '1,10p' "$0"; exit 0 ;;
    *) echo "❌ 未知参数：$1" >&2; exit 2 ;;
  esac
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/apple-python-fetch.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
ARCHIVE_PATH="$TMP_DIR/ApplePython-ios.tar.gz"
SUM_PATH="$TMP_DIR/ApplePython-ios.tar.gz.sha256"

if [[ -n "$LOCAL_ARCHIVE" ]]; then
  cp "$LOCAL_ARCHIVE" "$ARCHIVE_PATH"
  if [[ -f "$(dirname "$LOCAL_ARCHIVE")/ApplePython-ios.tar.gz.sha256" ]]; then
    cp "$(dirname "$LOCAL_ARCHIVE")/ApplePython-ios.tar.gz.sha256" "$SUM_PATH"
  fi
else
  if [[ -z "$TAG" ]]; then
    echo "🔍 正在查询 ${REPO} 最新 Python Runtime Release..."
    TAG="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases?per_page=30" | python3 -c "
import json, sys
for r in json.load(sys.stdin):
    names = {a['name'] for a in r.get('assets', [])}
    if 'ApplePython-ios.tar.gz' in names:
        print(r['tag_name'])
        break
")"
    if [[ -z "$TAG" ]]; then
      echo "❌ 未在 ${REPO} 的 GitHub Releases 中找到 ApplePython-ios.tar.gz" >&2
      exit 1
    fi
  fi
  BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
  echo "⬇️  下载 ApplePython (${TAG})..."
  curl -fL --retry 3 -o "$ARCHIVE_PATH" "${BASE_URL}/ApplePython-ios.tar.gz"
  if ! curl -fsSL --retry 2 -o "$SUM_PATH" "${BASE_URL}/ApplePython-ios.tar.gz.sha256"; then
    echo "⚠️  未找到 SHA-256 校验文件，跳过远端哈希校验"
    rm -f "$SUM_PATH"
  fi
fi

if [[ -f "$SUM_PATH" ]]; then
  echo "🔐 校验 SHA-256..."
  EXPECTED="$(awk '{print $1}' "$SUM_PATH" | head -1)"
  ACTUAL="$(shasum -a 256 "$ARCHIVE_PATH" | awk '{print $1}')"
  if [[ "$EXPECTED" != "$ACTUAL" ]]; then
    echo "❌ SHA-256 不匹配：期望 $EXPECTED，实际 $ACTUAL" >&2
    exit 1
  fi
  echo "  ✅ $ACTUAL"
fi

rm -rf "$OUT_DIR/iphoneos"
mkdir -p "$OUT_DIR/iphoneos"
echo "📂 解压至 ${OUT_DIR}/iphoneos ..."
tar -xzf "$ARCHIVE_PATH" -C "$OUT_DIR/iphoneos"
if [[ ! -d "$OUT_DIR/iphoneos/Frameworks/Python.framework" || ! -f "$OUT_DIR/iphoneos/PythonHost/host.py" ]]; then
  echo "❌ 解压后缺少 Frameworks/Python.framework 或 PythonHost/host.py" >&2
  exit 1
fi
echo "✅ ApplePython 已就绪："
du -sh "$OUT_DIR/iphoneos"
if [[ -f "$OUT_DIR/iphoneos/runtime-version" ]]; then
  echo "   runtime-version: $(cat "$OUT_DIR/iphoneos/runtime-version")"
fi
