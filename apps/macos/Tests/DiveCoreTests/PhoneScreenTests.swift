import CoreGraphics
import Foundation
import Testing
@testable import DiveCore

struct PhoneScreenTests {
    // MARK: Picture

    @Test func testAPointJustOutsideStillCounts() throws {
        let geometry = PhoneScreenGeometry(rect: CGRect(x: 10, y: 20, width: 100, height: 200))
        let point = try #require(geometry.normalized(CGPoint(x: 60, y: 224), slop: 6))
        #expect(abs(point.x - 0.5) <= 1e-9)
        #expect(abs(point.y - 1) <= 1e-9)
        #expect(geometry.normalized(CGPoint(x: 60, y: 230), slop: 6) == nil)
        #expect(geometry.point(CGPoint(x: 0.5, y: 0.5)) == CGPoint(x: 60, y: 120))
    }

    @Test func testAScrollIsAFingerThatGoesDownMovesAndLifts() throws {
        var scroll = PhoneScrollGesture()
        let size = CGSize(width: 300, height: 600)
        let middle = CGPoint(x: 0.5, y: 0.5)
        #expect(scroll.handle(.began, dx: 0, dy: 0, anchor: middle, viewSize: size, now: 0) == [])
        let samples = scroll.handle(.changed, dx: 0, dy: -60, anchor: middle, viewSize: size, now: 0.1)
        #expect(samples.map(\.phase) == [.down, .move])
        let last = try #require(samples.last)
        #expect(abs(last.y - 0.4) <= 1e-9)
        #expect(scroll.handle(.ended, dx: 0, dy: 0, anchor: middle, viewSize: size, now: 0.2).map(\.phase) == [.up])
        #expect(!scroll.isActive)
    }

    @Test func testAWheelLiftsByItself() throws {
        var scroll = PhoneScrollGesture()
        _ = scroll.handle(.wheel, dx: 0, dy: 40, anchor: CGPoint(x: 0.5, y: 0.5),
                          viewSize: CGSize(width: 300, height: 600), now: 5)
        let deadline = try #require(scroll.nextDeadline)
        #expect(scroll.tick(now: deadline - 0.01) == [])
        #expect(scroll.tick(now: deadline).map(\.phase) == [.up])
    }

    @Test func testTheClockIsNoChange() {
        var cells = [UInt8](repeating: 100, count: 10 * 100)
        let before = PhonePictureGrid(columns: 10, rows: 100, cells: cells)
        cells[5] = 250
        #expect(PhonePictureGrid(columns: 10, rows: 100, cells: cells).change(since: before) == 0)
        // A top-band change must not trigger a center-band paste-alert diff.
        #expect(PhonePictureGrid(columns: 10, rows: 100, cells: cells).change(since: before, topFraction: 0.24, bottomFraction: 0.76) == 0)
        for index in 500..<594 { cells[index] = 0 }
        #expect(abs(PhonePictureGrid(columns: 10, rows: 100, cells: cells).change(since: before) - 0.1) <= 1e-9)
        #expect(PhonePictureGrid(columns: 10, rows: 100, cells: cells).change(since: before, topFraction: 0.24, bottomFraction: 0.76) > 0.15)
        #expect(PhonePictureGrid(columns: 100, rows: 10, cells: cells).change(since: before) == 1)
    }

    // MARK: Which phone

    @Test func testThePictureHasToBeOfThePhoneThatIsTouched() {
        var target = PhoneSourceTarget(udid: "0000-AB", name: "手机")
        #expect(target.pick([.init(id: "x", name: "别的")]) == nil)
        #expect(target.pick([.init(id: "x", name: "别的"), .init(id: "y", name: "手机")]) == "y")
        #expect(target.pick([.init(id: "z", name: "手机")]) == nil, "another source after a gap is another phone")
        var twins = PhoneSourceTarget(udid: "0000-AB", name: "手机")
        #expect(twins.pick([.init(id: "x", name: "手机"), .init(id: "y", name: "手机")]) == nil)
        #expect(twins.pick([.init(id: "0000ab", name: "手机"), .init(id: "y", name: "手机")]) == "0000ab")
    }

    // MARK: Capture

    private func live() -> PhoneCaptureMachine {
        var machine = PhoneCaptureMachine()
        _ = machine.handle(.start, now: 0)
        _ = machine.handle(.permission(nil), now: 0)
        #expect(machine.handle(.present(true), now: 1) == [.report(.starting), .startSession])
        // Starting makes the phone leave for a moment.
        #expect(machine.handle(.present(false), now: 1.2) == [])
        #expect(machine.handle(.present(true), now: 1.7) == [])
        #expect(machine.handle(.frame(width: 100, height: 200), now: 2) == [.report(.live(width: 100, height: 200))])
        return machine
    }

