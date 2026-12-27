import XCTest
@testable import DiveCore

final class PhoneProtocolTests: XCTestCase {
    private func json(_ line: Data) throws -> NSDictionary {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? NSDictionary)
    }

    private func assertWrites(_ command: PhoneCommand, _ line: String, at place: UInt = #line) throws {
        XCTAssertEqual(try json(command.encoded()), try json(Data(line.utf8)), line: place)
        XCTAssertEqual(command.encoded().last, 0x0A, line: place)
    }

    /// `PhoneHelper/src/protocol.rs` reads the same lines in its tests.
    func testCommandsHaveTheDocumentedForm() throws {
        try assertWrites(.connect(id: "u", session: 3), #"{"type":"connect","id":"u","session":3}"#)
        try assertWrites(.touch(PhoneTouch(phase: .down, x: 0.5, y: 0.25)), #"{"type":"touch","phase":"down","x":0.5,"y":0.25}"#)
        try assertWrites(.button(.appSwitcher), #"{"type":"button","button":"app_switcher"}"#)
        try assertWrites(.agent(seq: 7, grant: 2, input: .swipe(fromX: 0.5, fromY: 0.7, toX: 0.5, toY: 0.3, ms: 300)),
                         #"{"type":"agent","seq":7,"grant":2,"action":{"kind":"swipe","from":[0.5,0.7],"to":[0.5,0.3],"ms":300}}"#)
        try assertWrites(.agent(seq: 8, grant: 2, input: .key(usage: 40, times: 1)),
                         #"{"type":"agent","seq":8,"grant":2,"action":{"kind":"key","usage":40,"times":1}}"#)
        try assertWrites(.installImage(id: "u", directory: "/a b", replace: true),
                         #"{"type":"install_image","id":"u","dir":"/a b","replace":true}"#)
    }

    func testATextWithNewLinesStaysOneLine() {
        XCTAssertEqual(PhoneCommand.text("一\n二").encoded().filter { $0 == 0x0A }.count, 1)
    }

    func testEventsHaveTheDocumentedForm() {
        func read(_ line: String) -> PhoneEvent? { PhoneEvent(line: Data(line.utf8)) }
        XCTAssertEqual(read(#"{"type":"control","session":3,"state":"unavailable","reason":"developer_mode_off","detail":"off"}"#),
                       .control(session: 3, state: .unavailable(.developerModeOff), detail: "off"))
        XCTAssertEqual(read(#"{"type":"control","session":3,"state":"ready"}"#), .control(session: 3, state: .ready, detail: nil))
        XCTAssertEqual(read(#"{"type":"agent_result","seq":7,"ok":false,"error":"revoked"}"#),
                       .agentResult(seq: 7, error: .revoked, detail: nil))
        XCTAssertEqual(read(#"{"type":"agent_result","seq":7,"ok":true}"#), .agentResult(seq: 7, error: nil, detail: nil))
        XCTAssertEqual(read(#"{"type":"setup","step":"pair","ok":false,"trust":"denied"}"#), .setup(.pair, ok: false, error: .other))
        XCTAssertEqual(read(#"{"type":"control","session":1,"state":"unavailable","reason":"brand_new"}"#),
                       .control(session: 1, state: .unavailable(.error), detail: nil))
        XCTAssertEqual(read(#"{"type":"something"}"#), .unknown("something"))
        XCTAssertNil(read("not json"))
        XCTAssertNil(read(#"{"type":"granted"}"#))
    }

    func testDevices() {
        let line = #"{"type":"devices","devices":[{"id":"u","platform":"ios","name":"手机","model":"iPhone 14","product_type":"iPhone14,7","os_version":"26.1","support":"supported","trust":"untrusted"}]}"#
        XCTAssertEqual(PhoneEvent(line: Data(line.utf8)),
                       .devices([PhoneDevice(id: "u", name: "手机", model: "iPhone 14", osVersion: "26.1", trust: .untrusted)]))
    }

    func testLinesMayArriveInPieces() {
        var splitter = PhoneLineSplitter()
        XCTAssertEqual(splitter.append(Data("ab".utf8)), [])
        XCTAssertEqual(splitter.append(Data("c\n\nde\nf".utf8)), [Data("abc".utf8), Data("de".utf8)])
        XCTAssertEqual(splitter.append(Data("\n".utf8)), [Data("f".utf8)])
    }
}
