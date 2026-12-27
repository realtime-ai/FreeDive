import Foundation
import Testing
@testable import DiveCore

struct PhoneProtocolTests {
    private func json(_ line: Data) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: line) as? NSDictionary)
    }

    private func assertWrites(_ command: PhoneCommand, _ line: String, at place: SourceLocation = #_sourceLocation) throws {
        let actual = try json(command.encoded())
        let expected = try json(Data(line.utf8))
        #expect(actual == expected, sourceLocation: place)
        #expect(command.encoded().last == 0x0A, sourceLocation: place)
    }

    /// `PhoneHelper/src/protocol.rs` reads the same lines in its tests.
    @Test func testCommandsHaveTheDocumentedForm() throws {
        try assertWrites(.connect(id: "u", session: 3), #"{"type":"connect","id":"u","session":3}"#)
        try assertWrites(.touch(PhoneTouch(phase: .down, x: 0.5, y: 0.25)), #"{"type":"touch","phase":"down","x":0.5,"y":0.25}"#)
        try assertWrites(.button(.appSwitcher), #"{"type":"button","button":"app_switcher"}"#)
        try assertWrites(.agent(seq: 7, grant: 2, input: .swipe(fromX: 0.5, fromY: 0.7, toX: 0.5, toY: 0.3, ms: 300)),
                         #"{"type":"agent","seq":7,"grant":2,"action":{"kind":"swipe","from":[0.5,0.7],"to":[0.5,0.3],"ms":300}}"#)
        try assertWrites(.agent(seq: 8, grant: 2, input: .key(usage: 40, times: 1)),
                         #"{"type":"agent","seq":8,"grant":2,"action":{"kind":"key","usage":40,"times":1}}"#)
        try assertWrites(.agent(seq: 9, grant: 2, input: .openApp(name: "微信")),
                         #"{"type":"agent","seq":9,"grant":2,"action":{"kind":"open_app","name":"微信"}}"#)
        try assertWrites(.installImage(id: "u", directory: "/a b", replace: true),
                         #"{"type":"install_image","id":"u","dir":"/a b","replace":true}"#)
    }

    @Test func testATextWithNewLinesStaysOneLine() {
        #expect(PhoneCommand.text("一\n二").encoded().filter { $0 == 0x0A }.count == 1)
    }

    @Test func testEventsHaveTheDocumentedForm() {
        func read(_ line: String) -> PhoneEvent? { PhoneEvent(line: Data(line.utf8)) }
        #expect(read(#"{"type":"control","session":3,"state":"unavailable","reason":"developer_mode_off","detail":"off"}"#) == .control(session: 3, state: .unavailable(.developerModeOff), detail: "off"))
        #expect(read(#"{"type":"control","session":3,"state":"ready"}"#) == .control(session: 3, state: .ready, detail: nil))
        #expect(read(#"{"type":"agent_result","seq":7,"ok":false,"error":"revoked"}"#) == .agentResult(seq: 7, error: .revoked, detail: nil))
        #expect(read(#"{"type":"agent_result","seq":7,"ok":true}"#) == .agentResult(seq: 7, error: nil, detail: nil))
        #expect(read(#"{"type":"setup","step":"pair","ok":false,"trust":"denied"}"#) == .setup(.pair, ok: false, error: .other))
        #expect(read(#"{"type":"control","session":1,"state":"unavailable","reason":"brand_new"}"#) == .control(session: 1, state: .unavailable(.error), detail: nil))
        #expect(read(#"{"type":"something"}"#) == .unknown("something"))
        #expect(read("not json") == nil)
        #expect(read(#"{"type":"granted"}"#) == nil)
    }

    @Test func testDevices() {
        let line = #"{"type":"devices","devices":[{"id":"u","platform":"ios","name":"手机","model":"iPhone 14","product_type":"iPhone14,7","os_version":"26.1","support":"supported","trust":"untrusted"}]}"#
        #expect(PhoneEvent(line: Data(line.utf8)) == .devices([PhoneDevice(id: "u", name: "手机", model: "iPhone 14", osVersion: "26.1", trust: .untrusted)]))
    }

    @Test func testLinesMayArriveInPieces() {
        var splitter = PhoneLineSplitter()
        #expect(splitter.append(Data("ab".utf8)) == [])
        #expect(splitter.append(Data("c\n\nde\nf".utf8)) == [Data("abc".utf8), Data("de".utf8)])
        #expect(splitter.append(Data("\n".utf8)) == [Data("f".utf8)])
    }
}
