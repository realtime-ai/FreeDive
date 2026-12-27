#include "../firmware/overlay/main/apps/ohmydive/action_protocol.h"
#include "../firmware/overlay/main/apps/ohmydive/hid_descriptor.h"

#include <cassert>
#include <cstdio>

using namespace ohmydive::hid;
using namespace ohmydive::proto;

int main()
{
    // 1. HID 0x0D absolute coordinate bounds & packing
    assert(norm_to_hid_coord(0.0) == 0);
    assert(norm_to_hid_coord(1.0) == 32767);
    assert(norm_to_hid_coord(0.5) == 16384);
    assert(norm_to_hid_coord(-0.5) == 0);
    assert(norm_to_hid_coord(1.8) == 32767);

    auto touch_down = pack_touch_report(true, 0.5, 0.25, 0);
    assert(touch_down[0] == 0x03); // Tip + InRange
    assert(touch_down[1] == 0);
    uint16_t rx = static_cast<uint16_t>(touch_down[2] | (touch_down[3] << 8));
    uint16_t ry = static_cast<uint16_t>(touch_down[4] | (touch_down[5] << 8));
    assert(rx == 16384);
    assert(ry == 8192);
    assert(touch_down[6] == 1);

    auto touch_up = pack_touch_report(false, 0.5, 0.25, 0);
    assert(touch_up[0] == 0x00);
    assert(touch_up[6] == 0);

    // 2. Cmd+Space Spotlight key mapping
    uint8_t mod = 0, key = 0;
    assert(lookup_key_name("cmd", mod, key) && mod == kModLeftGui && key == 0);
    assert(lookup_key_name("Space", mod, key) && mod == 0 && key == 0x2C);
    assert(lookup_key_name("v", mod, key) && key == 0x19);

    // 3. UTF-8 -> UTF-16LE (Chinese + ASCII + 4-byte Emoji surrogate pair)
    auto units = utf8_to_utf16("你好A🚀");
    assert(units.size() == 5);
    assert(units[0] == 0x4F60); // 你
    assert(units[1] == 0x597D); // 好
    assert(units[2] == 0x0041); // A
    assert(units[3] == 0xD83D); // 🚀 high surrogate
    assert(units[4] == 0xDE80); // 🚀 low surrogate

    // 4. Protocol JSON parsing (both flat USB CLI & Swift Codable shapes)
    Command cmd{};
    assert(parse_command_json(R"({"t":"tap","id":"req-1","x":0.89,"y":0.91,"label":"新建"})", cmd));
    assert(cmd.kind == ActionKind::Tap && cmd.id == "req-1" && cmd.label == "新建");

    assert(parse_command_json(R"({"tap":{"xNorm":0.5,"yNorm":0.5}})", cmd));
    assert(cmd.kind == ActionKind::Tap && cmd.x == 0.5 && cmd.y == 0.5);

    assert(!parse_command_json(R"({"t":"tap","x":1.5,"y":0.5})", cmd)); // out of bounds rejected

    assert(parse_command_json(R"({"t":"hotkey","keys":["cmd","space"]})", cmd));
    assert(cmd.kind == ActionKind::Hotkey && cmd.keys.size() == 2 && cmd.keys[0] == "cmd" && cmd.keys[1] == "space");

    assert(parse_command_json(R"({"t":"type","text":"牛奶\n鸡蛋"})", cmd));
    assert(cmd.kind == ActionKind::TypeText && cmd.text == "牛奶\n鸡蛋");

    assert(parse_command_json(R"({"t":"approval","id":"ap-9","app":"美团外卖","label":"确认支付 ¥38.00"})", cmd));
    assert(cmd.kind == ActionKind::ApprovalPrompt && cmd.app_name == "美团外卖");

    // 5. Sorted-keys wire frames emitted by OhMyDive-iOS ESP32WireProtocol
    assert(parse_command_json(R"({"id":"act-1","label":"按钮","t":"tap","x":0.25,"y":0.75})", cmd));
    assert(cmd.kind == ActionKind::Tap && cmd.id == "act-1" && cmd.x == 0.25 && cmd.y == 0.75 && cmd.label == "按钮");

    assert(parse_command_json(R"({"id":"cal-1","t":"calibrate"})", cmd));
    assert(cmd.kind == ActionKind::Calibrate && cmd.id == "cal-1");

    assert(parse_command_json(R"({"t":"status"})", cmd));
    assert(cmd.kind == ActionKind::Status);

    assert(parse_command_json(R"({"t":"emergency_stop"})", cmd));
    assert(cmd.kind == ActionKind::EmergencyStop);

    assert(parse_command_json(R"({"t":"resume"})", cmd));
    assert(cmd.kind == ActionKind::Resume);

    assert(parse_command_json(R"({"duration_ms":300,"id":"act-2","t":"swipe","to_x":0.5,"to_y":0.2,"x":0.5,"y":0.8})", cmd));
    assert(cmd.kind == ActionKind::Swipe && cmd.id == "act-2" && cmd.x == 0.5 && cmd.y == 0.8 && cmd.to_x == 0.5 && cmd.to_y == 0.2);

    auto receipt = make_receipt_json("req-1", true, "ok", 16);
    assert(receipt.find("\"accepted\":true") != std::string::npos);

    std::printf("All OhMyDive-ESP32 host protocol & HID tests passed!\n");
    return 0;
}
