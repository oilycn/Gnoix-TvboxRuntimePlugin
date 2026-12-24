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
PYTHON_SRC="$ROOT_DIR/Sources/Native/ApplePython.c"
PYTHON_OBJ="$BUILD_DIR/ApplePython.o"
QUICKJS_DIR="${QUICKJS_DIR:-$ROOT_DIR/Vendor/QuickJS}"
QUICKJS_OBJS=()
if [[ -d "$QUICKJS_DIR" && -f "$QUICKJS_DIR/include/TVScript.h" ]]; then
  for src in quickjs.c libregexp.c libunicode.c dtoa.c TVScript.c; do
    QUICKJS_OBJS+=("$BUILD_DIR/quickjs/${src%.c}.o")
  done
fi
SWIFT_SOURCES=()
while IFS= read -r file; do
  SWIFT_SOURCES+=("$file")
done < <(find "$ROOT_DIR/Sources" -name "*.swift" -not -path "*/Worker/*" | sort)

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
  xcrun --sdk iphoneos clang -target "$TARGET" -isysroot "$SDK_PATH" \
    -O2 -Wall -Wextra -Werror -Wno-unused-parameter \
    -I "$ROOT_DIR/Sources/Native" \
    -c "$PYTHON_SRC" -o "$PYTHON_OBJ"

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
    -I "$QUICKJS_DIR/include" \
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
xcrun --sdk iphoneos clang -target "$TARGET" -isysroot "$SDK_PATH" \
  -O2 -Wall -Wextra -Wno-unused-parameter \
  -I "$ROOT_DIR/Sources/Native" \
  -c "$PYTHON_SRC" -o "$PYTHON_OBJ"

