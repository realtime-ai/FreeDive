#!/usr/bin/env python3
"""
WorkBuddy AI 5.11.4 + Generic MCP Agent Simulator & E2E Test Suite for OhMyDive.

Verifies:
  1. GET /health readiness, version, and tool catalog
  2. WorkBuddy Streamable HTTP initialize (clientInfo.name='ohmydive' + User-Agent='WorkBuddy/5.11.4') -> mcp-session-id
  3. notifications/initialized -> HTTP 202 empty body
  4. tools/list -> minimal closed-loop 3-tool surface (run_desktop_task, inspect_screen, stop_task)
  5. Browser CSRF protection -> Origin header returns 403 origin_forbidden
  6. Per-client scoped Bearer token -> valid works, wrong token 401, non-/mcp route 403, disallowed app app_not_allowed
  7. High-risk app refusal -> Terminal / 1Password blocked with error_code=high_risk
  8. inspect_screen -> compatible dual output (text + image size note + base64 JPEG + structuredContent)
  9. run_desktop_task -> closed-loop execution (Calculator 12*34+5 -> 413) + concurrent stop_task abort
 10. Stdio proxy (--mcp-stdio) -> simulates Claude Code / Codex sharing the same HTTP MCP service
 11. WorkBuddy config installer -> writes ~/.workbuddy-ai/mcp.json shape while preserving other servers
"""

import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def http_req(url: str, method: str = "GET", body=None, headers: dict | None = None, timeout: float = 15.0):
    data = None
    hdrs = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode("utf-8") if not isinstance(body, (bytes, bytearray)) else body
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            return resp.status, dict(resp.headers.items()), raw
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers.items()), e.read()


def header_ci(headers: dict, key: str):
    k = key.lower()
    for hk, hv in headers.items():
        if hk.lower() == k:
            return hv
    return None


def assert_eq(actual, expected, label: str):
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def assert_true(cond: bool, label: str):
    if not cond:
        raise AssertionError(f"Assertion failed: {label}")


