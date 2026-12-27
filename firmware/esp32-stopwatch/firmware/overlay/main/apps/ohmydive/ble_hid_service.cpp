#include "ble_hid_service.h"
#include "hid_descriptor.h"

#include <driver/usb_serial_jtag.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/task.h>
#include <host/ble_hs.h>
#include <host/util/util.h>
#include <nimble/nimble_port.h>
#include <nimble/nimble_port_freertos.h>
#include <services/gap/ble_svc_gap.h>
#include <services/gatt/ble_svc_gatt.h>
#include <store/config/ble_store_config.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>

extern "C" void ble_store_config_init(void);

namespace ohmydive::ble {
namespace {

constexpr const char* kTag = "OhMyDiveHID";

// Standard BLE SIG 16-bit UUIDs for HOGP + DIS + BAS
const ble_uuid16_t kUuidSvcHid       = BLE_UUID16_INIT(0x1812);
const ble_uuid16_t kUuidSvcDis       = BLE_UUID16_INIT(0x180A);
const ble_uuid16_t kUuidSvcBas       = BLE_UUID16_INIT(0x180F);

const ble_uuid16_t kUuidChrHidInfo   = BLE_UUID16_INIT(0x2A4A);
const ble_uuid16_t kUuidChrReportMap = BLE_UUID16_INIT(0x2A4B);
const ble_uuid16_t kUuidChrCtrlPt    = BLE_UUID16_INIT(0x2A4C);
const ble_uuid16_t kUuidChrReport    = BLE_UUID16_INIT(0x2A4D);
const ble_uuid16_t kUuidChrProtoMode = BLE_UUID16_INIT(0x2A4E);
const ble_uuid16_t kUuidDscReportRef = BLE_UUID16_INIT(0x2908);

const ble_uuid16_t kUuidChrMfgName   = BLE_UUID16_INIT(0x2A29);
const ble_uuid16_t kUuidChrPnpId     = BLE_UUID16_INIT(0x2A50);
const ble_uuid16_t kUuidChrBattLevel = BLE_UUID16_INIT(0x2A19);

// OhMyDive Custom Command GATT Service (matches OhMyDive-iOS ESP32BLEContract bit-for-bit)
// Service:  6E400001-B5A3-F393-E0A9-E50E24DCCA9E
// Write:    6E400002-B5A3-F393-E0A9-E50E24DCCA9E
// Notify:   6E400003-B5A3-F393-E0A9-E50E24DCCA9E
const ble_uuid128_t kUuidSvcCmd = BLE_UUID128_INIT(
    0x9e, 0xca, 0xdc, 0x24, 0x0e, 0xe5, 0xa9, 0xe0, 0x93, 0xf3, 0xa3, 0xb5, 0x01, 0x00, 0x40, 0x6e);
const ble_uuid128_t kUuidChrCmdWrite = BLE_UUID128_INIT(
    0x9e, 0xca, 0xdc, 0x24, 0x0e, 0xe5, 0xa9, 0xe0, 0x93, 0xf3, 0xa3, 0xb5, 0x02, 0x00, 0x40, 0x6e);
const ble_uuid128_t kUuidChrCmdNotify = BLE_UUID128_INIT(
    0x9e, 0xca, 0xdc, 0x24, 0x0e, 0xe5, 0xa9, 0xe0, 0x93, 0xf3, 0xa3, 0xb5, 0x03, 0x00, 0x40, 0x6e);

struct Frame {
    char* bytes;
    bool usb;
};

QueueHandle_t g_cmd_queue = nullptr;
QueueHandle_t g_out_queue = nullptr;
QueueHandle_t g_usb_log_queue = nullptr;

std::atomic<uint16_t> g_conn_handle{BLE_HS_CONN_HANDLE_NONE};
std::atomic<bool> g_encrypted{false};
std::atomic<bool> g_cmd_subscribed{false};
std::atomic<bool> g_hid_touch_sub{false};
std::atomic<bool> g_hid_kbd_sub{false};
std::atomic<bool> g_hid_consumer_sub{false};
std::atomic<bool> g_hid_mouse_sub{false};
std::atomic<bool> g_emergency_stopped{false};
std::atomic<bool> g_forget_requested{false};
std::atomic<uint8_t> g_battery_level{100};
std::atomic<uint32_t> g_actions_sent{0};

uint8_t g_own_addr_type = 0;
uint8_t g_protocol_mode = 1; // 1 = Report Protocol

uint16_t g_touch_handle = 0;
uint16_t g_kbd_handle = 0;
uint16_t g_consumer_handle = 0;
uint16_t g_mouse_handle = 0;
uint16_t g_batt_handle = 0;
uint16_t g_cmd_notify_handle = 0;

std::string g_ble_rx_buf;

// Report Reference descriptors: {Report ID, Report Type (1 = Input)}
uint8_t g_ref_touch[2]    = {hid::kReportIdTouch, 0x01};
uint8_t g_ref_kbd[2]      = {hid::kReportIdKeyboard, 0x01};
uint8_t g_ref_consumer[2] = {hid::kReportIdConsumer, 0x01};
uint8_t g_ref_mouse[2]    = {hid::kReportIdMouse, 0x01};

bool enqueue(QueueHandle_t q, const std::string& data, bool usb = false)
{
    if (!q || data.size() >= 4096) return false;
    Frame f{};
    f.usb = usb;
    f.bytes = static_cast<char*>(heap_caps_malloc(data.size() + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if (!f.bytes) f.bytes = static_cast<char*>(malloc(data.size() + 1));
    if (!f.bytes) return false;
    memcpy(f.bytes, data.c_str(), data.size() + 1);
    if (xQueueSend(q, &f, 0) == pdTRUE) return true;
    free(f.bytes);
    return false;
}

int hid_info_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    // bcdHID = 0x0111 (1.11), bCountryCode = 0x00, Flags = 0x03 (RemoteWake | NormallyConnectable)
    static constexpr uint8_t kHidInfo[4] = {0x11, 0x01, 0x00, 0x03};
    return os_mbuf_append(ctxt->om, kHidInfo, sizeof(kHidInfo)) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int hid_report_map_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    return os_mbuf_append(ctxt->om, hid::kCompositeReportMap, sizeof(hid::kCompositeReportMap)) == 0
        ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int hid_ctrl_pt_cb(uint16_t, uint16_t, ble_gatt_access_ctxt*, void*)
{
    return 0;
}

int hid_proto_mode_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR) {
        return os_mbuf_append(ctxt->om, &g_protocol_mode, 1) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
    }
    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        uint16_t len = 0;
        uint8_t val = 1;
        if (ble_hs_mbuf_to_flat(ctxt->om, &val, 1, &len) == 0 && len == 1) {
            g_protocol_mode = val;
        }
        return 0;
    }
    return BLE_ATT_ERR_UNLIKELY;
}

int hid_report_read_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void* arg)
{
    size_t len = std::min<size_t>(8, std::max<size_t>(1, reinterpret_cast<uintptr_t>(arg)));
    uint8_t zeros[8] = {};
    return os_mbuf_append(ctxt->om, zeros, len) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int hid_report_ref_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void* arg)
{
    const uint8_t* ref = static_cast<const uint8_t*>(arg);
    return os_mbuf_append(ctxt->om, ref, 2) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int dis_mfg_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    static constexpr char kMfg[] = "OhMyDive";
    return os_mbuf_append(ctxt->om, kMfg, sizeof(kMfg) - 1) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int dis_pnp_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    // Vendor ID Source = 0x02 (USB-IF), VID = 0x02E5 (Espressif), PID = 0x0DD1, Version = 0x0002
    static constexpr uint8_t kPnpId[7] = {0x02, 0xE5, 0x02, 0xD1, 0x0D, 0x02, 0x00};
    return os_mbuf_append(ctxt->om, kPnpId, sizeof(kPnpId)) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int batt_level_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    uint8_t level = g_battery_level.load();
    return os_mbuf_append(ctxt->om, &level, 1) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

int cmd_access_cb(uint16_t, uint16_t, ble_gatt_access_ctxt* ctxt, void*)
{
    if (ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR) {
        char buf[512];
        uint16_t len = 0;
        if (ble_hs_mbuf_to_flat(ctxt->om, buf, sizeof(buf), &len) != 0) {
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        }
        // Accept both single JSON object writes (CoreBluetooth direct write) and newline-delimited frames
        if (len > 0 && buf[0] == '{' && buf[len - 1] == '}' && g_ble_rx_buf.empty()) {
            enqueue(g_cmd_queue, std::string(buf, len), false);
            return 0;
        }
        g_ble_rx_buf.append(buf, len);
        if (g_ble_rx_buf.size() > 4095) {
            g_ble_rx_buf.clear();
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        }
        auto nl = g_ble_rx_buf.find('\n');
        while (nl != std::string::npos) {
            if (nl > 0) enqueue(g_cmd_queue, g_ble_rx_buf.substr(0, nl), false);
            g_ble_rx_buf.erase(0, nl + 1);
            nl = g_ble_rx_buf.find('\n');
        }
        return 0;
    }
    static constexpr char kVer[] = "OhMyDive-ESP32 0.1.0";
    return os_mbuf_append(ctxt->om, kVer, sizeof(kVer) - 1) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

// Descriptor arrays for the 4 HID Input Report characteristics
ble_gatt_dsc_def g_dsc_touch[2]{};
ble_gatt_dsc_def g_dsc_kbd[2]{};
ble_gatt_dsc_def g_dsc_consumer[2]{};
ble_gatt_dsc_def g_dsc_mouse[2]{};

ble_gatt_chr_def g_hid_chrs[9]{};
ble_gatt_chr_def g_dis_chrs[3]{};
ble_gatt_chr_def g_bas_chrs[2]{};
ble_gatt_chr_def g_cmd_chrs[3]{};
ble_gatt_svc_def g_services[5]{};

void start_advertising();

int gap_event_cb(ble_gap_event* event, void*)
{
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            g_conn_handle = event->connect.conn_handle;
            ble_gap_conn_desc desc{};
            bool enc = ble_gap_conn_find(g_conn_handle, &desc) == 0 && desc.sec_state.encrypted;
            g_encrypted = enc;
            if (!enc) {
                ble_gap_security_initiate(g_conn_handle);
            }
            ESP_LOGI(kTag, "Connected handle=%u enc=%d", g_conn_handle.load(), enc ? 1 : 0);
        } else {
            start_advertising();
        }
        break;

    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(kTag, "Disconnected reason=%d", event->disconnect.reason);
        g_conn_handle = BLE_HS_CONN_HANDLE_NONE;
        g_encrypted = false;
        g_cmd_subscribed = false;
        g_hid_touch_sub = false;
        g_hid_kbd_sub = false;
        g_hid_consumer_sub = false;
        g_hid_mouse_sub = false;
        g_ble_rx_buf.clear();
        start_advertising();
        break;

    case BLE_GAP_EVENT_ENC_CHANGE:
        if (event->enc_change.status == 0) {
            ble_gap_conn_desc desc{};
            if (ble_gap_conn_find(event->enc_change.conn_handle, &desc) == 0) {
                g_encrypted = desc.sec_state.encrypted;
            }
        }
        break;

    case BLE_GAP_EVENT_SUBSCRIBE: {
        const uint16_t h = event->subscribe.attr_handle;
        const bool sub = event->subscribe.cur_notify != 0;
        const char* channel = "other";
        if (h == g_touch_handle) { g_hid_touch_sub = sub; channel = "touch"; }
        else if (h == g_kbd_handle) { g_hid_kbd_sub = sub; channel = "kbd"; }
        else if (h == g_consumer_handle) { g_hid_consumer_sub = sub; channel = "consumer"; }
        else if (h == g_mouse_handle) { g_hid_mouse_sub = sub; channel = "mouse"; }
        else if (h == g_cmd_notify_handle) { g_cmd_subscribed = sub; channel = "cmd"; }
        ESP_LOGI(kTag, "Subscribe channel=%s handle=%u notify=%d", channel, h, sub ? 1 : 0);
        break;
    }

    case BLE_GAP_EVENT_REPEAT_PAIRING: {
        ble_gap_conn_desc desc{};
        if (ble_gap_conn_find(event->repeat_pairing.conn_handle, &desc) == 0) {
            ble_store_util_delete_peer(&desc.peer_id_addr);
        }
        return BLE_GAP_REPEAT_PAIRING_RETRY;
    }

    default:
        break;
    }
    return 0;
}

