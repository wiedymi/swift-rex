import CryptoKit
import Foundation
import RexCore

/// One RFC 6455 connection. No compression, cookies, redirects or plaintext TCP fallback.
public actor WebSocket {
    public enum Message: Sendable, Equatable {
        case text(String)
        case binary(Data)
    }
    public enum Service: String, Sendable {
        case control = "rex.control.v1"
        case terminal = "rex.data.terminal.v1"
        case bytes = "rex.data.bytes.v1"
    }
    private let channel: any ByteChannel
    private var buffer = Data()
    private var reading = false
    private enum State { case open, closing, closed }
    private var state = State.open
    private var writing = false
    private var writers: [(id: UUID, turn: CheckedContinuation<Void, Error>)] = []
    var queuedWriteCount: Int { writers.count }
    private static let maxSize = 1 << 20

    private init(channel: any ByteChannel) { self.channel = channel }
    deinit {
        if state != .closed {
            let channel = channel
            Task { await channel.close() }
        }
    }

    public static func connect(to endpoint: Endpoint, service: Service) async throws -> WebSocket {
        try await withDeadline(.seconds(10)) {
            let socket = WebSocket(channel: try await endpoint.open())
            do {
                try await socket.upgrade(endpoint.route, service)
                return socket
            } catch {
                await socket.abort()
                throw error
            }
        }
    }

    private func upgrade(_ route: Endpoint.Route, _ service: Service) async throws {
        let host: String
        switch route {
        case .socket: host = "localhost"
        case .secure(let authority): host = authority
        case .paired(let id):
            host = "localhost"
            let request = [
                "GET /api/pairing/dial?server=\(id) HTTP/1.1", "Host: localhost",
                "Connection: Upgrade", "Upgrade: rex.bytes.v1", "", "",
            ].joined(separator: "\r\n")
            _ = try await upgradeHTTP(request, to: "rex.bytes.v1")
        }

        let key = Self.random(16).base64EncodedString()
        let path = service == .control ? "/api/control" : "/api/data"
        let request = [
            "GET \(path) HTTP/1.1", "Host: \(host)", "Connection: Upgrade", "Upgrade: websocket",
            "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: \(key)",
            "Sec-WebSocket-Protocol: \(service.rawValue)", "", "",
        ].joined(separator: "\r\n")
        let fields = try await upgradeHTTP(request, to: "websocket")
        // RFC 6455 specifies SHA-1 for this upgrade check. TLS authenticates the host.
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        guard fields["sec-websocket-accept"] == Data(digest).base64EncodedString(),
            fields["sec-websocket-protocol"] == service.rawValue, fields["sec-websocket-extensions"] == nil
        else { throw RexError.invalidHandshake }
    }

    private func upgradeHTTP(_ request: String, to proto: String) async throws -> [String: String] {
        try await channel.write(Data(request.utf8))
        let end = Data("\r\n\r\n".utf8)
        while buffer.range(of: end) == nil {
            guard buffer.count < 16384 else { throw RexError.limitExceeded }
            try await fill(maximum: 16384 - buffer.count)
        }
        guard let range = buffer.range(of: end),
            let header = String(data: buffer[..<range.lowerBound], encoding: .utf8)
        else { throw RexError.invalidHandshake }
        buffer.removeSubrange(..<range.upperBound)
        let lines = header.components(separatedBy: "\r\n")
        guard let start = lines.first?.split(separator: " "), start.count >= 2, start[0] == "HTTP/1.1",
            let status = Int(start[1]) else { throw RexError.invalidHandshake }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { throw RexError.invalidHandshake }
            let name = pair[0].lowercased()
            guard fields[name] == nil else { throw RexError.invalidHandshake }
            fields[name] = pair[1].trimmingCharacters(in: .whitespaces)
        }
        if proto == "rex.bytes.v1", (400...599).contains(status) {
            if let size = fields["content-length"].flatMap(Int.init), (1...16384).contains(size),
                fields["content-type"]?.hasPrefix("application/json") == true,
                let body = try? JSONDecoder().decode(JSON.self, from: try await take(size)),
                let code = body["code"]?.string, let message = body["error"]?.string {
                throw RexError.server(code: code, status: status, message: message)
            }
            if status == 404 {
                throw RexError.server(code: "not_supported", status: status, message: "Update the local Rex server to use paired hosts.")
            }
        }
        guard status == 101, fields["upgrade"]?.lowercased() == proto,
            fields["connection"]?.lowercased().split(separator: ",").contains(where: {
                $0.trimmingCharacters(in: .whitespaces) == "upgrade"
            }) == true else { throw RexError.invalidHandshake }
        return fields
    }

    public func abort() async {
        guard state == .open else { return }
        await disconnect()
    }

    private func disconnect() async {
        guard state != .closed else { return }
        state = .closed
        rejectWriters()
        await channel.close()
    }

    public func close() async {
        await close(payload: Data([3, 232]))
    }

    private func close(payload: Data) async {
        guard state == .open else { return }
        state = .closing
        rejectWriters()
        // Finish the active frame before sending Close. Bound both waits together.
        try? await withDeadline(.seconds(2)) {
            try await self.write(8, payload)
        }
        await disconnect()
    }

    private func rejectWriters() {
        for writer in writers { writer.turn.resume(throwing: RexError.disconnected) }
        writers.removeAll()
    }

    private func cancelWriter(_ id: UUID) {
        guard let index = writers.firstIndex(where: { $0.id == id }) else { return }
        writers.remove(at: index).turn.resume(throwing: CancellationError())
    }

    public func send(_ message: Message) async throws {
        switch message {
        case .binary(let bytes): try await write(2, bytes)
        case .text(let text): try await write(1, Data(text.utf8))
        }
    }

    private func write(_ opcode: UInt8, _ bytes: Data) async throws {
        try Task.checkCancellation()
        let requiredState: State = opcode == 8 ? .closing : .open
        guard state == requiredState else { throw RexError.disconnected }
        guard bytes.count <= Self.maxSize, queuedWriteCount < 32 else { throw RexError.limitExceeded }
        if writing {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { turn in writers.append((id, turn)) }
            } onCancel: {
                Task { await self.cancelWriter(id) }
            }
        }
        writing = true
        defer {
            if writers.isEmpty { writing = false } else { writers.removeFirst().turn.resume() }
        }
        try Task.checkCancellation()
        guard state == requiredState else { throw RexError.disconnected }
        do { try await channel.write(Self.frame(opcode, bytes)) } catch {
            // A partial frame makes it unsafe to send even a queued Close.
            await disconnect()
            throw error
        }
    }

    private static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

    static func frame(_ opcode: UInt8, _ bytes: Data) -> Data {
        var result = Data([0x80 | opcode])
        if bytes.count < 126 {
            result.append(128 | UInt8(bytes.count))
        } else if bytes.count <= 65535 {
            result.append(254)
            withUnsafeBytes(of: UInt16(bytes.count).bigEndian) { result.append(contentsOf: $0) }
        } else {
            result.append(255)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { result.append(contentsOf: $0) }
        }
        let mask = Array(random(4))
        result.append(contentsOf: mask)
        result.reserveCapacity(result.count + bytes.count)
        let start = result.count
        result.append(bytes)
        result.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in 0..<bytes.count { buffer[start + index] ^= mask[index % 4] }
        }
        return result
    }

    public func receive(maximum: Int = 1 << 20) async throws -> Message {
        guard !reading else { throw RexError.busy }
        guard (1...Self.maxSize).contains(maximum) else { throw RexError.invalidArgument }
        reading = true
        defer { reading = false }
        do { return try await nextMessage(maximum: maximum) } catch {
            await abort()
            throw error
        }
    }

    private func nextMessage(maximum: Int) async throws -> Message {
        var fragments = Data()
        var kind: UInt8?
        while state == .open {
            try Task.checkCancellation()
            let first = try await take(2)
            let flags = first[0]
            let op = flags & 15
            let final = flags & 128 != 0
            guard flags & 112 == 0, first[1] < 128 else { throw RexError.invalidMessage }
            var count = UInt64(first[1])
            if count >= 126 {
                let n = count == 126 ? 2 : 8
                count = try await take(n).reduce(0) { $0 << 8 | UInt64($1) }
                guard count >= (n == 2 ? 126 : 65536) else { throw RexError.invalidMessage }
            }
            if op >= 8 {
                guard final, count <= 125 else { throw RexError.invalidMessage }
                let data = try await take(Int(count))
                switch op {
                case 8:
                    guard data.count != 1, let reason = String(data: data.dropFirst(2), encoding: .utf8) else {
                        throw RexError.invalidMessage
                    }
                    let code = data.isEmpty ? 1005 : UInt16(data[0]) << 8 | UInt16(data[1])
                    await close(payload: data)
                    throw RexError.closed(code: code, reason: reason)
                case 9: try await write(10, data)
                case 10: break
                default: throw RexError.invalidMessage
                }
                continue
            }
            guard op == 0 ? kind != nil : (kind == nil && (op == 1 || op == 2)) else {
                throw RexError.invalidMessage
            }
            if op != 0 { kind = op }
            guard count <= UInt64(maximum - fragments.count) else { throw RexError.limitExceeded }
            fragments.append(try await take(Int(count)))
            if final {
                if kind == 2 { return .binary(fragments) }
                guard let text = String(data: fragments, encoding: .utf8) else { throw RexError.invalidMessage }
                return .text(text)
            }
        }
        throw RexError.disconnected
    }

    private func fill(maximum: Int) async throws {
        let data = try await channel.read(maximum: maximum)
        guard !data.isEmpty, data.count <= maximum else { throw RexError.disconnected }
        buffer.append(data)
    }

    private func take(_ n: Int) async throws -> Data {
        while buffer.count < n { try await fill(maximum: 65536) }
        let value = Data(buffer.prefix(n))
        buffer.removeFirst(n)
        return value
    }
}
