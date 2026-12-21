#!/bin/bash
#
# 独立构建并打包 TvboxRuntimePlugin.gnoixplugin（真机 arm64，iOS 17.0+）
#
# 用法：
#   ./scripts/build_plugin.sh                 # 正式构建并输出 dist/TvboxRuntimePlugin.gnoixplugin
#   ./scripts/build_plugin.sh --syntax-check  # 无需 libTVAppleRuntime.a，仅做真机 arm64 ObjC/Swift 编译校验
#
# 环境变量：
#   GNOIX_ROOT         Gnoix 主仓库路径（默认 ../GNOIX）
#   PLUGINKIT_DIR      直接指定包含 GnoixPluginKit.framework 的目录（可选）
#   APPLE_RUNTIME_DIR  指定 AppleRuntime/iphoneos 目录（默认 Vendor/AppleRuntime/iphoneos）
#   OUTPUT_ROOT        插件输出目录（默认 dist）
#

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

SYNTAX_CHECK=0
if [[ "${1:-}" == "--syntax-check" ]]; then
  SYNTAX_CHECK=1
  shift
fi

GNOIX_ROOT="${GNOIX_ROOT:-$ROOT_DIR/../GNOIX}"
APPLE_RUNTIME_DIR="${APPLE_RUNTIME_DIR:-$ROOT_DIR/Vendor/AppleRuntime/iphoneos}"
OUTPUT_ROOT="${OUTPUT_ROOT:-$ROOT_DIR/dist}"
BUILD_DIR="$ROOT_DIR/build/plugin-arm64"
TARGET="arm64-apple-ios17.0"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
PLIST_SRC="$ROOT_DIR/TvboxRuntimePlugin-Info.plist"

PLUGIN_ID="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginID" "$PLIST_SRC")"
PLUGIN_NAME="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginName" "$PLIST_SRC")"
PLUGIN_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST_SRC")"
PLUGIN_API="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginAPIVersion" "$PLIST_SRC")"
PLUGIN_ENTRY="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginEntryClass" "$PLIST_SRC")"
PLUGIN_MIN_IOS="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginMinIOSVersion" "$PLIST_SRC")"
PLUGIN_AUTHOR="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginAuthor" "$PLIST_SRC" 2>/dev/null || echo "")"
PLUGIN_DESC="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginDescription" "$PLIST_SRC" 2>/dev/null || echo "")"
PLUGIN_UPDATE_URL="$(/usr/libexec/PlistBuddy -c "Print :GnoixPluginUpdateURL" "$PLIST_SRC" 2>/dev/null || echo "")"

