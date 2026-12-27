// Dial controller of the PocketJS image. Behaviour follows
// firmware/overlay/main/apps/ohmydive/dial_app.cpp; the differences are listed
// in ../../../README.md. The UI receives values through the PocketJS bridge and
// has no authority: approvals and the emergency stop come from the keys only.
//
// Tasks: "dial_cmd" runs protocol commands (HID gestures block for up to
// seconds), "dial_keys" polls the keys every 10 ms, so the emergency stop also
// interrupts a gesture that is being sent.
#include "ohmydive_dial.h"

#include "action_protocol.h"
#include "ble_hid_service.h"
#include "dial_text.h"

#include <driver/gpio.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_timer.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <m5_stopwatch/bsp.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>

namespace ohmydive {
namespace {

constexpr const char* kTag = "OhMyDiveDial";
constexpr int64_t kHoldMs = 500;
constexpr int64_t kUnpairMs = 3000;
constexpr int kDetailColumns = 34; // 20 px text in 380 px
constexpr int kHintColumns = 42;   // 16 px text in 360 px

enum class DialState { WaitingBLE = 0, Ready = 1, Executing = 2, AwaitingApproval = 3, EmergencyStopped = 4 };

std::mutex g_mutex; // guards the approval and g_last_action
std::string g_last_action;
bool g_approval_pending = false;
std::string g_approval_id;
std::string g_approval_app;
std::string g_approval_label;
int64_t g_approval_since_ms = 0;

std::atomic<bool> g_executing{false};
std::atomic<bool> g_calibrate_requested{false};
std::atomic<bool> g_spotlight_requested{false};
std::atomic<bool> g_key_a{false};
std::atomic<bool> g_key_b{false};
std::atomic<int> g_unpair_percent{0};
std::atomic<uint8_t> g_battery{0};

int64_t now_ms() { return esp_timer_get_time() / 1000; }

void set_last_action(const std::string& text)
{
    std::lock_guard<std::mutex> lock(g_mutex);
    g_last_action = text;
}

/// Pushes the current state to the UI. The bridge delivers changed values only.
void publish_ui()
{
    const auto st = ble::get_status();
    std::string action, app, label;
    bool approval;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        action = g_last_action;
        approval = g_approval_pending;
        app = g_approval_app;
        label = g_approval_label;
    }
    DialState state = st.hid_ready ? DialState::Ready : DialState::WaitingBLE;
    if (g_executing.load()) state = DialState::Executing;
    if (approval) state = DialState::AwaitingApproval;
    if (st.emergency_stopped) state = DialState::EmergencyStopped;

    pocket_bridge_set_text("lastAction", fit_line(action, kDetailColumns).c_str());
    pocket_bridge_set_text("approvalApp", fit_line(app, kDetailColumns).c_str());
    pocket_bridge_set_text("approvalLabel", fit_line(label, kHintColumns).c_str());
    pocket_bridge_set_bool("bleConnected", st.connected);
    pocket_bridge_set_bool("hidReady", st.hid_ready);
    pocket_bridge_set_number("actionCount", st.actions_sent);
    pocket_bridge_set_number("batteryLevel", g_battery.load());
    pocket_bridge_set_bool("keyA", g_key_a.load());
    pocket_bridge_set_bool("keyB", g_key_b.load());
    pocket_bridge_set_number("unpairPercent", g_unpair_percent.load());
    pocket_bridge_set_number("dialState", static_cast<int>(state));
}

void publish_status()
{
    const auto st = ble::get_status();
    char buf[600];
    std::snprintf(
        buf, sizeof(buf),
        "{\"t\":\"status\",\"product\":\"OhMyDive-Click\",\"hw\":\"M5StopWatch-ESP32S3\",\"ui\":\"pocketjs\","
        "\"ble_connected\":%s,\"ble_encrypted\":%s,\"hid_ready\":%s,"
        "\"sub_touch\":%s,\"sub_kbd\":%s,\"sub_consumer\":%s,\"sub_mouse\":%s,\"gatt_sub\":%s,"
        "\"emergency_stopped\":%s,\"wifi\":false,\"battery\":%u,\"actions\":%lu,\"heap\":%u,\"psram\":%u,\"psram_total\":%u}",
        st.connected ? "true" : "false", st.encrypted ? "true" : "false", st.hid_ready ? "true" : "false",
        st.sub_touch ? "true" : "false", st.sub_kbd ? "true" : "false",
        st.sub_consumer ? "true" : "false", st.sub_mouse ? "true" : "false",
        st.gatt_subscribed ? "true" : "false", st.emergency_stopped ? "true" : "false",
        static_cast<unsigned>(g_battery.load()), static_cast<unsigned long>(st.actions_sent),
        static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_INTERNAL)),
        static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_SPIRAM)),
        static_cast<unsigned>(heap_caps_get_total_size(MALLOC_CAP_SPIRAM)));
    ble::send_event(buf);
}

