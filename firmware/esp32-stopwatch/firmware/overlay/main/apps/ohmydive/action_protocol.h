#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace ohmydive::proto {

enum class ActionKind {
    Unknown,
    Tap,
    LongPress,
    Swipe,
    TypeText,
    Hotkey,
    Home,
    EmergencyStop,
    Resume,
    Status,
    Calibrate,
    ApprovalPrompt,
    WifiConfig,
};

struct Command {
    ActionKind kind = ActionKind::Unknown;
    std::string id;
    double x = 0.5;
    double y = 0.5;
    double to_x = 0.5;
    double to_y = 0.5;
    int duration_ms = 320;
    std::string text;
    std::string label;
    std::string app_name;
    std::string ssid;
    std::string password;
    std::vector<std::string> keys;
};

inline bool valid_norm(double v) { return v >= 0.0 && v <= 1.0; }

/// 轻量级、零外部依赖的扁平 JSON 动作解析器（同时兼容 USB 调试短格式与 iOS/Cloud 标准格式）
namespace detail {

inline void skip_ws(const std::string& s, size_t& i)
{
    while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) ++i;
}

inline bool find_key(const std::string& s, const std::string& key, size_t& val_pos)
{
    std::string needle = "\"" + key + "\"";
    size_t pos = 0;
    while ((pos = s.find(needle, pos)) != std::string::npos) {
        size_t after = pos + needle.size();
        skip_ws(s, after);
        if (after < s.size() && s[after] == ':') {
            ++after;
            skip_ws(s, after);
            val_pos = after;
            return true;
        }
        pos = after;
    }
    return false;
}

inline bool extract_string(const std::string& s, const std::string& key, std::string& out)
{
    size_t i = 0;
    if (!find_key(s, key, i) || i >= s.size() || s[i] != '"') return false;
    ++i;
    out.clear();
    while (i < s.size()) {
        char c = s[i++];
        if (c == '"') return true;
        if (c == '\\' && i < s.size()) {
            char esc = s[i++];
            switch (esc) {
            case 'n': out.push_back('\n'); break;
            case 'r': out.push_back('\r'); break;
            case 't': out.push_back('\t'); break;
            case '"': out.push_back('"'); break;
            case '\\': out.push_back('\\'); break;
            default: out.push_back(esc); break;
            }
        } else {
            out.push_back(c);
        }
    }
    return false;
}

inline bool extract_number(const std::string& s, const std::string& key, double& out)
{
    size_t i = 0;
    if (!find_key(s, key, i) || i >= s.size()) return false;
    char* end = nullptr;
    double v = std::strtod(s.c_str() + i, &end);
    if (end == s.c_str() + i) return false;
    out = v;
    return true;
}

inline bool extract_string_array(const std::string& s, const std::string& key, std::vector<std::string>& out)
{
    size_t i = 0;
    if (!find_key(s, key, i) || i >= s.size() || s[i] != '[') return false;
    ++i;
    out.clear();
    while (i < s.size()) {
        skip_ws(s, i);
        if (i < s.size() && s[i] == ']') return true;
        if (i >= s.size() || s[i] != '"') return false;
        ++i;
        std::string item;
        while (i < s.size() && s[i] != '"') item.push_back(s[i++]);
        if (i >= s.size()) return false;
        ++i;
        out.push_back(item);
        skip_ws(s, i);
        if (i < s.size() && s[i] == ',') ++i;
    }
    return false;
}

} // namespace detail

