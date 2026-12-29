import OhMyDiveCore
import OhMyDiveUI
import SwiftUI

#if os(iOS)
import CoreBluetooth
import UIKit

@main
struct OhMyDiveMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: DiveSessionStore
    @State private var captureManager: InProcessScreenCaptureManager
    @State private var bleManager: BLEHardwareManager
    @State private var voiceManager: VoiceInputManager
    @State private var liveActivityController: LiveActivityController

    init() {
        let session = DiveSessionStore.makePersistent()
        let capture = InProcessScreenCaptureManager(store: session)
        let ble = BLEHardwareManager(store: session)
        let voice = VoiceInputManager(store: session)
        let liveActivity = LiveActivityController()

        session.onRequestNativeScreenShareStart = {
            capture.presentSystemPicker()
        }
        session.onRequestNativeScreenShareStop = {
            Task { await capture.stopCapture() }
        }
        session.onRequestBLEScan = {
            ble.startScanning()
        }
        session.onRequestVoiceStart = {
            voice.startListening()
        }
        session.onRequestVoiceStop = {
            voice.stopListening()
        }
        session.onLiveActivitySync = { snapshot in
            liveActivity.sync(snapshot: snapshot)
        }

        _store = State(initialValue: session)
        _captureManager = State(initialValue: capture)
        _bleManager = State(initialValue: ble)
        _voiceManager = State(initialValue: voice)
        _liveActivityController = State(initialValue: liveActivity)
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

                    // 监听设备方向变化，横竖屏旋转时立即失效旧校准防误点
                    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                    let orientationTask = Task { @MainActor in
                        for await _ in NotificationCenter.default.notifications(named: UIDevice.orientationDidChangeNotification) {
                            if let mapped = Self.mapOrientation(UIDevice.current.orientation) {
                                await store.updateScreenOrientation(mapped)
                            }
                        }
                    }

                    // 持续轮询灵动岛 Live Activity 回传的审批/急停指令（300ms 响应）
                    defer { orientationTask.cancel() }
                    while !Task.isCancelled {
                        await store.pollSharedExtensionCommands()
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        Task { await store.pollSharedExtensionCommands() }
                    }
                }
        }
    }

    private static func mapOrientation(_ orientation: UIDeviceOrientation) -> ScreenOrientation? {
        switch orientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return nil
        }
    }
}

/// 标准 CoreBluetooth 伴侣硬件传输层（免 MFi）：
/// 1. 优先通过 `retrieveConnectedPeripherals` 找回已被 iOS 系统自动连上的 BLE HID 外设（OhMyDive Click）；
/// 2. 未连接时扫描广播名包含 `OhMyDive` 的周边设备（ESP32 广播包放 16-bit HID UUID 0x1812 + 名称）；
/// 3. 订阅 `6E400003` Notify 后立即握手 `status`，通过严格 FIFO `AsyncStream<Data>` 按顺序喂给 `ESP32TransportActuator`，
///    杜绝多 Task 竞争导致的 Notify 分片乱序问题；同时把蓝牙权限/开关状态同步展示到界面。
@Observable
@MainActor
final class BLEHardwareManager: NSObject, ESP32ByteTransport {
    nonisolated let channelName: String = "ble-gatt-esp32"

    var discoveredName: String?
    var isConnected: Bool = false

    private weak var store: DiveSessionStore?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var commandChar: CBCharacteristic?
    private var notifySubscribed: Bool = false
    private var actuator: ESP32TransportActuator?

    // 严格 FIFO 字节消费管线，确保 BLE Notify 分包按原始到达顺序进入 ESP32LineAssembler
    private var incomingContinuation: AsyncStream<Data>.Continuation?
    private var incomingConsumerTask: Task<Void, Never>?

    init(store: DiveSessionStore? = nil) {
        self.store = store
        super.init()
    }

    func bind(actuator: ESP32TransportActuator) {
        self.actuator = actuator
        incomingConsumerTask?.cancel()
        incomingContinuation?.finish()

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.incomingContinuation = continuation
        self.incomingConsumerTask = Task {
            for await chunk in stream {
                await actuator.handleIncomingBytes(chunk)
            }
        }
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
            return max(20, min(mtu, 512))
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
        } else if let central {
            handleCentralState(central)
        }
    }

    private func handleCentralState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            discoverOrReconnect()
        case .poweredOff:
            resetLinkState()
            store?.updateBLEPhase(.poweredOff, banner: "系统蓝牙尚未开启，打开蓝牙后即可自动连接 OhMyDive Click。")
        case .unauthorized:
            resetLinkState()
            store?.updateBLEPhase(.unauthorized, banner: "未授予蓝牙权限，请在系统设置中允许 OhMyDive 使用蓝牙。")
        case .unsupported:
            resetLinkState()
            store?.updateBLEPhase(.unsupported, banner: "当前设备环境不支持蓝牙，可开启下方 Demo 模拟器体验。")
        default:
            break
        }
    }

    private func resetLinkState() {
        isConnected = false
        notifySubscribed = false
        commandChar = nil
        if let actuator {
            Task { await actuator.handleDisconnect() }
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
        store?.updateBLEPhase(.scanning)
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func connect(to target: CBPeripheral) {
        central?.stopScan()
        peripheral = target
        discoveredName = target.name ?? "OhMyDive Click (ESP32-S3)"
        target.delegate = self
        store?.updateBLEPhase(.connecting)
        central?.connect(target, options: nil)
    }
}

extension BLEHardwareManager: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        handleCentralState(central)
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
        store?.updateBLEPhase(.handshaking)
        peripheral.discoverServices([CBUUID(string: ESP32BLEContract.commandServiceUUID)])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        resetLinkState()
        store?.updateBLEPhase(.disconnected, banner: "连接 OhMyDive Click 失败：\(error?.localizedDescription ?? "未知错误")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        resetLinkState()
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

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            store?.statusBanner = "向 StopWatch 写入蓝牙指令失败：\(error.localizedDescription)"
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID),
              let data = characteristic.value else {
            return
        }
        incomingContinuation?.yield(data)
    }
}
#endif
