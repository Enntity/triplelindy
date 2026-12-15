// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Monitors physical human input (`mouseMoved`, mouse click, or `Escape` key) while ignoring
/// synthetic events tagged with `TripleLindySyntheticEventTag`, giving instant Skydive-style
/// human takeover at any millisecond.
public final class TakeoverMonitor: @unchecked Sendable {
    private let thresholdPx: Double
    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var anchorPoint: CGPoint?
    private var onTakeover: (@Sendable (String) -> Void)?
    private var active = false

    public init(thresholdPx: Double = 42.0) {
        self.thresholdPx = max(12.0, thresholdPx)
    }

    deinit {
        stop()
    }

    public func start(onTakeover: @escaping @Sendable (String) -> Void) {
        stop()
        lock.lock()
        self.onTakeover = onTakeover
        self.anchorPoint = CGEvent(source: nil)?.location
        self.active = true
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.runEventTapLoop()
        }
        thread.name = "triplelindy.takeover"
        lock.lock()
        self.tapThread = thread
        lock.unlock()
        thread.start()
    }

    /// Resets the physical mouse anchor after TripleLindy intentionally moves the cursor.
    public func resetMouseAnchor() {
        lock.lock()
        anchorPoint = CGEvent(source: nil)?.location
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        active = false
        onTakeover = nil
        let rl = tapRunLoop
        let tap = eventTap
        let src = runLoopSource
        tapRunLoop = nil
        eventTap = nil
        runLoopSource = nil
        tapThread = nil
        lock.unlock()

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
        lock.lock()
        guard active else {
            lock.unlock()
            return
        }
        eventTap = tap
        runLoopSource = source
        tapRunLoop = rl
        lock.unlock()

        if let source {
            CFRunLoopAddSource(rl, source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }

        // Ignore TripleLindy's own synthetic mouse/keyboard actions!
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if tag == TripleLindySyntheticEventTag {
            if type == .mouseMoved || type == .leftMouseDown || type == .rightMouseDown {
                lock.lock()
                anchorPoint = event.location
                lock.unlock()
            }
            return
        }

        if type == .keyDown {
            let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
            if code == CGKeyCode(kVK_Escape) {
                trigger("Escape key pressed")
            }
            return
        }

        if type == .leftMouseDown || type == .rightMouseDown {
            trigger("Mouse clicked by user")
            return
        }

        if type == .mouseMoved {
            let loc = event.location
            lock.lock()
            if anchorPoint == nil {
                anchorPoint = loc
                lock.unlock()
                return
            }
            let anchor = anchorPoint!
            lock.unlock()
            let dist = hypot(loc.x - anchor.x, loc.y - anchor.y)
            if dist >= thresholdPx {
                trigger("Mouse moved by user")
            }
        }
    }

    private func trigger(_ reason: String) {
        lock.lock()
        guard active else {
            lock.unlock()
            return
        }
        active = false
        let callback = onTakeover
        onTakeover = nil
        lock.unlock()
        callback?(reason)
    }
}