void start_advertising()
{
    ble_hs_adv_fields adv{};
    adv.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    adv.appearance = 0x03C0; // Generic HID (iOS recognizes cleanly as HID accessory)
    adv.appearance_is_present = 1;
    ble_uuid16_t uuids16[1] = {kUuidSvcHid};
    adv.uuids16 = uuids16;
    adv.num_uuids16 = 1;
    adv.uuids16_is_complete = 1;
    ble_gap_adv_set_fields(&adv);

    ble_hs_adv_fields rsp{};
    const char* name = ble_svc_gap_device_name();
    rsp.name = reinterpret_cast<const uint8_t*>(name);
    rsp.name_len = static_cast<uint8_t>(strlen(name));
    rsp.name_is_complete = 1;
    ble_gap_adv_rsp_set_fields(&rsp);

    ble_gap_adv_params params{};
    params.conn_mode = BLE_GAP_CONN_MODE_UND;
    params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    ble_gap_adv_start(g_own_addr_type, nullptr, BLE_HS_FOREVER, &params, gap_event_cb, nullptr);
}

void on_sync()
{
    ble_hs_util_ensure_addr(0);
    ble_hs_id_infer_auto(0, &g_own_addr_type);
    start_advertising();
}

void nimble_host_task(void*)
{
    nimble_port_run();
    nimble_port_freertos_deinit();
}

