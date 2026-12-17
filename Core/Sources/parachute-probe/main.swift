// parachute-probe: a command-line stand-in for the iPhone app, used to test the Mac
// host before the iPhone client exists.
//
//   parachute-probe pair "<pairing link>" [--address <ip>]
//   parachute-probe watch [--seconds 10] [--out capture.h264] [--click] [--type "text"]
//
// `pair` saves the Mac's details to ~/.parachute-probe/host.json. `watch` connects,
// records the H.264 stream to a file you can open with `ffplay capture.h264`, and can
// send a test click at the centre of the screen or type text.

import Foundation
import Network
import ParachuteKit
import ParachuteProtocol

struct SavedHost: Codable {
    var fingerprintHex: String
    var name: String
    var port: UInt16
    var addresses: [String]
}

let configDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".parachute-probe", isDirectory: true)
let configURL = configDirectory.appendingPathComponent("host.json")
let queue = DispatchQueue(label: "probe")

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

let probeIdentity: TLSIdentity
do {
    probeIdentity = try TLSIdentityStore.loadOrCreate(label: "com.replynodes.parachute.probe-identity", commonName: "Parachute Probe")
} catch {
    fail("keychain: \(error)")
}

/// Opens a QUIC connection to the Mac (pinning its fingerprint) and returns a group
/// from which streams are created.
func connect(address: String, port: UInt16, hostFingerprint: Data, ready: @escaping (NWConnectionGroup) -> Void) {
    let parameters = ParachuteQUIC.parameters(identity: probeIdentity, isServer: false, queue: queue) { fingerprint in
        fingerprint == hostFingerprint
    }
    guard let nwPort = NWEndpoint.Port(rawValue: port) else { fail("bad port") }
    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: nwPort)
    let group = NWConnectionGroup(with: NWMultiplexGroup(to: endpoint), using: parameters)
    group.stateUpdateHandler = { state in
        switch state {
        case .ready: ready(group)
        case .failed(let error): fail("connection failed: \(error)")
        default: break
        }
    }
    group.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 10) {
        if group.state != .ready { fail("timed out connecting to \(address):\(port)") }
    }
}

func openStream(_ group: NWConnectionGroup) -> FramedConnection {
    guard let connection = NWConnection(from: group) else { fail("could not open a stream") }
    return FramedConnection(connection: connection, queue: queue)
}

// MARK: - pair

func pair(link: PairingLink, address overrideAddress: String?) {
    guard let address = overrideAddress ?? link.addresses.first else { fail("the link has no address; pass --address") }
    print("Pairing with \(link.hostName) at \(address):\(link.port)…")
    connect(address: address, port: link.port, hostFingerprint: link.hostFingerprint) { group in
        let control = openStream(group)
        control.onReady = {
            let proof = PairingProof.make(secret: link.secret, clientFingerprint: probeIdentity.fingerprint, hostFingerprint: link.hostFingerprint)
            control.send(.pairRequest(.init(deviceName: "Parachute Probe", proof: proof)))
        }
        control.onControl = { message in
            guard case .pairResult(let result) = message else { fail("unexpected reply: \(message)") }
            guard result.ok else { fail("pairing refused: \(result.reason ?? "no reason")") }
            let saved = SavedHost(fingerprintHex: Fingerprint.hex(link.hostFingerprint), name: link.hostName, port: link.port,
                                  addresses: overrideAddress.map { [$0] + link.addresses } ?? link.addresses)
            do {
                try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
                try JSONEncoder().encode(saved).write(to: configURL)
            } catch {
                fail("could not save \(configURL.path): \(error)")
            }
            print("Paired. Saved to \(configURL.path). Now run: parachute-probe watch")
            exit(0)
        }
        control.onClose = { error in fail("closed during pairing: \(error.map { "\($0)" } ?? "by the Mac")") }
        control.start()
    }
}

// MARK: - watch

final class Stats {
    var frames = 0
    var keyframes = 0
    var bytes = 0
    var first: Date?
}

