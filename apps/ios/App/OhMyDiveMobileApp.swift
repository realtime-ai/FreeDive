import OhMyDiveCore
import OhMyDiveUI
import SwiftUI

#if os(iOS)
import CoreBluetooth

@main
struct OhMyDiveMobileApp: App {
    @State private var store: DiveSessionStore
    @State private var captureManager: InProcessScreenCaptureManager
    @State private var bleManager: BLEHardwareManager

    init() {
        let session = DiveSessionStore()
        let capture = InProcessScreenCaptureManager(store: session)
        let ble = BLEHardwareManager()

        session.onRequestNativeScreenShareStart = {
            capture.presentSystemPicker()
        }
        session.onRequestNativeScreenShareStop = {
            Task { await capture.stopCapture() }
        }
        session.onRequestBLEScan = {
            ble.startScanning()
        }

        _store = State(initialValue: session)
        _captureManager = State(initialValue: capture)
        _bleManager = State(initialValue: ble)
    }

    var body: some Scene {
        WindowGroup {
            OhMyDiveRootView(store: store)
                .task {
                    // 绑定 ESP32 BLE 传输执行器并尝试自动回连已配对的 OhMyDive Click
                    let actuator = ESP32TransportActuator(transport: bleManager)
                    bleManager.bind(actuator: actuator)
                    await store.attachESP32Actuator(actuator)
                    bleManager.startScanning()

                    // 持续轮询灵动岛 Live Activity 回传的审批/急停指令
                    while !Task.isCancelled {
                        await store.pollSharedExtensionCommands()
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                }
        }
    }
}

/// 标准 CoreBluetooth 伴侣硬件传输层（免 MFi）：
/// 1. 优先通过 `retrieveConnectedPeripherals` 找回已被 iOS 系统自动连上的 BLE HID 外设（OhMyDive Click）；
/// 2. 未连接时扫描广播名包含 `OhMyDive` 的周边设备（ESP32 广播包放 16-bit HID UUID 0x1812 + 名称）；
/// 3. 订阅 `6E400003` Notify 后立即握手 `status`，透传全部字节给 `ESP32TransportActuator` 做分帧、回执、急停与断连恢复。
@Observable
@MainActor
final class BLEHardwareManager: NSObject, ESP32ByteTransport {
    nonisolated let channelName: String = "ble-gatt-esp32"

    var discoveredName: String?
    var isConnected: Bool = false

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var commandChar: CBCharacteristic?
    private var notifySubscribed: Bool = false
    private var actuator: ESP32TransportActuator?

    func bind(actuator: ESP32TransportActuator) {
        self.actuator = actuator
    }

    var isLinkConnected: Bool {
        get async {
            isConnected && peripheral?.state == .connected && commandChar != nil && notifySubscribed
        }
    }

    var maxWriteChunkBytes: Int {
        get async {
            guard let peripheral else { return 20 }
            let mtu = peripheral.maximumWriteValueLength(for: .withResponse)
            return max(20, min(mtu, 244))
        }
    }

    func writeChunk(_ data: Data) async throws {
        guard let peripheral, let commandChar, isConnected else {
            throw HardwareActuatorError.disconnected
        }
        peripheral.writeValue(data, for: commandChar, type: .withResponse)
    }

    func startScanning() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn {
            discoverOrReconnect()
        }
    }

    private func discoverOrReconnect() {
        guard let central else { return }
        let cmdService = CBUUID(string: ESP32BLEContract.commandServiceUUID)
        let hidService = CBUUID(string: ESP32BLEContract.standardHIDServiceUUID)

        // iOS 蓝牙设置里已配对的 HID 外设会被系统自动接管连接并停止广播，必须先从已连接列表找回
        let alreadyConnected = central.retrieveConnectedPeripherals(withServices: [cmdService, hidService])
        if let existing = alreadyConnected.first(where: { ($0.name ?? "").localizedCaseInsensitiveContains("OhMyDive") })
            ?? alreadyConnected.first {
            connect(to: existing)
            return
        }

        // 未建立系统连接时，不限 128-bit 服务过滤（ESP32 Legacy ADV 仅广播 0x1812 + 设备名）
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func connect(to target: CBPeripheral) {
        central?.stopScan()
        peripheral = target
        discoveredName = target.name ?? "OhMyDive Click (ESP32-S3)"
        target.delegate = self
        central?.connect(target, options: nil)
    }
}

extension BLEHardwareManager: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            discoverOrReconnect()
        } else {
            isConnected = false
            notifySubscribed = false
            commandChar = nil
            if let actuator {
                Task { await actuator.handleDisconnect() }
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        guard advName.localizedCaseInsensitiveContains("OhMyDive") else { return }
        connect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        isConnected = true
        notifySubscribed = false
        commandChar = nil
        peripheral.discoverServices([CBUUID(string: ESP32BLEContract.commandServiceUUID)])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        isConnected = false
        notifySubscribed = false
        commandChar = nil
        if let actuator {
            Task { await actuator.handleDisconnect() }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        isConnected = false
        notifySubscribed = false
        commandChar = nil
        if let actuator {
            Task { await actuator.handleDisconnect() }
        }
        // 安全回连：断连不重放旧动作，仅尝试重新发现并重新握手
        if central.state == .poweredOn {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                self?.discoverOrReconnect()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == CBUUID(string: ESP32BLEContract.commandServiceUUID) {
            peripheral.discoverCharacteristics(
                [
                    CBUUID(string: ESP32BLEContract.commandWriteCharUUID),
                    CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID)
                ],
                for: service
            )
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for char in chars {
            if char.uuid == CBUUID(string: ESP32BLEContract.commandWriteCharUUID) {
                commandChar = char
            } else if char.uuid == CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID) {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID),
              characteristic.isNotifying else {
            return
        }
        notifySubscribed = true
        if let actuator {
            Task {
                _ = try? await actuator.handleConnectedAndSubscribed()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID),
              let data = characteristic.value,
              let actuator else {
            return
        }
        Task {
            await actuator.handleIncomingBytes(data)
        }
    }
}
#endif
