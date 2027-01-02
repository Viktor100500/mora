"""Exercise Mora through the official MCP client, using disposable data only."""
from __future__ import annotations
import asyncio
import json
import os
import socket
import subprocess
import sys
import tempfile
from pathlib import Path

import httpx
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client

ROOT = Path(__file__).resolve().parent.parent
BRIDGE = ROOT / ".build/debug/MoraBridge"


async def successful(session: ClientSession, name: str, args: dict) -> dict:
    result = await session.call_tool(name, args)
    assert not result.isError, (name, result.content)
    return result.structuredContent


async def exercise_stdio(directory: Path) -> None:
    parameters = StdioServerParameters(command=sys.executable, args=[str(ROOT / "mcp/server.py"), "--bridge", str(BRIDGE), "--data-dir", str(directory)])
    async with stdio_client(parameters) as streams:
        async with ClientSession(*streams) as session:
            initialized = await session.initialize()
            assert initialized.serverInfo.name == "Mora"
            listing = await session.list_tools()
            assert len(listing.tools) == 16
            assert all(t.inputSchema.get("type") == "object" for t in listing.tools)
            resources = await session.list_resources()
            assert {str(r.uri) for r in resources.resources} == {"mora://context", "mora://csv-format"}
            assert (await session.get_prompt("mora_finance_assistant")).messages
            context = await successful(session, "mora_context", {})
            assert context["accounts"] == []
            account = {"name": "Test bank, Test", "currency": "RSD", "opening_balance": "1000"}
            await successful(session, "mora_create_account", account)
            repeated = await successful(session, "mora_create_account", account)
            assert repeated["status"] == "already_exists"
            await successful(session, "mora_create_account", {"name": "Test EUR", "currency": "EUR", "opening_balance": "20"})
            entry = {"date": context["today"], "merchant": 'Кофе, "утро"', "amount": "-125.50", "currency": "RSD", "account": "Test bank, Test", "type": "expense", "category": "Кафе и рестораны"}
            args = {"request_id": "stdio-batch", "entries": [entry, entry]}
            preview = await successful(session, "mora_preview_entries", args)
            assert not preview["saved"] and preview["imported"] == 2
            before = await successful(session, "mora_list_entries", {})
            assert before["total"] == 0
            written = await successful(session, "mora_add_entries", args)
            assert written["saved"] and written["imported"] == 2
            repeated = await successful(session, "mora_add_entries", args)
            assert repeated["imported"] == 0 and repeated["duplicates"] == 2
            changed = dict(entry, amount="-99")
            failed = await session.call_tool("mora_add_entries", {"request_id": "stdio-batch", "entries": [changed]})
            assert failed.isError
            invalid = dict(entry, currency="ZZZ")
            failed = await session.call_tool("mora_add_entries", {"request_id": "bad-batch", "entries": [entry, invalid]})
            assert failed.isError
            listed = await successful(session, "mora_list_entries", {})
            assert listed["total"] == 2 and listed["entries"][0]["amount"] == "-125.5"
            await successful(session, "mora_set_budget", {"category": "Продукты", "limit": "12000"})
            await successful(session, "mora_create_goal", {"request_id": "goal-1", "name": "Отпуск", "target": "100000", "saved": "0", "deadline": "2027-05-01"})
            await successful(session, "mora_create_recurring", {"request_id": "rent-1", "name": "Аренда", "amount": "400", "account": "Test EUR", "frequency": "monthly", "next_date": "2026-10-31", "category": "Дом"})
            resource = await session.read_resource("mora://context")
            assert "Test bank, Test" in resource.contents[0].text
            assert (await successful(session, "mora_monthly_summary", {"month": context["today"][:7]}))["rates_missing"] == ["EUR", "RSD"]
            # Reconciliation is a dated transaction; preview is read-only and retries are safe.
            reconciliation = {"request_id": "stdio-reconcile", "account": "Test bank, Test", "currency": "RSD", "date": context["today"], "expected_balance": "749", "target_balance": "700", "type": "expense", "category": "Продукты", "note": "User-confirmed missing groceries"}
            preview = await successful(session, "mora_reconcile_balance", reconciliation)
            assert not preview["saved"] and preview["adjustment"] == "-49"
            assert (await successful(session, "mora_list_entries", {}))["total"] == 2
            committed = dict(reconciliation, dry_run=False)
            assert (await successful(session, "mora_reconcile_balance", committed))["imported"] == 1
            assert (await successful(session, "mora_reconcile_balance", committed))["duplicates"] == 1
            assert (await session.call_tool("mora_reconcile_balance", dict(committed, target_balance="690"))).isError
            historical = await successful(session, "mora_context", {"as_of_date": "2020-01-01"})
            assert historical["balance_date"] == "2020-01-01"
            assert historical["accounts"][0]["balance"] == "1000"
            assert historical["accounts"][0]["opening_balance"] == "1000"
            # Statement corrections and deletions preview first, check the expected amount and never duplicate.
            coffees = [e for e in (await successful(session, "mora_list_entries", {}))["entries"] if e["merchant"] == 'Кофе, "утро"']
            correction = {"request_id": "stdio-fix", "changes": [{"id": coffees[0]["id"], "expected_amount": "-125.5", "amount": "-130", "merchant": "Кофе"}]}
            assert not (await successful(session, "mora_update_entries", correction))["saved"]
            assert (await successful(session, "mora_update_entries", dict(correction, dry_run=True)))["updated"] == 1
            assert (await successful(session, "mora_update_entries", dict(correction, dry_run=False)))["updated"] == 1
            assert (await successful(session, "mora_update_entries", dict(correction, dry_run=False)))["updated"] == 0
            stale = {"request_id": "stdio-stale", "changes": [{"id": coffees[1]["id"], "expected_amount": "-1", "amount": "-2"}], "dry_run": False}
            assert (await session.call_tool("mora_update_entries", stale)).isError
            removal = {"request_id": "stdio-delete", "entries": [{"id": coffees[1]["id"], "expected_amount": "-125.5"}]}
            assert (await successful(session, "mora_delete_entries", removal))["deleted"] == 1
            assert (await successful(session, "mora_list_entries", {}))["total"] == 3
            assert (await successful(session, "mora_delete_entries", dict(removal, dry_run=False)))["saved"]
            assert (await session.call_tool("mora_delete_entries", dict(removal, dry_run=False))).isError
            remaining = (await successful(session, "mora_list_entries", {}))["entries"]
            assert len(remaining) == 2 and any(e["merchant"] == "Кофе" and e["amount"] == "-130" for e in remaining)
            readonly_ids = [e["id"] for e in remaining if e["merchant"] == "Кофе"]
            # A wrongly entered starting balance is corrected explicitly; archiving is reversible and retries are safe.
            opening = {"request_id": "stdio-opening", "account": "Test EUR", "expected_opening_balance": "20", "opening_balance": "0"}
            assert (await successful(session, "mora_update_account", opening))["balance"] == "0"
            assert (await successful(session, "mora_update_account", dict(opening, dry_run=False)))["updated"]
            assert not (await successful(session, "mora_update_account", dict(opening, dry_run=False)))["updated"]
            assert (await session.call_tool("mora_update_account", dict(opening, expected_opening_balance="5", opening_balance="1", dry_run=False))).isError
            archive = {"request_id": "stdio-archive", "account": "Test EUR", "expected_opening_balance": "0", "archived": True, "dry_run": False}
            assert (await successful(session, "mora_update_account", archive))["archived"]
            assert not (await successful(session, "mora_update_account", dict(archive, archived=False)))["archived"]
            rename = {"request_id": "stdio-rename", "account": "Test EUR", "expected_opening_balance": "0", "new_name": "Test EUR card", "dry_run": False}
            assert (await successful(session, "mora_update_account", rename))["account"] == "Test EUR card"
            assert (await successful(session, "mora_update_account", rename))["account"] == "Test EUR card"
            assert (await successful(session, "mora_update_account", dict(rename, request_id="stdio-rename-back", account="Test EUR card", new_name="Test EUR")))["account"] == "Test EUR"
            numeric = dict(entry, amount=42)
            card = next(a for a in (await successful(session, "mora_context", {}))["accounts"] if a["name"] == "Test EUR")
            fees = dict(request_id="future-fees", account=card["name"], account_id=card["id"],
                        expected_conversion_fee_percent=card["conversion_fee_percent"],
                        expected_same_currency_fee_percent=card["same_currency_fee_percent"],
                        conversion_fee_percent="1.5", same_currency_fee_percent="1")
            assert not (await successful(session, "mora_set_future_fees", fees))["saved"]
            assert (await successful(session, "mora_set_future_fees", dict(fees, dry_run=False)))["updated"]
            updated = next(a for a in (await successful(session, "mora_context", {}))["accounts"] if a["id"] == card["id"])
            assert updated == dict(card, conversion_fee_percent="1.5", same_currency_fee_percent="1")
            assert (await session.call_tool("mora_add_entries", {"request_id": "not-string", "entries": [numeric]})).isError
    # A read-only server rejects writes even when a client calls them directly.
    parameters.args += ["--read-only"]
    async with stdio_client(parameters) as streams:
        async with ClientSession(*streams) as session:
            await session.initialize()
            assert (await successful(session, "mora_list_entries", {}))["total"] == 2
            readonly_fix = {"request_id": "readonly-fix", "changes": [{"id": readonly_ids[0], "expected_amount": "-130", "amount": "-131"}]}
            assert not (await successful(session, "mora_set_future_fees", fees))["saved"]
            assert (await session.call_tool("mora_set_future_fees", dict(fees, dry_run=False))).isError
            assert not (await successful(session, "mora_update_entries", readonly_fix))["saved"]
            assert (await session.call_tool("mora_update_entries", dict(readonly_fix, dry_run=False))).isError
            readonly_delete = {"request_id": "readonly-delete", "entries": [{"id": readonly_ids[0], "expected_amount": "-130"}], "dry_run": False}
            assert (await session.call_tool("mora_delete_entries", readonly_delete)).isError
            readonly_account = {"request_id": "readonly-account", "account": "Test EUR", "expected_opening_balance": "0", "opening_balance": "1"}
            assert not (await successful(session, "mora_update_account", readonly_account))["saved"]
            assert (await session.call_tool("mora_update_account", dict(readonly_account, dry_run=False))).isError
            readonly_preview = dict(reconciliation, request_id="readonly-preview", expected_balance="821", target_balance="800")
            assert not (await successful(session, "mora_reconcile_balance", readonly_preview))["saved"]
            assert (await session.call_tool("mora_reconcile_balance", dict(readonly_preview, dry_run=False))).isError
            assert (await successful(session, "mora_list_entries", {}))["total"] == 2
            assert (await session.call_tool("mora_create_account", {"name": "Forbidden", "currency": "USD", "opening_balance": "0"})).isError


