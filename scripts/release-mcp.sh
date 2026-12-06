#!/bin/zsh
# Light release for MCP-only changes: test, build MoraBridge, refresh the local plugin.
# It is allowed only when everything since the last full app build is MCP-only:
# MoraBridge writes the same ledger.json the installed app reads, so any change the
# app compiles (ledger models above all) must ship through build-app.sh instead.
set -eu
MORA_PROJECT_DIR="${0:A:h:h}"
cd "$MORA_PROJECT_DIR"
MORA_BUILD_ROOT="${MORA_BUILD_ROOT:-$MORA_PROJECT_DIR/build}"

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  print -u2 "Есть незакоммиченные изменения. Релиз MCP собирается из закоммиченного состояния."
  exit 1
fi
if [[ ! -f "$MORA_BUILD_ROOT/MCP/app-revision" ]]; then
  print -u2 "Неизвестно, из какой ревизии собрано приложение. Сначала полный релиз: zsh scripts/build-app.sh"
  exit 1
fi
APP_REVISION=$(<"$MORA_BUILD_ROOT/MCP/app-revision")
# Nothing changed since the app build: the bridge is simply rebuilt from the same sources.
SCOPE=$([[ "$(git rev-parse "$APP_REVISION")" == "$(git rev-parse HEAD)" ]] && print mcp || python3 scripts/mcp-scope.py "$APP_REVISION" HEAD)
if [[ "$SCOPE" != mcp ]]; then
  print -u2 "С момента сборки приложения ($APP_REVISION) изменилось не только MCP. Нужен полный релиз: zsh scripts/build-app.sh"
  exit 1
fi
zsh scripts/test-mcp.sh
zsh scripts/build-bridge.sh
python3 scripts/build-chatgpt-plugin.py --bridge "$MORA_BUILD_ROOT/MCP/MoraBridge"
python3 scripts/write-mcp-config.py
git rev-parse HEAD > "$MORA_BUILD_ROOT/MCP/bridge-revision"
print "MCP обновлен до $(git rev-parse --short HEAD). Перезапустите MCP-сервер в клиенте, чтобы он взял новый MoraBridge."
