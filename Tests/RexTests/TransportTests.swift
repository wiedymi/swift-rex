import CryptoKit
import Foundation
import RexClient
import RexCore
import Testing

@testable import RexTransport

/// Simulate a fragmented channel such as an SSH tunnel. Echo only the method name and arguments.
private actor Peer: ByteChannel {
    private var input = Data()
    private(set) var dialRequests: [String] = []
    private var waiting: CheckedContinuation<Void, Never>?
    private var closed = false
    private let injected: Data
    private let badAccept: Bool
    private let chunk: Int
    private(set) var pong: Data?
    private(set) var closePayload: Data?
    private var pauseNext = false
    private var paused: CheckedContinuation<Void, Never>?
    var isPaused: Bool { paused != nil }
    func pauseNextWrite() { pauseNext = true }
    func releaseWrite() {
        paused?.resume()
        paused = nil
    }
    init(_ injected: Data = Data(), badAccept: Bool = false, chunk: Int = 31) {
        self.injected = injected
        self.badAccept = badAccept
        self.chunk = chunk
    }
    func close() {
        closed = true
        releaseWrite()
        wake()
    }
    private func wake() {
        waiting?.resume()
        waiting = nil
    }
    func read(maximum: Int) async throws -> Data {
        if input.isEmpty && !closed { await withCheckedContinuation { waiting = $0 } }
        guard !closed else { throw RexError.disconnected }
        let result = Data(input.prefix(min(maximum, chunk)))
        input.removeFirst(result.count)
        return result
    }
    func write(_ data: Data) async throws {
        if pauseNext {
            pauseNext = false
            await withTaskCancellationHandler {
                await withCheckedContinuation { paused = $0 }
            } onCancel: {
                Task { await self.close() }
            }
        }
        guard !closed else { throw RexError.disconnected }
        defer { if !input.isEmpty { wake() } }
        if data.starts(with: "GET ".utf8) {
            let request = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
            if let first = request.first, first.hasPrefix("GET /api/pairing/dial") {
                dialRequests.append(first)
                #expect(request.contains("Connection: Upgrade"))
                #expect(request.contains("Upgrade: rex.bytes.v1"))
                input.append(contentsOf: "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: rex.bytes.v1\r\n\r\n".utf8)
                return
            }
            let service = try #require(request.first { $0.hasPrefix("Sec-WebSocket-Protocol: ") })
            let key = try #require(request.first { $0.hasPrefix("Sec-WebSocket-Key: ") }).dropFirst(19)
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                .base64EncodedString()
            let response = [
                "HTTP/1.1 101 Switching Protocols", "Upgrade: websocket", "Connection: Upgrade",
                service, "Sec-WebSocket-Accept: " + (badAccept ? "bad" : accept),
                "", "",
            ]
            input.append(contentsOf: response.joined(separator: "\r\n").utf8)
            input.append(injected)
            return
        }
        guard data.count >= 6, data[1] >= 128 else { throw RexError.invalidMessage }
        let start = data[1] == 255 ? 14 : (data[1] == 254 ? 8 : 6)
        let bytes = Data(data.dropFirst(start).enumerated().map { $0.element ^ data[start - 4 + $0.offset % 4] })
        if data[0] == 138 {
            pong = bytes
            return
        }
        if data[0] == 136 {
            closePayload = bytes
            return
        }
        let object = try JSONDecoder().decode(JSON.self, from: bytes)
        if object["type"] == "hello" {
            try reply([
                "type": "welcome", "protocol": "rex.control.v1", "api_revision": 31,
                "limits": ["max_message_bytes": 65536],
            ])
            return
        }
        let name = try #require(object["method"])
        let id = try #require(object["id"])
        if name == "no.reply" { return }
        if name == "error" {
            try reply([
                "type": "response", "id": id, "seq": 0,
                "error": ["code": "bad_request", "message": "test", "status": 400],
            ])
            return
        }
        if name == "events" {
            for seq in 1...2 {
                try reply(["type": "event", "seq": .integer(Int64(seq)), "payload": ["type": "future_event"]])
            }
        }
        try reply([
            "type": "response", "id": id, "seq": 0, "payload": ["name": name, "args": object["payload"] ?? .null],
        ])
    }
    private func reply(_ message: JSON) throws {
        let bytes = try JSONEncoder().encode(message)
        input.append(129)
        if bytes.count < 126 {
            input.append(UInt8(bytes.count))
        } else {
            input.append(126)
            input.append(UInt8(bytes.count >> 8))
            input.append(UInt8(truncatingIfNeeded: bytes.count))
        }
        input.append(bytes)
    }
}