    @Test func testAPulledCableGetsFifteenSeconds() {
        var machine = live()
        #expect(machine.handle(.present(false), now: 10) == [.stopSession, .report(.reconnecting)])
        #expect(machine.nextDeadline == 25)
        #expect(machine.handle(.present(true), now: 20) == [.startSession])
        #expect(machine.handle(.frame(width: 100, height: 200), now: 21) == [.report(.live(width: 100, height: 200))])
        _ = machine.handle(.present(false), now: 30)
        #expect(machine.handle(.tick, now: 45).contains(.report(.failed(.deviceNotFound))))
    }

    @Test func testNoCameraPermission() {
        var machine = PhoneCaptureMachine()
        _ = machine.handle(.start, now: 0)
        #expect(machine.handle(.permission(.cameraDenied), now: 1).last == .report(.failed(.cameraDenied)))
        #expect(machine.nextDeadline == nil)
    }

    // MARK: Setup

    private let phone = PhoneDevice(id: "u", name: "手机", model: "iPhone 14", osVersion: "26.1", trust: .trusted)

    private func status(_ change: (inout PhoneStatus) -> Void) -> PhoneStatus {
        var status = PhoneStatus()
        status.helper = .running
        change(&status)
        return status
    }

    @Test func testOneCardAtATimeInTheOrderOfTheSetup() {
        func card(_ change: (inout PhoneStatus) -> Void) -> PhoneSetupCard? { status(change).card }
        #expect(card { $0.helper = .missing } == .helperMissing)
        #expect(card { _ in } == .plugIn)
        for (trust, wanted) in [(PhoneTrust.untrusted, PhoneSetupCard.trust), (.pending, .trust), (.denied, .trustDenied), (.locked, .unlock)] {
            #expect(card { $0.device = PhoneDevice(id: "u", name: "", model: "", osVersion: "", trust: trust) } == wanted)
        }
        #expect(card { $0.device = phone; $0.capture = .starting } == nil)
        #expect(card { $0.device = phone; $0.capture = .failed(.cameraDenied) } == .allowCamera)
        #expect(card { $0.device = phone; $0.capture = .failed(.session("x")) } == .noPicture)
        #expect(card { $0.capture = .reconnecting } == nil, "the last picture stays while the cable is loose")
    }

    @Test func testThePictureStaysUsableWhileTouchIsNot() throws {
        func touching(_ control: PhoneControlState, image: Bool = false) -> PhoneStatus {
            status { $0.device = phone; $0.capture = .live(width: 1, height: 2); $0.control = control; $0.hasLocalImage = image }
        }
        #expect(touching(.ready).card == nil)
        #expect(touching(.ready).canTouch)
        #expect(touching(.connecting).card == nil)
        let cases: [(PhoneStatus, PhoneSetupCard)] = [
            (touching(.unavailable(.developerModeOff)), .developerMode),
            (touching(.unavailable(.imageMissing)), .needsXcode),
            (touching(.unavailable(.imageMissing), image: true), .installImage(replace: false)),
            (touching(.unavailable(.imageOutdated), image: true), .installImage(replace: true)),
            (touching(.unavailable(.busy)), .busy),
        ]
        for (status, wanted) in cases {
            #expect(status.card == wanted)
            #expect(status.hasPicture)
            #expect(!status.canTouch)
        }
    }

