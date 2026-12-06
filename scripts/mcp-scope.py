"""Decide whether a change can use the light MCP pipeline or needs the full app release.

The light pipeline covers MCP-only work: the Python server, the MoraBridge command
layer and their docs. Anything that the Mora app itself compiles, especially the
ledger models, needs the full pipeline: MoraBridge writes the same ledger.json the
installed app reads, so model changes must ship in both at once.
"""
from __future__ import annotations

import fnmatch
import subprocess
import sys

MCP_ONLY = [
    "mcp/*",
    "Sources/MoraBridge/*",
    "Sources/FinanceCore/Automation.swift",
    "Tests/FinanceCoreTests/AutomationTests.swift",
    "Tests/FinanceCoreTests/AccountCorrectionTests.swift",
    "Tests/FinanceCoreTests/EntryCorrectionTests.swift",
    "Tests/FinanceCoreTests/BalanceReconciliationTests.swift",
    "plugins/mora/*",
    "Prompts/mora-mcp.md",
    "Prompts/mora-csv.md",
    "scripts/build-bridge.sh",
    "scripts/release-mcp.sh",
    "scripts/test-mcp.sh",
    "scripts/mcp-scope.py",
    "scripts/build-chatgpt-plugin.py",
    "scripts/write-mcp-config.py",
    "CHANGELOG.md",
]


def scope(paths: list[str]) -> str:
    if not paths:
        return "full"
    light = all(any(fnmatch.fnmatch(p, pattern) for pattern in MCP_ONLY) for p in paths)
    return "mcp" if light else "full"


def changed(base: str, head: str) -> list[str]:
    out = subprocess.run(["git", "diff", "--name-only", f"{base}...{head}"], capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line]


if __name__ == "__main__":
    # Usage: mcp-scope.py BASE [HEAD]; any failure (missing base, new branch) means "full".
    try:
        print(scope(changed(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "HEAD")))
    except Exception:
        print("full")
