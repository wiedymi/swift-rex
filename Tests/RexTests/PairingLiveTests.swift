#if os(macOS)
import Foundation
import RexClient
import RexCore
import RexTransport
import RexTerminal
import Testing

extension LiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFT_REX_PAIR_CLI"] != nil))
    func pairTwoTestServers() async throws {
        let env = ProcessInfo.processInfo.environment
        let executable = URL(fileURLWithPath: try #require(env["SWIFT_REX_PAIR_CLI"]))
        let local = try Endpoint.unix(path: #require(env["SWIFT_REX_PAIR_SOCKET"]))
        let joining = try await RexClient.connect(to: local)
        let owner = try await open()
        let invitation = try await owner.openPairing(name: "Test + Studio")
        #expect(invitation.link.name == "Test + Studio")
        #expect(invitation.status.openUntil != nil)
        let image = try invitation.link.qrCode()
        guard case .pairing(let link) = try RexLink(qrCode: image) else { throw RexError.invalidMessage }

        try await withDeadline(.seconds(60)) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                let (codes, receiver) = AsyncStream<String>.makeStream()
                group.addTask {
                    defer { receiver.finish() }
                    try await link.pairUsingCLI(executable: executable, name: "Test Studio") { receiver.yield($0) }
                }
                group.addTask {
                    var iterator = codes.makeAsyncIterator()
                    guard let code = await iterator.next() else { throw RexError.disconnected }
                    while true {
                        if let request = try await owner.pairingStatus()?.request {
                            let status = try await owner.confirmPairing(request, codeFromDevice: code)
                            #expect(status.request == nil)
                            return
                        }
                        try await Task.sleep(for: .seconds(1))
                    }
                }
                try await group.waitForAll()
            }
        }
        let host = try #require(try await joining.pairedHosts().first)
        #expect(host.label == "Test Studio")
        let remote = try await RexClient.connect(to: .paired(host.address, via: local))
        let ownerID = try #require(try await owner.call(.serverStatus).payload["instance_id"]?.string)
        #expect(try await remote.call(.serverStatus).payload["instance_id"]?.string == ownerID)
        #expect(try await remote.pairingStatus() == nil)
        let first = try await owner.create(shell: shell)
        let id = first.terminal.sessionID
        let target = try SessionLink(sessionID: id, instanceID: ownerID, windowID: first.windowID)
        #expect(try await remote.matchingSession(for: target)?.id == id)
        #expect(try await remote.attach(id).view.resolve(target) == first.terminal)
        _ = try await remote.claim(first.terminal)
        let stream = try await remote.terminal(first.terminal)
        try await withDeadline(.seconds(10)) {
            var output = Data()
            while let updates = try await stream.next() {
                for update in updates {
                    switch update {
                    case .snapshotComplete:
                        try await remote.write("paired-test\n", to: first.terminal)
                    case .output(let bytes):
                        output.append(bytes)
                        if String(decoding: output, as: UTF8.self).contains("paired-test") { return }
                    default: break
                    }
                }
            }
            throw RexError.disconnected
        }
        await stream.close()
        try await remote.destroy(id)
        await remote.close()
        let device = try #require(try await owner.pairingStatus()?.devices.first)
        #expect(try await owner.removePairedDevice(device).devices.isEmpty)
        await joining.close()
        await owner.close()
    }
}
#endif
