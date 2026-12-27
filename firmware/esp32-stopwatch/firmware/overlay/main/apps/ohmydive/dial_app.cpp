#include "dial_app.h"
#include "action_protocol.h"
#include "ble_hid_service.h"

#include <hal/hal.h>
#include <ssid_manager.h>
#include <esp_heap_caps.h>
#include <esp_timer.h>

#include <cmath>
#include <cstdio>
#include <memory>
#include <string>

namespace ohmydive {
namespace {

enum class DialState {
    WaitingBLE,
    Ready,
    Executing,
    AwaitingApproval,
    EmergencyStopped,
};

DialState g_state = DialState::WaitingBLE;
std::string g_headline = "OhMyDive Click";
std::string g_subline = "请在 iPhone 蓝牙中配对";
std::string g_last_action = "等待指令…";
std::string g_approval_id;
std::string g_approval_app;
std::string g_approval_label;

std::unique_ptr<LGFX_Sprite> g_canvas;
uint32_t g_last_render_ms = 0;
uint32_t g_last_batt_ms = 0;
uint32_t g_combo_hold_start = 0;
bool g_combo_fired = false;
bool g_last_touching = false;

void publish_status()
{
    auto st = ble::get_status();
    auto wifi = GetHAL().getWifiStatus();
    char buf[512];
    std::snprintf(
        buf, sizeof(buf),
        "{\"t\":\"status\",\"product\":\"OhMyDive-Click\",\"hw\":\"M5StopWatch-ESP32S3\","
        "\"ble_connected\":%s,\"ble_encrypted\":%s,\"hid_ready\":%s,"
        "\"sub_touch\":%s,\"sub_kbd\":%s,\"sub_consumer\":%s,\"sub_mouse\":%s,"
        "\"gatt_sub\":%s,\"emergency_stopped\":%s,\"wifi\":%s,\"battery\":%u,\"actions\":%lu,\"heap\":%u}",
        st.connected ? "true" : "false",
        st.encrypted ? "true" : "false",
        st.hid_ready ? "true" : "false",
        st.sub_touch ? "true" : "false",
        st.sub_kbd ? "true" : "false",
        st.sub_consumer ? "true" : "false",
        st.sub_mouse ? "true" : "false",
        st.gatt_subscribed ? "true" : "false",
        st.emergency_stopped ? "true" : "false",
        wifi.connected ? "true" : "false",
        static_cast<unsigned>(GetHAL().getBatteryLevel()),
        static_cast<unsigned long>(st.actions_sent),
        static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_INTERNAL)));
    ble::send_event(buf);
}