@Test func methodRouting() async throws {
    let peer = Peer()
    let client = try await RexClient.connect(to: Endpoint { peer })
    for method in RexMethod.allCases {
        let response = try await client.call(method, ["test": 123])
        #expect(response.payload["name"]?.string == method.rawValue)
        #expect(response.payload["args"] == ["test": 123])
    }
    for method in BlockMethod.allCases {
        let response = try await client.call(method, on: Block(sessionID: "s", blockID: "b"), ["test": 123])
        #expect(response.payload["name"]?.string == method.rawValue)
        #expect(response.payload["args"] == ["session_id": "s", "block_id": "b", "args": ["test": 123]])
    }
    await client.close()
}

@Test func failuresDoNotReplayRequests() async throws {
    let peer = Peer()
    let client = try await RexClient.connect(to: Endpoint { peer })
    await #expect(throws: RexError.timedOut) { try await client.request("no.reply", timeout: .milliseconds(30)) }
    await #expect(throws: RexError.server(code: "bad_request", status: 400, message: "test")) {
        try await client.request("error")
    }
    await #expect(throws: RexError.limitExceeded) {
        try await client.request("big", ["data": .string(String(repeating: "x", count: 65536))])
    }
    let task = Task { try await client.request("no.reply") }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    let stream = try await client.events(capacity: 1)
    try await client.request("events")
    var iterator = stream.makeAsyncIterator()
    let item = try await iterator.next()
    #expect(item?.name == "future_event")
    #expect(item?.kind == nil)
    await #expect(throws: RexError.eventGap) { try await iterator.next() }
    await client.close()
    await #expect(throws: RexError.disconnected) { try await client.call(.serverVersion) }
}

@Test func fragmentsAndPings() async throws {
    let peer = Peer(Data([1, 1, 65, 137, 1, 33, 128, 1, 66]), chunk: 1)
    let ws = try await WebSocket.connect(to: Endpoint { peer }, service: .control)
    #expect(try await ws.receive() == .text("AB"))
    #expect(await peer.pong == Data([33]))
    await ws.close()
}

@Test(arguments: [
    Data([129, 128]), Data([128, 0]), Data([193, 0]), Data([129, 1, 255]), Data([9, 0]), Data([130, 126, 0, 1]),
])
func malformedFrames(bytes: Data) async throws {
    let peer = Peer(bytes)
    let ws = try await WebSocket.connect(to: Endpoint { peer }, service: .control)
    await #expect(throws: RexError.invalidMessage) { try await ws.receive() }
}

@Test func endpointValidation() async throws {
    #expect(throws: RexError.invalidArgument) { try Endpoint.secure(host: "host\r\nX-Foo: 1") }
    #expect(throws: RexError.invalidArgument) { try Endpoint.unix(path: "relative") }
    #expect(throws: RexError.invalidArgument) { try Endpoint.secure(host: "host", port: 0) }
    await #expect(throws: RexError.invalidHandshake) {
        try await WebSocket.connect(to: Endpoint { Peer(badAccept: true) }, service: .control)
    }
    let ws = try await WebSocket.connect(
        to: Endpoint { Peer(Data([130, 127] + Array(repeating: 255, count: 8))) }, service: .control)
    await #expect(throws: RexError.limitExceeded) { try await ws.receive() }
}

@Test func integerPrecision() throws {
    let value: JSON = [
        "unsigned": .unsigned(.max), "negative": .integer(.min), "empty": .null, "nested": [false, 0.125],
    ]
    #expect(try value.decode(JSON.self) == value)
}

