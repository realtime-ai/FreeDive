import { Match, Show, Switch } from "solid-js";
import { Image, Text, View } from "@pocketjs/framework/solid/components";
import { onMount } from "@pocketjs/framework/solid/lifecycle";
import { idiv } from "@pocketjs/framework/solid/std";
import { battery, charging, connected, detail, hint, keyA, keyB, run, state, tapOrb, unpair } from "./app";

// 466 x 466 round AMOLED on pure black. Back to front: glow, bezel ring and
// comet, status row, orb, text, key hints. Artwork: tools/render_assets.py.
export default function App() {
  onMount(run);
  return (
    <View debugName="Dial" class="w-full h-full bg-[#000000] overflow-hidden">
      <Image class="absolute left-0 top-0 w-[466] h-[466]" src={state() === 0 ? "images/glow_wait.png" : state() === 1 ? "images/glow_ready.png" : state() === 2 ? "images/glow_run.png" : state() === 3 ? "images/glow_alert.png" : "images/glow_stop.png"} />

      <View class={state() === 0 ? "absolute left-[6] top-[6] w-[454] h-[454] rounded-full border-[#1B2559] border-[3]" : state() === 1 ? "absolute left-[6] top-[6] w-[454] h-[454] rounded-full border-[#14C8A0] border-[3]" : state() === 2 ? "absolute left-[6] top-[6] w-[454] h-[454] rounded-full border-[#0B2F5E] border-[3]" : state() === 3 ? "absolute left-[6] top-[6] w-[454] h-[454] rounded-full border-[#FFA51F] border-[8]" : "absolute left-[6] top-[6] w-[454] h-[454] rounded-full border-[#FF4A4A] border-[8]"} />
      <Show when={state() === 0 && unpair() === 0}>
        <View class="absolute left-0 top-0 w-[466] h-[466] animate-orbit-slow">
          <Image class="absolute left-[7] top-0 w-[256] h-[64]" src="images/comet_wait.png" />
        </View>
      </Show>
      <Show when={state() === 2 && unpair() === 0}>
        <View class="absolute left-0 top-0 w-[466] h-[466] animate-orbit">
          <Image class="absolute left-[7] top-0 w-[256] h-[64]" src="images/comet_run.png" />
        </View>
      </Show>
      <Show when={unpair() > 0}>
        <View
          class="absolute left-[6] top-[6] w-[454] h-[454] bg-[#F8FAFC] arc-start-[0] arc-sweep-[0] arc-width-[8]"
          style={{ arcSweep: idiv(unpair() * 360, 100) }}
        />
      </Show>

      <View class="absolute left-0 top-[34] w-[466] h-[28] flex-row items-center justify-center gap-[8]">
        <View class={connected() ? "w-[8] h-[8] rounded-full bg-[#34E3BE]" : "w-[8] h-[8] rounded-full bg-[#64748B]"} />
        <View class="w-[30] h-[14] rounded-[5] border-[#94A3B8] border-[2] ml-[4]">
          <View
            class={
              charging()
                ? "absolute left-[3] top-[3] h-[8] rounded-[2] bg-[#34E36F]"
                : battery() > 20
                  ? "absolute left-[3] top-[3] h-[8] rounded-[2] bg-[#E2E8F0]"
                  : "absolute left-[3] top-[3] h-[8] rounded-[2] bg-[#FF4A4A]"
            }
            style={{ width: idiv(battery() * 24, 100) }}
          />
        </View>
        <Text class={battery() > 20 ? "text-xl text-[#CBD5E1]" : "text-xl text-[#FF8A8A]"}>{battery()}%</Text>
      </View>

      <View class="absolute left-[143] top-[66] w-[180] h-[180]" focusable onPress={() => tapOrb()}>
        <Switch>
          <Match when={state() === 1}>
            <View class="absolute left-0 top-0 w-[180] h-[180] rounded-full border-[#5EEAD4] border-[3] animate-breathe" />
          </Match>
          <Match when={state() === 3}>
            <View class="absolute left-0 top-0 w-[180] h-[180] rounded-full border-[#FFD27A] border-[5] animate-alert" />
          </Match>
        </Switch>
        <Image class="absolute left-[10] top-[10] w-[160] h-[160]" src={state() === 0 ? "images/orb_wait.png" : state() === 1 ? "images/orb_ready.png" : state() === 2 ? "images/orb_run.png" : state() === 3 ? "images/orb_alert.png" : "images/orb_stop.png"} />
        <Image class="absolute left-[58] top-[58] w-[64] h-[64]" src={state() === 0 ? "images/icon_wait.png" : state() === 1 ? "images/icon_ready.png" : state() === 2 ? "images/icon_run.png" : state() === 3 ? "images/icon_alert.png" : "images/icon_stop.png"} />
      </View>

      <Image class="absolute left-[105] top-[240] w-[256] h-[64]" src={state() === 0 ? "images/title_wait.png" : state() === 1 ? "images/title_ready.png" : state() === 2 ? "images/title_run.png" : state() === 3 ? "images/title_alert.png" : "images/title_stop.png"} />
      <View class="absolute left-[33] top-[303] w-[400] h-[28] items-center justify-center overflow-hidden">
        <Text class={state() === 3 ? "text-xl text-[#FFD27A]" : "text-xl text-[#E2E8F0]"}>{detail()}</Text>
      </View>
      <View class="absolute left-[53] top-[332] w-[360] h-[28] items-center justify-center overflow-hidden">
        <Text class={state() === 3 ? "text-xl text-[#FFFFFF]" : "text-xl text-[#8593A8]"}>{hint()}</Text>
      </View>

      <View
        class={
          state() === 3
            ? "absolute left-[117] top-[368] w-[112] h-[40] rounded-full bg-[#FFA51F] items-center justify-center"
            : keyA()
              ? "absolute left-[117] top-[368] w-[112] h-[40] rounded-full bg-[#8A5A08] items-center justify-center"
              : "absolute left-[117] top-[368] w-[112] h-[40] rounded-full items-center justify-center"
        }
      >
        <Text class={state() === 3 ? "text-xl text-[#1C1203]" : state() === 4 ? "text-xl text-[#64748B]" : "text-xl text-[#FFD27A]"}>{state() === 3 ? "A 允许" : state() === 4 ? "A 已锁定" : "A 测试点"}</Text>
      </View>
      <View
        class={
          state() === 4
            ? "absolute left-[237] top-[368] w-[112] h-[40] rounded-full bg-[#3B6BFF] items-center justify-center"
            : keyB()
              ? "absolute left-[237] top-[368] w-[112] h-[40] rounded-full bg-[#2347B8] items-center justify-center"
              : "absolute left-[237] top-[368] w-[112] h-[40] rounded-full items-center justify-center"
        }
      >
        <Text class={state() === 4 || keyB() ? "text-xl text-[#FFFFFF]" : "text-xl text-[#8FB0FF]"}>{state() === 4 ? "B 恢复" : "B 急停"}</Text>
      </View>
      <Show when={state() < 3 && !keyA() && !keyB()}>
        <View class="absolute left-[232] top-[380] w-[2] h-[16] bg-[#334155]" />
      </Show>
    </View>
  );
}
