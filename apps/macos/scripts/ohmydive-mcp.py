#!/usr/bin/env python3
"""OhMyDive MCP helper CLI: install configs for WorkBuddy & other agents, manage scoped tokens, and run doctor checks."""

import argparse
import datetime
import hashlib
import json
import os
import secrets
import shutil
import sys
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_URL = "http://127.0.0.1:18791/mcp"
DEFAULT_HEALTH = "http://127.0.0.1:18791/health"
WORKBUDDY_CONFIG = Path.home() / ".workbuddy" / "mcp.json"
TOKENS_FILE = Path.home() / ".config" / "ohmydive" / "mcp-tokens.json"
APP_BINARY = "/Applications/OhMyDive.app/Contents/MacOS/SkyDive"


def load_json(path: Path, default):
    if not path.exists():
        return default
    with path.open("r", encoding="utf-8") as f:
        return json.load(f)


def write_json_atomic(path: Path, data, mode: int | None = None):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    with tmp.open("w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    if mode is not None:
        os.chmod(tmp, mode)
    os.replace(tmp, path)
    if mode is not None:
        os.chmod(path, mode)


def check_health(health_url: str):
    try:
        with urllib.request.urlopen(health_url, timeout=3) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception as e:
        return {"ok": False, "error": str(e)}


def cmd_install(args):
    target = args.client.lower()
    url = args.url
    if target == "workbuddy":
        cfg_path = Path(args.config) if args.config else WORKBUDDY_CONFIG
        if cfg_path.exists():
            backup = cfg_path.with_suffix(".json.bak")
            shutil.copy2(cfg_path, backup)
            print(f"Backed up existing config to {backup}")
        root = load_json(cfg_path, {})
        servers = root.setdefault("mcpServers", {})
        entry = {"type": "http", "url": url, "disabled": False}
        if args.token:
            entry["headers"] = {"Authorization": f"Bearer {args.token}"}
        servers["ohmydive"] = entry
        write_json_atomic(cfg_path, root)
        print(f"Installed OhMyDive MCP into WorkBuddy config: {cfg_path}")
        print(json.dumps({"mcpServers": {"ohmydive": entry}}, indent=2, ensure_ascii=False))
        print("\nNext steps in WorkBuddy AI (macOS):")
        print("  1. Make sure OhMyDive.app is running.")
        print("  2. Restart WorkBuddy AI so it reloads ~/.workbuddy-ai/mcp.json.")
        print("  3. Open Experts · Skills · Connectors -> Connectors -> Custom connectors -> find 'ohmydive' -> click Trust.")
        print("  4. Optional: copy skills/workbuddy-ohmydive/SKILL.md into your WorkBuddy Skills folder so ToolSearch prefers OhMyDive.")
        return 0

    if target in ("claude", "codex", "opencode", "antigravity", "generic"):
        http_snippet = {
            "mcpServers": {
                "ohmydive": {
                    "type": "http",
                    "url": url,
                    **({"headers": {"Authorization": f"Bearer {args.token}"}} if args.token else {}),
                }
            }
        }
        stdio_snippet = {
            "mcpServers": {
                "ohmydive": {
                    "command": APP_BINARY,
                    "args": ["--mcp-stdio", "--url", url, "--client", target],
                    **({"env": {"OHMYDIVE_MCP_TOKEN": args.token}} if args.token else {}),
                }
            }
        }
        print(f"=== {target} Streamable HTTP config (recommended if supported) ===")
        print(json.dumps(http_snippet, indent=2, ensure_ascii=False))
        print(f"\n=== {target} Stdio proxy config (shares running OhMyDive.app) ===")
        print(json.dumps(stdio_snippet, indent=2, ensure_ascii=False))
        return 0

    print(f"Unsupported client target: {target}", file=sys.stderr)
    return 1


def cmd_doctor(args):
    health_url = args.url.replace("/mcp", "/health") if args.url.endswith("/mcp") else args.url
    h = check_health(health_url)
    print(f"Service health ({health_url}):")
    print(json.dumps(h, indent=2, ensure_ascii=False))
    print(f"\nWorkBuddy config ({WORKBUDDY_CONFIG}): {'EXISTS' if WORKBUDDY_CONFIG.exists() else 'NOT FOUND'}")
    if WORKBUDDY_CONFIG.exists():
        cfg = load_json(WORKBUDDY_CONFIG, {})
        print("  ohmydive entry:", "PRESENT" if "ohmydive" in cfg.get("mcpServers", {}) else "MISSING")
    tokens_path = Path(args.tokens_file) if args.tokens_file else TOKENS_FILE
    print(f"Tokens store ({tokens_path}): {'EXISTS' if tokens_path.exists() else 'NOT CONFIGURED (local default)'}")
    return 0 if h.get("ok") else 1


def cmd_token(args):
    tokens_path = Path(args.tokens_file) if args.tokens_file else TOKENS_FILE
    data = load_json(tokens_path, {"version": 1, "tokens": []})
    tokens = data.setdefault("tokens", [])

    if args.token_cmd == "create":
        raw_secret = "omd_tok_" + secrets.token_hex(24)
        rec = {
            "id": "tok_" + secrets.token_hex(4),
            "name": args.name,
            "hash": hashlib.sha256(raw_secret.encode("utf-8")).hexdigest(),
            "prefix": raw_secret[:14],
            "allowedApps": args.app if args.app else ["*"],
            "createdAt": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
        }
        tokens.append(rec)
        write_json_atomic(tokens_path, data, mode=0o600)
        out = {
            "id": rec["id"],
            "name": rec["name"],
            "token": raw_secret,
            "allowedApps": rec["allowedApps"],
            "file": str(tokens_path),
        }
        print(json.dumps(out, indent=2, ensure_ascii=False))
        return 0

    if args.token_cmd == "list":
        safe = [{k: v for k, v in t.items() if k != "hash"} for t in tokens]
        print(json.dumps({"tokens": safe}, indent=2, ensure_ascii=False))
        return 0

    if args.token_cmd == "revoke":
        before = len(tokens)
        data["tokens"] = [t for t in tokens if t["id"] != args.id and t["name"] != args.id]
        write_json_atomic(tokens_path, data, mode=0o600)
        removed = before - len(data["tokens"])
        print(json.dumps({"revoked": removed}, indent=2))
        return 0 if removed > 0 else 1

    return 1


def main():
    p = argparse.ArgumentParser(prog="ohmydive-mcp.py", description="OhMyDive MCP installer & diagnostics")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_inst = sub.add_parser("install", help="Install or print MCP client configuration")
    p_inst.add_argument("client", choices=["workbuddy", "claude", "codex", "opencode", "antigravity", "generic"])
    p_inst.add_argument("--url", default=DEFAULT_URL)
    p_inst.add_argument("--config", help="Override config file path (for workbuddy)")
    p_inst.add_argument("--token", help="Optional Bearer token")
    p_inst.set_defaults(func=cmd_install)

    p_doc = sub.add_parser("doctor", help="Check OhMyDive MCP health and permissions")
    p_doc.add_argument("--url", default=DEFAULT_HEALTH)
    p_doc.add_argument("--tokens-file", default=None)
    p_doc.set_defaults(func=cmd_doctor)

    p_tok = sub.add_parser("token", help="Manage per-client scoped MCP bearer tokens")
    p_tok.add_argument("--tokens-file", default=None)
    tsub = p_tok.add_subparsers(dest="token_cmd", required=True)

    p_tc = tsub.add_parser("create", help="Create a new client token")
    p_tc.add_argument("name", help="Client label (e.g. workbuddy)")
    p_tc.add_argument("--app", action="append", help="Allowed app name or bundle ID (repeatable; omit for '*')")
    p_tc.set_defaults(func=cmd_token)

    p_tl = tsub.add_parser("list", help="List configured tokens")
    p_tl.set_defaults(func=cmd_token)

    p_tr = tsub.add_parser("revoke", help="Revoke a token by id or name")
    p_tr.add_argument("id")
    p_tr.set_defaults(func=cmd_token)

    args = p.parse_args()
    sys.exit(args.func(args))


if __name__ == "__main__":
    main()
