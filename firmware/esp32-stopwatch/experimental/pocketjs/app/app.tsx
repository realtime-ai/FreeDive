import { Match, Show, Switch } from "solid-js";
import { Image, Text, View } from "@pocketjs/framework/solid/components";
import { onMount } from "@pocketjs/framework/solid/lifecycle";
import { idiv } from "@pocketjs/framework/solid/std";
import { battery, charging, connected, detail, hint, keyA, keyB, run, state, tapOrb, unpair } from "./app";

// 466 x 466 round AMOLED. Colours by state: blue waiting, teal ready, sky
// executing, amber approval, red stopped.
export default function App() {
  onMount(run);
  return (
    <View debugName="Dial" class="w-full h-full bg-[#030814] overflow-hidden">
      <View class="absolute left-[8] top-[8] w-[450] h-[450] rounded-full bg-gradient-to-b from-[#0B1E42] to-[#050B1A]" />
      <View
        class={
          state() === 0
            ? "absolute left-[8] top-[8] w-[450] h-[450] rounded-full border-[#1D4ED8] border-[5]"
            : state() === 1
              ? "absolute left-[8] top-[8] w-[450] h-[450] rounded-full border-[#14B8A6] border-[5]"
              : state() === 2
                ? "absolute left-[8] top-[8] w-[450] h-[450] rounded-full border-[#38BDF8] border-[5]"
                : state() === 3
                  ? "absolute left-[8] top-[8] w-[450] h-[450] rounded-full border-[#F59E0B] border-[5]"
                  : "absolute left-[8] top-[8] w-[450] h-[450] rounded-full border-[#EF4444] border-[5]"
        }
      />

      <View class="absolute left-0 top-[36] w-[466] h-[28] flex-row items-center justify-center gap-[8]">
        <View class={connected() ? "w-[10] h-[10] rounded-full bg-[#2DD4BF]" : "w-[10] h-[10] rounded-full bg-[#475569]"} />
        <Text class={connected() ? "text-base text-[#CBD5E1]" : "text-base text-[#64748B]"}>{connected() ? "蓝牙已连" : "蓝牙未连"}</Text>
        <View class="w-[34] h-[16] rounded-[5] border-[#64748B] border-[2] ml-[10]">
          <View
            class={
              charging()
                ? "absolute left-[4] top-[4] h-[8] rounded-[2] bg-[#22C55E]"
                : battery() > 20
                  ? "absolute left-[4] top-[4] h-[8] rounded-[2] bg-[#CBD5E1]"
                  : "absolute left-[4] top-[4] h-[8] rounded-[2] bg-[#EF4444]"
            }
            style={{ width: idiv(battery() * 26, 100) }}
          />
        </View>
        <Text class="text-base text-[#CBD5E1]">{battery()}%</Text>
      </View>

      <View class="absolute left-[167] top-[82] w-[132] h-[132]" focusable onPress={() => tapOrb()}>
        <Switch>
          <Match when={unpair() > 0}>
            <View class="absolute left-0 top-0 w-[132] h-[132] rounded-full border-[#1E293B] border-[8]" />
            <View
              class="absolute left-0 top-0 w-[132] h-[132] bg-[#F8FAFC] arc-start-[0] arc-sweep-[0] arc-width-[8]"
              style={{ arcSweep: idiv(unpair() * 360, 100) }}
            />
          </Match>
          <Match when={state() === 0}>
            <View class="absolute left-0 top-0 w-[132] h-[132] rounded-full border-[#172554] border-[6]" />
            <View class="absolute left-0 top-0 w-[132] h-[132] bg-[#3B82F6] arc-start-[0] arc-sweep-[80] arc-width-[6] animate-orbit-slow" />
          </Match>
          <Match when={state() === 1}>
            <View class="absolute left-0 top-0 w-[132] h-[132] rounded-full border-[#2DD4BF] border-[6] animate-breathe" />
          </Match>
          <Match when={state() === 2}>
            <View class="absolute left-0 top-0 w-[132] h-[132] rounded-full border-[#0C4A6E] border-[6]" />
            <View class="absolute left-0 top-0 w-[132] h-[132] bg-[#38BDF8] arc-start-[0] arc-sweep-[110] arc-width-[6] animate-orbit" />
          </Match>
          <Match when={state() === 3}>
            <View class="absolute left-0 top-0 w-[132] h-[132] rounded-full border-[#FBBF24] border-[8] animate-alert" />
          </Match>
          <Match when={state() === 4}>
            <View class="absolute left-0 top-0 w-[132] h-[132] rounded-full border-[#EF4444] border-[8]" />
          </Match>
        </Switch>
        <View
          class={
            state() === 0
              ? "absolute left-[16] top-[16] w-[100] h-[100] rounded-full bg-gradient-to-b from-[#2563EB] to-[#1E3A8A]"
              : state() === 1
                ? "absolute left-[16] top-[16] w-[100] h-[100] rounded-full bg-gradient-to-b from-[#14B8A6] to-[#115E59]"
                : state() === 2
                  ? "absolute left-[16] top-[16] w-[100] h-[100] rounded-full bg-gradient-to-b from-[#0EA5E9] to-[#075985]"
                  : state() === 3
                    ? "absolute left-[16] top-[16] w-[100] h-[100] rounded-full bg-gradient-to-b from-[#F59E0B] to-[#92400E]"
                    : "absolute left-[16] top-[16] w-[100] h-[100] rounded-full bg-gradient-to-b from-[#EF4444] to-[#7F1D1D]"
          }
        />
        <Image
          class="absolute left-[34] top-[34] w-[64] h-[64]"
          src={
            state() === 0
              ? "images/icon_wait.png"
              : state() === 1
                ? "images/icon_ready.png"
                : state() === 2
                  ? "images/icon_run.png"
                  : state() === 3
                    ? "images/icon_alert.png"
                    : "images/icon_stop.png"
          }
        />
      </View>

      <Image
        class="absolute left-[105] top-[224] w-[256] h-[64]"
        src={
          state() === 0
            ? "images/title_wait.png"
            : state() === 1
              ? "images/title_ready.png"
              : state() === 2
                ? "images/title_run.png"
                : state() === 3
                  ? "images/title_alert.png"
                  : "images/title_stop.png"
        }
      />
      <View class="absolute left-[43] top-[284] w-[380] h-[30] items-center justify-center overflow-hidden">
        <Text class={state() === 3 ? "text-xl text-[#FCD34D]" : "text-xl text-[#E2E8F0]"}>{detail()}</Text>
      </View>
      <View class="absolute left-[53] top-[316] w-[360] h-[26] items-center justify-center overflow-hidden">
        <Text class="text-base text-[#94A3B8]">{hint()}</Text>
      </View>

      <View
        class={
          state() === 3
            ? "absolute left-[92] top-[354] w-[134] h-[46] rounded-full bg-[#F59E0B] items-center justify-center"
            : keyA()
              ? "absolute left-[92] top-[354] w-[134] h-[46] rounded-full bg-[#854D0E] items-center justify-center"
              : "absolute left-[92] top-[354] w-[134] h-[46] rounded-full bg-[#2A2310] items-center justify-center"
        }
      >
        <Text class={state() === 3 ? "text-xl text-[#1C1203]" : state() === 4 ? "text-xl text-[#64748B]" : "text-xl text-[#FDE68A]"}>{state() === 3 ? "A 允许" : state() === 4 ? "A 已锁定" : "A 测试点"}</Text>
      </View>
      <View
        class={
          state() === 4
            ? "absolute left-[240] top-[354] w-[134] h-[46] rounded-full bg-[#2563EB] items-center justify-center"
            : keyB()
              ? "absolute left-[240] top-[354] w-[134] h-[46] rounded-full bg-[#1D4ED8] items-center justify-center"
              : "absolute left-[240] top-[354] w-[134] h-[46] rounded-full bg-[#10203F] items-center justify-center"
        }
      >
        <Text class="text-xl text-[#DBEAFE]">{state() === 4 ? "B 恢复" : "B 急停"}</Text>
      </View>
      <Show when={charging()}>
        <View class="absolute left-[203] top-[416] w-[60] h-[4] rounded-[2] bg-[#22C55E]" />
      </Show>
    </View>
  );
}