void emergency_stop(const char* reason)
{
    ble::trigger_emergency_stop();
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_approval_pending = false; // a stop also withdraws a pending approval
        g_last_action = reason;
    }
    g_calibrate_requested = false;
    g_spotlight_requested = false;
    m5_stopwatch_vibrate(250, 100);
}

/// Runs one HID action with the dial in the executing state.
template <typename Fn>
bool execute(const std::string& description, Fn&& send)
{
    set_last_action(description);
    g_executing = true;
    publish_ui();
    const bool ok = send();
    g_executing = false;
    if (ble::get_status().emergency_stopped) {
        // The stop may have come between the service's check and its "down"
        // report. Send the release reports again; the event is idempotent.
        ble::trigger_emergency_stop();
    }
    return ok;
}

void handle_command(const std::string& raw)
{
    proto::Command cmd{};
    if (!proto::parse_command_json(raw, cmd)) {
        ble::send_event(proto::make_receipt_json("", false, "invalid_json_or_out_of_bounds", 0));
        return;
    }

    switch (cmd.kind) {
    case proto::ActionKind::EmergencyStop:
        emergency_stop("收到远程急停指令");
        return;
    case proto::ActionKind::Resume:
        ble::clear_emergency_stop();
        set_last_action("已恢复待命");
        return;
    case proto::ActionKind::Status:
        publish_status();
        return;
    case proto::ActionKind::WifiConfig:
        // This image does not start Wi-Fi; nothing is stored.
        ble::send_event(proto::make_receipt_json(cmd.id, false, "wifi_unsupported", 0));
        return;
    default:
        break;
    }

    if (ble::get_status().emergency_stopped) {
        ble::send_event(proto::make_receipt_json(cmd.id, false, "emergency_stopped", 0));
        return;
    }

    if (cmd.kind == proto::ActionKind::ApprovalPrompt) {
        {
            std::lock_guard<std::mutex> lock(g_mutex);
            g_approval_id = cmd.id;
            g_approval_app = cmd.app_name;
            g_approval_label = cmd.label.empty() ? "高危动作确认" : cmd.label;
            g_approval_since_ms = now_ms();
            g_approval_pending = true;
        }
        m5_stopwatch_vibrate(180, 90);
        return;
    }

    const int64_t t0 = now_ms();
    bool ok = false;
    std::string desc;
    switch (cmd.kind) {
    case proto::ActionKind::Tap: {
        char buf[64];
        std::snprintf(buf, sizeof(buf), "点击 (%.2f, %.2f)", cmd.x, cmd.y);
        desc = cmd.label.empty() ? std::string(buf) : ("点「" + cmd.label + "」");
        ok = execute(desc, [&] { return ble::send_tap(cmd.x, cmd.y); });
        break;
    }
    case proto::ActionKind::Calibrate:
        desc = "靶心校准 (0.50, 0.50)";
        ok = execute(desc, [] { return ble::send_tap(0.5, 0.5); });
        break;
    case proto::ActionKind::LongPress:
        desc = "长按屏幕";
        ok = execute(desc, [&] { return ble::send_long_press(cmd.x, cmd.y, cmd.duration_ms); });
        break;
    case proto::ActionKind::Swipe:
        desc = "滑动手势";
        ok = execute(desc, [&] { return ble::send_swipe(cmd.x, cmd.y, cmd.to_x, cmd.to_y, cmd.duration_ms); });
        break;
    case proto::ActionKind::Hotkey:
        desc = "快捷键";
        ok = execute(desc, [&] { return ble::send_hotkey(cmd.keys); });
        break;
    case proto::ActionKind::Home:
        desc = "返回主屏幕";
        ok = execute(desc, [] { return ble::send_home(); });
        break;
    case proto::ActionKind::TypeText:
        desc = "Unicode 输入";
        ok = execute(desc, [&] { return ble::send_text_unicode(cmd.text); });
        break;
    default:
        break;
    }
    ble::send_event(proto::make_receipt_json(cmd.id, ok, ok ? desc : "hid_not_ready", static_cast<int>(now_ms() - t0)));
}

void read_battery()
{
    m5_stopwatch_battery_t battery{};
    if (m5_stopwatch_battery_read(&battery) != ESP_OK) return;
    g_battery = battery.level;
    ble::update_battery_level(battery.level);
    pocket_bridge_set_bool("charging", battery.external_power);
}

