// Adapted from agent-mobile (https://github.com/francize/agent-mobile), MIT License,
// Copyright (c) 2026 agent-mobile contributors. See THIRD_PARTY_NOTICES.md.

import Foundation

/// Decides when `PhoneCapture` starts, stops and restarts. No AVFoundation and no clock, so every path is testable.
public struct PhoneCaptureMachine: Equatable {
    static let discoveryTimeout: TimeInterval = 10
    /// launchd starts the capture service of macOS at most once in 10 s, and it quits with its last user. Opened again
    /// too early, it does not answer, and asking on only prolongs that. After a rest it answers at once.
    static let serviceRest: TimeInterval = 11
    /// The service connects to a phone once, when it is plugged in. A phone that was locked or not paired at that moment
    /// stays unknown to it. Without users it quits, and the next one starts over.
    static let serviceRestart: TimeInterval = 1
    static let firstFrameTimeout: TimeInterval = 10
    static let reconnectWindow: TimeInterval = 15
    /// Starting a capture makes the phone leave USB for a moment. A longer gap is a disconnect. After a shorter one
    /// the session gets as long again to deliver, because a restart would make the phone leave once more.
    static let startGap: TimeInterval = 2
    /// Unplugging can surface as a session error just before the device disappears.
    static let errorGrace: TimeInterval = 1

    public enum Input: Equatable, Sendable {
        case start
        case stop
        /// nil = granted.
        case permission(PhoneCaptureFailure?)
        /// `discover` got no answer from macOS.
        case serviceSilent
        /// Whether the wanted phone is currently listed.
        case present(Bool)
        case frame(width: Int, height: Int)
        case sessionError(String)
        /// Send at `nextDeadline`.
        case tick
    }

    public enum Effect: Equatable {
        case requestPermission
        case discover
        /// Takes the request of `discover` back, or the next one would do nothing.
        case withdraw
        /// Replaces a running session.
        case startSession
        case stopSession
        case stopDiscovery
        case report(PhoneCaptureState)
    }

    private struct Gap: Equatable {
        /// When the phone left, or came back.
        var since: TimeInterval
        var over = false
    }

    private enum Phase: Equatable {
        case idle
        case authorizing
        case discovering(until: TimeInterval, restarted: Bool, serviceRested: Bool)
        case resting(until: TimeInterval, restarted: Bool, serviceRested: Bool)
        case starting(until: TimeInterval, gap: Gap?, restarted: Bool, serviceRested: Bool)
        case live(width: Int, height: Int)
        case faulted(message: String, until: TimeInterval, restarted: Bool, serviceRested: Bool)
        case reconnecting(until: TimeInterval)
        case failed
    }

    private var phase = Phase.idle

    public init() {}

    public var nextDeadline: TimeInterval? {
        switch phase {
        case .idle, .authorizing, .live, .failed: return nil
        case .discovering(let until, _, _), .resting(let until, _, _), .faulted(_, let until, _, _), .reconnecting(let until):
            return until
        case .starting(let until, let gap, _, _): return min(until, gap.map { $0.since + Self.startGap } ?? until)
        }
    }

    public mutating func handle(_ input: Input, now: TimeInterval) -> [Effect] {
        switch input {
        case .start: return start()
        case .stop: return stop()
        case .permission(let failure): return permission(failure, now)
        case .serviceSilent: return serviceSilent(now)
        case .present(true): return appeared(now)
        case .present(false): return disappeared(now)
        case .frame(let width, let height): return frame(width, height)
        case .sessionError(let message): return sessionError(message, now)
        case .tick: return tick(now)
        }
    }

    private mutating func start() -> [Effect] {
        let teardown = teardown
        phase = .authorizing
        return teardown + [.report(.waitingForDevice), .requestPermission]
    }

    private mutating func stop() -> [Effect] {
        guard phase != .idle else { return [] }
        let teardown = teardown
        phase = .idle
        return teardown + [.report(.idle)]
    }

    private mutating func fail(_ failure: PhoneCaptureFailure) -> [Effect] {
        let teardown = teardown
        phase = .failed
        return teardown + [.report(.failed(failure))]
    }

    /// Always withdraws screen-capture opt-in whenever tearing down an active discovery/session so macOS's
    /// `iOSScreenCaptureAssistant` cleanly exits instead of staying wedged on stale `'!dev'` handles.
    private var teardown: [Effect] {
        switch phase {
        case .idle, .failed:
            return []
        case .authorizing, .resting:
            return [.stopSession, .stopDiscovery]
        case .discovering, .starting, .live, .faulted, .reconnecting:
            return [.stopSession, .stopDiscovery, .withdraw]
        }
    }

    private mutating func permission(_ failure: PhoneCaptureFailure?, _ now: TimeInterval) -> [Effect] {
        guard phase == .authorizing else { return [] }
        if let failure { return fail(failure) }
        phase = .discovering(until: now + Self.discoveryTimeout, restarted: false, serviceRested: false)
        return [.discover]
    }

    private mutating func serviceSilent(_ now: TimeInterval) -> [Effect] {
        guard case .discovering(_, let restarted, let serviceRested) = phase else { return [] }
        if serviceRested { return notFound() }
        let teardown = teardown
        phase = .resting(until: now + Self.serviceRest, restarted: restarted, serviceRested: true)
        return teardown
    }

    private mutating func nothingFound(restarted: Bool, serviceRested: Bool, _ now: TimeInterval) -> [Effect] {
        if restarted { return notFound() }
        let teardown = teardown
        phase = .resting(until: now + Self.serviceRestart, restarted: true, serviceRested: serviceRested)
        return teardown
    }

