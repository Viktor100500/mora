#!/bin/zsh
# Build only MoraBridge for MCP-only changes. The Mora app is not rebuilt or quit.
set -eu

MORA_PROJECT_DIR="${0:A:h:h}"
cd "$MORA_PROJECT_DIR"
MORA_BUILD_ROOT="${MORA_BUILD_ROOT:-$MORA_PROJECT_DIR/build}"
export CLANG_MODULE_CACHE_PATH="$MORA_PROJECT_DIR/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$MORA_PROJECT_DIR/.build/ModuleCache"

swift build -c release --product MoraBridge --disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"
mkdir -p "$MORA_BUILD_ROOT/MCP"
# Copy to a temporary name and rename, so a running MCP server never sees a half-written binary.
cp .build/release/MoraBridge "$MORA_BUILD_ROOT/MCP/MoraBridge.new"
codesign --force --sign - "$MORA_BUILD_ROOT/MCP/MoraBridge.new"
mv -f "$MORA_BUILD_ROOT/MCP/MoraBridge.new" "$MORA_BUILD_ROOT/MCP/MoraBridge"
print "Готово: $MORA_BUILD_ROOT/MCP/MoraBridge"
