import Testing
import LiveHarness
import OhMyDiveCore

// Test-only bridge. Never connect to BLE or inject input into an actual device.
@MainActor private final class DemoDevice: DeviceActionExecuting {
    let hardware = MockHardwareActuator(simulatedLatencyMs: 1)
    var stopped = false

    func perform(_ action: AgentAction, in mode: OperatingMode, validate: () throws -> Void) async throws {
        guard !stopped, mode == .demo,
              case let .click(nil, x?, y?, label) = action,
              (0...1000).contains(x), (0...1000).contains(y) else {
            throw DispatchRejection.inputUnavailable
        }
        try validate()
        _ = try await hardware.execute(.tap(xNorm: Double(x) / 1000, yNorm: Double(y) / 1000, label: label))
    }

    func emergencyReleaseAllHeldInputs() { stopped = true }
}

@MainActor @Test func mobileGuideAndDemoCannotShareInputAuthority() async throws {
    let device = DemoDevice()
    let policy = TaskPolicy(mode: .act)
    let image = ObservationEvidence(hasImage: true, hasControls: false, inputAvailable: true)
    let click = AgentAction.click(elementId: nil, x: 250, y: 750, label: "demo")
    for mode in [OperatingMode.copilot, .demo] {
        let profile = DeviceProfile(input: mode.supportsAutomatedInput ? .external : .none)
        let capabilities = policy.resolve(profile: profile, evidence: image)
        #expect(capabilities == (mode == .copilot ? .guide : .visual))
        do {
            try await capabilities.dispatch(click, to: device, context: mode, chained: false) {}
            #expect(mode == .demo)
        } catch DispatchRejection.inputUnavailable {
            #expect(mode == .copilot)
        }
    }
    let receipts = await device.hardware.recordedReceipts()
    #expect(receipts.map(\.action) == [.tap(xNorm: 0.25, yNorm: 0.75, label: "demo")])
    device.emergencyReleaseAllHeldInputs()
    do {
        try await StepCapabilities.visual.dispatch(click, to: device, context: .demo, chained: false) {}
        Issue.record("A stopped device accepted input")
    } catch DispatchRejection.inputUnavailable {}
    let finalCount = await device.hardware.recordedReceipts().count
    #expect(finalCount == 1)
}