bool notify_hid_report(uint16_t attr_handle, const std::atomic<bool>& subscribed, const uint8_t* payload, size_t len)
{
    if (g_emergency_stopped.load()) return false;
    uint16_t conn = g_conn_handle.load();
    if (conn == BLE_HS_CONN_HANDLE_NONE || !g_encrypted.load() || !subscribed.load()) return false;
    os_mbuf* om = ble_hs_mbuf_from_flat(payload, len);
    if (!om) return false;
    int rc = ble_gatts_notify_custom(conn, attr_handle, om);
    return rc == 0;
}

void io_task(void*)
{
    std::string usb_rx;
    Frame frame{};
    while (true) {
        char ch = 0;
        while (usb_serial_jtag_read_bytes(&ch, 1, 0) == 1) {
            if (ch == '\n' || ch == '\r') {
                if (!usb_rx.empty()) {
                    enqueue(g_cmd_queue, usb_rx, true);
                    usb_rx.clear();
                }
            } else if (usb_rx.size() < 4095) {
                usb_rx.push_back(ch);
            } else {
                usb_rx.clear();
            }
        }

        while (xQueueReceive(g_usb_log_queue, &frame, 0) == pdTRUE) {
            std::string line = std::string(frame.bytes) + "\n";
            free(frame.bytes);
            usb_serial_jtag_write_bytes(line.data(), line.size(), pdMS_TO_TICKS(50));
        }

        uint16_t conn = g_conn_handle.load();
        if (conn != BLE_HS_CONN_HANDLE_NONE && g_cmd_subscribed.load()) {
            while (xQueueReceive(g_out_queue, &frame, 0) == pdTRUE) {
                std::string line = std::string(frame.bytes) + "\n";
                free(frame.bytes);
                size_t mtu = std::max<size_t>(20, ble_att_mtu(conn) - 3);
                for (size_t off = 0; off < line.size(); off += mtu) {
                    size_t chunk = std::min(mtu, line.size() - off);
                    os_mbuf* om = ble_hs_mbuf_from_flat(line.data() + off, chunk);
                    if (om) ble_gatts_notify_custom(conn, g_cmd_notify_handle, om);
                }
            }
        } else {
            while (xQueueReceive(g_out_queue, &frame, 0) == pdTRUE) free(frame.bytes);
        }

        if (g_forget_requested.exchange(false)) {
            if (conn != BLE_HS_CONN_HANDLE_NONE) {
                ble_gap_terminate(conn, BLE_ERR_REM_USER_CONN_TERM);
            }
            ble_store_clear();
            log_usb("{\"t\":\"ble_bonds_cleared\"}");
        }

        vTaskDelay(pdMS_TO_TICKS(10));
    }
}

