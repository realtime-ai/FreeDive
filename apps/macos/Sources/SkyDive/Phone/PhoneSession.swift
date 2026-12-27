import AppKit
import AVFoundation
import DiveCore
import os
import SwiftUI

/// Runs on the main thread, in the order of the calls.
private func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
}

/// The iPhone in the iPhone window: its picture, its touch channel, and who is using it, the person or the agent.
///
/// Starting and stopping the picture makes the phone leave USB for about half a second. So the picture comes first, touch
/// opens after the first frame, and closing goes the other way round.
@MainActor
final class PhoneSession: ObservableObject {
    /// What the picture shows on top of itself.
    enum Mark: Equatable {
        case agentTouch(PhoneInput)
        /// Screen guidance: tap here.
        case target(CGPoint)
        case none
    }

    @Published private(set) var status = PhoneStatus()
    @Published private(set) var frameSize: CGSize?
    /// The agent works on the phone. False again when its task ends, not when the person takes over for a moment.
    @Published private(set) var agentIsActive = false
    /// The person has the phone while a task runs.
    @Published private(set) var agentIsWaiting = false
    @Published private(set) var target: CGPoint?
    /// Shown for a moment at the bottom of the window.
    @Published private(set) var hint: String?

    let frames = PhoneFrames()
    /// The picture itself draws these.
    var onMark: ((Mark) -> Void)?
    /// Escape twice in the window.
    var onStopRequest: (() -> Void)?
    /// Fired when the iPhone window opens or becomes live so the engine can pre-warm HTTP/2.
    var onWarmup: (() -> Void)?

    private var isOpen = false
    /// Tells callbacks of an earlier opening apart.
    private var opening = 0
    // The frame queue keeps delivering during shutdown. Invalidate its opening before clearing.
    private let frameOpening = OSAllocatedUnfairLock<Int?>(initialState: nil)
    private var helper: PhoneHelperClient?
    private var capture: PhoneCapture?
    private var pendingCaptureStop: Task<Void, Never>?
    private var devices: [PhoneDevice] = []

    /// Of the last installation, for another try.
    private(set) var replacesImage = false

    private var controlSession = 0
    private var controlFailures = 0
    private var controlReadySince: TimeInterval = 0
    private var retry: Task<Void, Never>?
    private var pairing: String?
    private var hintEnd: Task<Void, Never>?
    private var pasteWatch: Task<Void, Never>?

    private var fingerIsDown = false
    private var lastTouch = CGPoint.zero
    private var heldKeys = Set<UInt16>()
    private var lastEscape: TimeInterval = 0

    private var grant: Int?
    private var grantWaiter: CheckedContinuation<Int?, Never>?
    private var lastSeq = 0
    private var results: [Int: CheckedContinuation<Void, Error>] = [:]
    private var lastHumanInput: TimeInterval = 0
    /// Goes up with every input of the person. What the agent planned before that is void.
    private(set) var humanInputs = 0

    /// The agent goes on after the person has left the phone alone for this long.
    static let quietSeconds: TimeInterval = 1.5

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Open and close

    func open() {
        guard !isOpen else { return }
        isOpen = true
        opening += 1
        frameOpening.withLock { [opening] in $0 = opening }
        status = PhoneStatus()
        status.hasLocalImage = PhoneDeveloperImage.local() != nil
        onWarmup?()
        startHelper()
    }

    /// Touch first, then the picture.
    func close() {
        guard isOpen else { return }
        cancelInput()
        endAgent()
        isOpen = false
        opening += 1
        frameOpening.withLock { $0 = nil }
        retry?.cancel()
        pasteWatch?.cancel()
        pasteWatch = nil
        helper?.stop()
        helper = nil
        let capture = capture
        self.capture = nil
        if let capture {
            let previousStop = pendingCaptureStop
            pendingCaptureStop = Task { @MainActor [weak self] in
                await previousStop?.value
                try? await Task.sleep(for: .milliseconds(220))
                await withCheckedContinuation { cont in
                    capture.stop { cont.resume() }
                }
                self?.pendingCaptureStop = nil
            }
        }
        frames.clear()
        frameSize = nil
        devices = []
        pairing = nil
        controlFailures = 0
        status = PhoneStatus()
    }

