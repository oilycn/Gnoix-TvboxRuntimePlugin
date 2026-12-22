#!/bin/bash
#
# 拉取并校验 AppleRuntime-ios.tar.gz 到 Vendor/AppleRuntime/iphoneos
#
# 用法：
#   ./scripts/fetch_runtime.sh                         # 拉取最新包含 AppleRuntime-ios.tar.gz 的 GitHub Release
#   ./scripts/fetch_runtime.sh --tag runtime-v1.0.0    # 拉取指定 Release tag
#   ./scripts/fetch_runtime.sh --archive /path/to/AppleRuntime-ios.tar.gz [--sums /path/to/SHA256SUMS]
#

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

REPO="${GITHUB_REPO:-oilycn/Gnoix-TvboxRuntimePlugin}"
TAG=""
LOCAL_ARCHIVE=""
LOCAL_SUMS=""
OUT_DIR="${APPLE_RUNTIME_OUT:-$ROOT_DIR/Vendor/AppleRuntime}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      TAG="$2"
      shift 2
      ;;
    --archive)
      LOCAL_ARCHIVE="$2"
      shift 2
      ;;
    --sums)
      LOCAL_SUMS="$2"
      shift 2
      ;;
    --repo)
      REPO="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '1,12p' "$0"
      exit 0
      ;;
    *)
      echo "❌ 未知参数：$1" >&2
      exit 2
      ;;
  esac
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tvbox-runtime-fetch.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

ARCHIVE_PATH="$TMP_DIR/AppleRuntime-ios.tar.gz"
SUMS_PATH="$TMP_DIR/SHA256SUMS"

if [[ -n "$LOCAL_ARCHIVE" ]]; then
  echo "📦 使用本地归档：$LOCAL_ARCHIVE"
  cp "$LOCAL_ARCHIVE" "$ARCHIVE_PATH"
  if [[ -n "$LOCAL_SUMS" ]]; then
    cp "$LOCAL_SUMS" "$SUMS_PATH"
  elif [[ -f "$(dirname "$LOCAL_ARCHIVE")/SHA256SUMS" ]]; then
    cp "$(dirname "$LOCAL_ARCHIVE")/SHA256SUMS" "$SUMS_PATH"
  fi
else
  if [[ -z "$TAG" ]]; then
    echo "🔍 正在查询 ${REPO} 最新 runtime Release..."
    TAG="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases?per_page=20" | python3 -c "
import json, sys
for r in json.load(sys.stdin):
    names = {a['name'] for a in r.get('assets', [])}
    if 'AppleRuntime-ios.tar.gz' in names:
        print(r['tag_name'])
        break
")"
    if [[ -z "$TAG" ]]; then
      echo "❌ 未在 ${REPO} 的 GitHub Releases 中找到 AppleRuntime-ios.tar.gz" >&2
      exit 1
    fi
  fi
  BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
  echo "⬇️  下载 AppleRuntime (${TAG})..."
  curl -fL --retry 3 -o "$ARCHIVE_PATH" "${BASE_URL}/AppleRuntime-ios.tar.gz"
  if ! curl -fsSL --retry 2 -o "$SUMS_PATH" "${BASE_URL}/SHA256SUMS"; then
    echo "⚠️  未找到 SHA256SUMS，跳过远端哈希校验"
    rm -f "$SUMS_PATH"
  fi
fi

if [[ -f "$SUMS_PATH" ]]; then
  echo "🔐 校验 SHA-256..."
  (cd "$TMP_DIR" && grep 'AppleRuntime-ios.tar.gz' SHA256SUMS | shasum -a 256 -c -)
fi

rm -rf "$OUT_DIR/iphoneos"
mkdir -p "$OUT_DIR"
echo "📂 解压至 ${OUT_DIR}/iphoneos ..."
tar -xzf "$ARCHIVE_PATH" -C "$OUT_DIR"

if [[ ! -f "$OUT_DIR/iphoneos/lib/libTVAppleRuntime.a" ]]; then
  echo "❌ 解压后未找到 ${OUT_DIR}/iphoneos/lib/libTVAppleRuntime.a" >&2
  exit 1
fi

echo "✅ AppleRuntime 已就绪："
du -sh "$OUT_DIR/iphoneos"
if [[ -f "$OUT_DIR/iphoneos/runtime-version" ]]; then
  echo "   runtime-version: $(cat "$OUT_DIR/iphoneos/runtime-version")"
fi

# 可选拉取并精简 iOS arm64 OpenJDK 21 HotSpot（供 LiveProcess 真 JIT Worker 使用）
if [[ "${FETCH_HOTSPOT21:-1}" == "1" ]]; then
  HS_OUT="$ROOT_DIR/Vendor/HotSpot21/iphoneos"
  if [[ ! -f "$HS_OUT/lib/server/libjvm.dylib" ]]; then
    HS_URL="${HOTSPOT21_URL:-https://assets.angelauramc.dev/openjdk/ios-arm64/jre21-ios-aarch64.zip}"
    echo "⬇️  下载 OpenJDK 21 HotSpot (iOS arm64)..."
    curl -fL --retry 3 -o "$TMP_DIR/jre21-ios-aarch64.zip" "$HS_URL"
    unzip -o -q "$TMP_DIR/jre21-ios-aarch64.zip" -d "$TMP_DIR/hs_zip"
    mkdir -p "$TMP_DIR/hs_unpacked"
    tar -xf "$TMP_DIR/hs_zip"/jre21-*.tar.xz -C "$TMP_DIR/hs_unpacked"
    rm -rf "$HS_OUT"
    mkdir -p "$HS_OUT/lib/server" "$HS_OUT/lib/security" "$HS_OUT/conf"
    cp "$TMP_DIR/hs_unpacked/release" "$HS_OUT/"
    cp -R "$TMP_DIR/hs_unpacked/conf/" "$HS_OUT/conf/"
    cp -R "$TMP_DIR/hs_unpacked/lib/security/" "$HS_OUT/lib/security/"
    cp "$TMP_DIR/hs_unpacked/lib/server/libjvm.dylib" "$HS_OUT/lib/server/"
    for d in libjli.dylib libjava.dylib libjimage.dylib libverify.dylib libzip.dylib libnet.dylib libnio.dylib libextnet.dylib libprefs.dylib libsyslookup.dylib libmanagement.dylib libmanagement_ext.dylib libmanagement_agent.dylib libjaas.dylib libj2gss.dylib libj2pkcs11.dylib librmi.dylib; do
      cp "$TMP_DIR/hs_unpacked/lib/$d" "$HS_OUT/lib/"
    done
    cp "$TMP_DIR/hs_unpacked/lib/modules" "$HS_OUT/lib/"
    cp "$TMP_DIR/hs_unpacked/lib/tzdb.dat" "$HS_OUT/lib/"
    cp "$TMP_DIR/hs_unpacked/lib/jvm.cfg" "$HS_OUT/lib/"
    cp "$TMP_DIR/hs_unpacked/lib/classlist" "$HS_OUT/lib/"
    echo "✅ HotSpot 21 已就绪："
    du -sh "$HS_OUT"
  else
    echo "ℹ️  HotSpot 21 已存在：$HS_OUT"
  fi
fi