void configure_gatt_tables()
{
    auto set_ref_dsc = [](ble_gatt_dsc_def dsc[2], uint8_t* ref_pair) {
        dsc[0].uuid = &kUuidDscReportRef.u;
        dsc[0].att_flags = BLE_ATT_F_READ | BLE_ATT_F_READ_ENC;
        dsc[0].access_cb = hid_report_ref_cb;
        dsc[0].arg = ref_pair;
        dsc[1] = {};
    };
    set_ref_dsc(g_dsc_touch, g_ref_touch);
    set_ref_dsc(g_dsc_kbd, g_ref_kbd);
    set_ref_dsc(g_dsc_consumer, g_ref_consumer);
    set_ref_dsc(g_dsc_mouse, g_ref_mouse);

    // HID Service characteristics
    auto set_chr = [](ble_gatt_chr_def& chr, const ble_uuid_t* uuid, ble_gatt_access_fn* cb, ble_gatt_chr_flags flags, uint16_t* handle = nullptr) {
        chr = {};
        chr.uuid = uuid;
        chr.access_cb = cb;
        chr.flags = flags;
        chr.val_handle = handle;
    };
    set_chr(g_hid_chrs[0], &kUuidChrHidInfo.u, hid_info_cb, BLE_GATT_CHR_F_READ);
    set_chr(g_hid_chrs[1], &kUuidChrReportMap.u, hid_report_map_cb, BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC);
    set_chr(g_hid_chrs[2], &kUuidChrCtrlPt.u, hid_ctrl_pt_cb, BLE_GATT_CHR_F_WRITE_NO_RSP);
    set_chr(g_hid_chrs[3], &kUuidChrProtoMode.u, hid_proto_mode_cb, BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE_NO_RSP);

    auto set_report_chr = [](ble_gatt_chr_def& chr, ble_gatt_dsc_def* dsc, uint16_t* handle, size_t report_len) {
        chr = {};
        chr.uuid = &kUuidChrReport.u;
        chr.access_cb = hid_report_read_cb;
        chr.arg = reinterpret_cast<void*>(static_cast<uintptr_t>(report_len));
        chr.descriptors = dsc;
        chr.flags = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY | BLE_GATT_CHR_F_READ_ENC;
        chr.val_handle = handle;
    };
    set_report_chr(g_hid_chrs[4], g_dsc_touch, &g_touch_handle, 7);
    set_report_chr(g_hid_chrs[5], g_dsc_kbd, &g_kbd_handle, 8);
    set_report_chr(g_hid_chrs[6], g_dsc_consumer, &g_consumer_handle, 2);
    set_report_chr(g_hid_chrs[7], g_dsc_mouse, &g_mouse_handle, 4);
    g_hid_chrs[8] = {};

    // Device Information Service
    set_chr(g_dis_chrs[0], &kUuidChrMfgName.u, dis_mfg_cb, BLE_GATT_CHR_F_READ);
    set_chr(g_dis_chrs[1], &kUuidChrPnpId.u, dis_pnp_cb, BLE_GATT_CHR_F_READ);
    g_dis_chrs[2] = {};

    // Battery Service
    set_chr(g_bas_chrs[0], &kUuidChrBattLevel.u, batt_level_cb, BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY, &g_batt_handle);
    g_bas_chrs[1] = {};

    // OhMyDive Custom Command GATT Service
    set_chr(g_cmd_chrs[0], &kUuidChrCmdWrite.u, cmd_access_cb, BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP | BLE_GATT_CHR_F_WRITE_ENC);
    set_chr(g_cmd_chrs[1], &kUuidChrCmdNotify.u, cmd_access_cb, BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_NOTIFY | BLE_GATT_CHR_F_READ_ENC, &g_cmd_notify_handle);
    g_cmd_chrs[2] = {};

    auto set_svc = [](ble_gatt_svc_def& svc, const ble_uuid_t* uuid, ble_gatt_chr_def* chrs) {
        svc = {};
        svc.type = BLE_GATT_SVC_TYPE_PRIMARY;
        svc.uuid = uuid;
        svc.characteristics = chrs;
    };
    set_svc(g_services[0], &kUuidSvcHid.u, g_hid_chrs);
    set_svc(g_services[1], &kUuidSvcDis.u, g_dis_chrs);
    set_svc(g_services[2], &kUuidSvcBas.u, g_bas_chrs);
    set_svc(g_services[3], &kUuidSvcCmd.u, g_cmd_chrs);
    g_services[4] = {};
}

} // namespace

