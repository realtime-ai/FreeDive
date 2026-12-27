import Testing
import LiveHarness

private let image = ObservationEvidence(hasImage: true, hasControls: false, inputAvailable: true)
private let controls = ObservationEvidence(hasImage: true, hasControls: true, inputAvailable: true)
private let native = DeviceProfile(input: .native)
private let acting = TaskPolicy(mode: .act)

@Test func policyCannotElevateDeviceOrUserPermission() {
    #expect(acting.resolve(profile: .init(input: .none), evidence: controls) == .guide)
    #expect(TaskPolicy(mode: .guide).resolve(profile: native, evidence: controls) == .guide)
    #expect(acting.resolve(profile: native, evidence: .init(hasImage: true, hasControls: true, inputAvailable: false)) == .guide)
    #expect(acting.resolve(profile: native, evidence: .init(hasImage: false, hasControls: false, inputAvailable: true)) == .paused)
}

@Test func currentObservationDeterminesChaining() {
    #expect(acting.resolve(profile: native, evidence: controls).allowsChaining)
    #expect(acting.resolve(profile: native, evidence: image) == .visual)
    #expect(!acting.resolve(profile: .init(input: .external), evidence: controls).allowsChaining)
}

@MainActor private final class Recorder: DeviceActionExecuting {
    var events: [Int] = []
    func perform(_ action: AgentAction, in context: Int, validate: () throws -> Void) async throws {
        try validate()
        events.append(context)
    }
    func emergencyReleaseAllHeldInputs() {}
}

@MainActor @Test func dispatchRejectsUnavailableStaleAndChainedActions() async throws {
    let device = Recorder()
    let action = AgentAction.click(elementId: nil, x: 20, y: 30, label: "test")
    for state in [StepCapabilities.paused, .guide] {
        do {
            try await state.dispatch(action, to: device, context: 1, chained: false) {}
            Issue.record("Read-only mode dispatched input")
        } catch DispatchRejection.inputUnavailable {}
    }
    do {
        try await StepCapabilities.visual.dispatch(action, to: device, context: 2, chained: true) {}
        Issue.record("Visual-only mode dispatched a second action")
    } catch DispatchRejection.freshObservationRequired {}
    do {
        try await StepCapabilities.controls.dispatch(action, to: device, context: 3, chained: false) {
            throw DispatchRejection.freshObservationRequired
        }
        Issue.record("Stale target executed")
    } catch DispatchRejection.freshObservationRequired {}
    try await StepCapabilities.visual.dispatch(action, to: device, context: 4, chained: false) {}
    #expect(device.events == [4])
}

@Test func visualProgressDoesNotNeedControlTree() {
    var watchdog = ProgressWatchdog(config: .init(frozenAXThreshold: 3))
    for i in 1...12 {
        let result = watchdog.evaluate(.init(screenHash: UInt64(i), controlFingerprint: nil,
                                              actionKey: "a-\(i)", actionSummary: "draw"))
        #expect(result == .healthy)
    }
    #expect(watchdog.frozenAXStreak == 0)
}

@Test func missingControlsDoNotHideStalledImage() {
    var watchdog = ProgressWatchdog(config: .init(noProgressThreshold: 3))
    var switched = false
    for i in 1...5 {
        let result = watchdog.evaluate(.init(screenHash: 4, controlFingerprint: nil,
                                              actionKey: "a-\(i)", actionSummary: "no change"))
        if case .switchStrategy = result { switched = true }
    }
    #expect(switched)
}

@Test func changedGoalRejectsOldCompletion() {
    var session = MultiTurnSession()
    let previous = session.beginTurn(goal: "old", mode: .act, wasWorking: false)
    let current = session.beginTurn(goal: "new", mode: .guide, wasWorking: true)
    let accepted = session.finishTurn(generation: previous.generation, status: .completed,
                                      outcome: "late result", executedActions: [])
    #expect(!accepted)
    #expect(session.currentTurn?.generation == current.generation)
    #expect(session.currentTurn?.status == .running)
}

@Test func visualRecoveryNeedsDistinctActionsAndFreshFrames() {
    var dog = ProgressWatchdog(config: .init(noProgressThreshold: 2, postSwitchGraceSteps: 4))
    func observe(_ hash: UInt64, _ key: String) {
        _ = dog.evaluate(.init(screenHash: hash, controlFingerprint: nil, actionKey: key, actionSummary: key))
    }
    for _ in 1...3 { observe(1, "click") }
    #expect(dog.strategySwitchCount == 1)
    observe(2, "click")
    observe(3, "click")
    #expect(dog.strategySwitchCount == 1)
    observe(4, "open")
    #expect(dog.strategySwitchCount == 1)
    observe(5, "select")
    #expect(dog.strategySwitchCount == 0)
}
