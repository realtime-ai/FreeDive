#!/usr/bin/env node
// Runs Mars-CRM-Agent/OpenSkydive's 10 everyday macOS benchmark tasks against the local OhMyDive MCP server.
// Usage:
//   node scripts/bench-everyday.mjs [--only id1,id2] [--out /tmp/omd-bench] [--timeout 120] [--max-steps 30]
import { copyFileSync, existsSync, mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { execFile } from "node:child_process";
import { SCENARIOS } from "/tmp/openskydive-ref/bench/compare-video/scenarios/index.js";

const MCP_URL = process.env.OHMYDIVE_MCP_URL || "http://127.0.0.1:18791/mcp";
const HEALTH_URL = process.env.OHMYDIVE_HEALTH_URL || "http://127.0.0.1:18791/health";
const RUN_LOG = join(homedir(), "Library", "Application Support", "SkyDive", "last-run.log");

const args = process.argv.slice(2);
const flag = (n, def) => {
  const i = args.indexOf(n);
  return i >= 0 && args[i + 1] ? args[i + 1] : def;
};
const only = flag("--only", "")
  .split(",")
  .map((s) => s.trim())
  .filter(Boolean);
const outDir = flag("--out", `/tmp/omd-bench-${Date.now()}`);
const timeoutS = Number(flag("--timeout", "120"));
const maxSteps = Number(flag("--max-steps", "30"));
const POLL_MS = 2000;

mkdirSync(outDir, { recursive: true });

// Scenarios where setup() opens a fixture window that should be visible in front at t=0
// (matching OpenSkydive take.js where unrelated windows are hidden and the fixture is parked in view).
const FRONT_APP_ON_START = {
  "dark-mode": "com.apple.systempreferences",
  "game-2048": "/Applications/Google Chrome.app",
  "pages-letter": "com.apple.iWork.Pages",
  "keynote-chart": "com.apple.iWork.Keynote",
  "quicktime-scrub": "com.apple.QuickTimePlayerX",
  "rename-files": "com.apple.finder",
  "pdf-to-sheet": "com.apple.Preview",
  "reminder": "com.apple.reminders",
};

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function sh(cmd, cmdArgs = [], timeoutMs = 15000) {
  return new Promise((ok, fail) => {
    execFile(cmd, cmdArgs, { timeout: timeoutMs }, (err, stdout, stderr) => {
      if (err) return fail(new Error((stderr || err.message).trim()));
      ok(stdout.trim());
    });
  });
}

async function activateApp(appRef) {
  if (!appRef) return;
  if (appRef.startsWith("/")) {
    await sh("open", ["-a", appRef]).catch(() => {});
  } else {
    await sh("open", ["-b", appRef]).catch(() => {});
  }
  await sleep(600);
}

async function mcpCall(toolName, toolArgs, timeoutMs = 300000) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetch(MCP_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
      },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: Math.floor(Math.random() * 1e9),
        method: "tools/call",
        params: {
          name: toolName,
          arguments: toolArgs,
        },
      }),
      signal: controller.signal,
    });
    const text = await res.text();
    let json = null;
    try {
      json = JSON.parse(text);
    } catch {
      return { ok: false, error: `Invalid JSON (${res.status}): ${text.slice(0, 300)}` };
    }
    return { ok: res.ok && !json.error, status: res.status, json };
  } catch (e) {
    return { ok: false, error: e.name === "AbortError" ? "HTTP timeout/aborted" : e.message };
  } finally {
    clearTimeout(timer);
  }
}

async function checkHealth() {
  const res = await fetch(HEALTH_URL);
  if (!res.ok) throw new Error(`Health check failed: HTTP ${res.status}`);
  return await res.json();
}

async function stopTask(reason) {
  return await mcpCall("stop_task", { reason }, 10000).catch(() => null);
}

