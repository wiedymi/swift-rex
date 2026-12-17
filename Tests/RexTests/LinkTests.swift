import Foundation
import RexClient
import RexCore
import RexTransport
import Testing

private let id = "01234567-89ab-4cde-8910-123456789abc"
private let session = "session:" + id
private let window = "window:" + id
private let block = "block:" + id
private let invitation =
    "rex://pair?a=rxAQEgNyZXgtcmVsYXktYS5leGFtcGxlLmNvbTo0NDM&n=Test+%2B+%E6%9C%BA&t=Xq3vR8pL2mN0aB7cD4eF"

@Test func sessionAndTabLinks() throws {
    let link = try SessionLink(sessionID: session, instanceID: id, windowID: window, blockID: block)
    let text = "rex://session/\(session)?instance_id=\(id)&window_id=\(window)&block_id=\(block)"
    #expect(try RexLink(text) == .session(link))
    #expect(try RexLink(url: link.url) == .session(link))
    #expect(try RexLink("rex://session/session%3A\(id)") == .session(SessionLink(sessionID: session)))
    #expect(
        try RexLink("rex://session/\(session)?window_id=\(window)")
            == .session(SessionLink(sessionID: session, windowID: window)))
}

@Test func pairingLinkIsPrivate() throws {
    let parsed = try RexLink(" \n" + invitation + "\n")
    guard case .pairing(let link) = parsed else { throw RexError.invalidMessage }
    #expect(link.name == "Test + 机")
    #expect(link.url.absoluteString == invitation)
    for text in [String(describing: link), String(reflecting: parsed)] {
        #expect(!text.contains("Xq3v"))
        #expect(!text.contains("rxAQ"))
    }
    var output = ""
    dump(parsed, to: &output)
    #expect(!output.contains("Xq3v"))
    #expect(try RexLink(qrCode: link.qrCode()) == parsed)
}

@Test func invalidLinks() {
    for text in [
        "https://session/\(session)", "rex://session", "rex://session/\(window)",
        "rex://session/\(session)/extra", "rex://session/\(session)%2Fextra",
        "rex://session/\(session)?window_id=\(block)", "rex://session/\(session)?instance_id=",
        "rex://session/\(session)?window_id=\(window)&window_id=\(window)",
        "rex://session/\(session)?host=example.org", "rex://user@session/\(session)",
        "rex://pair", "rex://pair?a=abc", "rex://pair?t=test", "rex://pair?a=abc&t=def", "rex://pair?a=%FF&t=abc",
        invitation + "&%74=other", invitation + "#fragment", invitation + "&n=test",
        invitation.replacingOccurrences(of: "pair?", with: "pair:42?"),
        invitation.replacingOccurrences(of: "Test", with: "%00"),
        invitation.replacingOccurrences(of: "Test", with: "%zz"),
        invitation + String(repeating: "x", count: 8192),
    ] {
        #expect(throws: RexError.invalidArgument) { try RexLink(text) }
    }
}

extension LiveTests {
    @Test func resolveSavedSession() async throws {
        let client = try await open()
        let first = try await client.create(shell: shell)
        let sid = first.terminal.sessionID
        try await client.attach(sid)
        let second = try await client.newWindow(in: sid, shell: shell)
        try await client.detach(sid)
        let instance = try #require(try await client.call(.serverStatus).payload["instance_id"]?.string)
        let link = try SessionLink(sessionID: sid, instanceID: instance, windowID: first.windowID)
        #expect(try await client.matchingSession(for: link)?.id == sid)
        #expect(try await client.matchingSession(for: SessionLink(sessionID: sid, instanceID: id)) == nil)
        let snapshot = try await client.attach(sid).view
        #expect(snapshot.resolve(link) == first.terminal)
        #expect(try snapshot.resolve(SessionLink(sessionID: sid)) == second.terminal)
        #expect(try snapshot.resolve(SessionLink(sessionID: sid, blockID: first.terminal.blockID)) == first.terminal)
        #expect(
            try snapshot.resolve(
                SessionLink(
                    sessionID: sid, windowID: second.windowID,
                    blockID: first.terminal.blockID)) == nil)
        #expect(snapshot.activeWindowID == second.windowID)
        try await client.destroy(sid)
        #expect(try await client.matchingSession(for: link) == nil)
        await client.close()
    }
}

@Test func pairingStatusFields() throws {
    let waiting: JSON = [
        "state": "on", "open_until": "2026-11-29T17:07:31Z",
        "request": [
            "device_id": "test-device", "name": "Phone", "code": "012345",
            "requested_at": "2026-11-29T17:03:12Z",
        ],
        "devices": [["id": "offline"], ["id": "online", "connected": true]],
    ]
    let status = try waiting.decode(PairingStatus.self)
    #expect(status.state == .on)
    #expect(status.request?.code == "012345")
    #expect(status.devices.map(\.connected) == [false, true])
    let future: JSON = ["state": "future-value", "devices": .null]
    #expect(try future.decode(PairingStatus.self).state == .starting)
    let malformed: JSON = [
        "state": "on", "request": ["device_id": "test", "code": "12345X", "requested_at": "test"],
    ]
    #expect(throws: RexError.invalidMessage) { try malformed.decode(PairingStatus.self) }
}

extension LiveTests {
    @Test func localPairingControls() async throws {
        let client = try await open()
        #expect(try await client.pairingStatus()?.state == .off)
        #expect(try await client.closePairing().devices.isEmpty)
        let request: JSON = ["device_id": "test-device", "code": "012345", "requested_at": "2026-11-29T17:03:12Z"]
        let pending = try request.decode(PairingStatus.Request.self)
        await #expect(throws: RexError.invalidArgument) {
            try await client.confirmPairing(pending, codeFromDevice: "123456")
        }
        await client.close()
    }

    @Test func pairedServerUnavailable() async throws {
        let client = try await open()
        let expected = client.welcome.serverRevision >= 34 ? "not_found" : "not_supported"
        await client.close()
        let path = try #require(ProcessInfo.processInfo.environment["SWIFT_REX_TEST_SOCKET"])
        let local = try Endpoint.unix(path: path)
        let paired = try Endpoint.paired("pair://0123456789abcdef0123456789abcdef", via: local)
        do {
            let unexpected = try await RexClient.connect(to: paired)
            await unexpected.close()
            Issue.record("Unpaired server connected")
        } catch RexError.server(let code, let status, _) {
            #expect(status == 404)
            #expect(code == expected)
        }
    }
}