void start(const char* device_name)
{
    g_cmd_queue = xQueueCreate(16, sizeof(Frame));
    g_out_queue = xQueueCreate(16, sizeof(Frame));
    g_usb_log_queue = xQueueCreate(16, sizeof(Frame));

    usb_serial_jtag_driver_config_t serial{};
    serial.rx_buffer_size = 4096;
    serial.tx_buffer_size = 4096;
    ESP_ERROR_CHECK(usb_serial_jtag_driver_install(&serial));

    ESP_ERROR_CHECK(nimble_port_init());
    ble_svc_gap_init();
    ble_svc_gatt_init();
    ble_svc_gap_device_name_set(device_name);

    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.sm_io_cap = BLE_HS_IO_NO_INPUT_OUTPUT; // Just Works encrypted bonding for instant iOS HID pairing
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 0;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_store_config_init();

    configure_gatt_tables();
    assert(ble_gatts_count_cfg(g_services) == 0);
    assert(ble_gatts_add_svcs(g_services) == 0);

    nimble_port_freertos_init(nimble_host_task);
    xTaskCreate(io_task, "ohmydive_ble_io", 6144, nullptr, 3, nullptr);
}

Status get_status()
{
    Status s{};
    s.connected = g_conn_handle.load() != BLE_HS_CONN_HANDLE_NONE;
    s.encrypted = g_encrypted.load();
    s.sub_touch = g_hid_touch_sub.load();
    s.sub_kbd = g_hid_kbd_sub.load();
    s.sub_consumer = g_hid_consumer_sub.load();
    s.sub_mouse = g_hid_mouse_sub.load();
    s.hid_ready = s.connected && s.encrypted && (s.sub_touch || s.sub_kbd || s.sub_consumer || s.sub_mouse);
    s.gatt_subscribed = g_cmd_subscribed.load();
    s.emergency_stopped = g_emergency_stopped.load();
    s.actions_sent = g_actions_sent.load();
    return s;
}