void draw_dial(uint32_t now)
{
    if (!g_canvas) return;
    if (now - g_last_render_ms < 120) return;
    g_last_render_ms = now;

    auto st = ble::get_status();
    auto wifi = GetHAL().getWifiStatus();
    uint8_t batt = GetHAL().getBatteryLevel();

    // Update ready/waiting state smoothly when not stopped or waiting for approval
    if (st.emergency_stopped) {
        g_state = DialState::EmergencyStopped;
    } else if (g_state != DialState::AwaitingApproval && g_state != DialState::Executing) {
        g_state = st.hid_ready ? DialState::Ready : DialState::WaitingBLE;
    }

    // Palette matching OhMyDive Deep-Dive Ocean Glass
    const uint32_t kBg       = 0x07142Eu;
    const uint32_t kRingIdle = 0x1860C7u;
    const uint32_t kRingOk   = 0x2DD4BFu;
    const uint32_t kRingWarn = 0xF59E0Bu;
    const uint32_t kRingStop = 0xEF4444u;
    const uint32_t kTextMain = 0xF8FAFCu;
    const uint32_t kTextMute = 0x94A3B8u;

    uint32_t accent = kRingIdle;
    const char* badge = "等待蓝牙配对";
    if (g_state == DialState::Ready) {
        accent = kRingOk;
        badge = "BLE HID 0x0D 就绪";
    } else if (g_state == DialState::Executing) {
        accent = 0x38BDF8u;
        badge = "正在执行动作";
    } else if (g_state == DialState::AwaitingApproval) {
        accent = kRingWarn;
        badge = "高危操作 · 等待确认";
    } else if (g_state == DialState::EmergencyStopped) {
        accent = kRingStop;
        badge = "已物理急停锁定";
    }

    g_canvas->fillScreen(kBg);

    // Outer ambient status ring (466x466 round AMOLED)
    g_canvas->drawArc(233, 233, 224, 214, 0, 360, accent);
    g_canvas->drawCircle(233, 233, 206, 0x1E3A6Eu);

    // Top status strip: BLE / Wi-Fi / Battery
    g_canvas->setFont(&fonts::efontCN_16);
    g_canvas->setTextDatum(MC_DATUM);
    g_canvas->setTextColor(st.hid_ready ? kRingOk : kTextMute, kBg);
    g_canvas->drawString(st.hid_ready ? "BLE✓" : "BLE…", 168, 72);

    g_canvas->setTextColor(wifi.connected ? 0x38BDF8u : kTextMute, kBg);
    g_canvas->drawString(wifi.connected ? "WiFi✓" : "WiFi-", 233, 72);

    char batt_buf[16];
    std::snprintf(batt_buf, sizeof(batt_buf), "%u%%", static_cast<unsigned>(batt));
    g_canvas->setTextColor(batt > 20 ? kTextMain : kRingStop, kBg);
    g_canvas->drawString(batt_buf, 298, 72);

    // Status pill
    g_canvas->fillRoundRect(118, 108, 230, 36, 18, accent);
    g_canvas->setFont(&fonts::efontCN_16);
    g_canvas->setTextColor(0x06101Fu, accent);
    g_canvas->drawString(badge, 233, 126);

    // Center headline & detail
    g_canvas->setFont(&fonts::efontCN_24);
    g_canvas->setTextColor(kTextMain, kBg);
    if (g_state == DialState::AwaitingApproval) {
        g_canvas->drawString(g_approval_app.empty() ? "高危确认" : g_approval_app.c_str(), 233, 198);
        g_canvas->setFont(&fonts::efontCN_16);
        g_canvas->setTextColor(kRingWarn, kBg);
        g_canvas->drawString(g_approval_label.c_str(), 233, 240);
    } else if (g_state == DialState::EmergencyStopped) {
        g_canvas->drawString("硬件输出已锁死", 233, 204);
        g_canvas->setFont(&fonts::efontCN_16);
        g_canvas->setTextColor(kTextMute, kBg);
        g_canvas->drawString("按蓝色 B 键恢复待命", 233, 244);
    } else {
        g_canvas->drawString(g_headline.c_str(), 233, 196);
        g_canvas->setFont(&fonts::efontCN_16);
        g_canvas->setTextColor(0x7DD3FCu, kBg);
        g_canvas->drawString(g_last_action.c_str(), 233, 242);
    }

    // Counter line
    char count_buf[48];
    std::snprintf(count_buf, sizeof(count_buf), "已执行 %lu 次 · 轻点表盘测靶心", static_cast<unsigned long>(st.actions_sent));
    g_canvas->setFont(&fonts::efontCN_16);
    g_canvas->setTextColor(kTextMute, kBg);
    g_canvas->drawString(count_buf, 233, 292);

    // Bottom physical button hints (Yellow A / Blue B)
    g_canvas->fillRoundRect(76, 338, 146, 44, 22, 0x3A2E0Au);
    g_canvas->drawRoundRect(76, 338, 146, 44, 22, 0xF59E0Bu);
    g_canvas->setFont(&fonts::efontCN_16);
    g_canvas->setTextColor(0xFDE68Au, 0x3A2E0Au);
    g_canvas->drawString(g_state == DialState::AwaitingApproval ? "A 允许" : "A 测试点", 149, 360);

    g_canvas->fillRoundRect(244, 338, 146, 44, 22, 0x2A1215u);
    g_canvas->drawRoundRect(244, 338, 146, 44, 22, 0xEF4444u);
    g_canvas->setTextColor(0xFCA5A5u, 0x2A1215u);
    g_canvas->drawString(g_state == DialState::EmergencyStopped ? "B 恢复" : "B 急停", 317, 360);

    g_canvas->pushSprite(0, 0);
}

