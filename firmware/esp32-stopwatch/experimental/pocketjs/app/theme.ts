import type { AnimationTheme } from "@pocketjs/framework/host-config";

// The StopWatch repaints on the CPU. Only the small comet tile moves along the
// bezel and only the orb area pulses; full-panel layers stay still.
export default {
  keyframes: {
    orbit: { from: { transform: "rotate(0deg)" }, to: { transform: "rotate(360deg)" } },
    breathe: { "0%": { opacity: 0.15 }, "50%": { opacity: 0.8 }, "100%": { opacity: 0.15 } },
  },
  animation: {
    orbit: "orbit 1.6s linear infinite",
    "orbit-slow": "orbit 4s linear infinite",
    breathe: "breathe 2.8s ease-in-out infinite",
    alert: "breathe 0.9s ease-in-out infinite",
  },
} satisfies AnimationTheme;