void update_battery_level(uint8_t percent)
{
    uint8_t clamped = std::min<uint8_t>(100, percent);
    if (g_battery_level.exchange(clamped) != clamped) {
        uint16_t conn = g_conn_handle.load();
        if (conn != BLE_HS_CONN_HANDLE_NONE && g_batt_handle != 0) {
            os_mbuf* om = ble_hs_mbuf_from_flat(&clamped, 1);
            if (om) ble_gatts_notify_custom(conn, g_batt_handle, om);
        }
    }
}

bool pop_command(std::string& json_line, bool& from_usb)
{
    Frame f{};
    if (!g_cmd_queue || xQueueReceive(g_cmd_queue, &f, 0) != pdTRUE) return false;
    json_line = f.bytes;
    from_usb = f.usb;
    free(f.bytes);
    return true;
}

void send_event(const std::string& json_line)
{
    enqueue(g_out_queue, json_line, false);
    enqueue(g_usb_log_queue, json_line, true);
}

void log_usb(const std::string& json_line)
{
    enqueue(g_usb_log_queue, json_line, true);
}

bool send_tap(double x_norm, double y_norm, int hold_ms)
{
    auto down = hid::pack_touch_report(true, x_norm, y_norm, 0);
    auto up = hid::pack_touch_report(false, x_norm, y_norm, 0);
    if (!notify_hid_report(g_touch_handle, g_hid_touch_sub, down.data(), down.size())) return false;
    vTaskDelay(pdMS_TO_TICKS(std::max(20, hold_ms)));
    bool ok = notify_hid_report(g_touch_handle, g_hid_touch_sub, up.data(), up.size());
    if (ok) g_actions_sent.fetch_add(1);
    return ok;
}

bool send_long_press(double x_norm, double y_norm, int duration_ms)
{
    return send_tap(x_norm, y_norm, std::max(300, duration_ms));
}

bool send_swipe(double from_x, double from_y, double to_x, double to_y, int duration_ms)
{
    constexpr int kSteps = 16;
    const int step_delay = std::max(8, duration_ms / kSteps);
    for (int i = 0; i <= kSteps; ++i) {
        if (g_emergency_stopped.load()) {
            auto release = hid::pack_touch_report(false, to_x, to_y, 0);
            notify_hid_report(g_touch_handle, g_hid_touch_sub, release.data(), release.size());
            return false;
        }
        double t = static_cast<double>(i) / static_cast<double>(kSteps);
        double cx = from_x + (to_x - from_x) * t;
        double cy = from_y + (to_y - from_y) * t;
        auto pkt = hid::pack_touch_report(true, cx, cy, 0);
        if (!notify_hid_report(g_touch_handle, g_hid_touch_sub, pkt.data(), pkt.size())) return false;
        vTaskDelay(pdMS_TO_TICKS(step_delay));
    }
    auto up = hid::pack_touch_report(false, to_x, to_y, 0);
    bool ok = notify_hid_report(g_touch_handle, g_hid_touch_sub, up.data(), up.size());
    if (ok) g_actions_sent.fetch_add(1);
    return ok;
}