void handle_command(const std::string& raw_json)
{
    proto::Command cmd{};
    if (!proto::parse_command_json(raw_json, cmd)) {
        ble::send_event(proto::make_receipt_json("", false, "invalid_json_or_out_of_bounds", 0));
        return;
    }

    if (cmd.kind == proto::ActionKind::EmergencyStop) {
        ble::trigger_emergency_stop();
        GetHAL().vibrate(250, 100);
        g_last_action = "收到远程急停指令";
        g_last_render_ms = 0;
        return;
    }

    if (cmd.kind == proto::ActionKind::Resume) {
        ble::clear_emergency_stop();
        g_state = DialState::Ready;
        g_last_action = "已恢复待命";
        g_last_render_ms = 0;
        return;
    }

    if (cmd.kind == proto::ActionKind::Status) {
        publish_status();
        return;
    }

    if (cmd.kind == proto::ActionKind::WifiConfig) {
        if (!cmd.ssid.empty()) {
            SsidManager::GetInstance().AddSsid(cmd.ssid, cmd.password);
            GetHAL().setWifiEnabled(true, true);
            ble::send_event(proto::make_receipt_json(cmd.id, true, "wifi_saved", 5));
            g_last_action = "已保存 Wi-Fi: " + cmd.ssid;
            g_last_render_ms = 0;
        }
        return;
    }

    if (cmd.kind == proto::ActionKind::ApprovalPrompt) {
        g_state = DialState::AwaitingApproval;
        g_approval_id = cmd.id;
        g_approval_app = cmd.app_name;
        g_approval_label = cmd.label.empty() ? "高危动作确认" : cmd.label;
        GetHAL().vibrate(180, 90);
        g_last_render_ms = 0;
        return;
    }

    if (ble::get_status().emergency_stopped) {
        ble::send_event(proto::make_receipt_json(cmd.id, false, "emergency_stopped", 0));
        return;
    }

    int64_t t0 = esp_timer_get_time();
    g_state = DialState::Executing;
    bool ok = false;
    std::string desc;

    switch (cmd.kind) {
    case proto::ActionKind::Tap: {
        char buf[64];
        std::snprintf(buf, sizeof(buf), "点击 (%.2f, %.2f)", cmd.x, cmd.y);
        desc = cmd.label.empty() ? std::string(buf) : ("点「" + cmd.label + "」");
        g_last_action = desc;
        g_last_render_ms = 0;
        draw_dial(GetHAL().millis());
        ok = ble::send_tap(cmd.x, cmd.y);
        break;
    }
    case proto::ActionKind::Calibrate: {
        desc = "靶心校准 (0.50, 0.50)";
        g_last_action = desc;
        ok = ble::send_tap(0.5, 0.5);
        break;
    }
    case proto::ActionKind::LongPress: {
        desc = "长按屏幕";
        g_last_action = desc;
        ok = ble::send_long_press(cmd.x, cmd.y, cmd.duration_ms);
        break;
    }
    case proto::ActionKind::Swipe: {
        desc = "滑动手势";
        g_last_action = desc;
        ok = ble::send_swipe(cmd.x, cmd.y, cmd.to_x, cmd.to_y, cmd.duration_ms);
        break;
    }
    case proto::ActionKind::Hotkey: {
        desc = "快捷键";
        g_last_action = desc;
        ok = ble::send_hotkey(cmd.keys);
        break;
    }
    case proto::ActionKind::Home: {
        desc = "返回主屏幕";
        g_last_action = desc;
        ok = ble::send_home();
        break;
    }
    case proto::ActionKind::TypeText: {
        desc = "Unicode 输入";
        g_last_action = desc;
        ok = ble::send_text_unicode(cmd.text);
        break;
    }
    default:
        break;
    }

    int latency_ms = static_cast<int>((esp_timer_get_time() - t0) / 1000);
    g_state = ble::get_status().hid_ready ? DialState::Ready : DialState::WaitingBLE;
    g_last_render_ms = 0;
    ble::send_event(proto::make_receipt_json(cmd.id, ok, ok ? desc : "hid_not_ready", latency_ms));
}

