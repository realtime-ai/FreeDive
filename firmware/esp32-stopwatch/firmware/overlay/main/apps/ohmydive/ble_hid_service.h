#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace ohmydive::ble {

struct Status {
    bool connected = false;
    bool encrypted = false;
    bool hid_ready = false;
    bool sub_touch = false;
    bool sub_kbd = false;
    bool sub_consumer = false;
    bool sub_mouse = false;
    bool gatt_subscribed = false;
    bool emergency_stopped = false;
    uint32_t actions_sent = 0;
};

void start(const char* device_name = "OhMyDive Click");
Status get_status();
void update_battery_level(uint8_t percent);

// Inbound command queue (from BLE GATT Command Service or USB Serial JTAG)
bool pop_command(std::string& json_line, bool& from_usb);

// Outbound notifications (BLE GATT Notify + USB Serial JTAG log)
void send_event(const std::string& json_line);
void log_usb(const std::string& json_line);

// Hardware HID execution primitives (all blocked automatically when emergency_stopped == true)
bool send_tap(double x_norm, double y_norm, int hold_ms = 45);
bool send_long_press(double x_norm, double y_norm, int duration_ms = 550);
bool send_swipe(double from_x, double from_y, double to_x, double to_y, int duration_ms = 320);
bool send_hotkey(const std::vector<std::string>& keys);
bool send_home();
bool send_text_unicode(const std::string& utf8_text);

// Safety & pairing control
void trigger_emergency_stop();
void clear_emergency_stop();
void forget_all_bonds();

} // namespace ohmydive::ble
