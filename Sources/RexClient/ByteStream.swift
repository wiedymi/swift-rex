import Foundation
import RexCore
import RexTransport

extension RexClient {
    /// Open a one-use bytes ticket returned by a block method. The caller owns
    /// local file policy and archive handling. No files are opened by this API.
    public func bytes(ticket: String) async throws -> ByteStream {
        let (socket, _) = try await DataWelcome.connect(
            endpoint, service: .bytes, DataWelcome.hello(ticket: ticket))
        return ByteStream(socket)
    }

    public func newBlock(
        in session: String, flavor: String, options: [String: JSON] = [:], retryKey: String? = nil
    ) async throws -> Block {
        var args: [String: JSON] = [
            "session_id": .string(session), "flavor": .string(flavor), "options": .object(options),
        ]
        args["idempotency_key"] = retryKey.map(JSON.string)
        let result = try await call(.sessionNewBlock, args)
        guard let id = result.payload["block_id"]?.string else { throw RexError.invalidMessage }
        return Block(sessionID: session, blockID: id)
    }

    public func download(_ path: String, from terminal: Block) async throws -> (stream: ByteStream, size: UInt64) {
        let ref = "download:" + UUID().uuidString.lowercased()
        let result = try await call(
            .terminalDownloadBegin, on: terminal, ["ref": .string(ref), "path": .string(path)])
        guard let size = result.payload["size"]?.uint, let ticket = result.payload["ticket"]?.string else {
            throw RexError.invalidMessage
        }
        return try await (bytes(ticket: ticket), size)
    }
}

/// Full-duplex bytes with explicit end of input. Use one reader and one writer.
public actor ByteStream {
    private let socket: WebSocket
    private var writing = false
    private var inputEnded = false
    private var outputEnded = false
    private var finished = false
    init(_ socket: WebSocket) { self.socket = socket }

    public func write(_ bytes: Data) async throws {
        guard !inputEnded, !finished else { throw RexError.disconnected }
        guard !writing else { throw RexError.busy }
        writing = true
        defer { writing = false }
        var rest = bytes
        while !rest.isEmpty {
            let chunk = rest.prefix(65536)
            try await socket.send(.binary(chunk))
            rest.removeFirst(chunk.count)
        }
    }

    public func endInput() async throws {
        guard !writing else { throw RexError.busy }
        guard !inputEnded, !finished else { throw RexError.disconnected }
        inputEnded = true
        try await socket.send(.binary(Data()))
    }

    public func read() async throws -> Data? {
        if outputEnded { return nil }
        guard !finished else { throw RexError.disconnected }
        guard case .binary(let bytes) = try await socket.receive(maximum: 65536) else {
            throw RexError.invalidMessage
        }
        if bytes.isEmpty {
            outputEnded = true
            return nil
        }
        return bytes
    }

    /// Check the final status after both directions have completed.
    public func waitForCompletion() async throws {
        guard !finished else { return }
        do {
            if !outputEnded, try await read() != nil { throw RexError.invalidMessage }
            _ = try await socket.receive()
            throw RexError.invalidMessage
        } catch RexError.closed(code: 1000, reason: _) { finished = true }
    }
    public func close() async { await socket.close() }
}