bool send_hotkey(const std::vector<std::string>& keys)
{
    uint8_t modifiers = 0;
    uint8_t keycode = 0;
    for (const auto& k : keys) {
        uint8_t m = 0, c = 0;
        if (hid::lookup_key_name(k, m, c)) {
            modifiers |= m;
            if (c != 0) keycode = c;
        }
    }
    auto press = hid::pack_keyboard_report(modifiers, keycode);
    auto release = hid::pack_keyboard_report(0, 0);
    if (!notify_hid_report(g_kbd_handle, g_hid_kbd_sub, press.data(), press.size())) return false;
    vTaskDelay(pdMS_TO_TICKS(45));
    bool ok = notify_hid_report(g_kbd_handle, g_hid_kbd_sub, release.data(), release.size());
    if (ok) g_actions_sent.fetch_add(1);
    return ok;
}

bool send_home()
{
    auto press = hid::pack_consumer_report(hid::kConsumerHome);
    auto release = hid::pack_consumer_report(0x0000);
    if (!notify_hid_report(g_consumer_handle, g_hid_consumer_sub, press.data(), press.size())) return false;
    vTaskDelay(pdMS_TO_TICKS(45));
    bool ok = notify_hid_report(g_consumer_handle, g_hid_consumer_sub, release.data(), release.size());
    if (ok) g_actions_sent.fetch_add(1);
    return ok;
}

bool send_text_unicode(const std::string& utf8_text)
{
    if (utf8_text.empty()) return true;
    auto release = hid::pack_keyboard_report(0, 0);
    size_t typed = 0;
    for (unsigned char uc : utf8_text) {
        if (g_emergency_stopped.load()) return false;
        if (uc >= 0x80) continue; // Non-ASCII is pasted by iOS App via clipboard + Cmd+V
        uint8_t mod = 0, code = 0;
        if (!hid::lookup_ascii_key(static_cast<char>(uc), mod, code)) continue;
        auto press = hid::pack_keyboard_report(mod, code);
        if (!notify_hid_report(g_kbd_handle, g_hid_kbd_sub, press.data(), press.size())) return false;
        vTaskDelay(pdMS_TO_TICKS(18));
        notify_hid_report(g_kbd_handle, g_hid_kbd_sub, release.data(), release.size());
        vTaskDelay(pdMS_TO_TICKS(14));
        ++typed;
    }
    if (typed == 0) return false;
    g_actions_sent.fetch_add(1);
    return true;
}

void trigger_emergency_stop()
{
    g_emergency_stopped = true;
    // Immediately send release packets on all HID channels before locking
    uint16_t conn = g_conn_handle.load();
    if (conn != BLE_HS_CONN_HANDLE_NONE && g_encrypted.load()) {
        auto touch_up = hid::pack_touch_report(false, 0.5, 0.5, 0);
        auto kbd_up = hid::pack_keyboard_report(0, 0);
        auto cons_up = hid::pack_consumer_report(0);
        if (os_mbuf* om = ble_hs_mbuf_from_flat(touch_up.data(), touch_up.size())) ble_gatts_notify_custom(conn, g_touch_handle, om);
        if (os_mbuf* om = ble_hs_mbuf_from_flat(kbd_up.data(), kbd_up.size())) ble_gatts_notify_custom(conn, g_kbd_handle, om);
        if (os_mbuf* om = ble_hs_mbuf_from_flat(cons_up.data(), cons_up.size())) ble_gatts_notify_custom(conn, g_consumer_handle, om);
    }
    send_event("{\"t\":\"emergency_stop\",\"source\":\"hardware_button\"}");
}

void clear_emergency_stop()
{
    g_emergency_stopped = false;
    send_event("{\"t\":\"resumed\",\"source\":\"hardware_button\"}");
}

void forget_all_bonds()
{
    g_forget_requested = true;
}

} // namespace ohmydive::ble