void handle_buttons_and_touch(uint32_t now)
{
    auto& hal = GetHAL();
    hal.updateButtonStates();

    // A + B simultaneous 3-second hold -> clear BLE bonds (for switching phones / refreshing iOS HID cache)
    if (hal.btnA.isPressed() && hal.btnB.isPressed()) {
        if (g_combo_hold_start == 0) g_combo_hold_start = now;
        if (!g_combo_fired && now - g_combo_hold_start >= 3000) {
            g_combo_fired = true;
            ble::forget_all_bonds();
            hal.vibrate(200, 100);
            g_last_action = "已清除蓝牙配对，可重新配对";
            g_last_render_ms = 0;
        }
        return;
    } else {
        g_combo_hold_start = 0;
        g_combo_fired = false;
    }

    // Blue Button B: Physical Emergency Stop / Resume
    if (hal.btnB.wasClicked()) {
        if (ble::get_status().emergency_stopped) {
            ble::clear_emergency_stop();
            hal.vibrate(60, 60);
            g_state = ble::get_status().hid_ready ? DialState::Ready : DialState::WaitingBLE;
            g_last_action = "已手动解除急停";
        } else {
            ble::trigger_emergency_stop();
            hal.vibrate(250, 100);
            g_state = DialState::EmergencyStopped;
            g_last_action = "物理按键 B 已急停";
        }
        g_last_render_ms = 0;
    }

    // Yellow Button A: Physical Approval OR Calibration Tap (long press -> Cmd+Space Spotlight test)
    if (hal.btnA.wasHold()) {
        if (!ble::get_status().emergency_stopped) {
            bool ok = ble::send_hotkey({"cmd", "space"});
            hal.vibrate(50, 70);
            g_last_action = ok ? "已发 Cmd+Space" : "蓝牙未就绪";
            g_last_render_ms = 0;
        }
    } else if (hal.btnA.wasClicked()) {
        if (g_state == DialState::AwaitingApproval) {
            char buf[160];
            std::snprintf(buf, sizeof(buf), "{\"t\":\"approval_decision\",\"id\":\"%s\",\"decision\":\"allow_once\"}",
                          proto::escape_json(g_approval_id).c_str());
            ble::send_event(buf);
            hal.vibrate(80, 80);
            g_state = DialState::Ready;
            g_last_action = "已按 A 物理放行";
            g_last_render_ms = 0;
        } else if (!ble::get_status().emergency_stopped) {
            bool ok = ble::send_tap(0.5, 0.5);
            hal.vibrate(35, 60);
            g_last_action = ok ? "测试点击 (0.50, 0.50)" : "请先在 iPhone 配对蓝牙";
            g_last_render_ms = 0;
        }
    }

    // Center touchscreen quick calibration tap
    auto tp = hal.getTouchPoint();
    if (tp.num > 0 && !g_last_touching) {
        g_last_touching = true;
        float dist = std::hypot(static_cast<float>(tp.x - 233), static_cast<float>(tp.y - 233));
        if (dist < 110.0f && g_state == DialState::Ready) {
            bool ok = ble::send_tap(0.5, 0.5);
            hal.vibrate(30, 50);
            g_last_action = ok ? "触屏测试点击 (0.50, 0.50)" : "蓝牙未连接";
            g_last_render_ms = 0;
        }
    } else if (tp.num == 0) {
        g_last_touching = false;
    }
}

} // namespace

void start()
{
    auto& hal = GetHAL();
    hal.stopLvglUpdate();
    g_canvas = std::make_unique<LGFX_Sprite>(&hal.getDisplay());
    g_canvas->setColorDepth(16);
    g_canvas->setPsram(true);
    g_canvas->createSprite(466, 466);

    ble::start("OhMyDive Click");
    ble::update_battery_level(hal.getBatteryLevel());
    g_last_render_ms = 0;
    draw_dial(hal.millis());
    publish_status();
}

void tick()
{
    uint32_t now = GetHAL().millis();

    std::string raw;
    bool from_usb = false;
    while (ble::pop_command(raw, from_usb)) {
        handle_command(raw);
    }

    handle_buttons_and_touch(now);

    if (now - g_last_batt_ms >= 15000) {
        g_last_batt_ms = now;
        ble::update_battery_level(GetHAL().getBatteryLevel());
    }

    draw_dial(now);
    GetHAL().delay(12);
}

} // namespace ohmydive