@Test func interruptedRequest() async throws {
    let peer = Peer()
    let client = try await RexClient.connect(to: Endpoint { peer })
    async let request = client.request("no.reply")
    try await Task.sleep(for: .milliseconds(10))
    await client.suspend()
    do {
        _ = try await request
        Issue.record("Suspended call completed")
    } catch RexError.disconnected {}
}

@Test func frameSizes() {
    for n in [0, 1, 125, 126, 65535, 65536, 1_048_576] {
        let input = Data(repeating: 0x42, count: n)
        let frame = WebSocket.frame(2, input)
        let header = n < 126 ? 6 : n < 65536 ? 8 : 14
        #expect(frame.count == header + n)
        #expect(frame[1] & 128 != 0)
        if n >= 126 {
            #expect(frame[2..<(header - 4)].reduce(0) { $0 << 8 | Int($1) } == n)
        }
        if n > 0 { #expect(frame[header + n - 1] ^ frame[header - 4 + (n - 1) % 4] == 0x42) }
    }
}

private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
    try await withDeadline(.seconds(2)) {
        while !(await condition()) {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}

@Test func cancelledWriterLeavesQueue() async throws {
    let peer = Peer()
    let socket = try await WebSocket.connect(to: Endpoint { peer }, service: .control)
    await peer.pauseNextWrite()
    let first = Task { try await socket.send(.text(#"{"type":"hello"}"#)) }
    do {
        try await waitUntil { await peer.isPaused }
        let queued = Task { try await socket.send(.text("cancelled")) }
        try await waitUntil { await socket.queuedWriteCount == 1 }
        queued.cancel()
        try await waitUntil { await socket.queuedWriteCount == 0 }
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(await peer.isPaused)
        await peer.releaseWrite()
        try await first.value
        await socket.close()
        #expect(await peer.closePayload == Data([3, 232]))
    } catch {
        await socket.abort()
        throw error
    }
}

@Test func closeFinishesActiveFrame() async throws {
    let peer = Peer()
    let client = try await RexClient.connect(to: Endpoint { peer })
    await peer.pauseNextWrite()
    let request = Task { try await client.request("no.reply") }
    try await waitUntil { await peer.isPaused }
    let closing = Task { await client.close() }
    await #expect(throws: RexError.disconnected) { try await request.value }
    await peer.releaseWrite()
    await closing.value
    #expect(await peer.closePayload == Data([3, 232]))
}

@Test func closeStopsStalledWrite() async throws {
    let peer = Peer()
    let socket = try await WebSocket.connect(to: Endpoint { peer }, service: .control)
    await peer.pauseNextWrite()
    let first = Task { try await socket.send(.text("blocked")) }
    try await waitUntil { await peer.isPaused }
    let queued = Task { try await socket.send(.text("queued")) }
    try await waitUntil { await socket.queuedWriteCount == 1 }
    let closing = Task { await socket.close() }
    await #expect(throws: RexError.disconnected) { try await queued.value }
    #expect(await peer.isPaused)
    await closing.value
    await #expect(throws: RexError.disconnected) { try await first.value }
    #expect(await peer.closePayload == nil)
    #expect(await socket.queuedWriteCount == 0)
}

@Test func pairedTransport() async throws {
    let id = "0123456789abcdef0123456789abcdef"
    for service: WebSocket.Service in [.control, .terminal, .bytes] {
        let peer = Peer(chunk: 1)
        let endpoint = try Endpoint.paired("pair://" + id, via: Endpoint { peer })
        let socket = try await WebSocket.connect(to: endpoint, service: service)
        #expect(await peer.dialRequests == ["GET /api/pairing/dial?server=\(id) HTTP/1.1"])
        await socket.close()
    }
    let local = try Endpoint.unix(path: "/tmp/test.sock")
    for text in ["pair://", "pair://bad", "rex://pair?a=test", "pair://\(id)/", "pair://\(id)?q", "pair://\(id)\r\n"] {
        #expect(throws: RexError.invalidArgument) { try Endpoint.paired(text, via: local) }
    }
    #expect(throws: RexError.invalidArgument) {
        try Endpoint.paired("pair://" + id, via: .secure(host: "localhost"))
    }
}
