// Renders each dial state with the PocketJS simulator (no board needed):
//   bun run preview        -> .build/preview/<state>.png
// These are simulator pictures, not photographs of a device.
import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { deflateSync } from "node:zlib";

const root = resolve(import.meta.dir, "..");
const out = join(root, ".build/preview");
const framework = join(root, "node_modules/@pocketjs/framework");
const js = join(out, "ohmydive-dial.js");
const pak = join(out, "ohmydive-dial.pak");
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });

// The npm framework package lacks the QuickJS bytecode compiler, so packing
// app.pkb fails at the end; the simulator needs only the .js and .pak before it.
const compiled = Bun.spawnSync(
  [
    "bun", join(framework, "tools/pocket.ts"), "compile",
    "--config", join(root, "app/pocket.host.config.ts"),
    "--outdir", out, "--output", join(out, "app.pkb"),
  ],
  { env: { ...process.env, POCKET_MODE: "js" }, stdout: "pipe", stderr: "pipe" },
);
if (!existsSync(js) || !existsSync(pak)) {
  console.error(compiled.stdout.toString() + compiled.stderr.toString());
  process.exit(1);
}

const numbers = new Map<string, number>();
const texts = new Map<string, string>();
(globalThis as Record<string, unknown>).pocketDevice = {
  mode: "js",
  sync(number: (n: string, v: number) => void, text: (n: string, v: string) => void): number {
    const calls = numbers.size + texts.size;
    for (const [name, value] of numbers) number(name, value);
    for (const [name, value] of texts) text(name, value);
    numbers.clear();
    texts.clear();
    return calls;
  },
  request: () => true,
  textures: () => 0,
};

(globalThis as { __POCKET_TICK_HZ__?: number }).__POCKET_TICK_HZ__ = 60;
const { bootBundle } = await import(join(framework, "programs/sim/sim.ts"));
const world = await bootBundle({
  js,
  pak,
  hz: 60,
  wasm: join(framework, "platforms/web/pocketjs.wasm"),
  viewport: { width: 466, height: 466, rasterDensity: 1 },
});

function png(width: number, height: number, rgba: Uint8Array): Buffer {
  const raw = Buffer.alloc((width * 4 + 1) * height);
  for (let y = 0; y < height; y++) {
    raw.set(rgba.subarray(y * width * 4, (y + 1) * width * 4), y * (width * 4 + 1) + 1);
  }
  const chunk = (type: string, data: Buffer) => {
    const body = Buffer.concat([Buffer.from(type), data]);
    const head = Buffer.alloc(4);
    const crc = Buffer.alloc(4);
    head.writeUInt32BE(data.length);
    crc.writeUInt32BE(Bun.hash.crc32(body));
    return Buffer.concat([head, body, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr.set([8, 6, 0, 0, 0], 8);
  const magic = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);
  return Buffer.concat([magic, chunk("IHDR", ihdr), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

function shot(name: string, values: Record<string, number | string>): void {
  for (const [key, value] of Object.entries(values)) {
    if (typeof value === "number") numbers.set(key, value);
    else texts.set(key, value);
  }
  for (let i = 0; i < 50; i++) {
    if (!world.step({ buttons: 0 })) throw new Error(world.failure?.stack ?? "guest failed");
  }
  const picture = world.pixels();
  const rgba = new Uint8Array(picture.rgba);
  // Round panel: transparent outside the inscribed circle.
  for (let y = 0; y < 466; y++) {
    for (let x = 0; x < 466; x++) {
      const distance = Math.hypot(x + 0.5 - 233, y + 0.5 - 233);
      rgba[(y * 466 + x) * 4 + 3] = Math.round(255 * Math.min(1, Math.max(0, 233.5 - distance)));
    }
  }
  writeFileSync(join(out, `${name}.png`), png(466, 466, rgba));
  console.log(`.build/preview/${name}.png`);
}

shot("waiting", { dialState: 0, batteryLevel: 86 });
shot("ready", { dialState: 1, bleConnected: 1, hidReady: 1, actionCount: 12, lastAction: "点「发送」" });
shot("executing", { dialState: 2, lastAction: "点「微信」" });
shot("approval", { dialState: 3, approvalApp: "支付宝", approvalLabel: "确认转账 ¥200.00" });
shot("stopped", { dialState: 4, batteryLevel: 18 });
shot("unpair", { dialState: 1, unpairPercent: 60, keyA: 1, keyB: 1, batteryLevel: 86, charging: 1 });
