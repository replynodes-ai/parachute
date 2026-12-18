import Foundation

/// Talks to the Tailscale command line to publish the local web server to the
/// user's own tailnet with `tailscale serve` (HTTPS with a real certificate for the
/// Mac's `*.ts.net` name; nothing is exposed to the public internet).
///
/// Calls block (they run a process), so call them off the main thread.
public enum TailscaleServe {
    public static let httpsPort = 8443
    static let timeout: TimeInterval = 15

    static let candidatePaths = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/usr/local/bin/tailscale",
        "/opt/homebrew/bin/tailscale",
    ]

    public struct Status: Equatable, Sendable {
        /// The Mac's tailnet name without the trailing dot, e.g. `mac.tail1234.ts.net`.
        public var dnsName: String?
        public var isRunning: Bool

        /// Where the phone opens the web app, once `serve` is on.
        public var baseURL: URL? {
            guard let dnsName, !dnsName.isEmpty else { return nil }
            return URL(string: "https://\(dnsName):\(TailscaleServe.httpsPort)")
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notInstalled
        case notRunning
        case commandFailed(String)

        public var description: String {
            switch self {
            case .notInstalled:
                return "Tailscale isn't installed on this Mac. Install it from tailscale.com, sign in, then try again."
            case .notRunning:
                return "Tailscale isn't connected. Open Tailscale and sign in, then try again."
            case .commandFailed(let output):
                return output
            }
        }
    }

    public static var cliPath: String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The command the user can run themselves if the button doesn't work.
    public static func manualCommand(localPort: UInt16) -> String {
        "tailscale serve --bg --https=\(httpsPort) http://127.0.0.1:\(localPort)"
    }

    public static func status() -> Result<Status, Failure> {
        guard let cli = cliPath else { return .failure(.notInstalled) }
        let result = run(cli, ["status", "--json"])
        guard result.exitCode == 0, let data = result.output.data(using: .utf8) else {
            return .failure(.notRunning)
        }
        return parseStatus(data).map { .success($0) } ?? .failure(.notRunning)
    }

    static func parseStatus(_ data: Data) -> Status? {
        struct Raw: Decodable {
            struct Peer: Decodable {
                let dnsName: String?
                enum CodingKeys: String, CodingKey { case dnsName = "DNSName" }
            }
            let backendState: String?
            let me: Peer?
            enum CodingKeys: String, CodingKey {
                case backendState = "BackendState"
                case me = "Self"
            }
        }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data) else { return nil }
        var name = raw.me?.dnsName ?? ""
        if name.hasSuffix(".") { name.removeLast() }
        return Status(dnsName: name.isEmpty ? nil : name, isRunning: raw.backendState == "Running")
    }

    /// Turns on `tailscale serve` for the local web server. The first time, Tailscale
    /// may answer that HTTPS certificates need to be enabled for the tailnet; that
    /// message (with the admin link Tailscale gives) is returned for the user to read.
    public static func enable(localPort: UInt16) -> Result<Status, Failure> {
        guard let cli = cliPath else { return .failure(.notInstalled) }
        switch status() {
        case .failure(let failure):
            return .failure(failure)
        case .success(let current) where !current.isRunning:
            return .failure(.notRunning)
        case .success:
            break
        }
        let result = run(cli, ["serve", "--bg", "--https=\(httpsPort)", "http://127.0.0.1:\(localPort)"])
        guard result.exitCode == 0 else {
            let output = String(result.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
            return .failure(.commandFailed(output.isEmpty ? "tailscale serve failed. Try in Terminal: \(manualCommand(localPort: localPort))" : output))
        }
        return status()
    }

    /// Turns the HTTPS port off again.
    public static func disable() {
        guard let cli = cliPath else { return }
        _ = run(cli, ["serve", "--https=\(httpsPort)", "off"])
    }

    /// Runs the CLI with a timeout and returns its exit code and combined output.
    static func run(_ path: String, _ arguments: [String]) -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        final class Box: @unchecked Sendable { var data = Data() }
        let output = Box()
        let done = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        DispatchQueue.global().async {
            output.data = reader.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            return (-1, "Tailscale didn't answer in time.")
        }
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output.data.prefix(4_000_000), as: UTF8.self))
    }
}