async function runOne(scenario) {
  const row = {
    id: scenario.id,
    instruction: scenario.instruction,
    started_at: new Date().toISOString(),
    pass: false,
    pass_s: null,
    total_s: null,
    steps: null,
    tokens: null,
    phase: null,
    readback_detail: null,
    tool_message: null,
    trajectory: [],
    error: null,
  };

  console.log(`\n========================================`);
  console.log(`[RUN] ${scenario.id}`);
  console.log(`      "${scenario.instruction}"`);

  try {
    // Ensure no leftover task is running
    await stopTask("bench pre-clean");
    await sleep(300);

    await scenario.setup();
    if (FRONT_APP_ON_START[scenario.id]) {
      await activateApp(FRONT_APP_ON_START[scenario.id]);
    }

    const pre = await scenario.readback();
    if (pre.pass) {
      throw new Error(`Pre-check unexpectedly passed before task started: ${pre.detail}`);
    }

    const t0 = Date.now();
    let taskDone = false;
    let taskResponse = null;

    // Launch run_desktop_task with ONLY the verbatim instruction (100% apples-to-apples).
    const taskPromise = mcpCall(
      "run_desktop_task",
      {
        goal: scenario.instruction,
        max_steps: maxSteps,
        include_screenshot: false,
        wait_if_busy: true,
      },
      (timeoutS + 30) * 1000
    ).then((res) => {
      taskDone = true;
      taskResponse = res;
      return res;
    });

    let passAt = null;
    let lastRb = pre;
    let doneAt = null;
    const deadline = t0 + timeoutS * 1000;

    while (Date.now() < deadline) {
      await sleep(POLL_MS);
      const checkAt = Date.now();
      let rb;
      try {
        rb = await scenario.readback();
      } catch (e) {
        rb = { pass: false, detail: `readback error: ${e.message}` };
      }
      lastRb = rb;

      if (rb.pass) {
        passAt = checkAt;
        row.pass = true;
        row.pass_s = +((passAt - t0) / 1000).toFixed(2);
        row.readback_detail = rb.detail;
        console.log(`  ✅ PASS at ${row.pass_s}s — ${rb.detail}`);
        // Give OhMyDive up to 5s to finish cleanly on its own; otherwise stop it so next scenario starts cleanly
        const waitEnd = Date.now() + 5000;
        while (!taskDone && Date.now() < waitEnd) await sleep(250);
        if (!taskDone) {
          await stopTask("benchmark readback already passed");
        }
        break;
      }

      if (taskDone) {
        doneAt ??= Date.now();
        // Grace period (6s for reminder quiet window / Apple Event flush, 3s otherwise)
        const graceMs = scenario.id === "reminder" ? 6500 : 3000;
        if (Date.now() - doneAt >= graceMs) {
          // One final readback after grace
          try {
            rb = await scenario.readback();
            lastRb = rb;
            if (rb.pass) {
              passAt = Date.now();
              row.pass = true;
              row.pass_s = +((passAt - t0) / 1000).toFixed(2);
              row.readback_detail = rb.detail;
              console.log(`  ✅ PASS (post-done grace) at ${row.pass_s}s — ${rb.detail}`);
            }
          } catch (e) {
            lastRb = { pass: false, detail: `readback error: ${e.message}` };
          }
          break;
        }
      }
    }

    if (!taskDone) {
      console.log(`  ⏱️ Timeout (${timeoutS}s) reached, stopping task...`);
      await stopTask(`benchmark timeout ${timeoutS}s`);
    }

    // Wait briefly for HTTP response to settle
    await Promise.race([taskPromise, sleep(5000)]);
    const totalMs = Date.now() - t0;
    row.total_s = +(totalMs / 1000).toFixed(2);

    if (!row.pass) {
      row.readback_detail = lastRb?.detail ?? "no readback";
      console.log(`  ❌ FAIL (${row.total_s}s) — readback: ${row.readback_detail}`);
    }

    // Parse structured output from MCP response
    const structured = taskResponse?.json?.result?.structuredContent;
    if (structured) {
      row.steps = structured.steps ?? null;
      row.tokens = structured.tokens ?? null;
      row.phase = structured.phase ?? null;
      row.tool_message = structured.message ?? null;
      row.trajectory = Array.isArray(structured.trajectory) ? structured.trajectory : [];
      if (structured.duration_ms != null) {
        row.tool_duration_s = +(structured.duration_ms / 1000).toFixed(2);
      }
    } else if (taskResponse?.error) {
      row.error = taskResponse.error;
    }

    console.log(
      `  [INFO] phase=${row.phase} steps=${row.steps} tokens=${row.tokens} msg=${(row.tool_message || "").slice(0, 120)}`
    );

    // Save last-run.log snapshot
    if (existsSync(RUN_LOG)) {
      copyFileSync(RUN_LOG, join(outDir, `${scenario.id}.run.log`));
    }
  } catch (e) {
    row.error = e.message;
    console.log(`  💥 ERROR: ${e.message}`);
  } finally {
    try {
      await scenario.reset();
    } catch (e) {
      row.reset_error = e.message;
      console.log(`  ⚠️ reset warning (${scenario.id}): ${e.message}`);
    }
  }

  return row;
}

async function main() {
  const health = await checkHealth();
  console.log(`OhMyDive MCP healthy: v${health.version} ax=${health.ax_trusted} screen=${health.screen_recording_granted}`);
  console.log(`Output dir: ${outDir} | timeout=${timeoutS}s | maxSteps=${maxSteps}`);

  const targets = only.length ? SCENARIOS.filter((s) => only.includes(s.id)) : SCENARIOS;
  if (!targets.length) {
    console.error("No matching scenarios.");
    process.exit(2);
  }

  const results = [];
  for (const scenario of targets) {
    const row = await runOne(scenario);
    results.push(row);
    writeFileSync(join(outDir, "results.json"), JSON.stringify({ health, timeoutS, maxSteps, results }, null, 2));
    await sleep(1000);
  }

  const passed = results.filter((r) => r.pass);
  const times = passed.map((r) => r.pass_s).sort((a, b) => a - b);
  const median =
    times.length === 0
      ? null
      : times.length % 2 === 1
      ? times[(times.length - 1) / 2]
      : +(((times[times.length / 2 - 1] + times[times.length / 2]) / 2)).toFixed(2);

  console.log(`\n================ SUMMARY ================`);
  console.log(`Pass rate: ${passed.length}/${results.length} | Median pass time: ${median ?? "N/A"}s`);
  for (const r of results) {
    const icon = r.pass ? "✅" : "❌";
    const t = r.pass ? `${r.pass_s}s` : `${r.total_s ?? "?"}s`;
    console.log(
      `${icon} ${r.id.padEnd(16)} ${t.padStart(7)}  steps=${String(r.steps ?? "-").padStart(2)}  ${r.readback_detail || r.error || ""}`
    );
  }
}

main().catch((e) => {
  console.error(e.stack || e.message);
  process.exit(1);
});
