import AppKit
import Carbon.HIToolbox
import DiveCore
import SwiftUI

/// The live picture. Mouse, scroll wheel and keyboard on it are finger and keyboard of the phone.
struct PhoneScreenView: NSViewRepresentable {
    let phone: PhoneSession
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> PhoneScreenNSView { PhoneScreenNSView(phone: phone) }

    func updateNSView(_ view: PhoneScreenNSView, context: Context) { view.cornerRadius = cornerRadius }
}

final class PhoneScreenNSView: NSView {
    /// A press just outside the picture still counts, or the gestures at its edges would be hard to hit.
    static let slop: CGFloat = 6

    var cornerRadius: CGFloat = 0 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    private let phone: PhoneSession
    private let person = PhoneFingerLayer(color: NSColor(white: 0.46, alpha: 1), border: .white)
    private let agent = PhoneFingerLayer(color: .systemBlue, border: .white)
    private let ring = PhoneRingLayer()
    private var scroll = PhoneScrollGesture()
    private var scrollEnd: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// What the input method of the Mac has not finished yet.
    private var marked = ""
    /// The key that the input method is looking at.
    private var pendingKey: NSEvent?

    init(phone: PhoneSession) {
        self.phone = phone
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        for part in [phone.frames.layer, ring, agent, person] { layer?.addSublayer(part) }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("iPhone 画面")
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        phone.onMark = { [weak self] in self?.show($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        phone.frames.layer.frame = bounds
        ring.fullSize = bounds.size
        CATransaction.commit()
        if let target = phone.target { show(.target(target)) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else { return cancelInput() }
        window.makeFirstResponder(self)
        let lost: [(Notification.Name, Any?)] = [(NSWindow.didResignKeyNotification, window),
                                                 (NSApplication.didResignActiveNotification, NSApp)]
        observers = lost.map { name, object in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelInput() }
            }
        }
    }

    private func cancelInput() {
        endScroll(.cancelled)
        phone.cancelInput()
        person.release()
    }

    // MARK: Marks

    private func show(_ mark: PhoneSession.Mark) {
        switch mark {
        case .none:
            agent.release()
            ring.hide()
        case .target(let point):
            ring.show(at: geometry.point(point))
        case .agentTouch(let input):
            switch input {
            case .tap(let x, let y), .doubleTap(let x, let y): agent.tap(at: geometry.point(CGPoint(x: x, y: y)), for: 0.12)
            case .longPress(let x, let y): agent.tap(at: geometry.point(CGPoint(x: x, y: y)), for: 0.8)
            case .swipe(let fromX, let fromY, let toX, let toY, let ms):
                agent.slide(from: geometry.point(CGPoint(x: fromX, y: fromY)), to: geometry.point(CGPoint(x: toX, y: toY)),
                            for: Double(ms) / 1000)
            case .key, .button, .text, .openApp: break
            }
        }
    }

    // MARK: Mouse

    private var geometry: PhoneScreenGeometry { PhoneScreenGeometry(rect: bounds) }

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    /// The click that brings the window to the front does not tap the phone, unless it takes the phone from the agent.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { phone.agentIsActive }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return super.hitTest(point) }
        return bounds.insetBy(dx: -Self.slop, dy: -Self.slop).contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = location(event)
        endScroll(.ended)
        guard let target = geometry.normalized(point, slop: Self.slop), phone.fingerDown(at: target) else { return }
        person.press(at: geometry.point(target))
    }

    override func mouseDragged(with event: NSEvent) {
        let target = geometry.clamped(location(event))
        phone.fingerMoved(to: target)
        person.move(to: geometry.point(target))
    }

    /// Comes even when the pointer has left the window.
    override func mouseUp(with event: NSEvent) {
        phone.fingerUp(at: geometry.clamped(location(event)))
        person.release()
    }

    // MARK: Scroll