if [[ ${#QUICKJS_OBJS[@]} -gt 0 ]]; then
  echo "⚡ 编译 QuickJS-ng + TVScript ($(basename "$QUICKJS_DIR"))..."
  mkdir -p "$BUILD_DIR/quickjs"
  for src in quickjs.c libregexp.c libunicode.c dtoa.c TVScript.c; do
    obj="$BUILD_DIR/quickjs/${src%.c}.o"
    xcrun --sdk iphoneos clang -target "$TARGET" -isysroot "$SDK_PATH" \
      -O2 -D_GNU_SOURCE -DQUICKJS_NG_BUILD -DNDEBUG -fno-strict-aliasing \
      -Wno-unused-parameter -Wno-unused-function -Wno-unused-variable -Wno-sign-compare \
      -I "$QUICKJS_DIR" -I "$QUICKJS_DIR/include" \
      -c "$QUICKJS_DIR/$src" -o "$obj"
  done
fi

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
  -I "$QUICKJS_DIR/include" \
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
  "$PYTHON_OBJ" \
  "${QUICKJS_OBJS[@]}" \
  "$BUILD_DIR/TvboxRuntimePlugin-swift.o" \
  -F "$RESOLVED_PLUGINKIT_DIR" -framework GnoixPluginKit \
  -lz -liconv \
  -framework Foundation -framework UIKit -framework SwiftUI -framework Security -framework CoreGraphics \
  -o "$FW_DIR/TvboxRuntimePlugin"

# 拷贝 Info.plist 与运行时资源（严禁 strip 导出符号，否则 JNI/JNA dlsym 将无法定位静态符号）
cp "$PLIST_SRC" "$FW_DIR/Info.plist"
cp -R "$APPLE_RUNTIME_DIR/Resources/lib" "$FW_DIR/lib"
cp -R "$APPLE_RUNTIME_DIR/Resources/JavaHost" "$FW_DIR/JavaHost"
if [[ -f "$ROOT_DIR/Resources/JavaHost/slf4j-1.7-compat.jar" ]]; then
  cp "$ROOT_DIR/Resources/JavaHost/slf4j-1.7-compat.jar" "$FW_DIR/JavaHost/lib/slf4j-1.7-compat.jar"
fi
if [[ -f "$APPLE_RUNTIME_DIR/runtime-version" ]]; then
  cp "$APPLE_RUNTIME_DIR/runtime-version" "$FW_DIR/runtime-version"
fi

if [[ -d "$ROOT_DIR/Resources/ScriptAssets" ]]; then
  echo "⚡ 打包 QuickJS ScriptAssets（tvbox prelude + js/lib）..."
  mkdir -p "$FW_DIR/ScriptAssets"
  rsync -a "$ROOT_DIR/Resources/ScriptAssets/" "$FW_DIR/ScriptAssets/"
  if [[ -f "$ROOT_DIR/Vendor/QuickJS/LICENSE" ]]; then
    cp "$ROOT_DIR/Vendor/QuickJS/LICENSE" "$FW_DIR/ScriptAssets/LICENSE.quickjs"
  fi
fi

NODE_HOST_SRC="$ROOT_DIR/Runtime/NodeHost"
NODE_MOBILE_FRAMEWORK="${NODE_MOBILE_FRAMEWORK:-}"
if [[ -z "$NODE_MOBILE_FRAMEWORK" ]]; then
  if [[ -f "$ROOT_DIR/Vendor/NodeMobile/NodeMobile.framework/NodeMobile" ]]; then
    NODE_MOBILE_FRAMEWORK="$ROOT_DIR/Vendor/NodeMobile/NodeMobile.framework"
  elif [[ -f "$ROOT_DIR/build/NodeMobile/NodeMobile.xcframework/ios-arm64/NodeMobile.framework/NodeMobile" ]]; then
    NODE_MOBILE_FRAMEWORK="$ROOT_DIR/build/NodeMobile/NodeMobile.xcframework/ios-arm64/NodeMobile.framework"
  fi
fi
if [[ -f "$NODE_HOST_SRC/main.mjs" && -n "$NODE_MOBILE_FRAMEWORK" && -f "$NODE_MOBILE_FRAMEWORK/NodeMobile" ]]; then
  echo "🟢 打包 Node 运行时（NodeHost + NodeMobile.framework）..."
  mkdir -p "$FW_DIR/NodeHost" "$FW_DIR/Frameworks"
  rsync -a --exclude '__pycache__' "$NODE_HOST_SRC/" "$FW_DIR/NodeHost/"
  rsync -a --exclude Headers --exclude Modules --exclude '_CodeSignature' "$NODE_MOBILE_FRAMEWORK/" "$FW_DIR/Frameworks/NodeMobile.framework/"
  cp "$ROOT_DIR/Config/Python/PrivacyInfo.xcprivacy" "$FW_DIR/Frameworks/NodeMobile.framework/" 2>/dev/null || true
  if [[ -f "$ROOT_DIR/Vendor/NodeMobile/LICENSE.node" ]]; then
    cp "$ROOT_DIR/Vendor/NodeMobile/LICENSE.node" "$FW_DIR/NodeHost/LICENSE.node"
  elif [[ -f "$ROOT_DIR/build/NodeMobile/LICENSE.node" ]]; then
    cp "$ROOT_DIR/build/NodeMobile/LICENSE.node" "$FW_DIR/NodeHost/LICENSE.node"
  fi
  if [[ -f "$ROOT_DIR/Vendor/NodeMobile/runtime-version" ]]; then
    cp "$ROOT_DIR/Vendor/NodeMobile/runtime-version" "$FW_DIR/node-runtime-version"
  elif [[ -f "$ROOT_DIR/build/NodeMobile/VERSION" ]]; then
    cp "$ROOT_DIR/build/NodeMobile/VERSION" "$FW_DIR/node-runtime-version"
  else
    echo "node-mobile-26.13.0-tvbox.2" > "$FW_DIR/node-runtime-version"
  fi
else
  echo "ℹ️  未找到 NodeHost/NodeMobile 资源，本次构建不包含 Node（猫源）引擎"
fi

APPLE_PYTHON_DIR="${APPLE_PYTHON_DIR:-$ROOT_DIR/Vendor/ApplePython/iphoneos}"
if [[ -d "$APPLE_PYTHON_DIR/Frameworks" && -d "$APPLE_PYTHON_DIR/python" && -d "$APPLE_PYTHON_DIR/PythonHost" ]]; then
  echo "🐍 打包内嵌 Python 运行时（PythonHost + CPython 3.14 + module frameworks）..."
  mkdir -p "$FW_DIR/Frameworks"
  rsync -a --exclude '__pycache__' --exclude '*.pyc' "$APPLE_PYTHON_DIR/Frameworks/" "$FW_DIR/Frameworks/"
  rsync -a --exclude '__pycache__' --exclude '*.pyc' "$APPLE_PYTHON_DIR/python/" "$FW_DIR/python/"
  rsync -a --exclude '__pycache__' --exclude '*.pyc' "$APPLE_PYTHON_DIR/PythonHost/" "$FW_DIR/PythonHost/"
  if [[ -f "$APPLE_PYTHON_DIR/runtime-version" ]]; then
    cp "$APPLE_PYTHON_DIR/runtime-version" "$FW_DIR/python-runtime-version"
  fi
  if [[ -f "$APPLE_PYTHON_DIR/LICENSE.python" ]]; then
    cp "$APPLE_PYTHON_DIR/LICENSE.python" "$FW_DIR/LICENSE.python"
  elif [[ -f "$ROOT_DIR/Config/Python/LICENSE.python" ]]; then
    cp "$ROOT_DIR/Config/Python/LICENSE.python" "$FW_DIR/LICENSE.python"
  fi
else
  echo "ℹ️  未找到 ApplePython 运行时（$APPLE_PYTHON_DIR），本次构建仅包含 JVM/JAR 引擎"
fi

HOTSPOT_SRC="${HOTSPOT21_DIR:-$ROOT_DIR/Vendor/HotSpot21/iphoneos}"
if [[ -f "$HOTSPOT_SRC/lib/server/libjvm.dylib" ]]; then
  echo "🚀 [4.5/5] 打包独立 HotSpot 21 真 JIT Worker 与原生桥接库..."
  HOTSPOT_DST="$FW_DIR/HotSpot21"
  rm -rf "$HOTSPOT_DST"
  cp -R "$HOTSPOT_SRC" "$HOTSPOT_DST"

  # 修补 HotSpot libjvm.dylib 与 libjava.dylib 中的 RTLD_FIRST (0x100) -> RTLD_LAZY (0x1)
  python3 - "$HOTSPOT_DST/lib/server/libjvm.dylib" "$HOTSPOT_DST/lib/libjava.dylib" <<'PY'
import re, struct, subprocess, sys

def patch_symbol(dylib_path, sym_name):
    dis = subprocess.check_output(
        ["xcrun", "llvm-objdump", "-d", f"--disassemble-symbols={sym_name}", dylib_path],
        text=True,
    )
    # 找到 mov w1, #0x100 的虚拟地址
    vm_addr = None
    for line in dis.splitlines():
        if "mov\tw1, #0x100" in line or "mov w1, #0x100" in line:
            m = re.match(r"\s*([0-9a-fA-F]+):", line)
            if m:
                vm_addr = int(m.group(1), 16)
                break
    if vm_addr is None:
        if "mov\tw1, #0x1" in dis or "mov w1, #0x1" in dis:
            print(f"  ℹ️  {dylib_path} ({sym_name}) 已是 RTLD_LAZY")
            return
        sys.exit(f"❌ 未在 {dylib_path} ({sym_name}) 中找到 mov w1, #0x100")

    # 通过 otool -l 将 __TEXT 虚拟地址映射为文件偏移
    sections = subprocess.check_output(["otool", "-l", dylib_path], text=True)
    file_off = None
    in_text = False
    sec_addr = sec_off = sec_size = 0
    for line in sections.splitlines():
        s = line.strip()
        if s == "sectname __text":
            in_text = True
        elif in_text and s.startswith("addr "):
            sec_addr = int(s.split()[1], 16)
        elif in_text and s.startswith("size "):
            sec_size = int(s.split()[1], 16)
        elif in_text and s.startswith("offset "):
            sec_off = int(s.split()[1], 10)
            if sec_addr <= vm_addr < sec_addr + sec_size:
                file_off = sec_off + (vm_addr - sec_addr)
            break
    if file_off is None:
        sys.exit(f"❌ 无法计算 {dylib_path} ({sym_name}) 的文件偏移 (vm=0x{vm_addr:x})")

    data = bytearray(open(dylib_path, "rb").read())
    old_insn = struct.unpack_from("<I", data, file_off)[0]
    if old_insn != 0x52802001:
        sys.exit(f"❌ {dylib_path} ({sym_name}) 偏移 0x{file_off:x} 指令异常: 0x{old_insn:08x}")
    struct.pack_into("<I", data, file_off, 0x52800021)
    open(dylib_path, "wb").write(data)
    print(f"  ✅ 已修补 {dylib_path} ({sym_name}): RTLD_FIRST (0x100) -> RTLD_LAZY (0x1)")

patch_symbol(sys.argv[1], "__ZN2os26get_default_process_handleEv")
patch_symbol(sys.argv[2], "_getProcessHandle")
PY

  # 验证 HotSpot 两处均已确认为 RTLD_LAZY
  HS_JVM_DIS="$(xcrun llvm-objdump -d --disassemble-symbols=__ZN2os26get_default_process_handleEv "$HOTSPOT_DST/lib/server/libjvm.dylib")"
  HS_JAVA_DIS="$(xcrun llvm-objdump -d --disassemble-symbols=_getProcessHandle "$HOTSPOT_DST/lib/libjava.dylib")"
  if grep -q "#0x100" <<< "$HS_JVM_DIS$HS_JAVA_DIS"; then
    echo "❌ HotSpot21 dylib 仍残留 RTLD_FIRST (#0x100)！" >&2
    exit 1
  fi

  # 从 libTVAppleRuntime.a 精确抽取 Unicorn/Capstone/Keystone/JNA/libffi 链接为独立 dylib
  python3 - "$APPLE_RUNTIME_DIR/lib/libTVAppleRuntime.a" "$HOTSPOT_DST/libTvboxNativeBridges.dylib" "$SDK_PATH" "$TARGET" <<'PY'
import os, subprocess, sys, tempfile

lib, out_dylib, sdk, target = sys.argv[1:]
with tempfile.TemporaryDirectory() as td:
    members = []
    with open(lib, "rb") as f:
        assert f.read(8) == b"!<arch>\n"
        idx = 0
        while True:
            hdr = f.read(60)
            if len(hdr) < 60: break
            name = hdr[:16].decode("ascii").strip()
            size = int(hdr[48:58].decode("ascii").strip())
            data = f.read(size)
            if size % 2 == 1: f.read(1)
            if name.startswith("#1/"):
                nlen = int(name[3:])
                real_name = data[:nlen].rstrip(b"\x00").decode("ascii", errors="replace")
                payload = data[nlen:]
            else:
                real_name = name.rstrip("/")
                payload = data
            if real_name.endswith(".o"):
                p = os.path.join(td, f"{idx:04d}_{real_name}")
                with open(p, "wb") as of:
                    of.write(payload)
                members.append((idx, real_name, p))
                idx += 1

    out = subprocess.check_output(["nm", "-P", *[m[2] for m in members]], text=True, errors="replace")
    path_to_idx = {m[2]: m[0] for m in members}
    idx_to_path = {m[0]: m[2] for m in members}
    defs, undefs = {}, {}
    cur = -1
    for line in out.splitlines():
        if line.endswith(":"):
            cur = path_to_idx.get(line[:-1], -1)
            continue
        if cur < 0: continue
        parts = line.split()
        if len(parts) >= 2:
            sym, typ = parts[0], parts[1]
            if typ == "U":
                undefs.setdefault(cur, set()).add(sym)
            elif typ in ("T", "D", "S", "B", "C", "R"):
                defs.setdefault(sym, set()).add(cur)

    seeds = set()
    seed_prefixes = (
        "_JNI_OnLoad_unicorn", "_JNI_OnLoad_disassembler", "_JNI_OnLoad_jnidispatch",
        "_TVJNA_OnLoad", "_TVUnicorn_OnLoad",
        "_Java_capstone_", "_Java_com_github_unidbg_", "_Java_com_sun_jna_",
        "_uc_", "_cs_", "_ks_", "_ffi_",
    )
    for sym, idxs in defs.items():
        if sym.startswith(seed_prefixes):
            seeds.update(idxs)

    jdk_objs = set()
    for sym, idxs in defs.items():
        if sym == "_JNI_CreateJavaVM" or sym.startswith(("_JVM_", "_JIO_", "_Java_java_", "_Java_sun_", "_Java_jdk_")):
            jdk_objs.update(idxs)

    needed = set(seeds) - jdk_objs
    queue = list(needed)
    while queue:
        o = queue.pop()
        for u in undefs.get(o, ()):
            for prov in defs.get(u, ()):
                if prov not in needed and prov not in jdk_objs:
                    needed.add(prov)
                    queue.append(prov)

    needed_files = [idx_to_path[i] for i in sorted(needed)]
    cmd = [
        "xcrun", "--sdk", "iphoneos", "clang++",
        "-target", target,
        "-isysroot", sdk,
        "-dynamiclib",
        "-install_name", "@rpath/libTvboxNativeBridges.dylib",
        "-Wl,-export_dynamic",
        "-o", out_dylib,
        *needed_files,
        "-lz", "-liconv",
        "-framework", "Foundation",
    ]
    subprocess.check_call(cmd)
    syms = subprocess.check_output(["nm", "-gU", out_dylib], text=True)
    if " _JNI_CreateJavaVM\n" in syms:
        sys.exit("❌ libTvboxNativeBridges.dylib 不应包含 _JNI_CreateJavaVM！")
    for req in ("_JNI_OnLoad_unicorn", "_JNI_OnLoad_disassembler", "_JNI_OnLoad_jnidispatch", "_ks_open", "_cs_open"):
        if f" {req}\n" not in syms:
            sys.exit(f"❌ libTvboxNativeBridges.dylib 缺少关键符号 {req}")
    print(f"  ✅ 已生成 libTvboxNativeBridges.dylib ({len(needed)} objs, {os.path.getsize(out_dylib)/(1024*1024):.2f} MB)")
PY

  # 编译独立 HotSpot 21 Worker 动态库（零 GnoixPluginKit / 零 Zero 依赖）
  WORKER_BUILD_DIR="$ROOT_DIR/build/worker-arm64"
  rm -rf "$WORKER_BUILD_DIR"
  mkdir -p "$WORKER_BUILD_DIR"

  xcrun --sdk iphoneos clang -target "$TARGET" -isysroot "$SDK_PATH" \
    -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
    -I "$ROOT_DIR/Sources/Native" \
    -I "$APPLE_RUNTIME_DIR/include" \
    -c "$ROOT_DIR/Sources/Worker/TvboxJITRuntime.m" \
    -o "$WORKER_BUILD_DIR/TvboxJITRuntime.o"

  xcrun --sdk iphoneos swiftc \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -O \
    -swift-version 5 \
    -parse-as-library \
    -whole-module-optimization \
    -emit-object \
    -module-name TvboxJITWorker \
    -I "$QUICKJS_DIR/include" \
    -import-objc-header "$ROOT_DIR/Sources/Native/TvboxAppleRuntime.h" \
    -o "$WORKER_BUILD_DIR/TvboxJITWorker-swift.o" \
    "$ROOT_DIR/Sources/Runtime/TvboxEmbeddedHost.swift" \
    "$ROOT_DIR/Sources/Runtime/TvboxPythonHost.swift" \
    "$ROOT_DIR/Sources/Runtime/TvboxNodeHost.swift" \
    "$ROOT_DIR/Sources/Runtime/TvboxScriptShims.swift" \
    "$ROOT_DIR/Sources/Runtime/TvboxScriptCrypto.swift" \
    "$ROOT_DIR/Sources/Runtime/TvboxScriptRuntime.swift" \
    "$ROOT_DIR/Sources/Runtime/TvboxScriptHost.swift" \
    "$ROOT_DIR/Sources/Server/TvboxLoopbackHTTPServer.swift" \
    "$ROOT_DIR/Sources/Worker/TvboxJITWorkerMain.swift"

  xcrun --sdk iphoneos clang++ \
    -target "$TARGET" \
    -isysroot "$SDK_PATH" \
    -dynamiclib \
    -install_name "@rpath/libTvboxJITWorker.dylib" \
    -Wl,-export_dynamic \
    "$WORKER_BUILD_DIR/TvboxJITRuntime.o" \
    "$PYTHON_OBJ" \
    "${QUICKJS_OBJS[@]}" \
    "$WORKER_BUILD_DIR/TvboxJITWorker-swift.o" \
    -framework Foundation -framework Security -framework CoreFoundation \
    -o "$HOTSPOT_DST/libTvboxJITWorker.dylib"

  WORKER_SYMS="$(nm -gU "$HOTSPOT_DST/libTvboxJITWorker.dylib")"
  if ! grep -q " _GnoixHeadlessWorkerMain$" <<< "$WORKER_SYMS"; then
    echo "❌ libTvboxJITWorker.dylib 缺少 _GnoixHeadlessWorkerMain 入口符号！" >&2
    exit 1
  fi
  if ! grep -q " _GnoixTvboxHotSpotDumpCDSMain$" <<< "$WORKER_SYMS"; then
    echo "❌ libTvboxJITWorker.dylib 缺少 _GnoixTvboxHotSpotDumpCDSMain 入口符号！" >&2
    exit 1
  fi
  echo "  ✅ 已生成 HotSpot21/libTvboxJITWorker.dylib"
else
  echo "ℹ️  未找到 $HOTSPOT_SRC/lib/server/libjvm.dylib，跳过 HotSpot 21 Worker 打包（仅输出 Zero 免 JIT 模式）"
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
  _TVPythonRequest \
  _TVAppleRuntimeTrimIfStarted \
  _TVAppleRuntimeIsStarted \
  _TVAppleRuntimeHasFailed \
  _TVAppleRuntimeHeapLimitMB \
  _TVAppleRuntimeCopyLastError \
  _TVAppleRuntimeCopyLogPath \
  _TVAppleRuntimeCopyJavaLogPath \
  _TVAppleRuntimeAppendLog \
  _TVAppleRuntimeIsCDSActive \
  _TVAppleRuntimeDumpCDS \
  _GnoixTvboxZeroDumpCDSMain \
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
