import Foundation
import RexClient
import RexCore
import RexTransport

extension RexClient {
    /// Requires an explicit session attachment. Opening the stream does not take ownership.
    public func terminal(_ block: Block, maximumSnapshotBytes: Int = 256 << 20) async throws -> TerminalStream {
        var args = block.identifiers
        args["data_ref_id"] = "terminal"
        args["subprotocol"] = .string(WebSocket.Service.terminal.rawValue)
        let result = try await call(.dataConnect, args)
        guard let ticket = result.payload["ticket"]?.string else { throw RexError.invalidHandshake }
        return try await TerminalStream.open(endpoint, ticket, maximumSnapshotBytes)
    }
}

/// Pull-based, with a single reader. Apply each batch in order before reading the next one.
public actor TerminalStream {
    private let endpoint: Endpoint
    private var socket: WebSocket
    private var handshake: DataWelcome
    private var decoder: TerminalDecoder
    private var offset: UInt64 = 0
    private enum State { case open, reading, suspended, resuming, closed }
    private var state = State.open
    public var retentionMilliseconds: UInt32 { handshake.retentionMilliseconds }

    private init(_ endpoint: Endpoint, _ socket: WebSocket, _ welcome: DataWelcome, _ decoder: TerminalDecoder) {
        self.endpoint = endpoint
        self.socket = socket
        handshake = welcome
        self.decoder = decoder
    }

    static func open(_ endpoint: Endpoint, _ ticket: String, _ maximum: Int) async throws -> TerminalStream {
        let (ws, info) = try await DataWelcome.connect(
            endpoint, service: .terminal, DataWelcome.hello(ticket: ticket))
        do {
            return try TerminalStream(
                endpoint, ws, info, TerminalDecoder(nonce: info.nonce, maximumSnapshotBytes: maximum))
        } catch {
            await ws.close()
            throw error
        }
    }

    public func next() async throws -> [TerminalUpdate]? {
        if state == .closed { return nil }
        guard state == .open else { throw state == .suspended ? RexError.disconnected : RexError.busy }
        state = .reading
        let message: WebSocket.Message
        let source = socket
        do { message = try await source.receive(maximum: 65536) } catch {
            if state == .closed { return nil }
            guard socket === source, state == .reading else { throw RexError.disconnected }
            if case RexError.closed(let code, _) = error, code == 1000 || code == 4000 {
                state = .closed
                let tail = try decoder.finish()
                return tail.isEmpty ? nil : tail
            }
            state = .suspended
            throw error
        }
        guard socket === source, state == .reading else { throw RexError.disconnected }
        do {
            guard case .binary(let bytes) = message, !bytes.isEmpty else { throw RexError.invalidMessage }
            let (next, overflow) = offset.addingReportingOverflow(UInt64(bytes.count))
            guard !overflow else { throw RexError.limitExceeded }
            let updates = try decoder.consume(bytes)
            offset = next
            state = .open
            return updates
        } catch {
            state = .closed
            await socket.close()
            throw error
        }
    }

    public func suspend() async {
        guard state == .open || state == .reading else { return }
        state = .suspended
        await socket.abort()
    }
    public func resume() async throws {
        guard state == .suspended else { throw RexError.busy }
        state = .resuming
        do {
            let (newSocket, info) = try await DataWelcome.connect(
                endpoint, service: .terminal, handshake.resume(at: offset))
            guard state == .resuming, info.nonce == handshake.nonce else {
                await newSocket.close()
                throw RexError.invalidHandshake
            }
            socket = newSocket
            handshake = info
            state = .open
        } catch {
            if state == .resuming { state = .suspended }
            throw error
        }
    }
    public func close() async {
        state = .closed
        await socket.close()
    }
}