    override func scrollWheel(with event: NSEvent) {
        // iOS adds a momentum of its own.
        guard event.momentumPhase.isEmpty, phone.status.canTouch else { return }
        let phase: PhoneScrollGesture.Phase
        switch event.phase {
        case []: phase = .wheel
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: return endScroll(.ended)
        case .cancelled: return endScroll(.cancelled)
        default: return
        }
        guard let anchor = geometry.normalized(location(event), slop: Self.slop) else { return }
        phone.scroll(scroll.handle(phase, dx: distance(event.scrollingDeltaX, event), dy: distance(event.scrollingDeltaY, event),
                                   anchor: anchor, viewSize: bounds.size, now: event.timestamp))
        waitForWheel()
    }

    /// Once the pointer has left, the end of a scroll does not arrive here any more.
    override func mouseExited(with event: NSEvent) { endScroll(.ended) }

    private func endScroll(_ phase: PhoneScrollGesture.Phase) {
        scrollEnd?.cancel()
        phone.scroll(scroll.handle(phase, dx: 0, dy: 0, anchor: .zero, viewSize: bounds.size,
                                   now: ProcessInfo.processInfo.systemUptime))
    }

    /// A wheel does not say when it stops.
    private func waitForWheel() {
        scrollEnd?.cancel()
        guard let deadline = scroll.nextDeadline else { return }
        scrollEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline - ProcessInfo.processInfo.systemUptime) + 0.01))
            guard !Task.isCancelled, let self else { return }
            phone.scroll(scroll.tick(now: ProcessInfo.processInfo.systemUptime))
        }
    }

    /// A wheel counts in lines, and a slow notch is 0.1 of one. A notch is always worth a line.
    private func distance(_ delta: CGFloat, _ event: NSEvent) -> CGFloat {
        guard !event.hasPreciseScrollingDeltas, delta != 0 else { return delta }
        return copysign(max(1, abs(delta)), delta) * 0.05 * min(bounds.width, bounds.height)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        unmarkText()
        phone.releaseKeys()
        return true
    }

    /// Chinese goes through the input method of the Mac, everything else straight to the phone, which repeats held keys
    /// by itself.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape), marked.isEmpty, phone.escapePressed() { return }
        let command = event.modifierFlags.contains(.command)
        if !command, usesInputMethod {
            pendingKey = event
            defer { pendingKey = nil }
            interpretKeyEvents([event])
            return
        }
        guard !event.isARepeat, let usage = PhoneKeyMap.usage(keyCode: event.keyCode) else { return }
        if command {
            // macOS reports no key up while Command is held.
            phone.chord(Array(PhoneKeyMap.modifiers(event.modifierFlags.intersection([.command, .shift]))), usage)
        } else {
            phone.key(usage, down: true)
        }
    }

    override func keyUp(with event: NSEvent) {
        if let usage = PhoneKeyMap.usage(keyCode: event.keyCode) { phone.key(usage, down: false) }
    }

    /// Without Command: shortcuts of the app would leave stray presses on the phone. With an input method, it decides
    /// what Shift means.
    override func flagsChanged(with event: NSEvent) {
        let wanted = usesInputMethod ? [] : PhoneKeyMap.modifiers(event.modifierFlags.subtracting(.command))
        for usage: UInt16 in 0xE0...0xE3 where wanted.contains(usage) != phone.isHeld(usage) {
            phone.key(usage, down: wanted.contains(usage))
        }
    }

    /// Editing shortcuts belong to the phone while it has the keyboard.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.type == .keyDown, window?.firstResponder === self else { return false }
        switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("v", .command): phone.pasteFromMac()
        case ("h", [.command, .shift]): phone.press(.home)
        case ("a", [.command, .shift]): phone.press(.appSwitcher)
        case ("l", [.command, .shift]): phone.press(.lock)
        case ("a", .command), ("c", .command), ("x", .command), ("z", .command), ("z", [.command, .shift]): keyDown(with: event)
        default: return false
        }
        return true
    }

    /// Return, delete, arrows and the rest that is no text, as the input method hands it back.
    override func doCommand(by selector: Selector) {
        guard let event = pendingKey, let usage = PhoneKeyMap.usage(keyCode: event.keyCode) else { return }
        phone.chord(Array(PhoneKeyMap.modifiers(event.modifierFlags.subtracting(.command))), usage)
    }

    /// Pinyin and the like. A plain keyboard layout is none.
    private var usesInputMethod: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return false }
        return Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue() != kTISTypeKeyboardLayout
    }
}