    private func startHelper() {
        guard let executable = PhoneHelperClient.locate() else {
            status.helper = .missing
            return
        }
        status.helper = .starting
        let helper = PhoneHelperClient(executable: executable)
        let opening = opening
        helper.onEvent = { [weak self] event in
            onMain { [weak self] in
                guard let self, self.opening == opening else { return }
                self.handle(event)
            }
        }
        helper.onExit = { [weak self] in
            onMain { [weak self] in
                guard let self, self.opening == opening else { return }
                self.helperEnded()
            }
        }
        do {
            try helper.start()
            self.helper = helper
        } catch {
            status.helper = .broken
            RunLogger.appendLine("PHONE helper did not start: \(error.localizedDescription)")
        }
    }

    private func helperEnded() {
        RunLogger.appendLine("PHONE helper ended")
        helper = nil
        dropAgentCalls()
        fingerIsDown = false
        heldKeys = []
        status.control = .closed
        status.helper = .broken
    }

    // MARK: Events

    private func handle(_ event: PhoneEvent) {
        switch event {
        case .hello:
            status.helper = .running
            connectControl()
        case .devices(let list):
            devices = list
            chooseDevice()
        case .control(let session, let state, let detail):
            guard session == controlSession else { return }
            controlChanged(state, detail)
        case .granted(let number):
            grant = number
            grantWaiter?.resume(returning: number)
            grantWaiter = nil
        case .revoked(let number):
            if grant == number { grant = nil }
        case .agentResult(let seq, let error, _):
            guard let waiter = results.removeValue(forKey: seq) else { return }
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        case .setup(let step, let ok, let error):
            setupEnded(step, ok ? nil : error ?? .other)
        case .badCommand(let detail):
            RunLogger.appendLine("PHONE command not understood: \(detail)")
        case .unknown:
            break
        }
    }

    /// Stays with one phone as long as it is there. While the picture starts, the phone is away for a moment.
    private func chooseDevice() {
        if let current = status.device {
            if let same = devices.first(where: { $0.id == current.id }) {
                status.device = same
            } else if captureIsOver {
                status.device = nil
                frameSize = nil
                frames.clear()
            }
        }
        if status.device == nil { status.device = devices.first }
        askForTrust()
        startCapture()
    }

    private var captureIsOver: Bool {
        switch status.capture {
        case .idle, .failed: return true
        default: return false
        }
    }

    /// Once for each time that the phone says no or is locked. The device list then follows the answer.
    private func askForTrust() {
        guard let device = status.device else { return pairing = nil }
        switch device.trust {
        case .untrusted where pairing != device.id:
            pairing = device.id
            helper?.send(.pair(id: device.id))
        case .locked:
            pairing = nil
            later(3) { [weak self] in
                guard let self, status.device?.trust == .locked else { return }
                helper?.send(.pair(id: device.id))
            }
        case .trusted: pairing = nil
        default: break
        }
    }

    // MARK: Picture

    private func openCapture(_ device: PhoneDevice) {
        let capture = capture ?? makeCapture()
        self.capture = capture
        status.capture = .waitingForDevice
        let hasNamesake = devices.contains { $0.id != device.id && $0.name == device.name }
        capture.start(deviceID: device.id, name: hasNamesake ? nil : device.name)
    }

    private func startCapture() {
        guard isOpen, status.mayCapture, captureIsOver, let device = status.device else { return }
        // The person has to do something about these first, or the phone has to come back.
        if status.capture == .failed(.cameraDenied) || status.capture == .failed(.cameraRestricted) { return }
        if let pending = pendingCaptureStop {
            // Wait for the previous capture's delayed stop/withdraw to finish before starting a new one so
            // global `kCMIOHardwarePropertyAllowScreenCaptureDevices` toggles never collide.
            let opening = opening
            Task { @MainActor [weak self] in
                await pending.value
                guard let self, self.isOpen, self.opening == opening, self.captureIsOver else { return }
                self.openCapture(device)
            }
            return
        }
        openCapture(device)
    }

