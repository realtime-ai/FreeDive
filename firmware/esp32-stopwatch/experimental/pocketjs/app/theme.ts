import type { AnimationTheme } from "@pocketjs/framework/host-config";

// The StopWatch repaints on the CPU, so looping motion stays inside the 132 px
// orb in the middle of the dial; the outer ring only changes colour.
export default {
  keyframes: {
    orbit: { from: { transform: "rotate(0deg)" }, to: { transform: "rotate(360deg)" } },
    breathe: { "0%": { opacity: 0.35 }, "50%": { opacity: 0.9 }, "100%": { opacity: 0.35 } },
  },
  animation: {
    orbit: "orbit 1.1s linear infinite",
    "orbit-slow": "orbit 2.6s linear infinite",
    breathe: "breathe 2.4s ease-in-out infinite",
    alert: "breathe 0.8s ease-in-out infinite",
  },
} satisfies AnimationTheme;
