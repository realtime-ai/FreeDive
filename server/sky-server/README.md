# sky-server

Low-latency multi-turn conversation and crash-recoverable asynchronous long-task orchestration service for OhMyDive.

- **Architecture Specification**: [docs/architecture/sky-server.md](../../docs/architecture/sky-server.md)
- **Status**: Architecture & offline verification probes finalized; runtime service implementation will live in this directory alongside [../sky-mqtt](../sky-mqtt).

## Offline Verification Probes

`probes/` contains the standalone verification scripts referenced by the architecture design:

- `probes/recovery-probe.py` — Pure Python 3 SQLite WAL crash-recovery, lease takeover, fencing epoch rejection, and idempotent outbox probe (no external dependencies):
  ```sh
  python3 server/sky-server/probes/recovery-probe.py
  ```
- `probes/pi-probe.mjs` — Node.js dual-instance Pi Agent foreground/background concurrency and abort-isolation probe (requires a local directory containing `@mariozechner/pi-agent-core` and `@mariozechner/pi-ai`):
  ```sh
  node server/sky-server/probes/pi-probe.mjs /path/to/pi-code-agent
  ```
