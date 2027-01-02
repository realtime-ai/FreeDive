import AppKit
import Carbon.HIToolbox
import DiveCore

/// Magic tag stamped onto all synthetic CGEvents posted by SkyDive so `TakeoverMonitor`
/// ignores our own mouse/keyboard actions and only trips on genuine human input.
let SkyDiveSyntheticEventTag: Int64 = 0x534B5944

/// Monitors real human input (mouse movement, clicks, scroll, keyboard, and double-Esc)
/// using OpenAI Skydive-style foreground co-piloting (Option 1):
/// - Physical mouse movement, clicks, scroll, or non-Esc keys trigger a polite **Yield + NACK**:
///   the AI immediately releases any held synthetic inputs, cancels stale in-flight actions/LLM streams,
///   restores the normal cursor, waits for the human to settle, and then replans from a fresh frame.
/// - Double-Esc (30...650ms) ALWAYS hard-stops the task immediately (both Act and Guide modes).
final class TakeoverMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var usesEventTap = false

    private var machine = CoPilotStateMachine()
    private var onTakeover: ((String) -> Void)?
    private var onYieldStarted: ((String, UInt64) -> Void)?
    private var onYieldResumed: ((UInt64) -> Void)?
    private var onNote: ((String) -> Void)?
    private var panelFrameProvider: (() -> CGRect?)?
    private var settleWorkItem: DispatchWorkItem?
    private var settleScheduleToken: UInt64 = 0

    var yieldGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return machine.yieldGeneration
    }

    var isYielding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return machine.active && machine.isYielding
    }

    var lastYieldReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return machine.lastYieldReason
    }

    /// True while SkyDive is actively suppressing its own synthetic mouse/keyboard actions,
    /// so UI hover detectors (such as notch auto-reveal) ignore AI-driven cursor motion.
    var isSuppressingSyntheticInput: Bool {
        let now = monotonicMs()
        lock.lock()
        defer { lock.unlock() }
        return machine.active && now < machine.syntheticUntilMs
    }

    func setPanelFrameProvider(_ provider: @escaping () -> CGRect?) {
        lock.lock()
        panelFrameProvider = provider
        lock.unlock()
    }

    func start(
        guideMode: Bool,
        graceMs: Double = 450,
        onNote: ((String) -> Void)? = nil,
        onYieldStarted: ((String, UInt64) -> Void)? = nil,
        onYieldResumed: ((UInt64) -> Void)? = nil,
        onTakeover: @escaping (String) -> Void
    ) {
        stop()
        let now = monotonicMs()
        let cursor = CGEvent(source: nil)?.location
        lock.lock()
        self.onNote = onNote
        self.onYieldStarted = onYieldStarted
        self.onYieldResumed = onYieldResumed
        self.onTakeover = onTakeover
        self.machine.start(
            guideMode: guideMode,
            nowMs: now,
            graceMs: graceMs,
            initialCursor: cursor.map { (Double($0.x), Double($0.y)) }
        )
        self.settleScheduleToken &+= 1
        lock.unlock()

        if installEventTap() {
            lock.lock()
            usesEventTap = true
            lock.unlock()
        } else {
            lock.lock()
            usesEventTap = false
            lock.unlock()
            installFallbackMonitors()
        }
    }

    func stop() {
        lock.lock()
        machine.stop()
        onTakeover = nil
        onYieldStarted = nil
        onYieldResumed = nil
        onNote = nil
        settleWorkItem?.cancel()
        settleWorkItem = nil
        settleScheduleToken &+= 1
        usesEventTap = false
        let oldTap = tap
        let oldSource = runLoopSource
        let oldGlobal = globalMonitor
        let oldLocal = localMonitor
        tap = nil
        runLoopSource = nil
        globalMonitor = nil
        localMonitor = nil
        lock.unlock()

        if let oldTap {
            CGEvent.tapEnable(tap: oldTap, enable: false)
        }
        if let oldSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), oldSource, .commonModes)
        }
        if let oldGlobal {
            NSEvent.removeMonitor(oldGlobal)
        }
        if let oldLocal {
            NSEvent.removeMonitor(oldLocal)
        }
    }

    func suppressForSyntheticAction(durationMs: Double = 180, expectedPoint: CGPoint? = nil) {
        let now = monotonicMs()
        lock.lock()
        machine.suppressForSyntheticAction(
            nowMs: now,
            durationMs: durationMs,
            expectedPoint: expectedPoint.map { (Double($0.x), Double($0.y)) }
        )
        lock.unlock()
    }

    private func installEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<TakeoverMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.handleCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)

        lock.lock()
        tap = machPort
        runLoopSource = source
        lock.unlock()
        return true
    }

    private func installFallbackMonitors() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
        let g = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleNSEvent(event)
        }
        let l = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            self?.handleNSEvent(event)
            return event
        }
        lock.lock()
        globalMonitor = g
        localMonitor = l
        lock.unlock()
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let t = tap
            lock.unlock()
            if let t { CGEvent.tapEnable(tap: t, enable: true) }
            return
        }

        if event.getIntegerValueField(.eventSourceUserData) == SkyDiveSyntheticEventTag {
            return
        }

        let humanEvent: HumanInputEvent
        let loc = event.location
        switch type {
        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            humanEvent = .keyDown(isEscape: keyCode == Int64(kVK_Escape))
        case .mouseMoved:
            humanEvent = .mouseMoved(x: Double(loc.x), y: Double(loc.y))
        case .leftMouseDown, .rightMouseDown:
            humanEvent = .mouseClick
        case .scrollWheel:
            humanEvent = .scrollWheel
        default:
            return
        }

        processHumanEvent(humanEvent, location: type == .keyDown ? nil : loc)
    }

    private func handleNSEvent(_ event: NSEvent) {
        let humanEvent: HumanInputEvent
        switch event.type {
        case .keyDown:
            humanEvent = .keyDown(isEscape: event.keyCode == UInt16(kVK_Escape))
        case .leftMouseDown, .rightMouseDown:
            humanEvent = .mouseClick
        case .scrollWheel:
            humanEvent = .scrollWheel
        case .mouseMoved:
            let loc = CGEvent(source: nil)?.location ?? .zero
            humanEvent = .mouseMoved(x: Double(loc.x), y: Double(loc.y))
        default:
            return
        }
        processHumanEvent(humanEvent, location: nil)
    }

    private func processHumanEvent(_ event: HumanInputEvent, location: CGPoint?) {
        let now = monotonicMs()
        lock.lock()
        let panelRect = panelFrameProvider?()
        let inPanel: Bool = {
            guard let panelRect, let location else { return false }
            return panelRect.contains(location)
        }()
        let directive = machine.handleHumanEvent(
            event,
            nowMs: now,
            inPanel: inPanel,
            usesEventTap: usesEventTap
        )
        switch directive {
        case .ignore:
            lock.unlock()
            return

        case .hardStop(let reason):
            // Capture callback BEFORE clearing `onTakeover` (fixes legacy bug where callback was always nil).
            let callback = onTakeover
            onTakeover = nil
            onYieldStarted = nil
            onYieldResumed = nil
            settleWorkItem?.cancel()
            settleWorkItem = nil
            settleScheduleToken &+= 1
            lock.unlock()
            DispatchQueue.main.async {
                callback?(reason)
            }

        case .yield(let reason, let gen, let delayMs, let isNewYield):
            settleWorkItem?.cancel()
            settleScheduleToken &+= 1
            let token = settleScheduleToken
            let yieldStartCb = isNewYield ? onYieldStarted : nil
            let noteCb = isNewYield ? onNote : nil
            let item = DispatchWorkItem { [weak self] in
                self?.finishSettleIfCurrent(token: token)
            }
            settleWorkItem = item
            lock.unlock()

            DispatchQueue.main.asyncAfter(deadline: .now() + delayMs / 1000.0, execute: item)
            if let yieldStartCb {
                DispatchQueue.main.async {
                    yieldStartCb(reason, gen)
                }
            }
            if let noteCb {
                DispatchQueue.main.async {
                    noteCb("检测到\(reason)，已让权暂停并作废旧动作，停手后按最新画面继续（双击 Esc 停止）")
                }
            }
        }
    }

    private func finishSettleIfCurrent(token: UInt64) {
        let now = monotonicMs()
        let cursor = CGEvent(source: nil)?.location
        lock.lock()
        guard settleScheduleToken == token else {
            lock.unlock()
            return
        }
        guard let resumedGen = machine.settleIfReady(
            nowMs: now,
            currentCursor: cursor.map { (Double($0.x), Double($0.y)) }
        ) else {
            // Deadline was extended slightly; reschedule for the remaining delta.
            let remainingMs = max(50, machine.settleDeadlineMs - now)
            let nextToken = settleScheduleToken
            let item = DispatchWorkItem { [weak self] in
                self?.finishSettleIfCurrent(token: nextToken)
            }
            settleWorkItem = item
            lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + remainingMs / 1000.0, execute: item)
            return
        }
        settleWorkItem = nil
        let resumeCb = onYieldResumed
        let noteCb = onNote
        lock.unlock()

        DispatchQueue.main.async {
            noteCb?("已检测到操作结束，按最新画面继续执行")
            resumeCb?(resumedGen)
        }
    }

    /// Suspends the caller while human input is still active; returns as soon as the human
    /// has been idle for the settle window (or the monitor stops / task is cancelled).
    func waitForHumanMouseSettle() async {
        while !Task.isCancelled {
            if !isYielding { return }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }
}