    private func makeCapture() -> PhoneCapture {
        let capture = PhoneCapture()
        let (frames, opening, frameOpening) = (frames, opening, frameOpening)
        capture.onFrame = { buffer, time in
            frameOpening.withLockUnchecked { activeOpening in
                guard activeOpening == opening else { return }
                frames.show(buffer, at: time)
            }
        }
        capture.onState = { [weak self] state in
            onMain { [weak self] in
                guard let self, self.opening == opening else { return }
                self.captureChanged(state)
            }
        }
        return capture
    }

    private func captureChanged(_ state: PhoneCaptureState) {
        let before = status.capture
        status.capture = state
        switch state {
        case .live(let width, let height):
            let size = CGSize(width: width, height: height)
            if frameSize != size { cancelInput() }
            frameSize = size
            helper?.send(.frame(width: width, height: height))
            if case .live = before { return }
            controlFailures = 0
            onWarmup?()
            connectControl()
        case .reconnecting:
            cancelInput()
            touchIsGone()
        case .failed(let failure):
            touchIsGone()
            if case .session(let detail) = failure { RunLogger.appendLine("PHONE no picture: \(detail)") }
            if !devices.contains(where: { $0.id == status.device?.id }) { chooseDevice() }
        case .idle, .waitingForDevice, .starting:
            break
        }
    }

    // MARK: Touch channel

    private func connectControl() {
        guard status.hasPicture, status.helper == .running, let device = status.device else { return }
        retry?.cancel()
        controlSession += 1
        if !waitsForPerson { status.control = .connecting }
        helper?.send(.connect(id: device.id, session: controlSession))
    }

    /// The card stays until the phone is unlocked, although every few seconds there is another try.
    private var waitsForPerson: Bool {
        status.control == .unavailable(.locked) || status.control == .unavailable(.untrusted)
    }

    private func touchIsGone() {
        retry?.cancel()
        controlSession += 1
        helper?.send(.disconnect)
        status.control = .closed
        dropAgentCalls()
    }

    private func controlChanged(_ state: PhoneControlState, _ detail: String?) {
        guard status.hasPicture, !(state == .connecting && waitsForPerson) else { return }
        let before = status.control
        status.control = state
        switch state {
        case .ready:
            controlReadySince = Self.now
            status.imageSetup = .none
        case .connecting:
            return
        case .closed, .unavailable:
            cancelInput()
            dropAgentCalls()
            // A connection that held for a while gets every try again.
            if before == .ready, Self.now - controlReadySince > 10 { controlFailures = 0 }
            RunLogger.appendLine("PHONE touch \(state) \(detail ?? "")")
            recover(from: state)
        }
    }

    private func recover(from state: PhoneControlState) {
        switch state {
        case .unavailable(.locked), .unavailable(.untrusted):
            // Unlocking and trusting happen on the phone, so nobody has to tell this window.
            if state == .unavailable(.untrusted), let device = status.device { helper?.send(.pair(id: device.id)) }
            later(3) { [weak self] in self?.connectControl() }
        case .unavailable(.developerModeOff):
            // Otherwise the switch does not even show in the settings of the phone.
            if let device = status.device { helper?.send(.revealDeveloperMode(id: device.id)) }
        case .closed, .unavailable(.deviceGone), .unavailable(.error):
            guard controlFailures < 3 else {
                if state == .closed { status.control = .unavailable(.error) }
                return
            }
            controlFailures += 1
            status.control = .connecting
            later(Double(controlFailures)) { [weak self] in self?.connectControl() }
        default:
            break
        }
    }