func watch(seconds: Double, outPath: String, click: Bool, text: String?) {
    guard let data = try? Data(contentsOf: configURL),
          let saved = try? JSONDecoder().decode(SavedHost.self, from: data),
          let hostFingerprint = Fingerprint.fromHex(saved.fingerprintHex),
          let address = saved.addresses.first
    else { fail("not paired yet; run: parachute-probe pair \"<link>\"") }

    FileManager.default.createFile(atPath: outPath, contents: nil)
    guard let out = FileHandle(forWritingAtPath: outPath) else { fail("cannot write \(outPath)") }
    let stats = Stats()
    let sessionId = UUID().uuidString

    print("Connecting to \(saved.name) at \(address):\(saved.port)…")
    connect(address: address, port: saved.port, hostFingerprint: hostFingerprint) { group in
        let control = openStream(group)
        var video: FramedConnection?

        control.onReady = {
            control.send(.hello(.init(sessionId: sessionId, deviceName: "Parachute Probe")))
        }
        control.onControl = { message in
            switch message {
            case .welcome(let welcome):
                print("Welcome: display \(welcome.displayWidth)x\(welcome.displayHeight) pt, stream \(welcome.streamWidth)x\(welcome.streamHeight) px, state \(welcome.state)")
                let stream = openStream(group)
                stream.onReady = { stream.send(.attachVideo(.init(sessionId: sessionId))) }
                stream.onVideo = { frame in
                    if stats.first == nil {
                        stats.first = Date()
                        print("First frame (\(frame.isKeyframe ? "keyframe" : "delta"), \(frame.width)x\(frame.height))")
                    }
                    stats.frames += 1
                    stats.bytes += frame.avcc.count
                    if frame.isKeyframe { stats.keyframes += 1 }
                    if let annexB = try? frame.annexB() { out.write(annexB) }
                }
                stream.onClose = { _ in print("Video stream closed") }
                stream.start()
                video = stream

                if click {
                    queue.asyncAfter(deadline: .now() + 2) {
                        print("Clicking the centre of the screen")
                        control.send(.pointer(.init(x: 0.5, y: 0.5, phase: .down)))
                        control.send(.pointer(.init(x: 0.5, y: 0.5, phase: .up)))
                    }
                }
                if let text {
                    queue.asyncAfter(deadline: .now() + 3) {
                        print("Typing \"\(text)\"")
                        control.send(.text(.init(string: text)))
                    }
                }
            case .state(let state):
                print("State: \(state)")
            case .bye(let bye):
                fail("Mac ended the session: \(bye.reason)")
            case .pong:
                break
            default:
                print("Message: \(message)")
            }
        }
        control.onClose = { _ in fail("control stream closed") }
        control.start()

        queue.asyncAfter(deadline: .now() + seconds) {
            let elapsed = stats.first.map { Date().timeIntervalSince($0) } ?? 0
            let fps = elapsed > 0 ? Double(stats.frames) / elapsed : 0
            print(String(format: "Done: %d frames (%d keyframes), %.1f MB, %.1f fps while the screen changed. Saved %@",
                         stats.frames, stats.keyframes, Double(stats.bytes) / 1_000_000, fps, outPath))
            print("Note: macOS sends no frames while the screen is still, so fps is lower on a static screen.")
            control.send(.bye(.init(reason: "probe finished")))
            video?.cancel()
            try? out.close()
            queue.asyncAfter(deadline: .now() + 0.5) { exit(0) }
        }
    }
}

// MARK: - main

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "pair":
    guard args.count >= 2, let url = URL(string: args[1]), let link = PairingLink(url: url) else {
        fail("usage: parachute-probe pair \"<pairing link>\" [--address <ip>]")
    }
    pair(link: link, address: option("--address", in: args))
case "watch":
    let seconds = option("--seconds", in: args).flatMap(Double.init) ?? 10
    let out = option("--out", in: args) ?? "capture.h264"
    watch(seconds: seconds, outPath: out, click: args.contains("--click"), text: option("--type", in: args))
default:
    print("""
    usage:
      parachute-probe pair "<pairing link>" [--address <ip>]
      parachute-probe watch [--seconds 10] [--out capture.h264] [--click] [--type "text"]
    """)
    exit(args.isEmpty ? 0 : 1)
}

dispatchMain()
