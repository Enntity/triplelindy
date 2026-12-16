// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon
import CoreGraphics
import Foundation
import os

/// Micro-optimized physical human-input monitor (`OSAllocatedUnfairLock` in the `CGEventTap`
/// hot path) distinguishing real human mouse moves/clicks and `Escape` from TripleLindy's own
/// `TripleLindySyntheticEventTag` events for instant takeover.
public final class TakeoverMonitor: @unchecked Sendable {
    private struct ThreadBox: @unchecked Sendable {
        let value: Thread
    }

    private struct State {
        var eventTap: CFMachPort?
        var runLoopSource: CFRunLoopSource?
        var tapThread: ThreadBox?
        var tapRunLoop: CFRunLoop?
        var anchorPoint: CGPoint?
        var graceUntil: Date = .distantPast
        var onTakeover: (@Sendable (String) -> Void)?
        var active = false
    }

    private let thresholdSq: Double
    private let startupGraceSeconds: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(thresholdPx: Double = 180.0, startupGraceSeconds: TimeInterval = 0.70) {
        let clamped = max(24.0, thresholdPx)
        self.thresholdSq = clamped * clamped
        self.startupGraceSeconds = max(0.0, startupGraceSeconds)
    }

    deinit {
        stop()
    }

    public func start(onTakeover: @escaping @Sendable (String) -> Void) {
        stop()
        let curLoc = CGEvent(source: nil)?.location
        let grace = Date().addingTimeInterval(startupGraceSeconds)
        state.withLock { s in
            s.onTakeover = onTakeover
            s.anchorPoint = curLoc
            s.graceUntil = grace
            s.active = true
        }

        let thread = Thread { [weak self] in
            self?.runEventTapLoop()
        }
        thread.name = "triplelindy.takeover"
        thread.qualityOfService = .userInteractive
        let tBox = ThreadBox(value: thread)
        state.withLock { $0.tapThread = tBox }
        thread.start()
    }

    /// Resets the physical mouse anchor after TripleLindy intentionally moves the cursor.
    public func resetMouseAnchor() {
        let loc = CGEvent(source: nil)?.location
        state.withLock { $0.anchorPoint = loc }
    }

    public func stop() {
        let (rl, tap, src) = state.withLock { s -> (CFRunLoop?, CFMachPort?, CFRunLoopSource?) in
            s.active = false
            s.onTakeover = nil
            let out = (s.tapRunLoop, s.eventTap, s.runLoopSource)
            s.tapRunLoop = nil
            s.eventTap = nil
            s.runLoopSource = nil
            s.tapThread = nil
            return out
        }

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl, let src {
            CFRunLoopRemoveSource(rl, src, .commonModes)
            CFRunLoopStop(rl)
        }
    }

    private func runEventTapLoop() {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<TakeoverMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handleEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let rl = CFRunLoopGetCurrent()
        let stillActive = state.withLock { s -> Bool in
            guard s.active else { return false }
            s.eventTap = tap
            s.runLoopSource = source
            s.tapRunLoop = rl
            return true
        }
        guard stillActive else { return }

        if let source {
            CFRunLoopAddSource(rl, source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = state.withLock { $0.eventTap }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }

        // Ignore TripleLindy's own synthetic mouse/keyboard events in <100 ns!
        if event.getIntegerValueField(.eventSourceUserData) == TripleLindySyntheticEventTag {
            if type == .mouseMoved || type == .leftMouseDown || type == .rightMouseDown {
                let loc = event.location
                state.withLock { $0.anchorPoint = loc }
            }
            return
        }

        if type == .keyDown {
            if CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)) == CGKeyCode(kVK_Escape) {
                trigger("Escape key pressed")
            }
            return
        }

        // Ignore mouse release / micro-bumps during the brief grace window right after the user
        // clicks Submit or speaks, and keep re-anchoring so intentional grabs afterward still trigger.
        let now = Date()
        let inGrace = state.withLock { s -> Bool in
            if now < s.graceUntil {
                s.anchorPoint = event.location
                return true
            }
            return false
        }
        if inGrace {
            return
        }

        if type == .leftMouseDown || type == .rightMouseDown {
            trigger("Mouse clicked by user")
            return
        }

        if type == .mouseMoved {
            let loc = event.location
            let exceeded = state.withLock { s -> Bool in
                guard let anchor = s.anchorPoint else {
                    s.anchorPoint = loc
                    return false
                }
                let dx = loc.x - anchor.x
                let dy = loc.y - anchor.y
                return (dx * dx + dy * dy) >= thresholdSq
            }
            if exceeded {
                trigger("Mouse moved by user")
            }
        }
    }

    private func trigger(_ reason: String) {
        let callback = state.withLock { s -> (@Sendable (String) -> Void)? in
            guard s.active else { return nil }
            s.active = false
            let cb = s.onTakeover
            s.onTakeover = nil
            return cb
        }
        callback?(reason)
    }
}
