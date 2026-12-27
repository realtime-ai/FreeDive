import { defineHostConfig } from "@pocketjs/framework/host-config";
import { defineNativeModule } from "@pocketjs/targets/core";
import { m5stackStopwatch, m5stackStopwatchHost } from "@pocketjs/targets/m5stack-stopwatch";
import theme from "./theme.ts";

const dial = defineNativeModule({
  id: "ohmydive-dial",
  root: import.meta.dir,
  depends: [m5stackStopwatchHost],
  espIdf: {
    components: ["../native/ohmydive_dial"],
    requires: ["ohmydive_dial"],
    partitions: "../partitions.csv",
    sdkconfigDefaults: ["../sdkconfig.defaults"],
  },
  hooks: {
    headers: ["ohmydive_dial.h"],
    init: "ohmydive_dial_init",
    onRequest: "ohmydive_dial_on_request",
  },
  bridge: {
    fields: [
      "dialState",
      "bleConnected",
      "hidReady",
      "batteryLevel",
      "charging",
      "actionCount",
      "lastAction",
      "approvalApp",
      "approvalLabel",
      "keyA",
      "keyB",
      "unpairPercent",
    ],
  },
});

export default defineHostConfig({
  host: m5stackStopwatch.compose({
    // AOT: no JavaScript engine on the device. "js" is used by tools/preview.ts.
    mode: process.env.POCKET_MODE === "js" ? "js" : "aot",
    modules: [dial],
    aot: { images: "in-place", textureBudget: 1024 * 1024 },
  }),
  app: {
    id: "ai.realtime.ohmydive.dial",
    title: "OhMyDive Dial",
    version: "0.1.0",
    entry: "main.tsx",
    output: "ohmydive-dial",
    framework: "solid",
    viewport: { fixed: { logical: [466, 466], presentation: "native" } },
    features: ["input.touch", "text.glyphs.baked"],
    fonts: { regular: "fonts/NotoSansSC-Regular.otf" },
    theme,
    tickHz: 60,
    aot: true,
    model: "compiled",
  },
});
