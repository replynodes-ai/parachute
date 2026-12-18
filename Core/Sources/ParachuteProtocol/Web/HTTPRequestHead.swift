import Foundation

/// The request line and headers of an HTTP/1.x request, as the Mac's small web
/// server needs them: enough to serve the phone page and accept a WebSocket upgrade.
/// Pure Swift so it can be unit-tested anywhere.
public struct HTTPRequestHead: Equatable, Sendable {
    /// Requests whose head is larger than this are refused.
    public static let maxSize = 16 * 1024

    public var method: String
    /// The path without the query string, e.g. `/app.js`.
    public var path: String
    public var query: String?
    /// Header names are lowercased. Repeated headers are joined with ", ".
    public var headers: [String: String]

    public init(method: String, path: String, query: String? = nil, headers: [String: String] = [:]) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    /// True when the header holds `token` as one of its comma-separated values,
    /// case-insensitively (e.g. `Connection: keep-alive, Upgrade`).
    public func header(_ name: String, contains token: String) -> Bool {
        guard let value = header(name) else { return false }
        return value.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == token.lowercased()
        }
    }

    public var isWebSocketUpgrade: Bool {
        method == "GET" && header("upgrade", contains: "websocket") && header("connection", contains: "upgrade")
    }

    public enum ParseResult: Equatable, Sendable {
        /// More bytes are needed.
        case incomplete
        /// Malformed or too large; the caller should answer 400 and close.
        case invalid
        /// A full head, and how many bytes of the input it used.
        case complete(HTTPRequestHead, consumed: Int)
    }

    public static func parse(_ data: Data) -> ParseResult {
        let bytes = [UInt8](data)
        guard let end = Self.endOfHead(bytes) else {
            return bytes.count > maxSize ? .invalid : .incomplete
        }
        guard end <= maxSize, let text = String(bytes: bytes[0..<end], encoding: .utf8) else { return .invalid }

        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .invalid }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty, parts[0].allSatisfy({ $0.isASCII && $0.isUppercase }),
              parts[1].hasPrefix("/"),
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else { return .invalid }

        let target = String(parts[1])
        var path = target
        var query: String?
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            query = String(target[target.index(after: mark)...])
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            let name = line[..<colon]
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else { return .invalid }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let key = name.lowercased()
            if let existing = headers[key] {
                headers[key] = existing + ", " + value
            } else {
                headers[key] = value
            }
        }
        return .complete(HTTPRequestHead(method: String(parts[0]), path: path, query: query, headers: headers), consumed: end + 4)
    }

    /// Index of the blank line's "\r\n\r\n", if present.
    private static func endOfHead(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4) where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i
        }
        return nil
    }
}

/// Builds a plain HTTP/1.1 response.
public enum HTTPResponse {
    public static func make(status: Int, reason: String, headers: [(String, String)] = [], body: Data = Data()) -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        // A 1xx response must not carry Content-Length.
        if status >= 200 {
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}