// MARK: - Input method

extension PhoneScreenNSView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        let wasComposing = !marked.isEmpty
        unmarkText()
        // A letter or digit that the input method let through needs no clipboard.
        if !wasComposing, let event = pendingKey, text == event.characters, text.allSatisfy(\.isASCII),
           let usage = PhoneKeyMap.usage(keyCode: event.keyCode) {
            phone.chord(Array(PhoneKeyMap.modifiers(event.modifierFlags.intersection(.shift))), usage)
        } else {
            phone.insert(text)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (string as? NSAttributedString)?.string ?? string as? String ?? ""
    }

    func unmarkText() {
        guard !marked.isEmpty else { return }
        marked = ""
        inputContext?.discardMarkedText()
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: marked.utf16.count)
    }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    /// Where the words to choose from appear: the cursor of the phone is not known, so at the lower end of the picture.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let place = NSRect(x: bounds.width * 0.2, y: bounds.height * 0.8, width: 1, height: 20)
        return window?.convertToScreen(convert(place, to: nil)) ?? .zero
    }
}

// MARK: - Layers

/// A dot where a finger is.
private final class PhoneFingerLayer: CALayer {
    init(color: NSColor, border: NSColor) {
        super.init()
        bounds = CGRect(x: 0, y: 0, width: 30, height: 30)
        cornerRadius = 15
        backgroundColor = color.withAlphaComponent(0.42).cgColor
        borderColor = border.cgColor
        borderWidth = 2
        opacity = 0
    }

    override init(layer: Any) { super.init(layer: layer) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Otherwise the dot would trail the pointer.
    override func action(forKey event: String) -> CAAction? { nil }

    func press(at point: CGPoint) {
        removeAllAnimations()
        position = point
        opacity = 1
    }

    func move(to point: CGPoint) { position = point }

    func release() {
        guard opacity > 0 else { return }
        opacity = 0
        fade(after: 0)
    }

    func tap(at point: CGPoint, for seconds: Double) {
        press(at: point)
        opacity = 0
        fade(after: seconds)
    }

    func slide(from start: CGPoint, to end: CGPoint, for seconds: Double) {
        press(at: end)
        let slide = CABasicAnimation(keyPath: "position")
        slide.fromValue = start
        slide.toValue = end
        slide.duration = seconds
        slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        add(slide, forKey: "slide")
        opacity = 0
        fade(after: seconds)
    }

    private func fade(after seconds: Double) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.3
        fade.beginTime = convertTime(CACurrentMediaTime(), from: nil) + seconds
        fade.fillMode = .backwards
        add(fade, forKey: "fade")
    }
}

/// Screen guidance: everything but the place to tap gets darker.
private final class PhoneRingLayer: CALayer {
    private let shade = CAShapeLayer()
    private let circle = CAShapeLayer()
    var fullSize = CGSize.zero

    override init() {
        super.init()
        shade.fillRule = .evenOdd
        shade.fillColor = NSColor.black.withAlphaComponent(0.32).cgColor
        circle.fillColor = nil
        circle.strokeColor = NSColor.systemBlue.cgColor
        circle.lineWidth = 3.5
        addSublayer(shade)
        addSublayer(circle)
        opacity = 0
    }

    override init(layer: Any) { super.init(layer: layer) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func action(forKey event: String) -> CAAction? { nil }

    func show(at point: CGPoint) {
        let spot = CGRect(x: point.x - 28, y: point.y - 28, width: 56, height: 56)
        let path = CGMutablePath()
        path.addRect(CGRect(origin: .zero, size: fullSize))
        path.addEllipse(in: spot)
        shade.path = path
        circle.path = CGPath(ellipseIn: spot, transform: nil)
        opacity = 1
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.7
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        circle.add(pulse, forKey: "pulse")
    }

    func hide() {
        opacity = 0
        circle.removeAllAnimations()
    }
}
