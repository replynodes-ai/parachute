import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ParachuteProtocol

/// Turns validated phone input into macOS events. Needs the Accessibility permission.
///
/// Every event we post carries `marker` in its source user data, so Away mode can tell
/// our injected input apart from someone physically using the Mac.
final class InputInjector {
    static let marker: Int64 = 0x5041_5241_4348 // "PARACH"

    private let source: CGEventSource?
    private var buttonDown: ControlMessage.Pointer.Button?
    private var lastDown: (time: TimeInterval, point: CGPoint, count: Int64)?

    init() {
        source = CGEventSource(stateID: .hidSystemState)
        source?.userData = Self.marker
    }

    var isAllowed: Bool { AXIsProcessTrusted() }

    func handle(_ message: ControlMessage) {
        guard isAllowed, !ScreenLock.isLocked else { return }
        switch message {
        case .pointer(let p): pointer(p)
        case .scroll(let s): scroll(s)
        case .key(let k): key(k)
        case .text(let t): typeText(t.string)
        default: break
        }
    }

    /// Releases a held button, e.g. when the phone disconnects mid-drag.
    func releaseAll() {
        guard let button = buttonDown else { return }
        let location = CGEvent(source: nil)?.location ?? .zero
        post(mouseType(button, phase: .up), at: location, button: button, clickState: 1)
        buttonDown = nil
    }

    // MARK: - Pointer

    private func pointer(_ p: ControlMessage.Pointer) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let x = min(max(p.x, 0), 1)
        let y = min(max(p.y, 0), 1)
        let point = CGPoint(x: bounds.minX + x * (bounds.width - 1), y: bounds.minY + y * (bounds.height - 1))

        switch p.phase {
        case .move:
            if let held = buttonDown {
                post(held == .left ? .leftMouseDragged : .rightMouseDragged, at: point, button: held, clickState: lastDown?.count ?? 1)
            } else {
                post(.mouseMoved, at: point, button: .left, clickState: 0)
            }
        case .down:
            if let held = buttonDown { // never leave a stuck button
                post(mouseType(held, phase: .up), at: point, button: held, clickState: 1)
            }
            let now = ProcessInfo.processInfo.systemUptime
            var count: Int64 = 1
            if let last = lastDown,
               now - last.time < NSEvent.doubleClickInterval,
               hypot(point.x - last.point.x, point.y - last.point.y) < 8 {
                count = min(last.count + 1, 3)
            }
            lastDown = (now, point, count)
            buttonDown = p.button
            post(mouseType(p.button, phase: .down), at: point, button: p.button, clickState: count)
        case .up:
            let button = buttonDown ?? p.button
            buttonDown = nil
            post(mouseType(button, phase: .up), at: point, button: button, clickState: lastDown?.count ?? 1)
        }
    }

    private func mouseType(_ button: ControlMessage.Pointer.Button, phase: ControlMessage.Pointer.Phase) -> CGEventType {
        switch (button, phase) {
        case (.left, .down): return .leftMouseDown
        case (.left, _): return .leftMouseUp
        case (.right, .down): return .rightMouseDown
        case (.right, _): return .rightMouseUp
        }
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: ControlMessage.Pointer.Button, clickState: Int64) {
        let cgButton: CGMouseButton = button == .left ? .left : .right
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: cgButton) else { return }
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Scroll and keys

    private func scroll(_ s: ControlMessage.Scroll) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
            wheel1: Int32(s.dy.rounded()), wheel2: Int32(s.dx.rounded()), wheel3: 0
        ) else { return }
        event.post(tap: .cghidEventTap)
    }

    private func key(_ k: ControlMessage.Key) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(k.code), keyDown: k.down) else { return }
        var flags = CGEventFlags()
        if k.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if k.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if k.modifiers.contains(.control) { flags.insert(.maskControl) }
        if k.modifiers.contains(.shift) { flags.insert(.maskShift) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    /// Types text as Unicode, independent of the Mac's keyboard layout or input method,
    /// so Vietnamese, emoji and any other script arrive exactly as typed on the phone.
    /// macOS accepts at most 20 UTF-16 units per event; chunks never split a character.
    private func typeText(_ text: String) {
        var chunk: [UniChar] = []
        func flush() {
            guard !chunk.isEmpty else { return }
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.post(tap: .cghidEventTap)
            }
            chunk.removeAll(keepingCapacity: true)
        }
        for character in text {
            let units = Array(String(character).utf16)
            if chunk.count + units.count > 20 { flush() }
            chunk.append(contentsOf: units.prefix(20))
        }
        flush()
    }
}

enum ScreenLock {
    /// True while the login window / lock screen is up. We never inject input then.
    static var isLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
