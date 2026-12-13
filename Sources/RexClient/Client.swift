import Foundation
import RexCore
import RexTransport

public struct Welcome: Sendable {
    public let revision: Int
    public let serverRevision: Int
    public let clientID: String?
    public let resumed: Bool
    public let features: Set<String>
    public let maximumMessageBytes: Int
}

/// One control connection. The caller decides when to reconnect. Calls are never replayed.
public actor RexClient {
    public nonisolated let welcome: Welcome
    package nonisolated let endpoint: Endpoint
    private let socket: WebSocket
    private enum Resume {
        case available(String)
        case connecting
        case unavailable
    }
    private var resume: Resume
    private let identity: [String: JSON]
    private var reader: Task<Void, Never>?
    private var subscribers: [UUID: AsyncThrowingStream<Event, Error>.Continuation] = [:]
    private var lastSequence: UInt64 = 0
    private struct Pending {
        let reply: CheckedContinuation<Response, Error>
        let timeout: Task<Void, Never>
        let write: Task<Void, Never>
    }
    private var pending: [String: Pending] = [:]

    public static func connect(
        to endpoint: Endpoint, identity: [String: JSON] = ["kind": "app", "name": "swift-rex"]
    ) async throws -> RexClient {
        try await open(endpoint, identity, nil)
    }

    private static func open(_ endpoint: Endpoint, _ identity: [String: JSON], _ token: String?) async throws
        -> RexClient
    {
        var hello: [String: JSON] = [
            "type": "hello", "client": .object(identity), "api_revision": 31, "api_min_revision": 31,
        ]
        hello["reconnect_token"] = token.map(JSON.string)
        var data = try JSONEncoder().encode(hello)
        if token != nil, data.count >= 512 {
            // The token is required to resume. The display identity is optional.
            hello["client"] = nil
            data = try JSONEncoder().encode(hello)
        }
        guard data.count < 512 else { throw RexError.limitExceeded }
        let socket = try await WebSocket.connect(to: endpoint, service: .control)
        do {
            let result = try await withDeadline(.seconds(5)) { [data] in
                try await socket.send(.text(String(decoding: data, as: UTF8.self)))
                return try await receive(socket, maximum: 65536)
            }
            let revision = result["api_revision"]?.uint
            guard result["type"] == "welcome", result["protocol"] == "rex.control.v1", revision == 31,
                let maximum = result["limits"]?["max_message_bytes"]?.uint, maximum >= 65536,
                let latest = Int(exactly: result["api_server_revision"]?.uint ?? 31)
            else { throw RexError.invalidHandshake }
            let info = result["client"]
            let welcome = Welcome(
                revision: 31, serverRevision: latest, clientID: info?["id"]?.string,
                resumed: info?["resumed"] == true,
                features: Set(result["features"]?.array?.compactMap(\.string) ?? []),
                maximumMessageBytes: Int(min(1 << 20, maximum)))
            let client = RexClient(endpoint, socket, welcome, identity, info?["reconnect_token"]?.string)
            await client.start()
            return client
        } catch {
            await socket.abort()
            throw error
        }
    }

    private init(
        _ endpoint: Endpoint, _ socket: WebSocket, _ welcome: Welcome, _ identity: [String: JSON], _ token: String?
    ) {
        self.endpoint = endpoint
        self.socket = socket
        self.welcome = welcome
        self.identity = identity
        self.resume = token.map(Resume.available) ?? .unavailable
    }

    deinit {
        reader?.cancel()
        for stream in subscribers.values { stream.finish() }
        let socket = socket
        Task { await socket.abort() }
    }

    private static func receive(_ socket: WebSocket, maximum: Int) async throws -> JSON {
        guard case .text(let message) = try await socket.receive(maximum: maximum) else {
            throw RexError.invalidMessage
        }
        return try JSONDecoder().decode(JSON.self, from: Data(message.utf8))
    }

    private func start() {
        reader = Task { [weak self, socket, welcome] in
            do {
                while !Task.isCancelled {
                    let value = try await Self.receive(socket, maximum: welcome.maximumMessageBytes)
                    guard let self else { return }
                    try await self.accept(value)
                }
            } catch {
                await self?.end(error)
                await socket.abort()
            }
        }
    }

    /// Subscribe before requesting a view. Apply events newer than the reply sequence.
    public func events(capacity: Int = 128) throws -> AsyncThrowingStream<Event, Error> {
        guard reader != nil else { throw RexError.disconnected }
        guard (1...4096).contains(capacity) else { throw RexError.invalidArgument }
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<Event, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(capacity))
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        subscribers[id] = continuation
        return stream
    }
    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    private func accept(_ value: JSON) throws {
        guard reader != nil else { return }
        guard let type = value["type"]?.string else { throw RexError.invalidMessage }
        switch type {
        case "event":
            guard let seq = value["seq"]?.uint, lastSequence < UInt64.max, seq == lastSequence + 1,
                let body = value["payload"], let name = body["type"]?.string
            else { throw RexError.eventGap }
            lastSequence = seq
            let event = Event(sequence: seq, name: name, payload: body["payload"] ?? .null)
            for (id, stream) in subscribers {
                if case .dropped = stream.yield(event) {
                    stream.finish(throwing: RexError.eventGap)
                    subscribers[id] = nil
                }
            }
        case "response":
            guard let id = value["id"]?.string, let seq = value["seq"]?.uint else { throw RexError.invalidMessage }
            if let error = value["error"], error != .null {
                guard let code = error["code"]?.string,
                    let status = error["status"]?.uint.flatMap(Int.init(exactly:)),
                    let message = error["message"]?.string
                else { throw RexError.invalidMessage }
                finish(id, .failure(RexError.server(code: code, status: status, message: message)))
            } else {
                finish(id, .success(Response(sequence: seq, payload: value["payload"] ?? .null)))
            }
        default: break
        }
    }

    @discardableResult public func call(
        _ method: RexMethod, _ arguments: [String: JSON] = [:], timeout: Duration = .seconds(15)
    ) async throws -> Response {
        try await request(method.rawValue, arguments, timeout: timeout)
    }

    @discardableResult public func call(
        _ method: BlockMethod, on target: Block, _ arguments: [String: JSON] = [:],
        timeout: Duration = .seconds(15)
    ) async throws -> Response {
        var fields = target.identifiers
        fields["args"] = .object(arguments)
        return try await request(method.rawValue, fields, timeout: timeout)
    }

    @discardableResult public func request(
        _ name: String, _ arguments: [String: JSON] = [:], timeout: Duration = .seconds(15)
    ) async throws -> Response {
        try Task.checkCancellation()
        guard reader != nil else { throw RexError.disconnected }
        guard !name.isEmpty, timeout > .zero else { throw RexError.invalidArgument }
        guard pending.count < 32 else { throw RexError.busy }
        let id = UUID().uuidString
        let obj: JSON = [
            "type": "request", "id": .string(id), "method": .string(name), "payload": .object(arguments),
        ]
        let data = try JSONEncoder().encode(obj)
        guard data.count <= welcome.maximumMessageBytes else { throw RexError.limitExceeded }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                let timer = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    finish(id, .failure(RexError.timedOut))
                }
                let writer = Task {
                    guard pending[id] != nil else { return }
                    do { try await socket.send(.text(String(decoding: data, as: UTF8.self))) } catch {
                        finish(id, .failure(error))
                    }
                }
                pending[id] = Pending(reply: reply, timeout: timer, write: writer)
            }
        } onCancel: {
            Task { await self.finish(id, .failure(CancellationError())) }
        }
    }

    private func finish(_ id: String, _ result: Result<Response, Error>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timeout.cancel()
        // A server error is also a reply. The local send completion can arrive later.
        // During shutdown the socket rejects queued writes and owns the active frame.
        if reader != nil, case .failure(let error) = result {
            switch error {
            case RexError.server: break
            default: entry.write.cancel()
            }
        }
        entry.reply.resume(with: result)
    }
    private func end(_ error: Error?) {
        reader = nil
        for id in pending.keys { finish(id, .failure(error ?? RexError.disconnected)) }
        for subscriber in subscribers.values { subscriber.finish(throwing: error) }
        subscribers.removeAll()
    }
    public func close() async {
        resume = .unavailable
        end(nil)
        await socket.close()
    }
    public func suspend() async {
        end(RexError.disconnected)
        await socket.abort()
    }
    /// Replace the connection and subscribe again. Refresh all views even on a successful resume.
    public func reconnect() async throws -> RexClient {
        guard reader == nil else { throw RexError.busy }
        guard case .available(let token) = resume else { throw RexError.disconnected }
        resume = .connecting
        do {
            let client = try await Self.open(endpoint, identity, token)
            guard case .connecting = resume else {
                await client.close()
                throw CancellationError()
            }
            resume = .unavailable
            return client
        } catch {
            if case .connecting = resume { resume = .available(token) }
            throw error
        }
    }
}