find_pluginkit_dir() {
  if [[ -n "${PLUGINKIT_DIR:-}" && -d "${PLUGINKIT_DIR}/GnoixPluginKit.framework" ]]; then
    echo "$PLUGINKIT_DIR"
    return 0
  fi
  for candidate in \
    "/tmp/Gnoix_DerivedData/Build/Products/Release-iphoneos" \
    "/tmp/Gnoix_Plugins_DerivedData/Build/Products/Release-iphoneos" \
    "/tmp/Gnoix_DerivedData/Build/Products/Debug-iphoneos" \
    "/tmp/Gnoix_Plugins_DerivedData/Build/Products/Debug-iphoneos"; do
    if [[ -d "${candidate}/GnoixPluginKit.framework" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

if ! RESOLVED_PLUGINKIT_DIR="$(find_pluginkit_dir)"; then
  if [[ -d "$GNOIX_ROOT/Gnoix.xcworkspace" ]]; then
    echo "🔨 未找到预编译 GnoixPluginKit.framework，正在从 ${GNOIX_ROOT} 构建..."
    xcodebuild build \
      -workspace "$GNOIX_ROOT/Gnoix.xcworkspace" \
      -scheme GnoixPluginKit \
      -configuration Release \
      -destination "generic/platform=iOS" \
      -derivedDataPath /tmp/Gnoix_DerivedData \
      CODE_SIGNING_ALLOWED=NO \
      CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY="" \
      -quiet
    RESOLVED_PLUGINKIT_DIR="/tmp/Gnoix_DerivedData/Build/Products/Release-iphoneos"
  else
    echo "❌ 找不到 GnoixPluginKit.framework，请设置 PLUGINKIT_DIR 或 GNOIX_ROOT" >&2
    exit 1
  fi
fi

if [[ ! -d "$RESOLVED_PLUGINKIT_DIR/GnoixPluginKit.framework" ]]; then
  echo "❌ 无效的 GnoixPluginKit.framework 目录：$RESOLVED_PLUGINKIT_DIR" >&2
  exit 1
fi
echo "🔗 使用 GnoixPluginKit：$RESOLVED_PLUGINKIT_DIR/GnoixPluginKit.framework"

if [[ "$SYNTAX_CHECK" -eq 0 && ! -f "$APPLE_RUNTIME_DIR/lib/libTVAppleRuntime.a" ]]; then
  echo "❌ 缺少 $APPLE_RUNTIME_DIR/lib/libTVAppleRuntime.a，请先运行 ./scripts/fetch_runtime.sh" >&2
  exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

OBJC_SRC="$ROOT_DIR/Sources/Native/TvboxAppleRuntime.m"
OBJC_OBJ="$BUILD_DIR/TvboxAppleRuntime.o"
SWIFT_SOURCES=()
while IFS= read -r file; do
  SWIFT_SOURCES+=("$file")
done < <(find "$ROOT_DIR/Sources" -name "*.swift" | sort)

if [[ ${#SWIFT_SOURCES[@]} -eq 0 ]]; then
  echo "❌ 未找到 Swift 源码" >&2
  exit 1
fi

if [[ "$SYNTAX_CHECK" -eq 1 ]]; then
  echo "🧪 [1/2] 编译 ObjC 原生桥接（TVBOX_RUNTIME_STUB_NATIVE=1，仅语法检查）..."
  xcrun --sdk iphoneos clang -target "$TARGET" -isysroot "$SDK_PATH" \
    -fobjc-arc -O2 -Wall -Wextra -Werror -Wno-unused-parameter -Wno-#warnings \
    -DTVBOX_RUNTIME_STUB_NATIVE=1 \
    -I "$ROOT_DIR/Sources/Native" \
    -c "$OBJC_SRC" -o "$OBJC_OBJ"

  echo "🧪 [2/2] 编译全部 Swift 源码（${#SWIFT_SOURCES[@]} 个文件，真机 arm64）..."
  xcrun --sdk iphoneos swiftc \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -O \
    -swift-version 5 \
    -parse-as-library \
    -whole-module-optimization \
    -emit-object \
    -module-name TvboxRuntimePlugin \
    -F "$RESOLVED_PLUGINKIT_DIR" \
    -import-objc-header "$ROOT_DIR/Sources/Native/TvboxAppleRuntime.h" \
    -o "$BUILD_DIR/TvboxRuntimePlugin-swift.o" \
    "${SWIFT_SOURCES[@]}"

  echo "✅ 语法与类型检查通过（arm64-apple-ios17.0，无错误）"
  exit 0
fi

echo "🔨 [1/4] 编译 ObjC 原生桥接..."
xcrun --sdk iphoneos clang -target "$TARGET" -isysroot "$SDK_PATH" \
  -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
  -I "$ROOT_DIR/Sources/Native" \
  -I "$APPLE_RUNTIME_DIR/include" \
  -c "$OBJC_SRC" -o "$OBJC_OBJ"

echo "🔨 [2/4] 编译全部 Swift 源码（${#SWIFT_SOURCES[@]} 个文件）..."
xcrun --sdk iphoneos swiftc \
  -target "$TARGET" \
  -sdk "$SDK_PATH" \
  -O \
  -swift-version 5 \
  -parse-as-library \
  -whole-module-optimization \
  -emit-object \
  -module-name TvboxRuntimePlugin \
  -F "$RESOLVED_PLUGINKIT_DIR" \
  -import-objc-header "$ROOT_DIR/Sources/Native/TvboxAppleRuntime.h" \
  -o "$BUILD_DIR/TvboxRuntimePlugin-swift.o" \
  "${SWIFT_SOURCES[@]}"

STAGE_DIR="$OUTPUT_ROOT/unpacked/TvboxRuntimePlugin"
FW_DIR="$STAGE_DIR/TvboxRuntimePlugin.framework"
rm -rf "$STAGE_DIR"
mkdir -p "$FW_DIR"

echo "🔧 [3/5] 准备插件用静态库（修复 Darwin RTLD_FIRST -> RTLD_LAZY，避免 dyld 仅搜索宿主主二进制）..."
PATCHED_RUNTIME_LIB="$BUILD_DIR/libTVAppleRuntime-plugin.a"
cp "$APPLE_RUNTIME_DIR/lib/libTVAppleRuntime.a" "$PATCHED_RUNTIME_LIB"
python3 - "$PATCHED_RUNTIME_LIB" <<'PY'
import os, struct, subprocess, sys, tempfile

archive = sys.argv[1]
targets = [
    (
        "os_posix.o",
        struct.pack("<4I", 0xD2800000, 0x52802001, 0xA8C17BFD, 0x14000000),
        struct.pack("<4I", 0xD2800000, 0x52800021, 0xA8C17BFD, 0x14000000),
    ),
    (
        "jni_util_md.o",
        struct.pack("<6I", 0xB4000080, 0xA9417BFD, 0xA8C24FF4, 0xD65F03C0, 0x52802001, 0x94000000),
        struct.pack("<6I", 0xB4000080, 0xA9417BFD, 0xA8C24FF4, 0xD65F03C0, 0x52800021, 0x94000000),
    ),
]

with tempfile.TemporaryDirectory() as td:
    for obj, old_bytes, new_bytes in targets:
        subprocess.check_call(["ar", "x", archive, obj], cwd=td)
        obj_path = os.path.join(td, obj)
        data = open(obj_path, "rb").read()
        old_count = data.count(old_bytes)
        new_count = data.count(new_bytes)
        if old_count == 1:
            patched = data.replace(old_bytes, new_bytes, 1)
            open(obj_path, "wb").write(patched)
            subprocess.check_call(["ar", "r", archive, obj], cwd=td)
            print(f"  ✅ 已修补 {obj}: RTLD_FIRST (0x100) -> RTLD_LAZY (0x1)")
        elif old_count == 0 and new_count == 1:
            print(f"  ℹ️  {obj} 已是 RTLD_LAZY (0x1)，跳过重复修补")
        else:
            sys.exit(f"❌ {obj} 指令匹配异常: old_count={old_count}, new_count={new_count}")
    subprocess.check_call(["ranlib", archive])
PY

echo "🔗 [4/5] 链接动态框架并保持导出符号..."
xcrun --sdk iphoneos clang++ \
  -target "$TARGET" \
  -isysroot "$SDK_PATH" \
  -dynamiclib \
  -install_name "@rpath/TvboxRuntimePlugin.framework/TvboxRuntimePlugin" \
  -Wl,-rpath,@loader_path/Frameworks \
  -Wl,-rpath,@executable_path/Frameworks \
  -Wl,-export_dynamic \
  -Wl,-force_load,"$PATCHED_RUNTIME_LIB" \
  "$OBJC_OBJ" \
  "$BUILD_DIR/TvboxRuntimePlugin-swift.o" \
  -F "$RESOLVED_PLUGINKIT_DIR" -framework GnoixPluginKit \
  -lz -liconv \
  -framework Foundation -framework UIKit -framework SwiftUI -framework Security -framework CoreGraphics \
  -o "$FW_DIR/TvboxRuntimePlugin"

# 拷贝 Info.plist 与运行时资源（严禁 strip 导出符号，否则 JNI/JNA dlsym 将无法定位静态符号）
cp "$PLIST_SRC" "$FW_DIR/Info.plist"
cp -R "$APPLE_RUNTIME_DIR/Resources/lib" "$FW_DIR/lib"
cp -R "$APPLE_RUNTIME_DIR/Resources/JavaHost" "$FW_DIR/JavaHost"
if [[ -f "$APPLE_RUNTIME_DIR/runtime-version" ]]; then
  cp "$APPLE_RUNTIME_DIR/runtime-version" "$FW_DIR/runtime-version"
fi

# 反汇编强制校验：确保动态插件进程句柄使用 RTLD_LAZY (0x1)，而非仅搜索宿主主二进制的 RTLD_FIRST (0x100)
echo "🔍 校验 process handle dlopen 标志（必须为 RTLD_LAZY）..."
HANDLE_DISASM="$(xcrun llvm-objdump -d --disassemble-symbols=__ZN2os26get_default_process_handleEv,_getProcessHandle "$FW_DIR/TvboxRuntimePlugin")"
echo "$HANDLE_DISASM"
if grep -q "#0x100" <<< "$HANDLE_DISASM"; then
  echo "❌ 检测到 RTLD_FIRST (#0x100) 残留，动态插件环境下 dlsym 将无法定位自身 JNI 符号！" >&2
  exit 1
fi
LAZY_COUNT="$(grep -c "mov\tw1, #0x1" <<< "$HANDLE_DISASM" || true)"
if [[ "$LAZY_COUNT" -lt 2 ]]; then
  echo "❌ 未确认两处 process handle 均已改为 RTLD_LAZY (mov w1, #0x1)，实际匹配数: ${LAZY_COUNT}" >&2
  exit 1
fi
echo "  ✅ 两处 dlopen(NULL, ...) 均已确认为 RTLD_LAZY (#0x1)"

# 校验关键导出符号
echo "🔍 校验关键导出符号..."
SYMBOLS_OUT="$(nm -gU "$FW_DIR/TvboxRuntimePlugin")"
MISSING=0
for sym in \
  _TVAppleRuntimeRequest \
  _TVAppleRuntimeTrimIfStarted \
  _TVAppleRuntimeIsStarted \
  _TVAppleRuntimeHasFailed \
  _TVAppleRuntimeHeapLimitMB \
  _TVAppleRuntimeCopyLastError \
  _TVAppleRuntimeCopyLogPath \
  _TVAppleRuntimeCopyJavaLogPath \
  _TVAppleRuntimeAppendLog \
  _JNI_CreateJavaVM \
  _JNI_OnLoad_java \
  _JNI_OnLoad_net \
  _JNI_OnLoad_nio \
  _JNI_OnLoad_zip \
  _JNI_OnLoad_jimage \
  _JNI_OnLoad_verify \
  _JNI_OnLoad_management \
  _JNI_OnLoad_jnidispatch \
  _JNI_OnLoad_unicorn \
  _JNI_OnLoad_disassembler \
  _TVJNA_OnLoad \
  _TVUnicorn_OnLoad \
  _ks_open \
  _cs_open; do
  if ! grep -q " ${sym}$" <<< "$SYMBOLS_OUT"; then
    echo "❌ 未在导出符号表中检测到 ${sym}" >&2
    MISSING=1
  fi
done
if [[ "$MISSING" -ne 0 ]]; then
  echo "❌ 关键导出符号缺失，终止打包以避免产出无法加载 JNI/JNA 的残缺插件" >&2
  exit 1
fi

echo "🔍 动态库依赖："
otool -L "$FW_DIR/TvboxRuntimePlugin"

# 生成 manifest.json
python3 - "$STAGE_DIR/manifest.json" \
  "$PLUGIN_ID" "$PLUGIN_NAME" "$PLUGIN_VER" "$PLUGIN_API" \
  "$PLUGIN_ENTRY" "$PLUGIN_MIN_IOS" "$PLUGIN_AUTHOR" "$PLUGIN_DESC" "$PLUGIN_UPDATE_URL" <<'PY'
import json, sys
out, pid, name, ver, api, entry, min_ios, author, desc, update_url = sys.argv[1:]
manifest = {
    "id": pid,
    "name": name,
    "version": ver,
    "apiVersion": int(api),
    "entryClass": entry,
    "binaryPath": "TvboxRuntimePlugin.framework/TvboxRuntimePlugin",
    "minIOSVersion": min_ios,
}
if author:
    manifest["author"] = author
if desc:
    manifest["details"] = desc
if update_url:
    manifest["updateURL"] = update_url
with open(out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

mkdir -p "$OUTPUT_ROOT"
OUT_PKG="$OUTPUT_ROOT/TvboxRuntimePlugin.gnoixplugin"
rm -f "$OUT_PKG"
echo "📦 [5/5] 打包 ${OUT_PKG} ..."
(cd "$STAGE_DIR" && zip -qry "$OUT_PKG" .)
ls -lh "$OUT_PKG"
echo "✅ 构建完成：${OUT_PKG}"
