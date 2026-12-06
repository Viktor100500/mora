#!/bin/zsh
# Tests for MCP-only changes: the MoraBridge command layer and both MCP transports.
set -eu
MORA_PROJECT_DIR="${0:A:h:h}"
cd "$MORA_PROJECT_DIR"
PYTHON="${MORA_PYTHON:-$MORA_PROJECT_DIR/.venv/bin/python}"

swift test --filter 'FinanceCoreTests\.(AutomationTests|AccountCorrectionTests|EntryCorrectionTests|BalanceReconciliationTests|AIImportCSVTests|ImportHistoryTests|CardConversionTests|SameCurrencyFeeTests)'
python3 mcp/bridge_selftest.py
"$PYTHON" mcp/selftest.py
python3 scripts/test-mcp-scope.py
python3 -m compileall -q mcp scripts
