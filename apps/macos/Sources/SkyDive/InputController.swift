import LiveHarness
import AppKit
import Carbon.HIToolbox
import DiveCore

/// Thrown when physical human input interrupts an in-flight synthetic gesture/action (OpenAI Skydive NACK).
struct HumanYielded: Error {
    let reason: String
    let generation: UInt64
}

/// Thrown when macOS Secure Event Input (password dialog / password field) is active.
struct SecureInputBlocked: Error {
    let reason: String
}

/// Executes desktop GUI actions on macOS using tagged CGEvents, AXUIElement, and NSWorkspace.
@MainActor
final class InputController {
    private let takeover: TakeoverMonitor
    private let eventSource = CGEventSource(stateID: .privateState)
    private var holdState = SyntheticInputHoldState()
    private var lastClickPoint: CGPoint?
    private var lastClickPID: pid_t = 0
    /// Role + title of the AX control actually under the last click point (ground truth for the model).
    private(set) var lastClickHit: String?
    /// How the last target was reached: "ax-press", "ax-focus", or "click".
    private(set) var lastActionMethod: String?
    /// Structured exit status + stdout/stderr captured from the last `.runShell` action.
    private(set) var lastShellOutput: String?
    /// Called with the Quartz-global point right after a click lands (drives the overlay ripple).
    var onClick: ((CGPoint) -> Void)?