inline bool parse_command_json(const std::string& json, Command& cmd)
{
    cmd = Command{};
    std::string type;
    if (!detail::extract_string(json, "t", type) && !detail::extract_string(json, "type", type)) {
        // 兼容 Swift Codable 默认 enum 键名形态，如 {"tap":{"xNorm":0.5,"yNorm":0.5}}
        if (json.find("\"tap\"") != std::string::npos) type = "tap";
        else if (json.find("\"longPress\"") != std::string::npos) type = "long_press";
        else if (json.find("\"swipe\"") != std::string::npos) type = "swipe";
        else if (json.find("\"typeText\"") != std::string::npos) type = "type";
        else if (json.find("\"hotkey\"") != std::string::npos) type = "hotkey";
        else if (json.find("\"home\"") != std::string::npos) type = "home";
        else if (json.find("\"emergencyStop\"") != std::string::npos) type = "emergency_stop";
        else return false;
    }

    detail::extract_string(json, "id", cmd.id);
    detail::extract_string(json, "label", cmd.label);
    detail::extract_string(json, "text", cmd.text);
    detail::extract_string(json, "app", cmd.app_name);

    double tmp = 0;
    if (detail::extract_number(json, "x", tmp) || detail::extract_number(json, "xNorm", tmp) || detail::extract_number(json, "fromX", tmp)) cmd.x = tmp;
    if (detail::extract_number(json, "y", tmp) || detail::extract_number(json, "yNorm", tmp) || detail::extract_number(json, "fromY", tmp)) cmd.y = tmp;
    if (detail::extract_number(json, "to_x", tmp) || detail::extract_number(json, "toX", tmp)) cmd.to_x = tmp;
    if (detail::extract_number(json, "to_y", tmp) || detail::extract_number(json, "toY", tmp)) cmd.to_y = tmp;
    if (detail::extract_number(json, "duration_ms", tmp) || detail::extract_number(json, "durationMs", tmp)) cmd.duration_ms = static_cast<int>(tmp);
    detail::extract_string_array(json, "keys", cmd.keys);

    if (type == "tap") {
        if (!valid_norm(cmd.x) || !valid_norm(cmd.y)) return false;
        cmd.kind = ActionKind::Tap;
    } else if (type == "long_press" || type == "longPress") {
        if (!valid_norm(cmd.x) || !valid_norm(cmd.y)) return false;
        if (cmd.duration_ms < 100) cmd.duration_ms = 550;
        cmd.kind = ActionKind::LongPress;
    } else if (type == "swipe") {
        if (!valid_norm(cmd.x) || !valid_norm(cmd.y) || !valid_norm(cmd.to_x) || !valid_norm(cmd.to_y)) return false;
        if (cmd.duration_ms < 60) cmd.duration_ms = 320;
        cmd.kind = ActionKind::Swipe;
    } else if (type == "type" || type == "type_text" || type == "typeText") {
        cmd.kind = ActionKind::TypeText;
    } else if (type == "hotkey") {
        if (cmd.keys.empty()) return false;
        cmd.kind = ActionKind::Hotkey;
    } else if (type == "home") {
        cmd.kind = ActionKind::Home;
    } else if (type == "emergency_stop" || type == "stop") {
        cmd.kind = ActionKind::EmergencyStop;
    } else if (type == "resume") {
        cmd.kind = ActionKind::Resume;
    } else if (type == "status") {
        cmd.kind = ActionKind::Status;
    } else if (type == "calibrate") {
        cmd.kind = ActionKind::Calibrate;
    } else if (type == "approval") {
        cmd.kind = ActionKind::ApprovalPrompt;
    } else if (type == "wifi_config") {
        detail::extract_string(json, "ssid", cmd.ssid);
        detail::extract_string(json, "password", cmd.password);
        cmd.kind = ActionKind::WifiConfig;
    } else {
        return false;
    }
    return true;
}

inline std::string escape_json(const std::string& input)
{
    std::string out;
    out.reserve(input.size() + 8);
    for (char c : input) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default: out.push_back(c); break;
        }
    }
    return out;
}

inline std::string make_receipt_json(const std::string& id, bool ok, const std::string& note, int latency_ms = 18)
{
    std::string s = "{\"t\":\"receipt\",\"id\":\"" + escape_json(id) +
                    "\",\"accepted\":" + (ok ? "true" : "false") +
                    ",\"latency_ms\":" + std::to_string(latency_ms) +
                    ",\"note\":\"" + escape_json(note) + "\"}";
    return s;
}

} // namespace ohmydive::proto