    @Test func testOnlyANewEnoughImageOfXcodeIsUsed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let restore = folder.appendingPathComponent("Restore")
        try FileManager.default.createDirectory(at: restore, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ build: String) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build], format: .xml, options: 0)
            try data.write(to: folder.appendingPathComponent("version.plist"))
        }
        try write("27A1")
        #expect(PhoneDeveloperImage.local(in: folder) == nil, "without its manifest")
        try Data().write(to: restore.appendingPathComponent("BuildManifest.plist"))
        #expect(PhoneDeveloperImage.local(in: folder)?.lastPathComponent == "Restore")
        try write("26C5")
        #expect(PhoneDeveloperImage.local(in: folder) == nil)
    }

    @Test func testSetupStageAndPanelStatusSummaries() {
        #expect(PhoneSetupCard.plugIn.stage == .connection)
        #expect(PhoneSetupCard.trust.stage == .connection)
        #expect(PhoneSetupCard.allowCamera.stage == .picture)
        #expect(PhoneSetupCard.developerMode.stage == .touch)
        #expect(PhoneSetupCard.installImage(replace: false).supportsGuideFallback)
        #expect(!PhoneSetupCard.plugIn.supportsGuideFallback)

        let ready = status {
            $0.device = phone
            $0.capture = .live(width: 1290, height: 2796)
            $0.control = .ready
        }
        #expect(ready.shortBadge == "可操作")
        #expect(ready.panelSummary.title.contains("手机"))

        let viewOnly = status {
            $0.device = phone
            $0.capture = .live(width: 1290, height: 2796)
            $0.control = .unavailable(.developerModeOff)
        }
        #expect(viewOnly.shortBadge == "仅可查看")
        #expect(viewOnly.panelSummary.detail.contains("屏幕指引"))
    }

    @Test func testPasteAlertDetectorMatchesStrictDtpasteboardDialogsOnly() throws {
        let chineseAlert = PhoneScreenText([
            PhoneTextLine(text: "“聚焦”想要从“dtpasteboardd”粘贴", box: CGRect(x: 0.15, y: 0.42, width: 0.70, height: 0.04)),
            PhoneTextLine(text: "不允许粘贴", box: CGRect(x: 0.22, y: 0.50, width: 0.25, height: 0.04)),
            PhoneTextLine(text: "允许粘贴", box: CGRect(x: 0.52, y: 0.50, width: 0.25, height: 0.04)),
        ])
        let zhPoint = try #require(PhonePasteAlert.allowButton(in: chineseAlert))
        #expect(abs(zhPoint.x - 0.645) < 0.01)
        #expect(abs(zhPoint.y - 0.52) < 0.01)

        let englishAlert = PhoneScreenText([
            PhoneTextLine(text: "\"Spotlight\" would like to paste from \"dtpasteboardd\"", box: CGRect(x: 0.12, y: 0.42, width: 0.76, height: 0.04)),
            PhoneTextLine(text: "Don't Allow Paste", box: CGRect(x: 0.20, y: 0.49, width: 0.60, height: 0.04)),
            PhoneTextLine(text: "Allow Paste", box: CGRect(x: 0.20, y: 0.55, width: 0.60, height: 0.04)),
        ])
        #expect(PhonePasteAlert.allowButton(in: englishAlert) != nil)

        // Must NEVER match generic permission, location, notification, or payment dialogs.
        let cameraAlert = PhoneScreenText([
            PhoneTextLine(text: "“微信”想访问您的相机", box: CGRect(x: 0.2, y: 0.42, width: 0.6, height: 0.04)),
            PhoneTextLine(text: "不允许", box: CGRect(x: 0.2, y: 0.50, width: 0.25, height: 0.04)),
            PhoneTextLine(text: "允许", box: CGRect(x: 0.55, y: 0.50, width: 0.25, height: 0.04)),
        ])
        #expect(PhonePasteAlert.allowButton(in: cameraAlert) == nil)

        let strayPasteWords = PhoneScreenText([
            PhoneTextLine(text: "设置", box: CGRect(x: 0.2, y: 0.1, width: 0.2, height: 0.04)),
            PhoneTextLine(text: "允许粘贴", box: CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.04)),
        ])
        #expect(PhonePasteAlert.allowButton(in: strayPasteWords) == nil)
    }

    @Test func testStopAndSessionFailuresWithdrawCaptureServiceAndAutoResetOnce() {
        // 1. Closing while live withdraws CoreMediaIO opt-in so iOSScreenCaptureAssistant exits cleanly.
        var liveMachine = live()
        let stopEffects = liveMachine.handle(.stop, now: 10)
        #expect(stopEffects == [.stopSession, .stopDiscovery, .withdraw, .report(.idle)])

        // 2. A session error (-11800 '!dev') during starting auto-resets the capture service once instead of wedging.
        var machine = PhoneCaptureMachine()
        _ = machine.handle(.start, now: 0)
        _ = machine.handle(.permission(nil), now: 0)
        _ = machine.handle(.present(true), now: 1)
        #expect(machine.handle(.sessionError("AVFoundationErrorDomain -11800"), now: 2) == [])
        // After errorGrace (1 s): tears down & withdraws, then rests before rediscovering fresh.
        let resetEffects = machine.handle(.tick, now: 3)
        #expect(resetEffects == [.stopSession, .stopDiscovery, .withdraw])
        #expect(machine.nextDeadline == 4)
        #expect(machine.handle(.tick, now: 4) == [.discover])
        #expect(machine.handle(.present(true), now: 5) == [.report(.starting), .startSession])
        #expect(machine.handle(.frame(width: 1290, height: 2796), now: 6) == [.report(.live(width: 1290, height: 2796))])

        // 3. If a second session error still occurs after reset, final failure STILL withdraws so Retry starts fresh.
        var failing = PhoneCaptureMachine()
        _ = failing.handle(.start, now: 0)
        _ = failing.handle(.permission(nil), now: 0)
        _ = failing.handle(.present(true), now: 1)
        // First-frame timeout (10 s) triggers one automatic withdraw + restart.
        #expect(failing.handle(.tick, now: 11) == [.stopSession, .stopDiscovery, .withdraw])
        #expect(failing.handle(.tick, now: 12) == [.discover])
        _ = failing.handle(.present(true), now: 13)
        _ = failing.handle(.sessionError("AVFoundationErrorDomain -11800"), now: 14)
        let finalEffects = failing.handle(.tick, now: 15)
        #expect(finalEffects == [.stopSession, .stopDiscovery, .withdraw, .report(.failed(.session("AVFoundationErrorDomain -11800")))])
    }
}
