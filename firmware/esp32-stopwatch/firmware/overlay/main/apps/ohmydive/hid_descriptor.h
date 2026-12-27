#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

namespace ohmydive::hid {

constexpr uint8_t kReportIdTouch    = 1; // Usage Page 0x0D (Absolute Multi-Touch Digitizer)
constexpr uint8_t kReportIdKeyboard = 2; // Usage Page 0x07 (Standard Keyboard + Cmd)
constexpr uint8_t kReportIdConsumer = 3; // Usage Page 0x0C (AC Home / Volume / Media)
constexpr uint8_t kReportIdMouse    = 5; // Usage Page 0x01 (Relative Mouse Fallback)

constexpr uint16_t kMaxLogicalCoord = 32767;

// Keyboard modifier bitmask (USB HID Usage Tables 1.12)
constexpr uint8_t kModLeftCtrl  = 1u << 0;
constexpr uint8_t kModLeftShift = 1u << 1;
constexpr uint8_t kModLeftAlt   = 1u << 2;
constexpr uint8_t kModLeftGui   = 1u << 3; // Command (⌘) on iOS/macOS

// Consumer control 16-bit usages
constexpr uint16_t kConsumerHome       = 0x0223; // AC Home
constexpr uint16_t kConsumerVolumeUp   = 0x00E9;
constexpr uint16_t kConsumerVolumeDown = 0x00EA;
constexpr uint16_t kConsumerPlayPause  = 0x00CD;

/// Strict iOS-compatible BLE HOGP Composite Report Map (no MFi required):
/// - Report 1: Digitizer Touch Screen (0x0D) — 0..32767 absolute coordinates (iOS Accessibility Zoom 1x)
/// - Report 2: Keyboard (0x07) — Cmd+Space Spotlight, Cmd+V paste, Enter, ASCII typing
/// - Report 3: Consumer Control (0x0C) — AC Home, Volume, Media
/// - Report 5: Relative Mouse (0x01) — AssistiveTouch mouse fallback
///
/// NOTE: Every Application Collection declares a unique non-zero Report ID, explicit
/// Logical/Physical bounds, and valid Usage Min/Max on every Array item so Apple's
/// IOHIDDescriptorParser accepts the entire Report Map cleanly.
inline constexpr uint8_t kCompositeReportMap[] = {
    // ===== Report ID 1: Touch Screen Digitizer (7 bytes) =====
    0x05, 0x0D,       // Usage Page (Digitizer)
    0x09, 0x04,       // Usage (Touch Screen)
    0xA1, 0x01,       // Collection (Application)
    0x85, kReportIdTouch,
    0x09, 0x22,       //   Usage (Finger)
    0xA1, 0x02,       //   Collection (Logical)
    0x09, 0x42,       //     Usage (Tip Switch)
    0x09, 0x32,       //     Usage (In Range)
    0x15, 0x00,       //     Logical Minimum (0)
    0x25, 0x01,       //     Logical Maximum (1)
    0x35, 0x00,       //     Physical Minimum (0)
    0x45, 0x01,       //     Physical Maximum (1)
    0x75, 0x01,       //     Report Size (1)
    0x95, 0x02,       //     Report Count (2)
    0x81, 0x02,       //     Input (Data, Var, Abs)
    0x75, 0x06,       //     Report Size (6) - padding
    0x95, 0x01,       //     Report Count (1)
    0x81, 0x03,       //     Input (Const, Var, Abs)
    0x09, 0x51,       //     Usage (Contact Identifier)
    0x15, 0x00,       //     Logical Minimum (0)
    0x25, 0x05,       //     Logical Maximum (5)
    0x35, 0x00,       //     Physical Minimum (0)
    0x45, 0x05,       //     Physical Maximum (5)
    0x75, 0x08,       //     Report Size (8)
    0x95, 0x01,       //     Report Count (1)
    0x81, 0x02,       //     Input (Data, Var, Abs)
    0x05, 0x01,       //     Usage Page (Generic Desktop)
    0x09, 0x30,       //     Usage (X)
    0x09, 0x31,       //     Usage (Y)
    0x16, 0x00, 0x00, //     Logical Minimum (0)
    0x26, 0xFF, 0x7F, //     Logical Maximum (32767)
    0x36, 0x00, 0x00, //     Physical Minimum (0)
    0x46, 0xFF, 0x7F, //     Physical Maximum (32767)
    0x75, 0x10,       //     Report Size (16)
    0x95, 0x02,       //     Report Count (2)
    0x81, 0x02,       //     Input (Data, Var, Abs)
    0xC0,             //   End Collection (Logical)
    0x05, 0x0D,       //   Usage Page (Digitizer)
    0x09, 0x54,       //   Usage (Contact Count)
    0x15, 0x00,       //   Logical Minimum (0)
    0x25, 0x05,       //   Logical Maximum (5)
    0x35, 0x00,       //   Physical Minimum (0)
    0x45, 0x05,       //   Physical Maximum (5)
    0x75, 0x08,       //   Report Size (8)
    0x95, 0x01,       //   Report Count (1)
    0x81, 0x02,       //   Input (Data, Var, Abs)
    0xC0,             // End Collection (Application)

    // ===== Report ID 2: Standard Keyboard (8 bytes) =====
    0x05, 0x01,       // Usage Page (Generic Desktop)
    0x09, 0x06,       // Usage (Keyboard)
    0xA1, 0x01,       // Collection (Application)
    0x85, kReportIdKeyboard,
    0x05, 0x07,       //   Usage Page (Key Codes)
    0x19, 0xE0,       //   Usage Minimum (224 - Left Ctrl)
    0x29, 0xE7,       //   Usage Maximum (231 - Right GUI)
    0x15, 0x00,       //   Logical Minimum (0)
    0x25, 0x01,       //   Logical Maximum (1)
    0x75, 0x01,       //   Report Size (1)
    0x95, 0x08,       //   Report Count (8)
    0x81, 0x02,       //   Input (Data, Var, Abs) - Modifier byte
    0x95, 0x01,       //   Report Count (1)
    0x75, 0x08,       //   Report Size (8)
    0x81, 0x01,       //   Input (Const) - Reserved byte
    0x95, 0x06,       //   Report Count (6)
    0x75, 0x08,       //   Report Size (8)
    0x15, 0x00,       //   Logical Minimum (0)
    0x25, 0x65,       //   Logical Maximum (101)
    0x05, 0x07,       //   Usage Page (Key Codes)
    0x19, 0x00,       //   Usage Minimum (0)
    0x29, 0x65,       //   Usage Maximum (101)
    0x81, 0x00,       //   Input (Data, Array) - 6 key slots
    0xC0,             // End Collection

    // ===== Report ID 3: Consumer Control (2 bytes) =====
    0x05, 0x0C,       // Usage Page (Consumer)
    0x09, 0x01,       // Usage (Consumer Control)
    0xA1, 0x01,       // Collection (Application)
    0x85, kReportIdConsumer,
    0x15, 0x00,       //   Logical Minimum (0)
    0x26, 0xFF, 0x03, //   Logical Maximum (1023)
    0x19, 0x00,       //   Usage Minimum (0)
    0x2A, 0xFF, 0x03, //   Usage Maximum (1023)
    0x75, 0x10,       //   Report Size (16)
    0x95, 0x01,       //   Report Count (1)
    0x81, 0x00,       //   Input (Data, Array)
    0xC0,             // End Collection

    // ===== Report ID 5: Relative Mouse Fallback (4 bytes) =====
    0x05, 0x01,       // Usage Page (Generic Desktop)
    0x09, 0x02,       // Usage (Mouse)
    0xA1, 0x01,       // Collection (Application)
    0x85, kReportIdMouse,
    0x09, 0x01,       //   Usage (Pointer)
    0xA1, 0x00,       //   Collection (Physical)
    0x05, 0x09,       //     Usage Page (Button)
    0x19, 0x01,       //     Usage Minimum (1)
    0x29, 0x03,       //     Usage Maximum (3)
    0x15, 0x00,       //     Logical Minimum (0)
    0x25, 0x01,       //     Logical Maximum (1)
    0x95, 0x03,       //     Report Count (3)
    0x75, 0x01,       //     Report Size (1)
    0x81, 0x02,       //     Input (Data, Var, Abs)
    0x95, 0x01,       //     Report Count (1)
    0x75, 0x05,       //     Report Size (5)
    0x81, 0x01,       //     Input (Const)
    0x05, 0x01,       //     Usage Page (Generic Desktop)
    0x09, 0x30,       //     Usage (X)
    0x09, 0x31,       //     Usage (Y)
    0x09, 0x38,       //     Usage (Wheel)
    0x15, 0x81,       //     Logical Minimum (-127)
    0x25, 0x7F,       //     Logical Maximum (127)
    0x75, 0x08,       //     Report Size (8)
    0x95, 0x03,       //     Report Count (3)
    0x81, 0x06,       //     Input (Data, Var, Rel)
    0xC0,             //   End Collection
    0xC0              // End Collection
};

inline uint16_t norm_to_hid_coord(double norm)
{
    double clamped = std::min(1.0, std::max(0.0, norm));
    return static_cast<uint16_t>(std::llround(clamped * static_cast<double>(kMaxLogicalCoord)));
}

inline std::array<uint8_t, 7> pack_touch_report(bool pressed, double x_norm, double y_norm, uint8_t contact_id = 0)
{
    uint16_t x = norm_to_hid_coord(x_norm);
    uint16_t y = norm_to_hid_coord(y_norm);
    uint8_t flags = pressed ? 0x03u : 0x00u; // Tip Switch (bit0) + In Range (bit1)
    return {
        flags,
        contact_id,
        static_cast<uint8_t>(x & 0xFFu),
        static_cast<uint8_t>((x >> 8) & 0xFFu),
        static_cast<uint8_t>(y & 0xFFu),
        static_cast<uint8_t>((y >> 8) & 0xFFu),
        static_cast<uint8_t>(pressed ? 1u : 0u),
    };
}

inline std::array<uint8_t, 8> pack_keyboard_report(uint8_t modifiers, uint8_t keycode)
{
    return {modifiers, 0x00, keycode, 0, 0, 0, 0, 0};
}

inline std::array<uint8_t, 2> pack_consumer_report(uint16_t usage)
{
    return {static_cast<uint8_t>(usage & 0xFFu), static_cast<uint8_t>((usage >> 8) & 0xFFu)};
}

inline std::array<uint8_t, 2> pack_unicode_report(uint16_t code_unit)
{
    return {static_cast<uint8_t>(code_unit & 0xFFu), static_cast<uint8_t>((code_unit >> 8) & 0xFFu)};
}

inline std::array<uint8_t, 4> pack_mouse_report(uint8_t buttons, int8_t dx, int8_t dy, int8_t wheel = 0)
{
    return {buttons, static_cast<uint8_t>(dx), static_cast<uint8_t>(dy), static_cast<uint8_t>(wheel)};
}

/// 将名称（如 "cmd", "space", "enter", "v", "tab"）映射为 HID 修饰键或键码
inline bool lookup_key_name(const std::string& raw, uint8_t& modifier_bit, uint8_t& keycode)
{
    std::string k;
    k.reserve(raw.size());
    for (unsigned char c : raw) {
        if (c >= 'A' && c <= 'Z') k.push_back(static_cast<char>(c - 'A' + 'a'));
        else k.push_back(static_cast<char>(c));
    }
    modifier_bit = 0;
    keycode = 0;
    if (k == "cmd" || k == "command" || k == "gui" || k == "meta") { modifier_bit = kModLeftGui; return true; }
    if (k == "ctrl" || k == "control") { modifier_bit = kModLeftCtrl; return true; }
    if (k == "shift") { modifier_bit = kModLeftShift; return true; }
    if (k == "alt" || k == "opt" || k == "option") { modifier_bit = kModLeftAlt; return true; }
    if (k == "space") { keycode = 0x2C; return true; }
    if (k == "enter" || k == "return") { keycode = 0x28; return true; }
    if (k == "esc" || k == "escape") { keycode = 0x29; return true; }
    if (k == "backspace" || k == "delete") { keycode = 0x2A; return true; }
    if (k == "tab") { keycode = 0x2B; return true; }
    if (k.size() == 1) {
        char c = k[0];
        if (c >= 'a' && c <= 'z') { keycode = static_cast<uint8_t>(0x04 + (c - 'a')); return true; }
        if (c >= '1' && c <= '9') { keycode = static_cast<uint8_t>(0x1E + (c - '1')); return true; }
        if (c == '0') { keycode = 0x27; return true; }
    }
    return false;
}

/// 将可打印 ASCII 字符映射为标准 US 键盘 HID 修饰键与键码（用于 Report ID 2 键盘直打）
inline bool lookup_ascii_key(char c, uint8_t& modifier_bit, uint8_t& keycode)
{
    modifier_bit = 0;
    keycode = 0;
    if (c >= 'a' && c <= 'z') { keycode = static_cast<uint8_t>(0x04 + (c - 'a')); return true; }
    if (c >= 'A' && c <= 'Z') { modifier_bit = kModLeftShift; keycode = static_cast<uint8_t>(0x04 + (c - 'A')); return true; }
    if (c >= '1' && c <= '9') { keycode = static_cast<uint8_t>(0x1E + (c - '1')); return true; }
    if (c == '0') { keycode = 0x27; return true; }
    switch (c) {
    case '\n': keycode = 0x28; return true;
    case '\t': keycode = 0x2B; return true;
    case ' ':  keycode = 0x2C; return true;
    case '-':  keycode = 0x2D; return true;
    case '_':  modifier_bit = kModLeftShift; keycode = 0x2D; return true;
    case '=':  keycode = 0x2E; return true;
    case '+':  modifier_bit = kModLeftShift; keycode = 0x2E; return true;
    case '[':  keycode = 0x2F; return true;
    case '{':  modifier_bit = kModLeftShift; keycode = 0x2F; return true;
    case ']':  keycode = 0x30; return true;
    case '}':  modifier_bit = kModLeftShift; keycode = 0x30; return true;
    case '\\': keycode = 0x31; return true;
    case '|':  modifier_bit = kModLeftShift; keycode = 0x31; return true;
    case ';':  keycode = 0x33; return true;
    case ':':  modifier_bit = kModLeftShift; keycode = 0x33; return true;
    case '\'': keycode = 0x34; return true;
    case '"':  modifier_bit = kModLeftShift; keycode = 0x34; return true;
    case '`':  keycode = 0x35; return true;
    case '~':  modifier_bit = kModLeftShift; keycode = 0x35; return true;
    case ',':  keycode = 0x36; return true;
    case '<':  modifier_bit = kModLeftShift; keycode = 0x36; return true;
    case '.':  keycode = 0x37; return true;
    case '>':  modifier_bit = kModLeftShift; keycode = 0x37; return true;
    case '/':  keycode = 0x38; return true;
    case '?':  modifier_bit = kModLeftShift; keycode = 0x38; return true;
    case '!':  modifier_bit = kModLeftShift; keycode = 0x1E; return true;
    case '@':  modifier_bit = kModLeftShift; keycode = 0x1F; return true;
    case '#':  modifier_bit = kModLeftShift; keycode = 0x20; return true;
    case '$':  modifier_bit = kModLeftShift; keycode = 0x21; return true;
    case '%':  modifier_bit = kModLeftShift; keycode = 0x22; return true;
    case '^':  modifier_bit = kModLeftShift; keycode = 0x23; return true;
    case '&':  modifier_bit = kModLeftShift; keycode = 0x24; return true;
    case '*':  modifier_bit = kModLeftShift; keycode = 0x25; return true;
    case '(':  modifier_bit = kModLeftShift; keycode = 0x26; return true;
    case ')':  modifier_bit = kModLeftShift; keycode = 0x27; return true;
    default: return false;
    }
}

/// 将 UTF-8 字符串编码为 UTF-16LE 码元序列（支持中英文与代理对 Emoji）
inline std::vector<uint16_t> utf8_to_utf16(const std::string& utf8)
{
    std::vector<uint16_t> out;
    size_t i = 0;
    const size_t n = utf8.size();
    while (i < n) {
        uint8_t c = static_cast<uint8_t>(utf8[i]);
        uint32_t cp = 0;
        if (c < 0x80) {
            cp = c;
            i += 1;
        } else if ((c & 0xE0) == 0xC0 && i + 1 < n) {
            cp = ((c & 0x1Fu) << 6) | (static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu);
            i += 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < n) {
            cp = ((c & 0x0Fu) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu) << 6) |
                 (static_cast<uint8_t>(utf8[i + 2]) & 0x3Fu);
            i += 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < n) {
            cp = ((c & 0x07u) << 18) |
                 ((static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu) << 12) |
                 ((static_cast<uint8_t>(utf8[i + 2]) & 0x3Fu) << 6) |
                 (static_cast<uint8_t>(utf8[i + 3]) & 0x3Fu);
            i += 4;
        } else {
            i += 1;
            continue;
        }

        if (cp <= 0xFFFF) {
            out.push_back(static_cast<uint16_t>(cp));
        } else if (cp <= 0x10FFFF) {
            cp -= 0x10000;
            out.push_back(static_cast<uint16_t>(0xD800 + (cp >> 10)));
            out.push_back(static_cast<uint16_t>(0xDC00 + (cp & 0x3FF)));
        }
    }
    return out;
}

} // namespace ohmydive::hid