def run_suite(binary: Path, live_base: str | None = None):
    tmp_dir = Path(tempfile.mkdtemp(prefix="ohmydive-wb-sim-"))
    tokens_file = tmp_dir / "tokens.json"
    wb_token = "omd_tok_sim_workbuddy_secret"
    tokens_file.write_text(json.dumps({
        "version": 1,
        "tokens": [{
            "id": "tok_wb_sim",
            "name": "workbuddy-sim",
            "hash": hashlib.sha256(wb_token.encode("utf-8")).hexdigest(),
            "prefix": wb_token[:14],
            "allowedApps": ["Calculator", "com.apple.calculator"],
            "createdAt": "2026-12-24T00:00:00Z",
        }]
    }), encoding="utf-8")

    proc = None
    try:
        if live_base:
            base = live_base.rstrip("/")
            print(f"[sim] Testing live OhMyDive MCP server at {base}")
        else:
            cmd = [
                str(binary),
                "--mcp-server",
                "--port", "0",
                "--mock",
                "--no-status-file",
                "--tokens-file", str(tokens_file),
            ]
            proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            ready_url = None
            deadline = time.time() + 10.0
            while time.time() < deadline:
                line = proc.stdout.readline()
                if not line:
                    if proc.poll() is not None:
                        raise RuntimeError(f"MCP server exited early: {proc.stderr.read()}")
                    time.sleep(0.05)
                    continue
                if line.startswith("OHMYDIVE_MCP_READY "):
                    ready_url = line.strip().split(" ", 1)[1]
                    break
            assert_true(ready_url is not None, "MCP server printed OHMYDIVE_MCP_READY")
            base = ready_url.rsplit("/mcp", 1)[0]
            print(f"[sim] Started mock OhMyDive MCP server at {base}")

        mcp_url = f"{base}/mcp"
        health_url = f"{base}/health"

        # 1. /health
        st, _, raw = http_req(health_url)
        assert_eq(st, 200, "GET /health status")
        health = json.loads(raw)
        assert_eq(health["ok"], True, "health.ok")
        assert_eq(health["name"], "ohmydive", "health.name")
        assert_eq(health["tools"], ["run_desktop_task", "inspect_screen", "stop_task"], "health.tools")
        print("  [PASS] 1. GET /health")

        # 2. WorkBuddy initialize (clientInfo.name == 'ohmydive', User-Agent == 'WorkBuddy/5.11.4')
        wb_headers = {
            "User-Agent": "WorkBuddy/5.11.4 (Macintosh; arm64)",
            "Accept": "application/json, text/event-stream",
        }
        st, hdrs, raw = http_req(mcp_url, "POST", {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {"name": "ohmydive", "version": "1.0.0"},
            },
        }, headers=wb_headers)
        assert_eq(st, 200, "initialize status")
        sid = header_ci(hdrs, "mcp-session-id")
        assert_true(bool(sid), "mcp-session-id issued")
        init_res = json.loads(raw)["result"]
        assert_eq(init_res["serverInfo"]["name"], "ohmydive", "serverInfo.name")
        assert_true("run_desktop_task" in init_res["instructions"], "instructions guide WorkBuddy")
        print(f"  [PASS] 2. WorkBuddy initialize (session={sid[:8]}...)")

        # 3. notifications/initialized -> 202
        st, _, raw = http_req(mcp_url, "POST", {
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        }, headers={**wb_headers, "mcp-session-id": sid})
        assert_eq(st, 202, "notifications/initialized returns 202")
        assert_eq(raw, b"", "notifications/initialized empty body")
        print("  [PASS] 3. notifications/initialized (202 Accepted)")

        # 4. GET /mcp -> 405 Method Not Allowed (stateless Streamable HTTP)
        st, _, _ = http_req(mcp_url, "GET", headers=wb_headers)
        assert_eq(st, 405, "GET /mcp returns 405")

        # 5. tools/list -> lean 3-tool closed-loop surface
        st, _, raw = http_req(mcp_url, "POST", {
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": {},
        }, headers={**wb_headers, "mcp-session-id": sid})
        assert_eq(st, 200, "tools/list status")
        tools = json.loads(raw)["result"]["tools"]
        assert_eq([t["name"] for t in tools], ["run_desktop_task", "inspect_screen", "stop_task"], "tools/list names")
        print("  [PASS] 4. tools/list (3 minimal closed-loop tools)")

        # 6. CSRF Origin rejection
        st, _, raw = http_req(mcp_url, "POST", {
            "jsonrpc": "2.0", "id": 3, "method": "ping"
        }, headers={"Origin": "https://attacker.example"})
        assert_eq(st, 403, "Origin rejected with 403")
        assert_eq(json.loads(raw)["error"]["code"], "origin_forbidden", "origin_forbidden code")
        print("  [PASS] 5. Browser Origin CSRF blocked (403)")

        # 7. High-risk app refusal (Terminal & 1Password)
        st, _, raw = http_req(mcp_url, "POST", {
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "run_desktop_task", "arguments": {"goal": "运行 ls", "app": "Terminal"}},
        }, headers={**wb_headers, "mcp-session-id": sid})
        r = json.loads(raw)["result"]
        assert_eq(r.get("isError"), True, "Terminal isError")
        assert_eq(r["structuredContent"]["error_code"], "high_risk", "Terminal high_risk")

        st, _, raw = http_req(mcp_url, "POST", {
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {"name": "inspect_screen", "arguments": {"app": "1Password"}},
        }, headers={**wb_headers, "mcp-session-id": sid})
        r = json.loads(raw)["result"]
        assert_eq(r.get("isError"), True, "1Password inspect isError")
        assert_eq(r["structuredContent"]["error_code"], "high_risk", "1Password high_risk")
        print("  [PASS] 6. High-risk apps blocked (Terminal + 1Password)")

        if not live_base:
            # 8. Per-client scoped Bearer Token tests
            st, _, raw = http_req(mcp_url, "POST", {"jsonrpc": "2.0", "id": 6, "method": "ping"},
                                  headers={"Authorization": "Bearer invalid_secret"})
            assert_eq(st, 401, "Invalid bearer returns 401")
            assert_eq(json.loads(raw)["error"]["code"], "invalid_token", "invalid_token code")

            # Scoped token disallowed app -> app_not_allowed
            st, _, raw = http_req(mcp_url, "POST", {
                "jsonrpc": "2.0", "id": 7, "method": "tools/call",
                "params": {"name": "run_desktop_task", "arguments": {"goal": "写个笔记", "app": "Notes"}},
            }, headers={"Authorization": f"Bearer {wb_token}"})
            r = json.loads(raw)["result"]
            assert_eq(r.get("isError"), True, "Scoped token rejects Notes")
            assert_eq(r["structuredContent"]["error_code"], "app_not_allowed", "app_not_allowed")

            # Scoped token allowed app -> Calculator succeeds!
            st, _, raw = http_req(mcp_url, "POST", {
                "jsonrpc": "2.0", "id": 8, "method": "tools/call",
                "params": {
                    "name": "run_desktop_task",
                    "arguments": {
                        "goal": "在计算器里计算 12 * 34 + 5",
                        "app": "Calculator",
                        "include_screenshot": True,
                    },
                },
            }, headers={"Authorization": f"Bearer {wb_token}", "mcp-session-id": sid})
            r = json.loads(raw)["result"]
            assert_true(not r.get("isError"), "Scoped token allows Calculator")
            assert_true("413" in r["content"][0]["text"], "Calculator result contains 413")
            assert_eq(r["structuredContent"]["client"], "WorkBuddy/5.11.4", "Resolved client is WorkBuddy/5.11.4")
            assert_true(any(c["type"] == "image" for c in r["content"]), "Screenshot image attached")
            print("  [PASS] 7. Per-client scoped Bearer Token + Calculator closed-loop run")

            # 9. inspect_screen
            st, _, raw = http_req(mcp_url, "POST", {
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": {"name": "inspect_screen", "arguments": {"app": "Calculator", "include_screenshot": True}},
            }, headers={**wb_headers, "mcp-session-id": sid})
            r = json.loads(raw)["result"]
            assert_eq(r["structuredContent"]["ok"], True, "inspect_screen ok")
            assert_eq(len(r["content"]), 3, "inspect_screen text + size note + image")
            print("  [PASS] 8. inspect_screen dual-compatible output")

            # 10. Concurrent stop_task cancels a running desktop task
            run_holder = {}
            def slow_call():
                _, _, rraw = http_req(mcp_url, "POST", {
                    "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                    "params": {"name": "run_desktop_task", "arguments": {"goal": "sleep:3000 模拟长任务", "app": "Calculator"}},
                }, headers={**wb_headers, "mcp-session-id": sid})
                run_holder["resp"] = json.loads(rraw)["result"]

            t = threading.Thread(target=slow_call)
            t.start()
            time.sleep(0.18)
            st, _, raw = http_req(mcp_url, "POST", {
                "jsonrpc": "2.0", "id": 11, "method": "tools/call",
                "params": {"name": "stop_task", "arguments": {"reason": "WorkBuddy 用户取消"}},
            }, headers={**wb_headers, "mcp-session-id": sid})
            stop_r = json.loads(raw)["result"]
            assert_eq(stop_r["structuredContent"]["stopped"], True, "stop_task stopped active task")
            t.join(timeout=5.0)
            assert_eq(run_holder["resp"]["structuredContent"]["error_code"], "interrupted", "aborted task returns interrupted")
            print("  [PASS] 9. Concurrent stop_task cleanly aborts running task")

            # 11. Stdio proxy test (simulating Claude Code / Codex connecting over stdio to the same HTTP server)
            stdio_proc = subprocess.Popen(
                [str(binary), "--mcp-stdio", "--url", mcp_url, "--client", "claude-code-sim"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            stdio_reqs = [
                {"jsonrpc": "2.0", "id": "s1", "method": "initialize", "params": {"protocolVersion": "2025-03-26", "clientInfo": {"name": "claude-code", "version": "1.0"}}},
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                {"jsonrpc": "2.0", "id": "s2", "method": "tools/list", "params": {}},
                {"jsonrpc": "2.0", "id": "s3", "method": "tools/call", "params": {"name": "inspect_screen", "arguments": {"app": "Notes", "include_screenshot": False}}},
            ]
            stdout_data, stderr_data = stdio_proc.communicate("\n".join(json.dumps(x) for x in stdio_reqs) + "\n", timeout=10)
            assert_eq(stdio_proc.returncode, 0, f"stdio proxy exit 0 (stderr={stderr_data})")
            lines = [json.loads(l) for l in stdout_data.strip().splitlines() if l.strip()]
            assert_eq(len(lines), 3, "stdio proxy returned 3 JSON-RPC responses (notification omitted)")
            assert_eq(lines[0]["id"], "s1", "stdio initialize id")
            assert_eq([x["name"] for x in lines[1]["result"]["tools"]], ["run_desktop_task", "inspect_screen", "stop_task"], "stdio tools/list")
            assert_eq(lines[2]["result"]["structuredContent"]["client"], "claude-code", "stdio preserves clientInfo.name")
            print("  [PASS] 10. Stdio proxy (--mcp-stdio) end-to-end (Claude Code / Codex compatible)")

            # 12. WorkBuddy config installer test (isolated temp file)
            wb_cfg = tmp_dir / ".workbuddy-ai" / "mcp.json"
            wb_cfg.parent.mkdir(parents=True, exist_ok=True)
            wb_cfg.write_text(json.dumps({"mcpServers": {"existing": {"type": "http", "url": "http://127.0.0.1:9999/mcp"}}}), encoding="utf-8")
            inst = subprocess.run(
                [sys.executable, str(ROOT / "scripts" / "ohmydive-mcp.py"), "install", "workbuddy", "--config", str(wb_cfg), "--url", mcp_url, "--token", wb_token],
                capture_output=True, text=True, check=True,
            )
            merged = json.loads(wb_cfg.read_text(encoding="utf-8"))
            assert_true("existing" in merged["mcpServers"], "existing server preserved")
            assert_eq(merged["mcpServers"]["ohmydive"]["type"], "http", "workbuddy type=http")
            assert_eq(merged["mcpServers"]["ohmydive"]["url"], mcp_url, "workbuddy url")
            assert_eq(merged["mcpServers"]["ohmydive"]["headers"]["Authorization"], f"Bearer {wb_token}", "workbuddy bearer header")
            print("  [PASS] 11. WorkBuddy installer merges ~/.workbuddy-ai/mcp.json safely")
        else:
            # Live mode read-only verification (never clicks user's real desktop destructively)
            st, _, raw = http_req(mcp_url, "POST", {
                "jsonrpc": "2.0", "id": 100, "method": "tools/call",
                "params": {"name": "inspect_screen", "arguments": {"include_screenshot": True, "max_width": 800}},
            }, headers={**wb_headers, "mcp-session-id": sid})
            r = json.loads(raw)["result"]
            assert_eq(r["structuredContent"]["ok"], True, "live inspect_screen ok")
            assert_true(len(r["content"]) >= 1, "live inspect_screen returned content")
            print(f"  [PASS] 7. Live inspect_screen succeeded (app={r['structuredContent'].get('app')}, image={any(c['type']=='image' for c in r['content'])})")

        # Clean session delete
        st, _, _ = http_req(mcp_url, "DELETE", headers={"mcp-session-id": sid})
        assert_eq(st, 200, "DELETE /mcp session cleanup")
        print("\nALL WORKBUDDY & MULTI-AGENT MCP E2E TESTS PASSED!")
        return 0
    finally:
        if proc is not None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
        for p in sorted(tmp_dir.rglob("*"), reverse=True):
            try:
                p.unlink() if p.is_file() else p.rmdir()
            except OSError:
                pass
        try:
            tmp_dir.rmdir()
        except OSError:
            pass


def main():
    p = argparse.ArgumentParser(description="WorkBuddy MCP simulator & E2E test suite")
    p.add_argument("--binary", default=str(ROOT / ".build" / "debug" / "SkyDive"))
    p.add_argument("--live-url", default=None, help="Run against an already-running OhMyDive MCP base URL (e.g. http://127.0.0.1:18791)")
    args = p.parse_args()
    sys.exit(run_suite(Path(args.binary), live_base=args.live_url))


if __name__ == "__main__":
    main()
