"""Checks for the rule that decides between the light MCP pipeline and the full release."""
import importlib.util
from pathlib import Path

spec = importlib.util.spec_from_file_location("mcp_scope", Path(__file__).with_name("mcp-scope.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

assert module.scope(["mcp/server.py", "Sources/FinanceCore/Automation.swift", "Sources/MoraBridge/main.swift", "CHANGELOG.md"]) == "mcp"
assert module.scope(["plugins/mora/plugin.json", "Prompts/mora-mcp.md", "Tests/FinanceCoreTests/AccountCorrectionTests.swift"]) == "mcp"
# Ledger models, other FinanceCore files, the app and its version always need the full pipeline.
for path in ["Sources/FinanceCore/Models.swift", "Sources/FinanceCore/CardConversion.swift", "Sources/Mora/Transactions.swift",
             "Resources/Info.plist", "iOS/MoraiOS/App.swift", ".github/workflows/ci.yml"]:
    assert module.scope(["mcp/server.py", path]) == "full", path
assert module.scope([]) == "full"
print("MCP scope rule passed")