void command_task(void*)
{
    int64_t battery_at = 0;
    publish_status();
    while (true) {
        std::string raw;
        bool from_usb = false;
        while (ble::pop_command(raw, from_usb)) {
            handle_command(raw);
            publish_ui();
        }
        if (g_calibrate_requested.exchange(false) && !ble::get_status().emergency_stopped) {
            const bool ok = execute("测试点击 (0.50, 0.50)", [] { return ble::send_tap(0.5, 0.5); });
            m5_stopwatch_vibrate(35, 60);
            if (!ok) set_last_action("请先在 iPhone 配对蓝牙");
        }
        if (g_spotlight_requested.exchange(false) && !ble::get_status().emergency_stopped) {
            const bool ok = execute("已发 Cmd+Space", [] { return ble::send_hotkey({"cmd", "space"}); });
            m5_stopwatch_vibrate(50, 70);
            if (!ok) set_last_action("蓝牙未就绪");
        }
        if (now_ms() >= battery_at) {
            battery_at = now_ms() + 5000;
            read_battery();
        }
        publish_ui();
        vTaskDelay(pdMS_TO_TICKS(20));
    }
}

/// Allows the pending approval if the key press began after it was shown, so a
/// press meant for something else cannot approve it.
bool try_approve(int64_t pressed_at)
{
    std::string id;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        if (!g_approval_pending || pressed_at <= g_approval_since_ms) return false;
        g_approval_pending = false;
        id = g_approval_id;
        g_last_action = "已按 A 物理放行";
    }
    ble::send_event("{\"t\":\"approval_decision\",\"id\":\"" + proto::escape_json(id) + "\",\"decision\":\"allow_once\"}");
    m5_stopwatch_vibrate(80, 80);
    return true;
}

bool approval_pending()
{
    std::lock_guard<std::mutex> lock(g_mutex);
    return g_approval_pending;
}

struct Key {
    gpio_num_t pin;
    bool down = false;
    int samples = 0;

    /// Debounces over 3 samples; true on a change of `down`.
    bool poll()
    {
        const bool raw = gpio_get_level(pin) == 0;
        if (raw == down) {
            samples = 0;
            return false;
        }
        if (++samples < 3) return false;
        samples = 0;
        down = raw;
        return true;
    }
};

void key_task(void*)
{
    Key a{M5_STOPWATCH_PIN_BUTTON_A};
    Key b{M5_STOPWATCH_PIN_BUTTON_B};
    int64_t a_since = 0;
    bool a_used = false; // this press was a hold or part of A + B
    int64_t combo_since = 0;
    bool combo_fired = false;

    while (true) {
        const bool a_changed = a.poll();
        const bool b_changed = b.poll();
        const int64_t now = now_ms();
        g_key_a = a.down;
        g_key_b = b.down;

        if (a_changed && a.down) {
            a_since = now;
            a_used = false;
        }

        // B acts on the press, not the release. With A already down it starts
        // the A + B hold instead; pressing B first stops, which is the safe side.
        if (b_changed && b.down && !a.down) {
            if (ble::get_status().emergency_stopped) {
                ble::clear_emergency_stop();
                set_last_action("已手动解除急停");
                m5_stopwatch_vibrate(60, 60);
            } else {
                emergency_stop("物理按键 B 已急停");
            }
        }

        if (a.down && b.down) {
            a_used = true;
            if (combo_since == 0) combo_since = now;
            const int64_t held = now - combo_since;
            g_unpair_percent = combo_fired ? 0 : static_cast<int>(held * 100 / kUnpairMs);
            if (!combo_fired && held >= kUnpairMs) {
                combo_fired = true;
                g_unpair_percent = 0;
                ble::forget_all_bonds();
                set_last_action("已清除蓝牙配对");
                m5_stopwatch_vibrate(200, 100);
            }
        } else {
            combo_since = 0;
            combo_fired = false;
            g_unpair_percent = 0;
        }

        const bool stopped = ble::get_status().emergency_stopped;
        if (a.down && !a_used && now - a_since >= kHoldMs) {
            a_used = true;
            // A hold never approves; while an approval is shown it does nothing.
            if (!stopped && !approval_pending()) g_spotlight_requested = true;
        }
        if (a_changed && !a.down && !a_used && !stopped) {
            if (approval_pending()) try_approve(a_since);
            else g_calibrate_requested = true;
        }
        vTaskDelay(pdMS_TO_TICKS(10));
    }
}

} // namespace
} // namespace ohmydive

extern "C" void ohmydive_dial_init(void)
{
    using namespace ohmydive;
    ESP_LOGI(kTag, "Starting experimental PocketJS dial");
    ble::start("OhMyDive Click");
    publish_ui();
    ESP_ERROR_CHECK(xTaskCreatePinnedToCore(command_task, "dial_cmd", 8192, nullptr, 4, nullptr, 0) == pdPASS ? ESP_OK : ESP_ERR_NO_MEM);
    ESP_ERROR_CHECK(xTaskCreatePinnedToCore(key_task, "dial_keys", 4096, nullptr, 6, nullptr, 0) == pdPASS ? ESP_OK : ESP_ERR_NO_MEM);
}

extern "C" void ohmydive_dial_on_request(void*, const pocket_app_request* request)
{
    if (request->name_length == 9 && std::memcmp(request->name, "calibrate", 9) == 0) {
        ohmydive::g_calibrate_requested = true;
    }
}
