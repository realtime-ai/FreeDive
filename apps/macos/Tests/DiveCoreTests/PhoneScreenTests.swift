import CoreGraphics
import XCTest
@testable import DiveCore

final class PhoneScreenTests: XCTestCase {
    // MARK: Picture

    func testAPointJustOutsideStillCounts() throws {
        let geometry = PhoneScreenGeometry(rect: CGRect(x: 10, y: 20, width: 100, height: 200))
        let point = try XCTUnwrap(geometry.normalized(CGPoint(x: 60, y: 224), slop: 6))
        XCTAssertEqual(point.x, 0.5, accuracy: 1e-9)
        XCTAssertEqual(point.y, 1, accuracy: 1e-9)
        XCTAssertNil(geometry.normalized(CGPoint(x: 60, y: 230), slop: 6))
        XCTAssertEqual(geometry.point(CGPoint(x: 0.5, y: 0.5)), CGPoint(x: 60, y: 120))
    }

    func testAScrollIsAFingerThatGoesDownMovesAndLifts() throws {
        var scroll = PhoneScrollGesture()
        let size = CGSize(width: 300, height: 600)
        let middle = CGPoint(x: 0.5, y: 0.5)
        XCTAssertEqual(scroll.handle(.began, dx: 0, dy: 0, anchor: middle, viewSize: size, now: 0), [])
        let samples = scroll.handle(.changed, dx: 0, dy: -60, anchor: middle, viewSize: size, now: 0.1)
        XCTAssertEqual(samples.map(\.phase), [.down, .move])
        XCTAssertEqual(try XCTUnwrap(samples.last).y, 0.4, accuracy: 1e-9)
        XCTAssertEqual(scroll.handle(.ended, dx: 0, dy: 0, anchor: middle, viewSize: size, now: 0.2).map(\.phase), [.up])
        XCTAssertFalse(scroll.isActive)
    }

    func testAWheelLiftsByItself() throws {
        var scroll = PhoneScrollGesture()
        _ = scroll.handle(.wheel, dx: 0, dy: 40, anchor: CGPoint(x: 0.5, y: 0.5),
                          viewSize: CGSize(width: 300, height: 600), now: 5)
        let deadline = try XCTUnwrap(scroll.nextDeadline)
        XCTAssertEqual(scroll.tick(now: deadline - 0.01), [])
        XCTAssertEqual(scroll.tick(now: deadline).map(\.phase), [.up])
    }

    func testTheClockIsNoChange() {
        var cells = [UInt8](repeating: 100, count: 10 * 100)
        let before = PhonePictureGrid(columns: 10, rows: 100, cells: cells)
        cells[5] = 250
        XCTAssertEqual(PhonePictureGrid(columns: 10, rows: 100, cells: cells).change(since: before), 0)
        for index in 500..<594 { cells[index] = 0 }
        XCTAssertEqual(PhonePictureGrid(columns: 10, rows: 100, cells: cells).change(since: before), 0.1, accuracy: 1e-9)
        XCTAssertEqual(PhonePictureGrid(columns: 100, rows: 10, cells: cells).change(since: before), 1)
    }

    // MARK: Which phone

    func testThePictureHasToBeOfThePhoneThatIsTouched() {
        var target = PhoneSourceTarget(udid: "0000-AB", name: "手机")
        XCTAssertNil(target.pick([.init(id: "x", name: "别的")]))
        XCTAssertEqual(target.pick([.init(id: "x", name: "别的"), .init(id: "y", name: "手机")]), "y")
        XCTAssertNil(target.pick([.init(id: "z", name: "手机")]), "another source after a gap is another phone")
        var twins = PhoneSourceTarget(udid: "0000-AB", name: "手机")
        XCTAssertNil(twins.pick([.init(id: "x", name: "手机"), .init(id: "y", name: "手机")]))
        XCTAssertEqual(twins.pick([.init(id: "0000ab", name: "手机"), .init(id: "y", name: "手机")]), "0000ab")
    }

    // MARK: Capture

    private func live() -> PhoneCaptureMachine {
        var machine = PhoneCaptureMachine()
        _ = machine.handle(.start, now: 0)
        _ = machine.handle(.permission(nil), now: 0)
        XCTAssertEqual(machine.handle(.present(true), now: 1), [.report(.starting), .startSession])
        // Starting makes the phone leave for a moment.
        XCTAssertEqual(machine.handle(.present(false), now: 1.2), [])
        XCTAssertEqual(machine.handle(.present(true), now: 1.7), [])
        XCTAssertEqual(machine.handle(.frame(width: 100, height: 200), now: 2), [.report(.live(width: 100, height: 200))])
        return machine
    }