async def exercise_http(directory: Path) -> None:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    token = "test-only-" + "x" * 48
    token_file = directory / "http-token"
    token_file.write_text(token)
    token_file.chmod(0o600)
    argv = [sys.executable, str(ROOT / "mcp/server.py"), "--transport", "streamable-http", "--bridge", str(BRIDGE), "--data-dir", str(directory), "--port", str(port), "--token-file", str(token_file)]
    with tempfile.TemporaryFile() as logs:
        process = subprocess.Popen(argv, stdout=logs, stderr=logs)
        try:
            url = f"http://127.0.0.1:{port}/mcp"
            async with httpx.AsyncClient(timeout=2) as client:
                for _ in range(60):
                    try:
                        response = await client.post(url, json={})
                        if response.status_code == 401:
                            break
                    except httpx.ConnectError:
                        pass
                    if process.poll() is not None:
                        raise AssertionError("HTTP server exited")
                    await asyncio.sleep(0.1)
                else:
                    raise AssertionError("HTTP server did not start")
                assert (await client.post(url, json={}, headers={"Authorization": "Bearer incorrect"})).status_code == 401
                malicious = {"Authorization": "Bearer " + token, "Origin": "https://untrusted.example"}
                assert (await client.post(url, json={}, headers=malicious)).status_code == 403
                assert (await client.post(url, json={}, headers={"Authorization": "Bearer " + token, "Host": "untrusted.example"})).status_code == 421
            async with httpx.AsyncClient(headers={"Authorization": "Bearer " + token}) as client:
                async with streamable_http_client(url, http_client=client) as streams:
                    async with ClientSession(streams[0], streams[1]) as session:
                        await session.initialize()
                        assert len((await session.list_tools()).tools) == 16
                        context = await successful(session, "mora_context", {})
                        assert len(context["accounts"]) == 2
                        account = await successful(session, "mora_create_account", {"name": "HTTP USD", "currency": "USD", "opening_balance": "10"})
                        assert account["status"] == "created"
                        reconciliation = {"request_id": "http-reconcile", "account": "HTTP USD", "currency": "USD", "date": context["today"], "expected_balance": "10", "target_balance": "12", "type": "income", "category": "Зарплата", "note": "User-confirmed missing salary"}
                        assert not (await successful(session, "mora_reconcile_balance", reconciliation))["saved"]
                        assert (await successful(session, "mora_reconcile_balance", dict(reconciliation, dry_run=False)))["imported"] == 1

        finally:
            process.terminate()
            process.wait(timeout=10)


async def main() -> None:
    with tempfile.TemporaryDirectory(prefix="MoraMCPTests-") as folder:
        directory = Path(folder)
        await exercise_stdio(directory)
        print("stdio: tools, schemas, prompts, resources, money precision, writes, retries, atomic errors and read-only mode passed")
        await exercise_http(directory)
        print("Streamable HTTP: authenticated handshake, tools, writes and unauthorized/origin/host rejection passed")


if __name__ == "__main__":
    asyncio.run(main())
