import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// macOS permissions the host needs.
public enum Permissions {
    public static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }
    public static var accessibility: Bool { AXIsProcessTrusted() }

    public static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    public static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// macOS applies the Screen Recording grant only after the app restarts.
    /// Relaunching for the user removes the "quit and reopen" step.
    public static func relaunch() {
        let path = Bundle.main.bundlePath
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? process.run()
        NSApp.terminate(nil)
    }
}

enum NetworkInfo {
    /// Non-loopback IPv4 addresses of active interfaces. Includes the Tailscale
    /// address (100.64.0.0/10) when Tailscale is connected, which is what makes the
    /// pairing link work from outside the home network.
    static func ipv4Addresses() -> [String] {
        var result: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = current.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !result.contains(ip) { result.append(ip) }
            }
        }
        // Tailscale addresses last: LAN is faster when both work.
        return result.sorted { isTailscale($0) == isTailscale($1) ? false : !isTailscale($0) }
    }

    static func isTailscale(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    static var hostName: String {
        Host.current().localizedName ?? "Mac"
    }
}