    /// Withdraws via `teardown`, so that the next `start` gets a fresh `iOSScreenCaptureAssistant`.
    private mutating func notFound() -> [Effect] {
        fail(.deviceNotFound)
    }

    private mutating func resetServiceAndRetry(serviceRested: Bool, _ now: TimeInterval) -> [Effect] {
        let teardown = teardown
        phase = .resting(until: now + Self.serviceRestart, restarted: true, serviceRested: serviceRested)
        return teardown
    }

    private mutating func discoverAgain(restarted: Bool, serviceRested: Bool, _ now: TimeInterval) -> [Effect] {
        phase = .discovering(until: now + Self.discoveryTimeout, restarted: restarted, serviceRested: serviceRested)
        return [.discover]
    }

    private mutating func appeared(_ now: TimeInterval) -> [Effect] {
        switch phase {
        case .discovering(_, let restarted, let serviceRested):
            phase = .starting(until: now + Self.firstFrameTimeout, gap: nil, restarted: restarted, serviceRested: serviceRested)
            return [.report(.starting), .startSession]
        case .starting(let until, .some(let gap), let restarted, let serviceRested) where !gap.over:
            phase = .starting(until: until, gap: Gap(since: now, over: true), restarted: restarted, serviceRested: serviceRested)
            return []
        case .reconnecting:
            phase = .starting(until: now + Self.firstFrameTimeout, gap: nil, restarted: false, serviceRested: false)
            return [.startSession]
        default:
            return []
        }
    }

    private mutating func disappeared(_ now: TimeInterval) -> [Effect] {
        switch phase {
        case .starting(let until, let gap, let restarted, let serviceRested) where gap?.over ?? true:
            phase = .starting(until: until, gap: Gap(since: now), restarted: restarted, serviceRested: serviceRested)
            return []
        case .live, .faulted:
            return reconnect(since: now)
        default:
            return []
        }
    }

    private mutating func reconnect(since lostAt: TimeInterval) -> [Effect] {
        phase = .reconnecting(until: lostAt + Self.reconnectWindow)
        return [.stopSession, .report(.reconnecting)]
    }

    /// The session did not survive the gap. The deadline stays, so this cannot go on forever.
    private mutating func restart(until: TimeInterval, restarted: Bool, serviceRested: Bool) -> [Effect] {
        phase = .starting(until: until, gap: nil, restarted: restarted, serviceRested: serviceRested)
        return [.startSession]
    }

    private mutating func frame(_ width: Int, _ height: Int) -> [Effect] {
        switch phase {
        case .starting, .live:
            let next = Phase.live(width: width, height: height)
            guard phase != next else { return [] }
            phase = next
            return [.report(.live(width: width, height: height))]
        default:
            return []
        }
    }

    private mutating func sessionError(_ message: String, _ now: TimeInterval) -> [Effect] {
        switch phase {
        case .starting(_, .some(let gap), _, _) where !gap.over:
            return reconnect(since: gap.since)
        case .starting(let until, .some, let restarted, let serviceRested):
            return restart(until: until, restarted: restarted, serviceRested: serviceRested)
        case .starting(_, nil, let restarted, let serviceRested):
            phase = .faulted(message: message, until: now + Self.errorGrace, restarted: restarted, serviceRested: serviceRested)
            return []
        case .live:
            phase = .faulted(message: message, until: now + Self.errorGrace, restarted: false, serviceRested: false)
            return []
        default:
            return []
        }
    }

    private mutating func tick(_ now: TimeInterval) -> [Effect] {
        guard let deadline = nextDeadline, now >= deadline else { return [] }
        switch phase {
        case .discovering(_, let restarted, let serviceRested):
            return nothingFound(restarted: restarted, serviceRested: serviceRested, now)
        case .reconnecting:
            return notFound()
        case .resting(_, let restarted, let serviceRested):
            return discoverAgain(restarted: restarted, serviceRested: serviceRested, now)
        case .faulted(let message, _, let restarted, let serviceRested):
            if !restarted { return resetServiceAndRetry(serviceRested: serviceRested, now) }
            return fail(.session(message))
        case .starting(_, .some(let gap), _, _) where !gap.over:
            return reconnect(since: gap.since)
        case .starting(let until, .some, let restarted, let serviceRested) where now < until:
            return restart(until: until, restarted: restarted, serviceRested: serviceRested)
        case .starting(_, _, let restarted, let serviceRested):
            if !restarted { return resetServiceAndRetry(serviceRested: serviceRested, now) }
            return fail(.session("no picture within \(Int(Self.firstFrameTimeout)) s"))
        case .idle, .authorizing, .live, .failed:
            return []
        }
    }
}

public enum PhoneCaptureFailure: Equatable, Sendable {
    case cameraDenied
    case cameraRestricted
    /// Not found within 10 s, twice, or gone for more than 15 s.
    case deviceNotFound
    /// AVFoundation refused or broke. The text is diagnostic, not for the person.
    case session(String)
}

public enum PhoneCaptureState: Equatable, Sendable {
    case idle
    /// Also covers the time the Camera permission prompt is on screen.
    case waitingForDevice
    case starting
    /// Reported again when the phone rotates.
    case live(width: Int, height: Int)
    /// The phone went away. Stays until the picture is back or a failure is reported.
    case reconnecting
    case failed(PhoneCaptureFailure)
}