    /// Live AX probe for Plan C Brake 1: returns `true` when focus sits inside an editable text/document control,
    /// `false` when focus is clearly on non-editable chrome (or absent), and `nil` if AX is unavailable.
    func liveFocusedElementIsEditable(pid: pid_t) -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        let checkPID = pid > 0 ? pid : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        guard checkPID > 0 else { return nil }
        guard let focused = focusedElement(pid: checkPID) else { return false }
        let role = axRole(focused)
        let editableOrDocRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            "AXSearchField",
            kAXComboBoxRole as String,
            "AXWebArea",
            "AXDocument",
            "AXScrollArea",
            "AXLayoutArea",
            "AXCell"
        ]
        if editableOrDocRoles.contains(role) { return true }
        // Check if the element explicitly accepts setting AXValue (common for custom Electron/Web inputs).
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue {
            return true
        }
        return false
    }

    /// Live AX probe for Plan C Brake 2: returns `true` when the target/frontmost app is currently displaying
    /// an active modal sheet, dialog, or alert window.
    func hasModalDialogOrSheet(pid: pid_t) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication
        if let bid = front?.bundleIdentifier, FocusStealGuard.permissionDialogBundles.contains(bid) {
            return true
        }
        guard AXIsProcessTrusted() else { return false }
        let checkPID = front?.processIdentifier ?? pid
        guard checkPID > 0 else { return false }
        let app = AXUIElementCreateApplication(checkPID)
        AXUIElementSetMessagingTimeout(app, 0.08)
        if let winRef = AccessibilityReader.readAttribute(app, kAXFocusedWindowAttribute),
           CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            let win = winRef as! AXUIElement
            let subrole = (AccessibilityReader.readAttribute(win, kAXSubroleAttribute) as? String) ?? ""
            if subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXSheet" || subrole == "AXFloatingWindow" {
                return true
            }
            if let sheets = AccessibilityReader.readAttribute(win, "AXSheets") as? [AXUIElement], !sheets.isEmpty {
                return true
            }
        }
        return false
    }

    /// Returns true when macOS Secure Event Input (password fields, auth prompts, sudo) is active
    /// or the currently focused accessibility element is a password field (`AXSecureTextField`).
    func isSecureInputActive(targetPID: pid_t = 0) -> Bool {
        if IsSecureEventInputEnabled() {
            return true
        }
        let pids = [targetPID, NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0].filter { $0 > 0 }
        for pid in pids {
            if let focused = focusedElement(pid: pid) {
                let role = axRole(focused)
                let subrole = (AccessibilityReader.readAttribute(focused, kAXSubroleAttribute) as? String) ?? ""
                if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                    return true
                }
            }
        }
        return false
    }

    /// Immediately releases any synthetic mouse buttons (e.g., mid-drag leftMouseDown) and modifier flags
    /// so human takeover/yield never leaves stuck drags or stuck Command/Shift keys.
    func emergencyReleaseAllHeldInputs() {
        let plan = holdState.drainReleasePlan()
        guard !plan.isEmpty else { return }
        let pt = CGPoint(x: plan.releasePoint.x, y: plan.releasePoint.y)
        for button in plan.buttonsToRelease {
            let (upType, cgButton): (CGEventType, CGMouseButton) = {
                switch button {
                case .left: return (.leftMouseUp, .left)
                case .right: return (.rightMouseUp, .right)
                case .center: return (.otherMouseUp, .center)
                }
            }()
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: pt, mouseButton: cgButton) {
                up.setIntegerValueField(.mouseEventClickState, value: 1)
                tagAndPost(up)
            }
        }
        if plan.shouldClearModifiers,
           let flagsClear = CGEvent(source: eventSource) {
            flagsClear.type = .flagsChanged
            flagsClear.flags = []
            tagAndPost(flagsClear)
        }
    }

    /// Checks whether a system security dialog or unexpected background window stole foreground focus
    /// (inspired by OpenAI Skydive's `SystemFocusStealPreventer`).
    func validateForegroundFocus(expectedPID: pid_t, isChainedStep: Bool, allowsAppSwitch: Bool) throws {
        let front = NSWorkspace.shared.frontmostApplication
        let verdict = FocusStealGuard.evaluate(
            expectedPID: expectedPID,
            selfPID: ProcessInfo.processInfo.processIdentifier,
            frontmostPID: front?.processIdentifier ?? 0,
            frontmostBundleID: front?.bundleIdentifier,
            frontmostAppName: front?.localizedName,
            isChainedStep: isChainedStep,
            allowsAppSwitch: allowsAppSwitch
        )
        switch verdict {
        case .ok:
            return
        case .permissionDialog:
            throw TargetGeometry.Stale(reason: "检测到系统权限/认证弹窗，已暂停当前动作并重新观察")
        case .focusStolen(let actualApp):
            throw TargetGeometry.Stale(reason: "前台窗口已意外切换为「\(actualApp)」，已中止后续连发并重新观察")
        }
    }

    private func ensureNotYielded(since expectedGen: UInt64?) throws {
        guard let expectedGen else { return }
        let current = takeover.yieldGeneration
        if current != expectedGen || takeover.isYielding {
            throw HumanYielded(reason: takeover.lastYieldReason ?? "人工操作", generation: current)
        }
    }

    private func ensureNotSecureInput(targetPID: pid_t) throws {
        if isSecureInputActive(targetPID: targetPID) {
            throw SecureInputBlocked(reason: "检测到系统安全密码输入状态，已自动暂停键鼠输入")
        }
    }

    private static let editableRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, "AXSearchField", kAXComboBoxRole as String
    ]

    private func axElement(at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success else {
            return nil
        }
        return element
    }

    private func axRole(_ element: AXUIElement) -> String {
        (AccessibilityReader.readAttribute(element, kAXRoleAttribute) as? String) ?? ""
    }

    private func focusedElement(pid: pid_t) -> AXUIElement? {
        guard pid > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let ref = AccessibilityReader.readAttribute(app, kAXFocusedUIElementAttribute),
              CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private func editableAncestor(of element: AXUIElement) -> AXUIElement? {
        var node: AXUIElement? = element
        for _ in 0..<5 {
            guard let current = node else { return nil }
            if Self.editableRoles.contains(axRole(current)) { return current }
            guard let parent = AccessibilityReader.readAttribute(current, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            node = (parent as! AXUIElement)
        }
        return nil
    }

    private func describe(_ element: AXUIElement) -> String {
        let attrs = AccessibilityReader.readAttributes(element, [
            kAXRoleAttribute as String,
            kAXTitleAttribute as String,
            kAXDescriptionAttribute as String
        ])
        let role = (attrs[kAXRoleAttribute as String] as? String) ?? ""
        let title = (attrs[kAXTitleAttribute as String] as? String)
            ?? (attrs[kAXDescriptionAttribute as String] as? String)
            ?? ""
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? role : "\(role) \"\(trimmed.prefix(40))\""
    }

    /// Sets AX focus on `element` (or an editable ancestor) when it is a text input, so web
    /// editors that ignore synthesized clicks still receive the caret before we type.
    @discardableResult
    private func tryAXFocus(_ element: AXUIElement) -> Bool {
        guard let editable = editableAncestor(of: element) else { return false }
        return AXUIElementSetAttributeValue(editable, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// True when a `type` or `replace` action would land on an editable control (by element id, coordinates,
    /// or the app's current focus). Used to refuse blind typing that lands nowhere.
    /// Allows document canvas roles (`AXScrollArea`/`AXLayoutArea`/`AXWebArea`) because rich document editors
    /// like Pages, Keynote, and Notes expose their body canvas as `AXScrollArea` rather than `AXTextArea`.
    func hasEditableTarget(action: AgentAction, snapshot: AccessibilitySnapshot, windowFrame: CGRect, pid: pid_t) -> Bool {
        let target: (id: Int?, x: Int?, y: Int?)
        switch action {
        case .type(_, let id, let x, let y, _), .replace(_, let id, let x, let y, _):
            target = (id, x, y)
        default:
            return true
        }
        let canvasEditableRoles: Set<String> = ["AXScrollArea", "AXLayoutArea", "AXWebArea", "AXCell"]
        if let id = target.id, let el = snapshot.element(id: id) {
            if Self.editableRoles.contains(el.model.role) || canvasEditableRoles.contains(el.model.role) { return true }
            return editableAncestor(of: el.axElement) != nil
        }
        if let x = target.x, let y = target.y, let point = try? resolvePoint(elementId: nil, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame) {
            if let hit = axElement(at: point) {
                if editableAncestor(of: hit) != nil || canvasEditableRoles.contains(axRole(hit)) { return true }
            }
            return false
        }
        if let focused = focusedElement(pid: pid) {
            let role = axRole(focused)
            if Self.editableRoles.contains(role) || canvasEditableRoles.contains(role) { return true }
        }
        // Rich document editors (Pages/TextEdit/Notes/Numbers/Keynote) may report focused=none even with an active caret.
        if let app = NSRunningApplication(processIdentifier: pid),
           let bid = app.bundleIdentifier?.lowercased() {
            let docEditors = ["pages", "textedit", "notes", "numbers", "keynote", "word"]
            if docEditors.contains(where: { bid.contains($0) }) { return true }
        }
        return false
    }

    /// Role / title / value of the AX control at `point`, so coordinate clicks can still be
    /// evaluated by `SafetyPolicy` (otherwise a coordinate click on "Post" carries no text at all).
    func elementModel(at point: CGPoint) -> WindowElement? {
        guard let hit = axElement(at: point) else { return nil }
        let attrs = AccessibilityReader.readAttributes(hit, [
            kAXRoleAttribute as String,
            kAXTitleAttribute as String,
            kAXDescriptionAttribute as String,
            kAXValueAttribute as String
        ])
        let role = (attrs[kAXRoleAttribute as String] as? String) ?? ""
        let title = (attrs[kAXTitleAttribute as String] as? String)
            ?? (attrs[kAXDescriptionAttribute as String] as? String)
            ?? ""
        let value = (attrs[kAXValueAttribute as String] as? String) ?? ""
        return WindowElement(
            id: 0,
            role: role,
            title: String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48)),
            value: String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48)),
            enabled: true,
            x: 0, y: 0, width: 0, height: 0
        )
    }

    private func axPress(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Presses a non-editable accessibility control directly when the action names one.
    /// Editable controls (AXTextArea / AXTextField / AXSearchField) ALWAYS receive a real
    /// synthesized mouse click + AX focus because web rich-text editors (Chrome Draft.js on X.com,
    /// Lexical, Slate) ignore AXPress / kAXFocusedAttribute alone and only initialize their DOM caret on click.
    private func clickOrPress(element: ResolvedElement?, at point: CGPoint, pid: pid_t) async throws {
        if let element {
            lastClickHit = describe(element.axElement)
            let isEditable = Self.editableRoles.contains(element.model.role) || editableAncestor(of: element.axElement) != nil
            if !isEditable, axPress(element.axElement) {
                lastActionMethod = "ax-press"
                lastClickPoint = point
                lastClickPID = pid
                onClick?(point)
                return
            }
        }
        try await clickAndFocus(at: point, pid: pid, button: .left, clicks: 1)
        lastActionMethod = "click"
    }

    private func clickAndFocus(at point: CGPoint, pid: pid_t, button: CGMouseButton, clicks: Int) async throws {
        let hit = axElement(at: point)
        lastClickHit = hit.map { describe($0) }
        try await postMouseClick(at: point, button: button, clicks: clicks)
        lastClickPoint = point
        lastClickPID = pid
        onClick?(point)
        if clicks >= 2 {
            let notify = onClick
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                notify?(point)
            }
        }
        if button == .left, let hit {
            tryAXFocus(hit)
        }
    }

    init(takeover: TakeoverMonitor) {
        self.takeover = takeover
    }

    func resolveTargetRect(action: AgentAction, snapshot: AccessibilitySnapshot, windowFrame: CGRect) -> CGRect? {
        func rectFor(elementId: Int?, x: Int?, y: Int?, label: String = "") -> CGRect? {
            if let el = snapshot.element(id: elementId) {
                return el.screenRect
            }
            if elementId == nil, let x, let y {
                if let snapped = snappedElement(x: x, y: y, label: label, snapshot: snapshot) {
                    return snapped.screenRect
                }
                if let p = TargetGeometry.point(x, y, in: windowFrame) {
                    return CGRect(x: p.x - 20, y: p.y - 20, width: 40, height: 40)
                }
            }
            return nil
        }

        switch action {
        case .click(let id, let x, let y, let label),
             .doubleClick(let id, let x, let y, let label),
             .tripleClick(let id, let x, let y, let label),
             .rightClick(let id, let x, let y, let label),
             .middleClick(let id, let x, let y, let label),
             .modifierClick(_, let id, let x, let y, let label),
             .hover(let id, let x, let y, let label):
            return rectFor(elementId: id, x: x, y: y, label: label)
        case .point(let id, let x, let y, let instruction):
            return rectFor(elementId: id, x: x, y: y, label: instruction)
        case .type(_, let id, let x, let y, _),
             .replace(_, let id, let x, let y, _):
            return rectFor(elementId: id, x: x, y: y)
        case .scroll(_, _, let x, let y):
            return rectFor(elementId: nil, x: x, y: y) ?? CGRect(x: windowFrame.midX - 20, y: windowFrame.midY - 20, width: 40, height: 40)
        case .scrollElement(_, _, let id, let label):
            return rectFor(elementId: id, x: nil, y: nil, label: label)
                ?? CGRect(x: windowFrame.midX - 20, y: windowFrame.midY - 20, width: 40, height: 40)
        case .drag(let fx, let fy, let tx, let ty, _):
            guard let p1 = TargetGeometry.point(fx, fy, in: windowFrame),
                  let p2 = TargetGeometry.point(tx, ty, in: windowFrame) else { return nil }
            return boundingRect(of: [p1, p2])
        case .drawPath(let pts, _):
            let resolved = pts.compactMap { TargetGeometry.point($0.x, $0.y, in: windowFrame) }
            guard resolved.count >= 2 else { return nil }
            return boundingRect(of: resolved)
        default:
            return nil
        }
    }

    private func boundingRect(of points: [CGPoint]) -> CGRect {
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let minX = xs.min() ?? 0
        let maxX = xs.max() ?? 0
        let minY = ys.min() ?? 0
        let maxY = ys.max() ?? 0
        let width = max(24, maxX - minX)
        let height = max(24, maxY - minY)
        return CGRect(
            x: (minX + maxX) / 2 - width / 2,
            y: (minY + maxY) / 2 - height / 2,
            width: width,
            height: height
        )
    }

    private func snappedElement(x: Int, y: Int, label: String, snapshot: AccessibilitySnapshot) -> ResolvedElement? {
        guard !snapshot.elements.isEmpty,
              let match = CoordinateSnapper.snap(x: x, y: y, label: label, elements: snapshot.elements.map(\.model)) else {
            return nil
        }
        return snapshot.element(id: match.id)
    }

    func execute(_ action: AgentAction, snapshot: AccessibilitySnapshot, windowFrame: CGRect, targetPID: pid_t, expectedYieldGen: UInt64? = nil, isChainedStep: Bool = false, validateTarget: () throws -> Void = {}) async throws {
        try Task.checkCancellation()
        try ensureNotYielded(since: expectedYieldGen)
        lastClickHit = nil
        lastActionMethod = nil
        lastShellOutput = nil

        let allowsAppSwitch: Bool = {
            switch action {
            case .openApp, .openURL, .runShell, .switchDisplay, .wait, .point, .done, .fail:
                return true
            default:
                return false
            }
        }()
        try validateForegroundFocus(expectedPID: targetPID, isChainedStep: isChainedStep, allowsAppSwitch: allowsAppSwitch)

        switch action {
        case .openApp(let name):
            takeover.suppressForSyntheticAction(durationMs: 450)
            try await openApplication(named: name)

        case .openURL(let url):
            guard LocalCommand.validatedWebURL(url.absoluteString) != nil else {
                throw Failure("不支持打开该网址协议")
            }
            takeover.suppressForSyntheticAction(durationMs: 450)
            guard NSWorkspace.shared.open(url) else {
                throw Failure("无法在浏览器中打开 \(url.absoluteString)")
            }

        case .runShell(let command):
            if let blocked = SafetyPolicy.catastrophicShellReason(command) {
                throw Failure(blocked)
            }
            takeover.suppressForSyntheticAction(durationMs: 400)
            lastActionMethod = "shell"
            let timeout: Double = command.contains("shortcuts sign") ? 65 : 45
            lastShellOutput = try await executeShellCommand(command, timeoutSeconds: timeout)

        case .click(let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            if let id {
                let resolved = snapshot.element(id: id)
                let point = try resolvePoint(elementId: id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
                try await clickOrPress(element: resolved, at: point, pid: targetPID)
            } else {
                // Coordinate clicks MUST dispatch a real foreground mouse click rather than AXPress:
                // AXPress targets underlying main-window AX nodes directly and pierces straight through
                // floating right-click context menus, popovers, and Qt/Electron overlays (e.g. WeCom "撤回").
                let snapped = (x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
                let point = try resolvePoint(elementId: snapped?.model.id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
                try await clickAndFocus(at: point, pid: targetPID, button: .left, clicks: 1)
                lastActionMethod = snapped != nil ? "click-snap" : "click"
            }

        case .doubleClick(let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
            let resolved = snapshot.element(id: id) ?? snapped
            let point = try resolvePoint(elementId: resolved?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            try await clickAndFocus(at: point, pid: targetPID, button: .left, clicks: 2)
            lastActionMethod = snapped != nil ? "click-snap" : "click"
            if let el = resolved { tryAXFocus(el.axElement) }

        case .tripleClick(let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
            let resolved = snapshot.element(id: id) ?? snapped
            let point = try resolvePoint(elementId: resolved?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            try await clickAndFocus(at: point, pid: targetPID, button: .left, clicks: 3)
            lastActionMethod = snapped != nil ? "triple-click-snap" : "triple-click"
            if let el = resolved { tryAXFocus(el.axElement) }

        case .rightClick(let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
            let point = try resolvePoint(elementId: snapped?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            try await postMouseClick(at: point, button: .right, clicks: 1)
            onClick?(point)
            lastActionMethod = snapped != nil ? "click-snap" : "click"

        case .middleClick(let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
            let point = try resolvePoint(elementId: snapped?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            try await postMouseClick(at: point, button: .center, clicks: 1)
            onClick?(point)
            lastActionMethod = snapped != nil ? "middle-click-snap" : "middle-click"

        case .modifierClick(let modifiers, let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
            let resolved = snapshot.element(id: id) ?? snapped
            let point = try resolvePoint(elementId: resolved?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            let flags = Self.eventFlags(for: modifiers)
            let hit = axElement(at: point)
            lastClickHit = hit.map { describe($0) }
            try await postMouseClick(at: point, button: .left, clicks: 1, modifiers: flags)
            lastClickPoint = point
            lastClickPID = targetPID
            onClick?(point)
            lastActionMethod = snapped != nil ? "mod-click-snap" : "mod-click"

        case .hover(let id, let x, let y, let label):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: label, snapshot: snapshot) : nil
            let resolved = snapshot.element(id: id) ?? snapped
            let point = try resolvePoint(elementId: resolved?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            try await postMouseHover(at: point)
            lastActionMethod = snapped != nil ? "hover-snap" : "hover"

        case .drag(let fx, let fy, let tx, let ty, _):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try ensureNotYielded(since: expectedYieldGen)
            try validateTarget()
            guard let start = TargetGeometry.point(fx, fy, in: windowFrame),
                  let end = TargetGeometry.point(tx, ty, in: windowFrame) else {
                throw Failure("拖拽起止坐标超出当前窗口范围")
            }
            try await postMouseDrag(along: [start, end], expectedYieldGen: expectedYieldGen)
            lastClickPoint = end
            lastClickPID = targetPID
            lastActionMethod = "drag"

        case .drawPath(let pts, _):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try ensureNotYielded(since: expectedYieldGen)
            try validateTarget()
            let screenPoints = pts.compactMap { TargetGeometry.point($0.x, $0.y, in: windowFrame) }
            guard screenPoints.count >= 2 else {
                throw Failure("绘制轨迹至少需要 2 个有效坐标点")
            }
            try await postMouseDrag(along: screenPoints, expectedYieldGen: expectedYieldGen)
            lastClickPoint = screenPoints.last
            lastClickPID = targetPID
            lastActionMethod = "draw-path"

        case .type(let text, let id, let x, let y, let submit):
            try ensureNotSecureInput(targetPID: targetPID)
            try await executeTextEntry(text: text, id: id, x: x, y: y, clearBeforeTyping: false, submit: submit, snapshot: snapshot, windowFrame: windowFrame, targetPID: targetPID, expectedYieldGen: expectedYieldGen, validateTarget: validateTarget)

        case .replace(let text, let id, let x, let y, let submit):
            try ensureNotSecureInput(targetPID: targetPID)
            try await executeTextEntry(text: text, id: id, x: x, y: y, clearBeforeTyping: true, submit: submit, snapshot: snapshot, windowFrame: windowFrame, targetPID: targetPID, expectedYieldGen: expectedYieldGen, validateTarget: validateTarget)

        case .hotkey(let key, let modifiers):
            try ensureTrusted()
            try ensureNotSecureInput(targetPID: targetPID)
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try ensureNotYielded(since: expectedYieldGen)
            try validateTarget()
            guard let code = Self.keyCode(for: key) else {
                throw Failure("暂不支持按键「\(key)」")
            }
            let flags = Self.eventFlags(for: modifiers)
            try postKey(code: code, flags: flags)

        case .keySequence(let strokes):
            try ensureTrusted()
            try ensureNotSecureInput(targetPID: targetPID)
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try ensureNotYielded(since: expectedYieldGen)
            try validateTarget()
            for (idx, stroke) in strokes.enumerated() {
                try Task.checkCancellation()
                try ensureNotYielded(since: expectedYieldGen)
                try ensureNotSecureInput(targetPID: targetPID)
                guard let code = Self.keyCode(for: stroke.key) else {
                    throw Failure("暂不支持按键「\(stroke.key)」")
                }
                let flags = Self.eventFlags(for: stroke.modifiers)
                try postKey(code: code, flags: flags)
                if idx + 1 < strokes.count {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            lastActionMethod = "key-seq(\(strokes.count))"

        case .scroll(let direction, let amount, let x, let y):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let point = (try? resolvePoint(elementId: nil, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame))
                ?? CGPoint(x: windowFrame.midX, y: windowFrame.midY)
            try await postScroll(at: point, direction: direction, amount: amount)
            lastActionMethod = (x != nil && y != nil) ? "scroll-at" : "scroll"

        case .scrollElement(let direction, let amount, let id, _):
            try ensureTrusted()
            await activateAppIfNeeded(pid: targetPID)
            try Task.checkCancellation()
            try validateTarget()
            let point = try resolvePoint(elementId: id, x: nil, y: nil, snapshot: snapshot, windowFrame: windowFrame)
            try await postScroll(at: point, direction: direction, amount: amount)
            lastActionMethod = "scroll-element"

        case .wait(let ms, _):
            try await Task.sleep(for: .milliseconds(ms))

        case .switchDisplay, .point, .done, .fail:
            break
        }
    }

    private func ensureTrusted() throws {
        guard AXIsProcessTrusted() else {
            throw Failure("需要「辅助功能」权限才能执行桌面操作，请在面板设置中授权后重试")
        }
    }

    private func activateAppIfNeeded(pid: pid_t) async {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return }
        if app.isActive { return }
        takeover.suppressForSyntheticAction(durationMs: 220)
        app.activate(options: [])
        for _ in 0..<6 {
            if app.isActive { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    func resolvePoint(elementId: Int?, x: Int?, y: Int?, snapshot: AccessibilitySnapshot, windowFrame: CGRect) throws -> CGPoint {
        if let el = snapshot.element(id: elementId) {
            return CGPoint(x: el.screenRect.midX, y: el.screenRect.midY)
        }
        if elementId == nil, let x, let y, let p = TargetGeometry.point(x, y, in: windowFrame) { return p }
        throw Failure("未能定位目标控件或有效坐标")
    }

    private func tagAndPost(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SkyDiveSyntheticEventTag)
        event.post(tap: .cgSessionEventTap)
    }

    private func displayID(at point: CGPoint) -> CGDirectDisplayID? {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 else { return nil }
        return display
    }

    /// Teleports the cursor cleanly across display boundaries before posting synthetic mouse events
    /// so macOS never clamps `.mouseMoved` at a vertical/horizontal monitor seam or triggers takeover.
    private func warpCursorIfCrossingDisplay(to point: CGPoint) async throws {
        guard let currentLoc = CGEvent(source: nil)?.location,
              let fromDisp = displayID(at: currentLoc),
              let toDisp = displayID(at: point),
              fromDisp != toDisp else {
            return
        }
        takeover.suppressForSyntheticAction(durationMs: 240, expectedPoint: point)
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        try await Task.sleep(for: .milliseconds(12))
    }

    private static func eventFlags(for modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    private func executeTextEntry(
        text: String,
        id: Int?,
        x: Int?,
        y: Int?,
        clearBeforeTyping: Bool,
        submit: Bool,
        snapshot: AccessibilitySnapshot,
        windowFrame: CGRect,
        targetPID: pid_t,
        expectedYieldGen: UInt64? = nil,
        validateTarget: () throws -> Void
    ) async throws {
        try ensureTrusted()
        try ensureNotSecureInput(targetPID: targetPID)
        await activateAppIfNeeded(pid: targetPID)
        try Task.checkCancellation()
        try ensureNotYielded(since: expectedYieldGen)
        try validateTarget()
        if id != nil || (x != nil && y != nil) {
            let snapped = (id == nil && x != nil && y != nil) ? snappedElement(x: x!, y: y!, label: "", snapshot: snapshot) : nil
            let resolved = snapshot.element(id: id) ?? snapped
            let point = try resolvePoint(elementId: resolved?.model.id ?? id, x: x, y: y, snapshot: snapshot, windowFrame: windowFrame)
            // Always send a real click + AX focus for text fields so Chrome Draft.js / contenteditable
            // initializes its DOM Selection/caret (kAXFocusedAttribute alone leaves caret unplaced).
            try await clickAndFocus(at: point, pid: targetPID, button: .left, clicks: 1)
            lastActionMethod = snapped != nil ? "click-snap" : "click"
            if let el = resolved { tryAXFocus(el.axElement) }
            try await Task.sleep(for: .milliseconds(70))
            try ensureNotYielded(since: expectedYieldGen)
            try ensureNotSecureInput(targetPID: targetPID)
        } else if let focused = focusedElement(pid: targetPID), !Self.editableRoles.contains(axRole(focused)) {
            if lastClickPID == targetPID, let p = lastClickPoint {
                try await clickAndFocus(at: p, pid: targetPID, button: .left, clicks: 1)
            }
            try await Task.sleep(for: .milliseconds(50))
            try ensureNotYielded(since: expectedYieldGen)
            try ensureNotSecureInput(targetPID: targetPID)
        }
        if clearBeforeTyping {
            try postKey(code: CGKeyCode(kVK_ANSI_A), flags: [.maskCommand])
            try await Task.sleep(for: .milliseconds(25))
            try postKey(code: CGKeyCode(kVK_Delete), flags: [])
            try await Task.sleep(for: .milliseconds(25))
        }
        try ensureNotYielded(since: expectedYieldGen)
        try ensureNotSecureInput(targetPID: targetPID)
        try await typeTextReliably(text, pid: targetPID)
        if clearBeforeTyping {
            lastActionMethod = "replace"
        }
        if submit {
            let isSearchBox: Bool = {
                if let el = snapshot.element(id: id) {
                    return el.model.role == "AXSearchField" || el.model.title.contains("搜索") || el.model.title.localizedCaseInsensitiveContains("search")
                }
                return false
            }()
            try await Task.sleep(for: .milliseconds(isSearchBox ? 220 : 40))
            try postKey(code: CGKeyCode(kVK_Return), flags: [])
        }
    }

    private func postMouseHover(at point: CGPoint) async throws {
        try await warpCursorIfCrossingDisplay(to: point)
        takeover.suppressForSyntheticAction(durationMs: 260, expectedPoint: point)
        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            tagAndPost(move)
        }
        // Hold hover briefly so CSS :hover menus, tooltips, and action buttons reveal before next capture.
        try await Task.sleep(for: .milliseconds(140))
    }

    private func postMouseClick(at point: CGPoint, button: CGMouseButton, clicks: Int, modifiers: CGEventFlags = []) async throws {
        try await warpCursorIfCrossingDisplay(to: point)
        takeover.suppressForSyntheticAction(durationMs: 200, expectedPoint: point)
        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button) {
            tagAndPost(move)
        }
        try await Task.sleep(for: .milliseconds(12))

        let downType: CGEventType
        let upType: CGEventType
        switch button {
        case .right:
            downType = .rightMouseDown
            upType = .rightMouseUp
        case .center:
            downType = .otherMouseDown
            upType = .otherMouseUp
        default:
            downType = .leftMouseDown
            upType = .leftMouseUp
        }

        let heldBtn: HeldMouseButton = {
            switch button {
            case .right: return .right
            case .center: return .center
            default: return .left
            }
        }()

        for clickState in 1...clicks {
            guard let down = CGEvent(mouseEventSource: eventSource, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
                throw Failure("无法创建系统鼠标事件")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            if !modifiers.isEmpty {
                down.flags = modifiers
                up.flags = modifiers
            }
            holdState.beginMouseDown(heldBtn, x: Double(point.x), y: Double(point.y), modifierMask: modifiers.rawValue)
            tagAndPost(down)
            try await Task.sleep(for: .milliseconds(12))
            tagAndPost(up)
            holdState.endMouseUp(heldBtn, x: Double(point.x), y: Double(point.y))
            if clickState < clicks {
                try await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    /// Performs a smooth, continuous left-button drag along 2+ screen waypoints (Quartz coordinates).
    /// Continuously refreshes `TakeoverMonitor` suppression so long canvas strokes never trigger
    /// false human-takeover pauses, breaks immediately on genuine human yield, and guarantees
    /// `.leftMouseUp` is posted even on cancellation or yield.
    private func postMouseDrag(along points: [CGPoint], expectedYieldGen: UInt64? = nil) async throws {
        guard let start = points.first, points.count >= 2 else { return }
        try ensureNotYielded(since: expectedYieldGen)
        try await warpCursorIfCrossingDisplay(to: start)
        takeover.suppressForSyntheticAction(durationMs: 260, expectedPoint: start)

        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left) {
            tagAndPost(move)
        }
        try await Task.sleep(for: .milliseconds(18))

        guard let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) else {
            throw Failure("无法创建系统鼠标按下事件")
        }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        down.setDoubleValueField(.mouseEventPressure, value: 1.0)
        takeover.suppressForSyntheticAction(durationMs: 260, expectedPoint: start)
        holdState.beginMouseDown(.left, x: Double(start.x), y: Double(start.y))
        tagAndPost(down)

        var current = start
        var released = false
        func releaseMouse() {
            guard !released else { return }
            released = true
            takeover.suppressForSyntheticAction(durationMs: 240, expectedPoint: current)
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: current, mouseButton: .left) {
                up.setIntegerValueField(.mouseEventClickState, value: 1)
                tagAndPost(up)
            }
            holdState.endMouseUp(.left, x: Double(current.x), y: Double(current.y))
        }
        defer { releaseMouse() }

        try await Task.sleep(for: .milliseconds(20))

        for segIndex in 0..<(points.count - 1) {
            let p0 = points[segIndex]
            let p1 = points[segIndex + 1]
            let dist = hypot(p1.x - p0.x, p1.y - p0.y)
            let steps = max(4, min(28, Int((dist / 12.0).rounded(.up))))
            for step in 1...steps {
                try Task.checkCancellation()
                try ensureNotYielded(since: expectedYieldGen)
                let t = CGFloat(step) / CGFloat(steps)
                let pt = CGPoint(x: p0.x + (p1.x - p0.x) * t, y: p0.y + (p1.y - p0.y) * t)
                current = pt
                holdState.updateDragPoint(x: Double(pt.x), y: Double(pt.y))
                takeover.suppressForSyntheticAction(durationMs: 260, expectedPoint: pt)
                if let drag = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                    drag.setIntegerValueField(.mouseEventClickState, value: 1)
                    drag.setDoubleValueField(.mouseEventPressure, value: 1.0)
                    tagAndPost(drag)
                }
                try await Task.sleep(for: .milliseconds(6))
            }
        }

        try await Task.sleep(for: .milliseconds(12))
        releaseMouse()
        try await Task.sleep(for: .milliseconds(18))
    }

    private func postScroll(at point: CGPoint, direction: ScrollDirection, amount: Int) async throws {
        try await warpCursorIfCrossingDisplay(to: point)
        takeover.suppressForSyntheticAction(durationMs: 180, expectedPoint: point)
        if let move = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            tagAndPost(move)
        }
        try await Task.sleep(for: .milliseconds(12))
        let dy: Int32 = direction == .up ? Int32(amount * 2) : direction == .down ? Int32(-amount * 2) : 0
        let dx: Int32 = direction == .left ? Int32(amount * 2) : direction == .right ? Int32(-amount * 2) : 0
        guard let scroll = CGEvent(scrollWheelEvent2Source: eventSource, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
            throw Failure("无法创建系统滚轮事件")
        }
        tagAndPost(scroll)
    }

    /// Always uses clipboard-preserving Cmd+V for text input so:
    /// 1) Web rich-text editors (Chrome Draft.js on X.com, Lexical, Slate, Electron) receive text natively
    ///    (they silently drop multi-char virtualKey=0 CGEventKeyboardSetUnicodeString events).
    /// 2) Active macOS CJK IME (e.g. Pinyin) never hijacks short ASCII strings like "mydive".
    private func typeTextReliably(_ text: String, pid: pid_t) async throws {
        try await pasteText(text, pid: pid)
    }

    /// Fast Cmd+V with non-blocking async clipboard restore: releases execution as soon as the paste
    /// lands (20–55ms) instead of blocking chained actions for 110–260ms, then restores the user's
    /// previous clipboard asynchronously once `changeCount` confirms no newer paste occurred.
    private func pasteText(_ text: String, pid: pid_t) async throws {
        let pb = NSPasteboard.general
        let previousString = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let ourChangeCount = pb.changeCount
        try await Task.sleep(for: .milliseconds(18))
        try postKey(code: CGKeyCode(kVK_ANSI_V), flags: [.maskCommand])

        let fastDeadline = monotonicMs() + 55
        try await Task.sleep(for: .milliseconds(20))
        while monotonicMs() < fastDeadline {
            if editableContains(text, pid: pid) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        if let previousString {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(240))
                if pb.changeCount == ourChangeCount {
                    pb.clearContents()
                    pb.setString(previousString, forType: .string)
                }
            }
        }
    }

    private func editableContains(_ text: String, pid: pid_t) -> Bool {
        guard let focused = focusedElement(pid: pid) else { return false }
        let target = editableAncestor(of: focused) ?? focused
        guard let value = AccessibilityReader.readAttribute(target, kAXValueAttribute) as? String else { return false }
        func normalize(_ s: String) -> String { s.filter { !$0.isWhitespace } }
        return normalize(value).contains(normalize(text))
    }

    private func typeUnicode(_ text: String) async throws {
        let utf16 = Array(text.utf16)
        let chunkSize = 16
        var idx = 0
        while idx < utf16.count {
            try Task.checkCancellation()
            let end = min(utf16.count, idx + chunkSize)
            var slice = Array(utf16[idx..<end])
            takeover.suppressForSyntheticAction(durationMs: 200)
            guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) else {
                throw Failure("无法创建系统键盘事件")
            }
            down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            tagAndPost(down)
            tagAndPost(up)
            idx = end
            if idx < utf16.count {
                try await Task.sleep(for: .milliseconds(18))
            }
        }
    }

    private func postKey(code: CGKeyCode, flags: CGEventFlags) throws {
        takeover.suppressForSyntheticAction(durationMs: 200)
        guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: false) else {
            throw Failure("无法创建系统快捷键事件")
        }
        down.flags = flags
        up.flags = flags
        holdState.beginKeyDown(modifierMask: flags.rawValue)
        defer { holdState.endKeyUp() }
        tagAndPost(down)
        tagAndPost(up)
    }

    private func executeShellCommand(_ command: String, timeoutSeconds: Double) async throws -> String {
        let permissionDialogBundles: Set<String> = [
            "com.apple.UserNotificationCenter",
            "com.apple.SecurityAgent"
        ]
        let initialFrontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let initiallyInPermissionDialog = permissionDialogBundles.contains(initialFrontBundle)

        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", command]
            var env = ProcessInfo.processInfo.environment
            let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["PATH"] = env["PATH"].map { "\($0):\(defaultPath)" } ?? defaultPath
            process.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            try process.run()

            let deadline = Date().addingTimeInterval(timeoutSeconds)
            var timedOut = false
            var permissionDialogBlocked = false
            var permissionDialogFirstSeen: Date?
            var pollTick = 0
            while process.isRunning {
                if Task.isCancelled {
                    process.terminate()
                    throw CancellationError()
                }
                if Date() >= deadline {
                    timedOut = true
                    process.terminate()
                    break
                }
                // Detect macOS TCC/Automation permission prompts blocking `osascript` / CLI tools so
                // the agent can click "Allow" in ~2.5s instead of hanging for the full shell timeout.
                pollTick += 1
                if !initiallyInPermissionDialog && pollTick % 7 == 0 {
                    let frontBundle = await MainActor.run {
                        NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
                    }
                    if permissionDialogBundles.contains(frontBundle) {
                        if let first = permissionDialogFirstSeen {
                            if Date().timeIntervalSince(first) >= 2.0 {
                                permissionDialogBlocked = true
                                process.terminate()
                                break
                            }
                        } else {
                            permissionDialogFirstSeen = Date()
                        }
                    } else {
                        permissionDialogFirstSeen = nil
                    }
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            process.waitUntilExit()

            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let stdout = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            func clip(_ s: String, _ limit: Int) -> String {
                s.count <= limit ? s : String(s.prefix(limit)) + "…(truncated)"
            }

            if permissionDialogBlocked {
                return "exit=blocked_by_permission_dialog | stderr=macOS permission dialog appeared and blocked this command; click Allow in the dialog and retry"
            }
            if timedOut {
                return "exit=timeout(>\(Int(timeoutSeconds))s) stdout=\(clip(stdout, 400)) stderr=\(clip(stderr, 400))"
            }
            var parts = ["exit=\(process.terminationStatus)"]
            if !stdout.isEmpty { parts.append("stdout=\(clip(stdout, 700))") }
            if !stderr.isEmpty { parts.append("stderr=\(clip(stderr, 500))") }
            return parts.joined(separator: " | ")
        }.value
    }

    private func openApplication(named rawName: String) async throws {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases: [String: String] = [
            "访达": "Finder", "浏览器": "Safari", "备忘录": "Notes", "日历": "Calendar",
            "提醒事项": "Reminders", "计算器": "Calculator", "系统设置": "System Settings",
            "系统偏好设置": "System Settings", "终端": "Terminal", "邮件": "Mail",
            "音乐": "Music", "照片": "Photos", "信息": "Messages", "快捷指令": "Shortcuts",
            "文本编辑": "TextEdit", "预览": "Preview", "快速时间": "QuickTime Player",
            "QuickTime": "QuickTime Player", "quicktime": "QuickTime Player",
            "文稿": "Pages", "表格": "Numbers", "讲演": "Keynote",
            "图书": "Books", "地图": "Maps", "天气": "Weather", "通讯录": "Contacts",
            "语音备忘录": "Voice Memos", "活动监视器": "Activity Monitor",
            "Chrome": "Google Chrome", "chrome": "Google Chrome", "谷歌浏览器": "Google Chrome",
            "微信": "WeChat", "企业微信": "WeCom"
        ]
        let name = aliases[trimmed] ?? aliases[trimmed.lowercased()] ?? trimmed

        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
            NSHomeDirectory() + "/Applications"
        ]
        let candidatePaths = searchDirs.map { "\($0)/\(name).app" }

        var appURL: URL? = candidatePaths.map(URL.init(fileURLWithPath:)).first {
            FileManager.default.fileExists(atPath: $0.path)
        }
        // Fallback 1: bundle identifier lookup (e.g. "com.apple.shortcuts")
        if appURL == nil, name.contains(".") {
            appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name)
        }
        // Fallback 2: already running application by localized name or bundle ID
        if appURL == nil, let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame ||
            $0.localizedName?.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            appURL = running.bundleURL
        }
        // Fallback 3: case-insensitive filename or localized macOS displayName scan across app directories
        if appURL == nil {
            let fm = FileManager.default
            outer: for dir in searchDirs {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for entry in entries where entry.hasSuffix(".app") {
                    let base = String(entry.dropLast(4))
                    let fullPath = "\(dir)/\(entry)"
                    let localized = fm.displayName(atPath: fullPath).replacingOccurrences(of: ".app", with: "")
                    if base.caseInsensitiveCompare(name) == .orderedSame ||
                       base.caseInsensitiveCompare(trimmed) == .orderedSame ||
                       localized.caseInsensitiveCompare(name) == .orderedSame ||
                       localized.caseInsensitiveCompare(trimmed) == .orderedSame {
                        appURL = URL(fileURLWithPath: fullPath)
                        break outer
                    }
                }
            }
        }
        guard let appURL else {
            throw Failure("未找到应用「\(rawName)」")
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                if let error {
                    cont.resume(throwing: Failure("无法启动「\(rawName)」：\(error.localizedDescription)"))
                } else {
                    cont.resume()
                }
            }
        }
    }

    private static func keyCode(for raw: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
            "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "left": kVK_LeftArrow, "arrow-left": kVK_LeftArrow, "arrow_left": kVK_LeftArrow, "leftarrow": kVK_LeftArrow,
            "right": kVK_RightArrow, "arrow-right": kVK_RightArrow, "arrow_right": kVK_RightArrow, "rightarrow": kVK_RightArrow,
            "down": kVK_DownArrow, "arrow-down": kVK_DownArrow, "arrow_down": kVK_DownArrow, "downarrow": kVK_DownArrow,
            "up": kVK_UpArrow, "arrow-up": kVK_UpArrow, "arrow_up": kVK_UpArrow, "uparrow": kVK_UpArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash
        ]
        return map[raw.lowercased()].map(CGKeyCode.init)
    }
}
