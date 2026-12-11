#!/bin/zsh
set -eu

MORA_PROJECT_DIR="${0:A:h:h}"
cd "$MORA_PROJECT_DIR"
MORA_BUILD_ROOT="${MORA_BUILD_ROOT:-$MORA_PROJECT_DIR/build}"
export CLANG_MODULE_CACHE_PATH="$MORA_PROJECT_DIR/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$MORA_PROJECT_DIR/.build/ModuleCache"

# SwiftPM's default build system in Xcode 27 (swiftbuild) links through clang with
# --sysroot, which does not read the SDK version: the linker records the deployment
# target (14.0) as the SDK, and macOS runs Mora in its old-design compatibility mode
# (no Liquid Glass, older controls and toolbar). The native build system links correctly.
MORA_SDK=$(xcrun --sdk macosx --show-sdk-path)
swift build -c release --build-system native --disable-sandbox --sdk "$MORA_SDK" --cache-path .build/cache --config-path .build/config --security-path .build/security -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"
for binary in .build/release/Mora .build/release/MoraBridge; do
  LINKED_SDK=$(otool -l "$binary" | awk '/LC_BUILD_VERSION/ { found = 1 } found && $1 == "sdk" { print $2; exit }')
  if (( ${LINKED_SDK%%.*} < 26 )); then
    print -u2 "$binary is linked with macOS SDK ${LINKED_SDK:-unknown}: Mora would run in the old-design compatibility mode."
    print -u2 "Build with access to Xcode's macOS SDK: $MORA_SDK"
    exit 1
  fi
done
mkdir -p "$MORA_BUILD_ROOT/Mora.app/Contents/MacOS" "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/MCP" "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/Prompts"
cp .build/release/Mora "$MORA_BUILD_ROOT/Mora.app/Contents/MacOS/Mora"
cp .build/release/MoraBridge "$MORA_BUILD_ROOT/Mora.app/Contents/MacOS/MoraBridge"
cp mcp/server.py mcp/requirements.txt mcp/README.md "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/MCP/"
cp Prompts/mora-csv.md Prompts/mora-mcp.md "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/Prompts/"
cp Resources/Info.plist "$MORA_BUILD_ROOT/Mora.app/Contents/Info.plist"
cp Resources/WalletSender.plist "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/WalletSender.plist"
if [[ -f LICENSE ]]; then cp LICENSE "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/License.txt"; fi
ditto .build/release/Mora_FinanceCore.bundle "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/Mora_FinanceCore.bundle"
ditto Resources/en.lproj "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/en.lproj"
swift scripts/GenerateIcon.swift "$MORA_BUILD_ROOT/Mora.iconset"
cp "$MORA_BUILD_ROOT/AppIcon.icns" "$MORA_BUILD_ROOT/Mora.app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$MORA_BUILD_ROOT/Mora.app/Contents/MacOS/MoraBridge"
codesign --force --sign - "$MORA_BUILD_ROOT/Mora.app"
codesign --verify --deep --strict "$MORA_BUILD_ROOT/Mora.app"
# Keep the standalone MCP bridge in step with the app after every full build.
mkdir -p "$MORA_BUILD_ROOT/MCP"
cp .build/release/MoraBridge "$MORA_BUILD_ROOT/MCP/MoraBridge.new"
codesign --force --sign - "$MORA_BUILD_ROOT/MCP/MoraBridge.new"
mv -f "$MORA_BUILD_ROOT/MCP/MoraBridge.new" "$MORA_BUILD_ROOT/MCP/MoraBridge"
# The light MCP release compares against this revision to decide whether the app must be rebuilt too.
git rev-parse HEAD > "$MORA_BUILD_ROOT/MCP/app-revision" 2>/dev/null || rm -f "$MORA_BUILD_ROOT/MCP/app-revision"
ditto -c -k --sequesterRsrc --keepParent "$MORA_BUILD_ROOT/Mora.app" "$MORA_BUILD_ROOT/Mora.zip"
print "Готово: $MORA_BUILD_ROOT/Mora.app"
