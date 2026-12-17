import AppKit
import Foundation
import IOKit.pwr_mgt

/// Away mode keeps the Mac usable from outside without leaving its screen on show:
///
/// - Holds a display-sleep power assertion, so the Mac doesn't idle into the lock
///   screen (a locked Mac can't be controlled remotely, by design).
/// - Covers every display with a black "In use remotely" curtain. Our own windows are
///   excluded from our capture, so the phone still sees the real desktop.
/// - Any physical input at the Mac (not ours) turns Away mode off, ends remote
///   sessions and sleeps the display, so the person at the Mac has to unlock it.
///
/// Main thread only.
public final class AwayMode {
    public private(set) var isOn = false
    /// Called on the main thread when someone uses the Mac's own keyboard or mouse.
    public var onPhysicalInput: (() -> Void)?

    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var curtains: [NSWindow] = []
    private var monitor: Any?
    private var accumulatedMouseMove: CGFloat = 0

    public init() {}

    public func setOn(_ on: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard on != isOn else { return }
        isOn = on
        if on {
            takeAssertion()
            showCurtains()
            startMonitoring()
        } else {
            stopMonitoring()
            hideCurtains()
            releaseAssertion()
        }
    }

    // MARK: - Power assertion

    private func takeAssertion() {
        guard !hasAssertion else { return }
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Parachute Away mode keeps this Mac reachable" as CFString,
            &assertionID
        )
        hasAssertion = result == kIOReturnSuccess
    }

    private func releaseAssertion() {
        guard hasAssertion else { return }
        IOPMAssertionRelease(assertionID)
        hasAssertion = false
    }

    // MARK: - Curtain

    private func showCurtains() {
        hideCurtains()
        for screen in NSScreen.screens {
            let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            window.backgroundColor = .black
            window.isOpaque = true
            window.hasShadow = false
            // Clicks pass through to the apps below, so the phone can still click them.
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            // Ask other screen recorders (including ChatGPT Skydive) to leave it out too.
            // Must be verified on macOS 15: if Skydive sees the curtain, it sees a black screen.
            window.sharingType = .none
            window.isReleasedWhenClosed = false

            let label = NSTextField(labelWithString: "In use remotely")
            label.textColor = NSColor(white: 0.6, alpha: 1)
            label.font = .systemFont(ofSize: 22, weight: .medium)
            label.translatesAutoresizingMaskIntoConstraints = false
            let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            content.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
            window.contentView = content
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
            curtains.append(window)
        }
    }

    private func hideCurtains() {
        curtains.forEach { $0.orderOut(nil) }
        curtains.removeAll()
    }

    // MARK: - Physical input

    private func startMonitoring() {
        accumulatedMouseMove = 0
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            self?.handle(event)
        }
    }

    private func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(_ event: NSEvent) {
        guard isOn else { return }
        if let cgEvent = event.cgEvent,
           cgEvent.getIntegerValueField(.eventSourceUserData) == InputInjector.marker {
            return // our own injected input
        }
        if event.type == .mouseMoved {
            // Ignore a desk bump; require a deliberate move.
            accumulatedMouseMove += abs(event.deltaX) + abs(event.deltaY)
            guard accumulatedMouseMove > 40 else { return }
        }
        setOn(false)
        Self.sleepDisplayNow()
        onPhysicalInput?()
    }

    /// Sleeps the display so the person at the Mac must unlock it (when the user has
    /// "require password after screen saver begins or display is turned off" set).
    static func sleepDisplayNow() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        try? process.run()
    }
}
