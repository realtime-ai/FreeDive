// Values published by native/ohmydive_dial, by field name, and the requests the
// UI may send back. The UI only displays state: approving an action and the
// emergency stop are handled natively, from the physical keys.
import { clear, copy, i32, push, type f32, type f64 } from "@pocketjs/framework/solid/std";

/** 0 waiting for BLE, 1 ready, 2 executing, 3 awaiting approval, 4 stopped. */
export let dialState: i32 = 0;
export let bleConnected: boolean = false;
export let hidReady: boolean = false;
export let batteryLevel: i32 = 0;
export let charging: boolean = false;
export let actionCount: i32 = 0;
export let lastAction: string = "";
export let approvalApp: string = "";
export let approvalLabel: string = "";
export let keyA: boolean = false;
export let keyB: boolean = false;
/** Progress of the A + B hold that clears the pairings, 0..100. */
export let unpairPercent: i32 = 0;

export let requests: string[] = [];

export function requestCalibrate(): void {
  push(requests, "calibrate");
}

export function hostNumber(name: string, value: f64): void {
  switch (name) {
    case "dialState":
      dialState = i32(value);
      break;
    case "bleConnected":
      bleConnected = value !== 0.0;
      break;
    case "hidReady":
      hidReady = value !== 0.0;
      break;
    case "batteryLevel":
      batteryLevel = i32(value);
      break;
    case "charging":
      charging = value !== 0.0;
      break;
    case "actionCount":
      actionCount = i32(value);
      break;
    case "keyA":
      keyA = value !== 0.0;
      break;
    case "keyB":
      keyB = value !== 0.0;
      break;
    case "unpairPercent":
      unpairPercent = i32(value);
      break;
    default:
      break;
  }
}

export function hostText(name: string, value: string): void {
  switch (name) {
    case "lastAction":
      lastAction = value;
      break;
    case "approvalApp":
      approvalApp = value;
      break;
    case "approvalLabel":
      approvalLabel = value;
      break;
    default:
      break;
  }
}

export function hostArray(name: string, values: f32[]): void {}

export function hostEvent(name: string, value: f64): void {}

export function takeRequests(): string[] {
  const taken = copy(requests);
  clear(requests);
  return taken;
}
