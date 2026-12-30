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
        session.autoContinueHardwareLoop = true
        session.useSwipeGestureForHome = true
        session.onLiveActivitySync = { snapshot in
            liveActivity.sync(snapshot: snapshot)
        }
        session.onPreparePasteboardText = { text in
            UIPasteboard.general.string = text
            return UIPasteboard.general.string == text
        }
        session.onTraceEvent = { line in
            Self.appendSessionTrace(line)
        }
        session.setNetworkMetricsHandler { metrics in
            Self.appendSessionTrace(metrics.logLine)
        }
        session.onBeforePlanCapture = { [weak session, weak capture] in
            guard let session,
                  session.screenMetrics.isBroadcasting,
                  session.autoHardwareStepCount == 0,
                  UIApplication.shared.applicationState == .active else {
                return
            }
            // 收起软件键盘并立即放开采样节流，260ms 极速落稳
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            capture?.resetSampleThrottle()
            try? await Task.sleep(for: .milliseconds(260))
        }
        session.onAfterHardwareAction = { [weak capture] in
            capture?.resetSampleThrottle()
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
                    Task { await store.prewarmAIPlannerConnection(force: true) }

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

    nonisolated private static let traceLogLock = NSLock()

    nonisolated private static func appendSessionTrace(_ line: String) {
        traceLogLock.lock()
        defer { traceLogLock.unlock() }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let fileURL = caches.appendingPathComponent("session_trace.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "[\(stamp)] \(line)\n"
        guard let data = entry.data(using: .utf8) else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > 256 * 1024 {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if FileManager.default.fileExists(atPath: fileURL.path),
           let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL, options: .atomic)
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
    private var notifyChar: CBCharacteristic?
    private var notifySubscribed: Bool = false
    private var actuator: ESP32TransportActuator?
    private var handshakeTask: Task<Void, Never>?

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
        handshakeTask?.cancel()
        handshakeTask = nil
        isConnected = false
        notifySubscribed = false
        commandChar = nil
        notifyChar = nil
        if let actuator {
            Task { await actuator.handleDisconnect() }
        }
    }

    private func discoverOrReconnect() {
        guard let central else { return }
        let cmdService = CBUUID(string: ESP32BLEContract.commandServiceUUID)
        let hidService = CBUUID(string: ESP32BLEContract.standardHIDServiceUUID)

        // 1. 优先按专属 128-bit GATT 命令服务查找已被 iOS 系统自动连上的 OhMyDive Click（绝不误连其它蓝牙键鼠）
        let cmdConnected = central.retrieveConnectedPeripherals(withServices: [cmdService])
        if let existing = cmdConnected.first(where: { ($0.name ?? "").localizedCaseInsensitiveContains("OhMyDive") })
            ?? cmdConnected.first {
            connect(to: existing)
            return
        }

        // 2. 兜底在已连接 HID 外设中仅按名称精准匹配 OhMyDive
        let hidConnected = central.retrieveConnectedPeripherals(withServices: [hidService])
        if let existing = hidConnected.first(where: { ($0.name ?? "").localizedCaseInsensitiveContains("OhMyDive") }) {
            connect(to: existing)
            return
        }

        // 3. 未建立系统连接时，不限 128-bit 服务过滤（ESP32 Legacy ADV 仅广播 0x1812 + 设备名）
        store?.updateBLEPhase(.scanning)
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func connect(to target: CBPeripheral) {
        central?.stopScan()
        handshakeTask?.cancel()
        handshakeTask = nil
        peripheral = target
        discoveredName = target.name ?? "OhMyDive Click (ESP32-S3)"
        target.delegate = self
        store?.updateBLEPhase(.connecting)
        central?.connect(target, options: nil)
    }

    /// 订阅就绪且命令特征已找到后发起带退避重试的 `status` 握手，解决 App 重开时 CCCD 订阅与首包竞态导致卡在「正在握手」的问题。
    private func startHandshakeIfReady() {
        guard isConnected,
              peripheral?.state == .connected,
              commandChar != nil,
              notifySubscribed,
              let actuator,
              handshakeTask == nil else {
            return
        }

        handshakeTask = Task { @MainActor [weak self] in
            defer { self?.handshakeTask = nil }
            await actuator.markLinkConnected()
            do {
                _ = try await actuator.performHandshakeWithRetry(
                    maxAttempts: 4,
                    initialDelayMs: 120,
                    retryDelayMs: 400
                )
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.isConnected, self.peripheral?.state == .connected else { return }
                if await actuator.currentStatus == nil {
                    self.store?.statusBanner = "蓝牙已连接，但表盘状态握手超时，请点「重新扫描」或确认 StopWatch 保持亮屏。"
                }
            }
        }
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
        handshakeTask?.cancel()
        handshakeTask = nil
        isConnected = true
        notifySubscribed = false
        commandChar = nil
        notifyChar = nil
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
        if let error {
            store?.statusBanner = "发现 StopWatch 蓝牙服务失败：\(error.localizedDescription)"
            return
        }
        let targetUUID = CBUUID(string: ESP32BLEContract.commandServiceUUID)
        guard let services = peripheral.services,
              let cmdService = services.first(where: { $0.uuid == targetUUID }) else {
            store?.statusBanner = "已连上蓝牙设备，但未发现 OhMyDive 控制服务，请确认连接的是 OhMyDive Click。"
            return
        }
        peripheral.discoverCharacteristics(
            [
                CBUUID(string: ESP32BLEContract.commandWriteCharUUID),
                CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID)
            ],
            for: cmdService
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            store?.statusBanner = "发现 StopWatch 蓝牙特征失败：\(error.localizedDescription)"
            return
        }
        guard let chars = service.characteristics else { return }
        for char in chars {
            if char.uuid == CBUUID(string: ESP32BLEContract.commandWriteCharUUID) {
                commandChar = char
            } else if char.uuid == CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID) {
                notifyChar = char
            }
        }
        guard let notifyChar else {
            store?.statusBanner = "未找到 StopWatch 状态回传通道，请重新扫描连接。"
            return
        }
        // App 重开时蓝牙连接若未断，特征可能已处于 notifying 状态；确保先收齐 commandChar 再发起订阅与握手
        if notifyChar.isNotifying {
            notifySubscribed = true
            startHandshakeIfReady()
        }
        peripheral.setNotifyValue(true, for: notifyChar)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == CBUUID(string: ESP32BLEContract.telemetryNotifyCharUUID) else {
            return
        }
        if let error {
            store?.statusBanner = "订阅 StopWatch 状态通道失败：\(error.localizedDescription)"
            return
        }
        notifySubscribed = characteristic.isNotifying
        if notifySubscribed {
            startHandshakeIfReady()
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
