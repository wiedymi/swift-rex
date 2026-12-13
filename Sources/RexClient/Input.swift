import Foundation
import RexCore

public enum Input: Sendable {
    case key([String: JSON])
    case paste(String)
    case mouse([String: JSON])
    case wheel([String: JSON])
    case focus(Bool)
    var event: JSON {
        let type: String
        let payload: [String: JSON]
        switch self {
        case .key(let fields):
            type = "key"
            payload = fields
        case .paste(let text):
            type = "paste"
            payload = ["text": .string(text)]
        case .mouse(let fields):
            type = "mouse"
            payload = fields
        case .wheel(let fields):
            type = "wheel"
            payload = fields
        case .focus(let active):
            type = "focus"
            payload = ["action": active ? "in" : "out"]
        }
        return ["type": .string(type), "payload": .object(payload)]
    }
}
public enum CaptureFormat: String, Sendable { case text, html, vt }

extension RexClient {
    /// Await each write before submitting dependent input. Never replay an ambiguous write.
    public func write(_ text: String, to block: Block) async throws {
        let result = try await call(.terminalWrite, on: block, ["data": .string(text)])
        guard result.payload["bytes_written"]?.uint == UInt64(text.utf8.count) else {
            throw RexError.invalidMessage
        }
    }
    public func send(_ input: Input, to block: Block) async throws {
        var args = block.identifiers
        args["event"] = input.event
        try await call(.blockEvent, args)
    }
    public func resize(_ block: Block, columns: Int, rows: Int, cellWidth: Int = 0, cellHeight: Int = 0)
        async throws
    {
        guard (1...65535).contains(columns), (1...65535).contains(rows),
            (0...65535).contains(cellWidth), (0...65535).contains(cellHeight)
        else { throw RexError.invalidArgument }
        guard (cellWidth == 0) == (cellHeight == 0) else { throw RexError.invalidArgument }
        var fields: [String: JSON] = ["columns": .integer(Int64(columns)), "rows": .integer(Int64(rows))]
        if cellWidth > 0 {
            fields["cell_width_px"] = .integer(Int64(cellWidth))
            fields["cell_height_px"] = .integer(Int64(cellHeight))
        }
        try await call(.terminalResize, on: block, fields)
    }
    public func workingDirectory(_ block: Block) async throws -> String? {
        try await call(.terminalPwd, on: block).payload["pwd"]?.string
    }
    public func capture(
        _ block: Block, format: CaptureFormat = .text, trim: Bool = true, maximumBytes: Int = 64 << 20
    ) async throws -> String {
        guard maximumBytes > 0 else { throw RexError.invalidArgument }
        let chunk = Int64(min(49152, maximumBytes))
        let result = try await call(
            .terminalFormat, on: block,
            ["format": .string(format.rawValue), "trim": .bool(trim), "max_bytes": .integer(chunk)])
        guard var content = result.payload["content"]?.string else { throw RexError.invalidMessage }
        var offset = content.utf8.count
        guard offset <= maximumBytes, (result.payload["total"]?.uint ?? 0) <= UInt64(maximumBytes) else {
            throw RexError.limitExceeded
        }
        guard let id = result.payload["id"] else { return content }
        while true {
            let piece = try await call(
                .terminalBlobRead, on: block,
                ["id": id, "offset": .integer(Int64(offset)), "max_bytes": .integer(chunk)]
            ).payload
            guard piece["id"] == id, let text = piece["data"]?.string, let total = piece["total"]?.uint else {
                throw RexError.invalidMessage
            }
            let count = text.utf8.count
            guard total <= UInt64(maximumBytes), count <= maximumBytes - offset else {
                throw RexError.limitExceeded
            }
            offset += count
            content.append(text)
            if piece["eof"] == true {
                guard UInt64(offset) == total else { throw RexError.invalidMessage }
                return content
            }
            guard count > 0, UInt64(offset) < total else { throw RexError.invalidMessage }
        }
    }
}