    private func later(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        retry?.cancel()
        retry = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { body() }
        }
    }

    private func setupEnded(_ step: PhoneSetupStep, _ error: PhoneSetupError?) {
        switch step {
        case .pair, .revealDeveloperMode:
            break   // The device list and the person say the rest.
        case .installImage:
            if let error {
                status.imageSetup = .failed(error)
            } else {
                status.imageSetup = .none
                controlFailures = 0
                connectControl()
            }
        }
    }

    // MARK: Buttons of the cards

    /// Tries whatever is open once more.
    func tryAgain() {
        status.hasLocalImage = PhoneDeveloperImage.local() != nil
        guard status.helper == .running else {
            helper?.stop()
            helper = nil
            return startHelper()
        }
        if status.hasPicture {
            controlFailures = 0
            status.imageSetup = .none
            return connectControl()
        }
        if let device = status.device, device.trust != .trusted, device.trust != .unknown {
            pairing = device.id
            helper?.send(.pair(id: device.id))
        }
        if case .failed = status.capture { status.capture = .idle }
        chooseDevice()
    }

    func installImage(replace: Bool) {
        guard let device = status.device, let folder = PhoneDeveloperImage.local() else {
            status.hasLocalImage = false
            return
        }
        replacesImage = replace
        status.imageSetup = .running
        controlSession += 1
        helper?.send(.installImage(id: device.id, directory: folder.path, replace: replace))
    }

    func openCameraSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The person may come back from the settings with the permission given.
    func appBecameActive() {
        guard isOpen, status.capture == .failed(.cameraDenied),
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        tryAgain()
    }

    // MARK: The person

    /// False when touch does not work yet. The caller then shows no finger.
    func fingerDown(at point: CGPoint) -> Bool {
        guard touchIsReady() else { return false }
        if fingerIsDown { send(PhoneTouch(phase: .cancel, x: lastTouch.x, y: lastTouch.y)) }
        personActs()
        fingerIsDown = true
        touch(.down, point)
        return true
    }

    func fingerMoved(to point: CGPoint) { if fingerIsDown { touch(.move, point) } }

    func fingerUp(at point: CGPoint) {
        guard fingerIsDown else { return }
        fingerIsDown = false
        touch(.up, point)
    }

    /// From `PhoneScrollGesture`, which keeps down and up in order itself.
    func scroll(_ samples: [PhoneTouch]) {
        guard !samples.isEmpty, status.canTouch else { return }
        personActs()
        samples.forEach(send)
    }

    func key(_ usage: UInt16, down: Bool) {
        if down {
            guard touchIsReady() else { return }
            personActs()
            heldKeys.insert(usage)
        } else {
            guard heldKeys.remove(usage) != nil else { return }
        }
        helper?.send(.key(usage: Int(usage), down: down))
    }

    /// With modifiers held, then everything let go.
    func chord(_ modifiers: [UInt16], _ usage: UInt16) {
        let keys = modifiers + [usage]
        keys.forEach { key($0, down: true) }
        keys.reversed().forEach { key($0, down: false) }
    }

    func isHeld(_ usage: UInt16) -> Bool { heldKeys.contains(usage) }

    func releaseKeys() { heldKeys.forEach { key($0, down: false) } }

    func press(_ button: PhoneButton) {
        guard touchIsReady() else { return }
        personActs()
        helper?.send(.button(button))
    }

    /// Goes to the clipboard of the phone and is pasted there.
    func insert(_ text: String) {
        guard !text.isEmpty, touchIsReady() else { return }
        guard text.utf8.count <= 8192 else { return show("这段文字太长，一次最多粘贴约 2700 个汉字") }
        let beforeGrid = frames.latest?.grid
        let beforeSequence = frames.currentSequence
        personActs()
        helper?.send(.text(text))
        watchAndAutoAllowHumanPaste(expectedHumanInputs: humanInputs, beforeGrid: beforeGrid, beforeSequence: beforeSequence)
    }

    /// Watches briefly after a human text/paste injection and taps iOS's strict
    /// `dtpasteboardd` "允许粘贴 / Allow Paste" alert if it appears.
    private func watchAndAutoAllowHumanPaste(expectedHumanInputs: Int, beforeGrid: PhonePictureGrid?, beforeSequence: UInt64) {
        pasteWatch?.cancel()
        pasteWatch = Task { [weak self] in
            let deadline = Self.now + 0.65
            try? await Task.sleep(for: .milliseconds(110))
            var lastCheckedSequence: UInt64 = beforeSequence
            var lastCheckedGrid: PhonePictureGrid?
            while !Task.isCancelled, Self.now < deadline {
                guard let self, self.isOpen, self.status.canTouch, !self.fingerIsDown,
                      self.humanInputs == expectedHumanInputs,
                      let frame = self.frames.latest else { return }
                if frame.sequence != lastCheckedSequence {
                    let grid = frame.grid
                    let centerChangedFromBefore = beforeGrid.map {
                        grid.change(since: $0, topFraction: 0.24, bottomFraction: 0.76) >= 0.003
                    } ?? true
                    let centerChangedFromLast = lastCheckedGrid.map {
                        grid.change(since: $0, topFraction: 0.24, bottomFraction: 0.76) >= 0.004
                    } ?? true
                    if centerChangedFromBefore && centerChangedFromLast {
                        lastCheckedSequence = frame.sequence
                        lastCheckedGrid = grid
                        guard let screen = try? await frame.pasteAlertWords(),
                              !Task.isCancelled,
                              self.isOpen, self.status.canTouch, !self.fingerIsDown,
                              self.humanInputs == expectedHumanInputs else { return }
                        if let point = PhonePasteAlert.allowButton(in: screen) {
                            RunLogger.appendLine("PHONE_PASTE_AUTO_ALLOW mode=human")
                            self.send(PhoneTouch(phase: .down, x: point.x, y: point.y))
                            try? await Task.sleep(for: .milliseconds(40))
                            self.send(PhoneTouch(phase: .up, x: point.x, y: point.y))
                            self.show("已自动允许粘贴")
                            return
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(65))
            }
        }
    }

    /// Watches briefly after an agent `.text(...)` injection and automatically taps
    /// iOS's strict `dtpasteboardd` "允许粘贴 / Allow Paste" alert if it appears.
    /// Gated on center-band visual change + cropped 720 px OCR (~118 ms) instead of 4x full-screen OCR (~2.8 s).
    @discardableResult
    func confirmPasteAlertIfShown(after humanInputs: Int,
                                  beforeGrid: PhonePictureGrid? = nil,
                                  beforeSequence: UInt64? = nil) async throws -> Bool {
        let deadline = Self.now + 0.55
        try await Task.sleep(for: .milliseconds(110))
        var lastCheckedSequence: UInt64 = beforeSequence ?? 0
        var lastCheckedGrid: PhonePictureGrid?
        var checkedOnce = false

        while Self.now < deadline {
            try Task.checkCancellation()
            guard self.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
            guard status.canTouch, let frame = frames.latest else { return false }

            let shouldInspect: Bool
            if checkedOnce && frame.sequence == lastCheckedSequence {
                shouldInspect = false
            } else {
                let grid = frame.grid
                let centerChangedFromBefore = beforeGrid.map {
                    grid.change(since: $0, topFraction: 0.24, bottomFraction: 0.76) >= 0.003
                } ?? true
                let centerChangedFromLast = lastCheckedGrid.map {
                    grid.change(since: $0, topFraction: 0.24, bottomFraction: 0.76) >= 0.004
                } ?? true
                if centerChangedFromBefore && centerChangedFromLast {
                    lastCheckedSequence = frame.sequence
                    lastCheckedGrid = grid
                    checkedOnce = true
                    shouldInspect = true
                } else {
                    shouldInspect = false
                }
            }

            if shouldInspect {
                let alertGrid = lastCheckedGrid
                if let screen = try? await frame.pasteAlertWords() {
                    try Task.checkCancellation()
                    guard self.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
                    if let point = PhonePasteAlert.allowButton(in: screen) {
                        RunLogger.appendLine("PHONE_PASTE_AUTO_ALLOW mode=agent")
                        try await perform(.tap(x: point.x, y: point.y), after: humanInputs)
                        // Wait dynamically for the alert card to dismiss (typically ~100–160 ms).
                        let dismissDeadline = Self.now + 0.26
                        try await Task.sleep(for: .milliseconds(70))
                        while Self.now < dismissDeadline {
                            try Task.checkCancellation()
                            guard self.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
                            if let alertGrid, let next = frames.latest,
                               next.grid.change(since: alertGrid, topFraction: 0.24, bottomFraction: 0.76) >= 0.05 {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(45))
                        }
                        return true
                    }
                }
            }

            let remaining = deadline - Self.now
            guard remaining > 0.02 else { break }
            try await Task.sleep(for: .milliseconds(min(65, Int(remaining * 1000))))
        }
        return false
    }

    func pasteFromMac() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            return show("剪贴板里没有文字")
        }
        insert(text)
    }

    /// While the agent works, Escape is for this window: twice stops the task. True when it was used here.
    func escapePressed() -> Bool {
        guard agentIsActive else { return false }
        if Self.now - lastEscape < 0.8 {
            lastEscape = 0
            onStopRequest?()
        } else {
            lastEscape = Self.now
            show("再按一次 Esc 停止任务")
        }
        return true
    }

    /// Lifts the finger and all keys without meaning a tap. Safe to repeat.
    func cancelInput() {
        pasteWatch?.cancel()
        pasteWatch = nil
        if fingerIsDown {
            fingerIsDown = false
            touch(.cancel, lastTouch)
        }
        releaseKeys()
    }

    private func touchIsReady() -> Bool {
        if status.canTouch { return true }
        if status.hasPicture, status.card == nil { show("触控还没连接好，请稍等") }
        return false
    }

    private func touch(_ phase: PhoneTouch.Phase, _ point: CGPoint) {
        lastTouch = point
        send(PhoneTouch(phase: phase, x: point.x, y: point.y))
    }

    private func send(_ touch: PhoneTouch) { helper?.send(.touch(touch)) }

    /// The helper takes the phone from the agent by itself, before the input goes out. This is for what the app knows.
    private func personActs() {
        lastHumanInput = Self.now
        humanInputs += 1
        grant = nil
        if agentIsActive { agentIsWaiting = true }
        onMark?(.none)
    }

    func show(_ text: String) {
        hint = text
        hintEnd?.cancel()
        hintEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.hint = nil }
        }
    }

    // MARK: The agent

    func beginAgent() {
        agentIsActive = true
        agentIsWaiting = false
    }

    func endAgent() {
        agentIsActive = false
        agentIsWaiting = false
        setTarget(nil)
        grant = nil
        dropAgentCalls()
        helper?.send(.revoke)
        onMark?(.none)
    }

    func setTarget(_ point: CGPoint?) {
        target = point
        onMark?(point.map(Mark.target) ?? .none)
    }

    /// Returns once the person has left the phone alone for a moment.
    func waitForQuiet() async throws {
        while fingerIsDown || Self.now - lastHumanInput < Self.quietSeconds {
            try await Task.sleep(for: .milliseconds(100))
        }
        agentIsWaiting = false
    }

    /// Throws `PhoneAgentError.revoked` when the person took over, before or while this happens.
    func perform(_ input: PhoneInput, after humanInputs: Int) async throws {
        guard self.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
        guard status.canTouch, let helper else { throw PhoneAgentError.failed }
        let grant: Int
        if let current = self.grant {
            grant = current
        } else {
            guard let new = await askForGrant() else { throw PhoneAgentError.failed }
            grant = new
        }
        try Task.checkCancellation()
        guard self.humanInputs == humanInputs else { throw PhoneAgentError.revoked }
        lastSeq += 1
        let seq = lastSeq
        onMark?(.agentTouch(input))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                results[seq] = waiter
                helper.send(.agent(seq: seq, grant: grant, input: input))
            }
        } onCancel: {
            onMain { [weak self] in
                guard let self, let waiter = self.results.removeValue(forKey: seq) else { return }
                self.helper?.send(.revoke)
                self.grant = nil
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    private func askForGrant() async -> Int? {
        guard grantWaiter == nil else { return nil }
        // Without a connection the helper does not answer.
        let limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let waiter = self?.grantWaiter else { return }
            self?.grantWaiter = nil
            waiter.resume(returning: nil)
        }
        defer { limit.cancel() }
        return await withCheckedContinuation { waiter in
            grantWaiter = waiter
            helper?.send(.grant)
        }
    }

    private func dropAgentCalls() {
        grant = nil
        grantWaiter?.resume(returning: nil)
        grantWaiter = nil
        let waiting = results
        results = [:]
        waiting.values.forEach { $0.resume(throwing: PhoneAgentError.failed) }
    }

    // MARK: For the check of the window

    /// A window without a phone.
    func preview(_ status: PhoneStatus, frame: CVPixelBuffer?, agentIsActive: Bool = false, target: CGPoint? = nil) {
        self.status = status
        self.agentIsActive = agentIsActive
        self.target = target
        guard let frame else { return frameSize = nil }
        frameSize = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        frames.show(frame, at: .zero)
    }
}
