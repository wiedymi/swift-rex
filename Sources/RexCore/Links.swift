import Foundation

/// Parsing a link never opens a connection or chooses an endpoint.
public enum RexLink: Sendable, Equatable {
    case session(SessionLink)
    case pairing(PairingLink)

    public init(url: URL) throws {
        try self.init(url.absoluteString)
    }

    public init(_ text: String) throws {
        guard text.utf8.count <= 8192 else { throw RexError.invalidArgument }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.allSatisfy({ (33...126).contains($0) }), !text.contains("#"),
            let url = URL(string: text), url.absoluteString == text,
            text.prefix(6).lowercased() == "rex://"
        else { throw RexError.invalidArgument }
        let parts = text.dropFirst(6).split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let route = parts[0].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let host = route[0].lowercased()
        var fields: [String: String] = [:]
        if parts.count == 2 {
            // Rex encodes pairing names as form data. Decode each field exactly once.
            func decode(_ part: Substring) -> String? {
                part.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
            for item in parts[1].split(separator: "&", omittingEmptySubsequences: false) {
                let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, let key = decode(pair[0]), let value = decode(pair[1]),
                    fields[key] == nil, !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil
                else { throw RexError.invalidArgument }
                fields[key] = value
            }
        }
        switch host {
        case "session":
            guard route.count == 2, let session = route[1].removingPercentEncoding,
                fields.keys.allSatisfy({ ["instance_id", "window_id", "block_id"].contains($0) })
            else { throw RexError.invalidArgument }
            self = .session(
                try SessionLink(
                    sessionID: session, instanceID: fields["instance_id"],
                    windowID: fields["window_id"], blockID: fields["block_id"]))
        case "pair":
            guard route.count == 1, fields.keys.allSatisfy({ ["a", "n", "t"].contains($0) }),
                let address = fields["a"], address.hasPrefix("rx"), address.count > 2, let token = fields["t"],
                [address, token].allSatisfy({ value in
                    value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
                }), (fields["n"]?.utf8.count ?? 0) <= 64
            else { throw RexError.invalidArgument }
            self = .pairing(PairingLink(url: url, name: fields["n"]))
        default:
            throw RexError.invalidArgument
        }
    }
}

public struct SessionLink: Sendable, Equatable {
    public let sessionID: String
    public let instanceID: String?
    public let windowID: String?
    public let blockID: String?

    public init(sessionID: String, instanceID: String? = nil, windowID: String? = nil, blockID: String? = nil) throws {
        func valid(_ value: String?, prefix: String = "") -> Bool {
            guard let value else { return true }
            return value.hasPrefix(prefix) && value.utf8.count == prefix.utf8.count + 36
                && UUID(uuidString: String(value.dropFirst(prefix.count))) != nil
        }
        guard valid(sessionID, prefix: "session:"), valid(instanceID),
            valid(windowID, prefix: "window:"), valid(blockID, prefix: "block:")
        else { throw RexError.invalidArgument }
        self.sessionID = sessionID
        self.instanceID = instanceID
        self.windowID = windowID
        self.blockID = blockID
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = "rex"
        parts.host = "session"
        parts.path = "/" + sessionID
        var items: [URLQueryItem] = []
        if let instanceID { items.append(URLQueryItem(name: "instance_id", value: instanceID)) }
        if let windowID { items.append(URLQueryItem(name: "window_id", value: windowID)) }
        if let blockID { items.append(URLQueryItem(name: "block_id", value: blockID)) }
        if !items.isEmpty { parts.queryItems = items }
        // All components are fixed strings or validated identifiers.
        return parts.url!
    }
}

/// One-time invitation. Give the original URL only to the pairing client or QR encoder.
public struct PairingLink: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public let url: URL
    public let name: String?
    public var description: String { "rex://pair?<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
    fileprivate init(url: URL, name: String?) {
        self.url = url
        self.name = name
    }
}