    func testAPulledCableGetsFifteenSeconds() {
        var machine = live()
        XCTAssertEqual(machine.handle(.present(false), now: 10), [.stopSession, .report(.reconnecting)])
        XCTAssertEqual(machine.nextDeadline, 25)
        XCTAssertEqual(machine.handle(.present(true), now: 20), [.startSession])
        XCTAssertEqual(machine.handle(.frame(width: 100, height: 200), now: 21), [.report(.live(width: 100, height: 200))])
        _ = machine.handle(.present(false), now: 30)
        XCTAssertTrue(machine.handle(.tick, now: 45).contains(.report(.failed(.deviceNotFound))))
    }

    func testNoCameraPermission() {
        var machine = PhoneCaptureMachine()
        _ = machine.handle(.start, now: 0)
        XCTAssertEqual(machine.handle(.permission(.cameraDenied), now: 1).last, .report(.failed(.cameraDenied)))
        XCTAssertNil(machine.nextDeadline)
    }

    // MARK: Setup

    private let phone = PhoneDevice(id: "u", name: "手机", model: "iPhone 14", osVersion: "26.1", trust: .trusted)

    private func status(_ change: (inout PhoneStatus) -> Void) -> PhoneStatus {
        var status = PhoneStatus()
        status.helper = .running
        change(&status)
        return status
    }

    func testOneCardAtATimeInTheOrderOfTheSetup() {
        func card(_ change: (inout PhoneStatus) -> Void) -> PhoneSetupCard? { status(change).card }
        XCTAssertEqual(card { $0.helper = .missing }, .helperMissing)
        XCTAssertEqual(card { _ in }, .plugIn)
        for (trust, wanted) in [(PhoneTrust.untrusted, PhoneSetupCard.trust), (.pending, .trust), (.denied, .trustDenied), (.locked, .unlock)] {
            XCTAssertEqual(card { $0.device = PhoneDevice(id: "u", name: "", model: "", osVersion: "", trust: trust) }, wanted)
        }
        XCTAssertNil(card { $0.device = phone; $0.capture = .starting })
        XCTAssertEqual(card { $0.device = phone; $0.capture = .failed(.cameraDenied) }, .allowCamera)
        XCTAssertEqual(card { $0.device = phone; $0.capture = .failed(.session("x")) }, .noPicture)
        XCTAssertNil(card { $0.capture = .reconnecting }, "the last picture stays while the cable is loose")
    }

    func testThePictureStaysUsableWhileTouchIsNot() throws {
        func touching(_ control: PhoneControlState, image: Bool = false) -> PhoneStatus {
            status { $0.device = phone; $0.capture = .live(width: 1, height: 2); $0.control = control; $0.hasLocalImage = image }
        }
        XCTAssertNil(touching(.ready).card)
        XCTAssertTrue(touching(.ready).canTouch)
        XCTAssertNil(touching(.connecting).card)
        let cases: [(PhoneStatus, PhoneSetupCard)] = [
            (touching(.unavailable(.developerModeOff)), .developerMode),
            (touching(.unavailable(.imageMissing)), .needsXcode),
            (touching(.unavailable(.imageMissing), image: true), .installImage(replace: false)),
            (touching(.unavailable(.imageOutdated), image: true), .installImage(replace: true)),
            (touching(.unavailable(.busy)), .busy),
        ]
        for (status, wanted) in cases {
            XCTAssertEqual(status.card, wanted)
            XCTAssertTrue(status.hasPicture)
            XCTAssertFalse(status.canTouch)
        }
    }

    func testOnlyANewEnoughImageOfXcodeIsUsed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let restore = folder.appendingPathComponent("Restore")
        try FileManager.default.createDirectory(at: restore, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ build: String) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build], format: .xml, options: 0)
            try data.write(to: folder.appendingPathComponent("version.plist"))
        }
        try write("27A1")
        XCTAssertNil(PhoneDeveloperImage.local(in: folder), "without its manifest")
        try Data().write(to: restore.appendingPathComponent("BuildManifest.plist"))
        XCTAssertEqual(PhoneDeveloperImage.local(in: folder)?.lastPathComponent, "Restore")
        try write("26C5")
        XCTAssertNil(PhoneDeveloperImage.local(in: folder))
    }
}
