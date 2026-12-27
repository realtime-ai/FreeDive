// Root model: copies the native state into signals once per frame.
import { createSignal } from "solid-js";
import { frames, type f32, type f64, type i32 } from "@pocketjs/framework/solid/std";
import * as device from "./device";

export const [state, setState] = createSignal<i32>(0);
export const [connected, setConnected] = createSignal<boolean>(false);
export const [battery, setBattery] = createSignal<i32>(0);
export const [charging, setCharging] = createSignal<boolean>(false);
export const [actions, setActions] = createSignal<i32>(0);
export const [detail, setDetail] = createSignal<string>("");
export const [hint, setHint] = createSignal<string>("");
export const [keyA, setKeyA] = createSignal<boolean>(false);
export const [keyB, setKeyB] = createSignal<boolean>(false);
export const [unpair, setUnpair] = createSignal<i32>(0);

function refresh(): void {
  setState(device.dialState);
  setConnected(device.bleConnected);
  setBattery(device.batteryLevel);
  setCharging(device.charging);
  setActions(device.actionCount);
  setKeyA(device.keyA);
  setKeyB(device.keyB);
  setUnpair(device.unpairPercent);
  if (device.unpairPercent > 0) {
    setDetail("继续按住 A + B");
    setHint("满 3 秒清除全部蓝牙配对");
    return;
  }
  switch (device.dialState) {
    case 0:
      setDetail(device.lastAction === "" ? "在 iPhone 蓝牙中配对" : device.lastAction);
      setHint("设备名 OhMyDive Click");
      break;
    case 3:
      setDetail(device.approvalApp === "" ? "高危操作" : device.approvalApp);
      setHint(device.approvalLabel);
      break;
    case 4:
      setDetail("硬件输出已锁定");
      setHint("按蓝色 B 键恢复待命");
      break;
    default:
      setDetail(device.lastAction === "" ? "等待指令" : device.lastAction);
      setHint(`已执行 ${device.actionCount} 次`);
      break;
  }
}

export async function run(): Promise<void> {
  // Compiled models admit bounded loops only; this one outlives the device uptime.
  for (let step: i32 = 0; step < 2147483647; step++) {
    refresh();
    await frames(1);
  }
}

/** Tapping the orb sends a centre test tap, as on the standard dial. */
export function tapOrb(): void {
  if (device.dialState === 1) {
    device.requestCalibrate();
  }
}

export function hostNumber(name: string, value: f64): void {
  device.hostNumber(name, value);
}

export function hostText(name: string, value: string): void {
  device.hostText(name, value);
}

export function hostArray(name: string, values: f32[]): void {
  device.hostArray(name, values);
}

export function hostEvent(name: string, value: f64): void {
  device.hostEvent(name, value);
}

export function takeRequests(): string[] {
  return device.takeRequests();
}
