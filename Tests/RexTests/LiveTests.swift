import Foundation
import RexClient
import RexCore
import RexTerminal
import RexTransport
import Testing

@Suite(.enabled(if: ProcessInfo.processInfo.environment["SWIFT_REX_TEST_SOCKET"] != nil), .serialized)
struct LiveTests {
    func open() async throws -> RexClient {
        let path = try #require(ProcessInfo.processInfo.environment["SWIFT_REX_TEST_SOCKET"])
        return try await RexClient.connect(to: .unix(path: path))
    }

    @Test func catalog() async throws {
        let client = try await open()
        let help = try await client.call(.helpAll).payload
        let methods = try #require(help["methods"]?.array)
        #expect(Set(methods.compactMap { $0["name"]?.string }) == Set(RexMethod.allCases.map(\.rawValue)))
        var names = Set<String>()
        for creator in try #require(help["block_types"]?.array) {
            let prefix = try #require(creator["creator"]?.string)
            for item in try #require(creator["methods"]?.array) {
                names.insert(prefix + "." + (try #require(item["name"]?.string)))
            }
        }
        #expect(names == Set(BlockMethod.allCases.map(\.rawValue)))
        await client.close()
    }
}

extension LiveTests {
    var shell: Shell {
        var shell = Shell(command: ["/bin/cat"], directory: "/tmp")
        shell.shell = "none"
        shell.keepOpen = true
        return shell
    }
    @Test func lifecycle() async throws {
        let client = try await open()
        let key = UUID().uuidString
        let before = try await client.sessions()
        let first = try await client.create(label: "example", shell: shell, retryKey: key)
        let target = first.terminal
        let id = target.sessionID
        let repeated = try await client.create(label: "example", shell: shell, retryKey: key)
        #expect(repeated.terminal == target)
        #expect(try await client.sessions().count == before.count + 1)
        var events = try await client.events().makeAsyncIterator()
        let attached = try await client.attach(id)
        #expect(attached.view.activeWindowID == first.windowID)
        try await client.rename(id, to: "renamed")
        #expect(try await client.view(id).view.label == "renamed")
        let event = try await events.next()
        #expect(event != nil)
        let other = try await client.newWindow(in: id, shell: shell)
        let split = try await client.split(other.terminal, toward: .below, shell: shell)
        try await client.focus(split)
        #expect(try await client.blocks(in: id).count == 3)
        try await client.closeBlock(split)
        #expect(try await client.claim(target) == client.welcome.clientID)
        try await client.resize(target, columns: 99, rows: 32)
        #expect(try await client.call(.terminalSize, on: target).payload["columns"] == 99)
        try await client.write("hello 世界\n", to: target)
        try await client.send(.paste("example\n"), to: target)
        try await client.send(.focus(true), to: target)
        for _ in 0..<50 {
            if try await client.capture(target).contains("example") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await client.capture(target).contains("世界"))
        #expect(try await client.capture(target).contains("example"))
        try await client.release(target)
        try await client.detach(id)
        try await client.attach(id)
        await client.suspend()
        let resumed = try await client.reconnect()
        await #expect(throws: RexError.disconnected) {
            try await client.reconnect()
        }
        #expect(resumed.welcome.resumed)
        #expect(resumed.welcome.clientID == client.welcome.clientID)
        #expect(try await resumed.view(id).view.label == "renamed")
        try await resumed.destroy(id)
        #expect(try await resumed.sessions() == before)
        await resumed.close()
        await #expect(throws: RexError.disconnected) { try await resumed.reconnect() }
    }
}

extension LiveTests {
    @Test func terminalStream() async throws {
        let client = try await open()
        let target = try await client.create(shell: shell).terminal
        try await client.attach(target.sessionID)
        _ = try await client.claim(target)
        let stream = try await client.terminal(target)
        var ready = false
        var complete = false
        var resized = false
        while !resized {
            let updates = try #require(await withDeadline(.seconds(5)) { try await stream.next() })
            for update in updates {
                switch update {
                case .ready: ready = true
                case .snapshotComplete:
                    #expect(ready)
                    complete = true
                case .resize:
                    #expect(complete)
                    resized = true
                default: break
                }
            }
        }
        await stream.suspend()
        try await client.write("stream-alive\n", to: target)
        try await stream.resume()
        try await client.resize(target, columns: 84, rows: 26, cellWidth: 8, cellHeight: 12)
        var output = Data()
        var sawSize = false
        while !sawSize || !String(decoding: output, as: UTF8.self).contains("stream-alive") {
            for update in try #require(await withDeadline(.seconds(5)) { try await stream.next() }) {
                switch update {
                case .output(let bytes): output.append(bytes)
                case .resize(84, 26, 8, 12, _): sawSize = true
                case .snapshot: Issue.record("Unexpected fresh snapshot")
                default: break
                }
            }
        }
        await stream.close()
        try await client.destroy(target.sessionID)
        await client.close()
    }

    @Test func cancelledControlInProgramOutput() async throws {
        let client = try await open()
        var program = shell
        program.command = ["/bin/sh", "-c", "read line; printf '\\033_rex1;0;cancelled\\030VISIBLE\\n'; exit 0"]
        let target = try await client.create(shell: program).terminal
        try await client.attach(target.sessionID)
        let stream = try await client.terminal(target)
        let output = try await withDeadline(.seconds(5)) {
            var output = Data()
            while let updates = try await stream.next() {
                for update in updates {
                    switch update {
                    case .snapshotComplete: try await client.write("\n", to: target)
                    case .output(let bytes): output.append(bytes)
                    case .childExited(0): return output
                    default: break
                    }
                }
            }
            throw RexError.disconnected
        }
        #expect(String(decoding: output, as: UTF8.self).contains("VISIBLE"))
        await stream.close()
        try await client.destroy(target.sessionID)
        await client.close()
    }

    @Test func reconnectWithLargeIdentity() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["SWIFT_REX_TEST_SOCKET"])
        let field = JSON.string(String(repeating: "x", count: 185))
        let client = try await RexClient.connect(
            to: .unix(path: path), identity: ["kind": "app", "name": field, "version": field])
        let session = try await client.create(shell: shell).terminal.sessionID
        try await client.attach(session)
        await client.suspend()
        let replacement = try await client.reconnect()
        #expect(replacement.welcome.resumed)
        #expect(replacement.welcome.clientID == client.welcome.clientID)
        #expect(try await replacement.view(session).view.sessionID == session)
        try await replacement.destroy(session)
        await replacement.close()
    }
}
