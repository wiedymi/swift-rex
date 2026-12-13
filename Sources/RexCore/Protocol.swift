import Foundation

public enum RexError: Error, Equatable, Sendable {
    case invalidArgument, invalidMessage, invalidHandshake, invalidSnapshot
    case limitExceeded, disconnected, busy, timedOut, eventGap
    case closed(code: UInt16, reason: String)
    case rejected(UInt8)
    case server(code: String, status: Int, message: String)
}

public struct Response: Sendable, Equatable {
    public let sequence: UInt64
    public let payload: JSON
    package init(sequence: UInt64, payload: JSON) {
        self.sequence = sequence
        self.payload = payload
    }
}

public struct Event: Sendable, Equatable {
    public let sequence: UInt64
    public let name: String
    public let payload: JSON
    public var kind: EventKind? { EventKind(rawValue: name) }
    package init(sequence: UInt64, name: String, payload: JSON) {
        self.sequence = sequence
        self.name = name
        self.payload = payload
    }
}

public struct Block: Hashable, Sendable, Codable {
    public let sessionID: String
    public let blockID: String
    public init(sessionID: String, blockID: String) {
        self.sessionID = sessionID
        self.blockID = blockID
    }
    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case blockID = "block_id"
    }
    package var identifiers: [String: JSON] { ["session_id": .string(sessionID), "block_id": .string(blockID)] }
}
