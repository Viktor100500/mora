"""Write portable MCP launch parameters using this checkout's actual paths."""
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
# The standalone bridge is refreshed by both the light MCP release and the full app build.
candidates = [root / "build/MCP/MoraBridge", root / "build/Mora.app/Contents/MacOS/MoraBridge", root / ".build/release/MoraBridge"]
bridge = next((p for p in candidates if p.is_file()), candidates[-1])
config = {"mcpServers": {"mora": {
    "command": str(root / ".venv/bin/python"),
    "args": [str(root / "mcp/server.py"), "--bridge", str(bridge)],
}}}
(root / "mcp/client-config.json").write_text(json.dumps(config, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print("Конфигурация MCP сохранена")
