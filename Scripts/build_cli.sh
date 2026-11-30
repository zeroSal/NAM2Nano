#!/usr/bin/env bash
# Build build/BringToNano.app with the macOS Command Line Tools only (no Xcode, no XcodeGen).
#   Scripts/build_cli.sh            # incremental release build
#   CLEAN=1 Scripts/build_cli.sh    # rebuild everything
# Requires Scripts/bootstrap.sh to have fetched NeuralAmpModelerCore + Eigen.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/BringToNano"
CORE="$SRC/Core/NAM/ThirdParty/NeuralAmpModelerCore"
OUT="${OUT:-$ROOT/build}"
OBJ="$OUT/obj"
APP="$OUT/BringToNano.app"
# Version from version.json (written by release.sh); the build number is the commit count.
VERSION="${VERSION:-$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$ROOT/version.json")}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
ARCH="$(uname -m)"
TARGET="$ARCH-apple-macos14.0"
# SwiftUI in the macOS 27 SDK implements @State & co. as macros whose plugin ships only with Xcode:
# prefer the newest 26.x SDK of the Command Line Tools (override with SDK=/path/to/sdk).
if [ -z "${SDK:-}" ]; then
  SDK="$(find /Library/Developer/CommandLineTools/SDKs -maxdepth 1 -name 'MacOSX26*.sdk' 2>/dev/null | sort -V | tail -1)"
  [ -n "$SDK" ] || SDK="$(xcrun --show-sdk-path)"
fi
echo "SDK: $SDK"
JOBS="$(sysctl -n hw.ncpu)"

[ -d "$CORE/NAM" ] || { echo "NeuralAmpModelerCore missing: run Scripts/bootstrap.sh first" >&2; exit 1; }
[ "${CLEAN:-0}" = 1 ] && rm -rf "$OBJ"
mkdir -p "$OBJ"

CXXFLAGS=(-std=c++20 -O3 -target "$TARGET" -isysroot "$SDK" -DNAM_SAMPLE_FLOAT=1 -DNAM_ENABLE_A2_FAST=1
          -I"$SRC/Core/NAM/Engine" -I"$CORE/NAM" -I"$CORE/Dependencies/eigen" -I"$CORE/Dependencies/nlohmann"
          -Wno-shorten-64-to-32 -Wno-comma)

# ---- C++ / Objective-C++ (incremental, parallel) ----------------------------------------
CXX_SOURCES=("$CORE"/NAM/*.cpp "$CORE"/NAM/wavenet/*.cpp "$SRC/Core/NAM/Engine/NAMEngine.cpp" "$SRC/Core/Capture/Link/CaptureLink.cpp")
compile_one() {
  local src="$1" obj="$2"; shift 2
  if [ ! -f "$obj" ] || [ "$src" -nt "$obj" ]; then
    echo "  c++ $(basename "$src")"
    xcrun clang++ "$@" -c "$src" -o "$obj"
  fi
}
export -f compile_one
OBJS=()
pids=()
i=0
for src in "${CXX_SOURCES[@]}"; do
  obj="$OBJ/$(echo "${src#"$ROOT"/}" | tr '/' '_' ).o"
  OBJS+=("$obj")
  compile_one "$src" "$obj" "${CXXFLAGS[@]}" &
  pids+=($!)
  i=$((i + 1))
  if [ $((i % JOBS)) -eq 0 ]; then for p in "${pids[@]}"; do wait "$p"; done; pids=(); fi
done
# bash 3.2 with set -u rejects an empty array: pids is empty when JOBS divides the source count.
for p in ${pids[@]+"${pids[@]}"}; do wait "$p"; done

BRIDGE_OBJ="$OBJ/NAMProcessorBridge.o"
compile_one "$SRC/Core/NAM/NAMProcessorBridge.mm" "$BRIDGE_OBJ" "${CXXFLAGS[@]}" -fobjc-arc -I"$SRC/Core/NAM"
# The bridge also depends on the engine header.
[ "$SRC/Core/NAM/Engine/NAMEngine.hpp" -nt "$BRIDGE_OBJ" ] && xcrun clang++ "${CXXFLAGS[@]}" -fobjc-arc -c "$SRC/Core/NAM/NAMProcessorBridge.mm" -o "$BRIDGE_OBJ"
OBJS+=("$BRIDGE_OBJ")
LISTEN_OBJ="$OBJ/LiveMonitor.o"
compile_one "$SRC/Core/Listen/LiveMonitor.mm" "$LISTEN_OBJ" "${CXXFLAGS[@]}" -fobjc-arc
[ "$SRC/Core/NAM/Engine/NAMEngine.hpp" -nt "$LISTEN_OBJ" ] && xcrun clang++ "${CXXFLAGS[@]}" -fobjc-arc -c "$SRC/Core/Listen/LiveMonitor.mm" -o "$LISTEN_OBJ"
OBJS+=("$LISTEN_OBJ")

# ---- Swift --------------------------------------------------------------------------------
# #Preview needs Xcode's PreviewsMacros plugin: strip those blocks into a temporary copy.
SWIFT_TMP="$OUT/swift-src"
rm -rf "$SWIFT_TMP"
mkdir -p "$SWIFT_TMP"
SWIFT_FILES=()
while IFS= read -r f; do
  rel="${f#"$SRC"/}"
  dst="$SWIFT_TMP/$(echo "$rel" | tr '/' '_')"
  python3 - "$f" "$dst" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src).read()
out, i = [], 0
while True:
    j = text.find("#Preview", i)
    if j < 0:
        out.append(text[i:]); break
    out.append(text[i:j])
    k = text.find("{", j)
    depth, p = 0, k
    while p < len(text):
        if text[p] == "{": depth += 1
        elif text[p] == "}":
            depth -= 1
            if depth == 0: break
        p += 1
    i = p + 1
open(dst, "w").write("".join(out))
PY
  SWIFT_FILES+=("$dst")
done < <(find "$SRC" -name '*.swift' -not -path '*/ThirdParty/*' | sort)

echo "  swiftc (${#SWIFT_FILES[@]} files)"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -O -target "$TARGET" -sdk "$SDK" -swift-version 5 -parse-as-library \
  -module-name BringToNano -module-cache-path "$OUT/ModuleCache" \
  -import-objc-header "$SRC/BringToNano-Bridging-Header.h" -I"$SRC" \
  "${SWIFT_FILES[@]}" "${OBJS[@]}" -lc++ -framework CoreAudioKit -framework Accelerate \
  -o "$APP/Contents/MacOS/BringToNano"

# ---- Bundle -------------------------------------------------------------------------------
# shellcheck disable=SC2016  # $(…) are Info.plist placeholders, not shell expansions
sed -e 's/$(EXECUTABLE_NAME)/BringToNano/' -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/it.zeroSal.BringToNano/' \
    -e 's/$(PRODUCT_NAME)/BringToNano/' -e "s/\$(MARKETING_VERSION)/$VERSION/" -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUMBER/" \
    -e 's/$(MACOSX_DEPLOYMENT_TARGET)/14.0/' "$SRC/Resources/Info.plist" > "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null || true
printf 'APPL????' > "$APP/Contents/PkgInfo"

ICONSET="$OUT/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
for f in "$SRC/Resources/Assets.xcassets/AppIcon.appiconset"/icon_*x*.png; do cp "$f" "$ICONSET/"; done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - --options runtime --entitlements "$SRC/Resources/BringToNano.entitlements" "$APP"
echo "built $APP"
