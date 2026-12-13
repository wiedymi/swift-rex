import Foundation
import RexCore

public struct Session: Identifiable, Decodable, Sendable, Equatable {
    public let id: String
    public let label: String
    enum CodingKeys: String, CodingKey {
        case id = "session_id"
        case label
    }
}

public struct SessionView: Decodable, Sendable {
    public let sessionID: String
    public let revision: UInt64
    public let label: String?
    public let activeWindowID: String?
    public let windows: [Window]?
    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case revision, label
        case activeWindowID = "active_window_id"
        case windows
    }
    public struct Window: Identifiable, Decodable, Sendable {
        public let id: String
        public let label: String?
        public let focusedBlockID: String?
        public let zoomedBlockID: String?
        public let tiledZoomedBlockID: String?
        public let layers: [Layer]?
        enum CodingKeys: String, CodingKey {
            case id = "window_id"
            case label
            case focusedBlockID = "focused_block_id"
            case zoomedBlockID = "zoomed_block_id"
            case tiledZoomedBlockID = "tiled_zoomed_block_id"
            case layers
        }
    }
    public struct Layer: Identifiable, Decodable, Sendable {
        public let id: String
        public let kind: String
        public let blocks: [Pane]?
        public let layout: JSON?
        public let bounds: [Double]
        public let state: String?
        enum CodingKeys: String, CodingKey {
            case id = "layer_id"
            case kind, blocks, layout, bounds, state
        }
    }
    public struct Pane: Identifiable, Decodable, Sendable {
        public let id: String
        public let label: String?
        public let creator: String?
        public let flavor: String?
        public let owner: String?
        public let windowID: String?
        public let placement: String?
        enum CodingKeys: String, CodingKey {
            case id = "block_id"
            case label
            case creator = "creator_name"
            case flavor, owner
            case windowID = "window_id"
            case placement
        }
    }
}

public struct Shell: Sendable {
    public var command: [String]?
    public var directory: String?
    public var environment: [String: String] = [:]
    public var shell: String?
    public var label: String?
    public var keepOpen: Bool = false
    public init(command: [String]? = nil, directory: String? = nil) {
        self.command = command
        self.directory = directory
    }
    public var layout: JSON {
        var options: [String: JSON] = [:]
        options["command"] = command.map { .array($0.map(JSON.string)) }
        options["cwd"] = directory.map(JSON.string)
        options["shell"] = shell.map(JSON.string)
        if !environment.isEmpty { options["env"] = .object(environment.mapValues(JSON.string)) }
        if keepOpen { options["exit"] = ["on_completion": false] }
        var block: [String: JSON] = ["flavor": "com.superlogical.terminal.shell", "options": .object(options)]
        block["label"] = label.map(JSON.string)
        return ["block": .object(block)]
    }
}

public struct CreatedWindow: Sendable {
    public let windowID: String
    public let terminal: Block

    init(_ value: JSON, sessionID: String) throws {
        guard let id = value["window_id"]?.string, let blockID = value["block_ids"]?.array?.first?.string else {
            throw RexError.invalidMessage
        }
        windowID = id
        terminal = Block(sessionID: sessionID, blockID: blockID)
    }
}

public enum SplitDirection: Sendable { case left, right, above, below }
public enum Claim: String, Sendable { case request, take }

extension RexClient {
    public func sessions() async throws -> [Session] {
        let result = try await call(.sessionList).payload
        guard let items = result["sessions"] else { throw RexError.invalidMessage }
        return items == .null ? [] : try items.decode([Session].self)
    }

    public func create(label: String? = nil, shell: Shell = Shell(), retryKey: String? = nil) async throws
        -> CreatedWindow
    {
        var args: [String: JSON] = ["initial_windows": [["layout": shell.layout]]]
        args["label"] = label.map(JSON.string)
        args["idempotency_key"] = retryKey.map(JSON.string)
        let result = try await call(.sessionCreate, args).payload
        guard let session = result["session_id"]?.string, let first = result["initial_windows"]?.array?.first
        else { throw RexError.invalidMessage }
        return try CreatedWindow(first, sessionID: session)
    }

    @discardableResult public func attach(_ session: String) async throws -> (sequence: UInt64, view: SessionView)
    {
        let result = try await call(.sessionAttach, ["session_id": .string(session)])
        guard let view = result.payload["view"] else { throw RexError.invalidMessage }
        return (result.sequence, try view.decode(SessionView.self))
    }
    public func view(_ session: String) async throws -> (sequence: UInt64, view: SessionView) {
        let result = try await call(.sessionView, ["session_id": .string(session)])
        return (result.sequence, try result.payload.decode(SessionView.self))
    }
    public func blocks(in session: String) async throws -> [SessionView.Pane] {
        let result = try await call(.sessionListBlocks, ["session_id": .string(session)])
        guard let items = result.payload["blocks"] else { throw RexError.invalidMessage }
        return items == .null ? [] : try items.decode([SessionView.Pane].self)
    }
    public func rename(_ session: String, to label: String) async throws {
        try await call(.sessionSetLabel, ["session_id": .string(session), "label": .string(label)])
    }
    public func detach(_ session: String) async throws {
        try await call(.sessionDetach, ["session_id": .string(session)])
    }
    public func destroy(_ session: String) async throws {
        try await call(.sessionDestroy, ["session_id": .string(session)])
    }
    public func newWindow(in session: String, shell: Shell = Shell(), focus: Bool = true, retryKey: String? = nil)
        async throws -> CreatedWindow
    {
        var args: [String: JSON] = ["session_id": .string(session), "layout": shell.layout, "focus": .bool(focus)]
        args["idempotency_key"] = retryKey.map(JSON.string)
        return try await CreatedWindow(call(.sessionNewWindow, args).payload, sessionID: session)
    }
    public func split(
        _ block: Block, toward direction: SplitDirection, ratio: Double = 0.5, shell: Shell = Shell(),
        focus: Bool = true, retryKey: String? = nil
    ) async throws -> Block {
        guard ratio > 0, ratio < 1 else { throw RexError.invalidArgument }
        var args: [String: JSON] = [
            "session_id": .string(block.sessionID), "anchor_id": .string(block.blockID),
            "direction": direction == .left || direction == .right ? "horizontal" : "vertical",
            "side": direction == .left || direction == .above ? "before" : "after",
            "layout": shell.layout, "focus": .bool(focus), "ratio": .number(ratio),
        ]
        args["idempotency_key"] = retryKey.map(JSON.string)
        let result = try await call(.sessionNewSplit, args)
        guard let id = result.payload["block_ids"]?.array?.first?.string else { throw RexError.invalidMessage }
        return Block(sessionID: block.sessionID, blockID: id)
    }
    public func claim(_ block: Block, mode: Claim = .request) async throws -> String? {
        let result = try await call(
            .sessionOwnBlock,
            [
                "session_id": .string(block.sessionID), "block_ids": [.string(block.blockID)],
                "mode": .string(mode.rawValue),
            ])
        return result.payload["blocks"]?.array?.first?["owner"]?.string
    }
    public func release(_ block: Block) async throws {
        try await call(
            .sessionDisownBlock, ["session_id": .string(block.sessionID), "block_ids": [.string(block.blockID)]])
    }
    public func focus(_ block: Block) async throws { try await call(.sessionFocusBlock, block.identifiers) }
    public func closeBlock(_ block: Block) async throws { try await call(.blockClose, block.identifiers) }
}
