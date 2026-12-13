import Foundation
import RexClient
import RexCore
import RexTransport
import Testing

extension LiveTests {
    @Test func serverAndClient() async throws {
        let client = try await open()
        let info = try await client.call(.serverVersion)
        #expect((info.payload["api_revision"]?.uint ?? 0) >= 31)
        async let status = client.call(.serverStatus)
        async let identity = client.call(.serverWhoami)
        let results = try await [status, identity]
        #expect(results[0].payload["instance_id"] != nil)
        #expect(results[1].payload != .null)
        let clientID = try #require(client.welcome.clientID)
        try await client.call(.clientSetLabel, ["label": "test-client"])
        try await client.call(.clientInspect, ["client_id": .string(clientID)])
        for method: RexMethod in [.clientList, .clientKeymap, .blockCreatorList, .hostsList] {
            try await client.call(method)
        }
        try await client.call(.sessionAttachAll, ["event_scope": "all"])
        try await client.call(.targetComplete, ["kinds": ["session"], "prefix": "test"])
        try await client.call(.targetResolve, ["kinds": ["client"], "queries": [.string(clientID)]])
        do {
            try await client.request("test.unknown")
            Issue.record("Unknown call succeeded")
        } catch RexError.server(_, let status, _) { #expect(status == 404) }
        await client.close()
    }

    @Test func layouts() async throws {
        let client = try await open()
        let first = try await client.create(shell: shell)
        let id = first.terminal.sessionID
        let second = try await client.create(shell: shell)
        let other = second.terminal.sessionID
        try await client.call(.sessionBootstrap, ["preferred_session_id": .string(id), "event_scope": "session"])
        try await client.attach(id)
        try await client.attach(other)
        @discardableResult func run(_ method: RexMethod, _ fields: [String: JSON] = [:]) async throws -> JSON {
            var args = fields
            args["session_id"] = .string(id)
            return try await client.call(method, args).payload
        }
        try await run(.sessionMove, ["before_session_id": .string(other)])
        try await run(.sessionListClients)
        let a = JSON.string(first.terminal.blockID)
        let b = JSON.string(try await client.split(first.terminal, toward: .right, shell: shell).blockID)
        try await run(.sessionDescribeBlock, ["block_id": a])
        try await run(.sessionSetBlockLabel, ["block_id": a, "label": "pane"])
        try await run(.sessionSetWindowLabel, ["window_id": .string(first.windowID), "label": "test"])
        try await run(
            .sessionResizePane,
            ["before_block_id": a, "after_block_id": b, "direction": "horizontal", "ratio": 0.6])
        try await run(.sessionFocusDirection, ["direction": "left", "wrap": true])
        try await run(.sessionFocusNextPane)
        try await run(.sessionFocusPreviousPane)
        try await run(.sessionZoomBlock, ["block_id": a, "zoom": true])
        let zoomed = try #require(try await client.view(id).view.windows?.first)
        #expect(zoomed.zoomedBlockID == first.terminal.blockID)
        #expect(zoomed.tiledZoomedBlockID == first.terminal.blockID)
        try await run(.sessionZoomBlock, ["block_id": a, "zoom": false])
        let restored = try #require(try await client.view(id).view.windows?.first)
        #expect(restored.zoomedBlockID == nil)
        #expect(restored.tiledZoomedBlockID == nil)
        try await run(.sessionSwapBlocks, ["block_id": a, "other_block_id": b])
        try await run(.sessionDetachBlock, ["block_id": b])
        try await run(.sessionMoveBlock, ["block_id": b, "anchor_block_id": a, "direction": "vertical"])
        try await run(.sessionFloatBlock, ["block_id": b, "bounds": [0.1, 0.1, 0.5, 0.5]])
        try await run(.sessionZoomBlock, ["block_id": a, "zoom": true])
        try await run(.sessionZoomBlock, ["block_id": b, "zoom": true])
        let layered = try #require(try await client.view(id).view.windows?.first)
        #expect(layered.zoomedBlockID == b.string)
        #expect(layered.tiledZoomedBlockID == a.string)
        try await run(.sessionZoomBlock, ["block_id": b, "zoom": false])
        try await run(.sessionZoomBlock, ["block_id": a, "zoom": false])
        let layer = try await run(.sessionNewLayer, ["layout": shell.layout, "bounds": [0.2, 0.2, 0.5, 0.5]])
        let lid = try #require(layer["layer_id"])
        try await run(.sessionResizeLayer, ["layer_id": lid, "bounds": [0.1, 0.1, 0.3, 0.3]])
        try await run(.sessionLowerLayer, ["layer_id": lid])
        try await run(.sessionRaiseLayer, ["layer_id": lid])
        try await run(.sessionSetLayerState, ["layer_id": lid, "state": "minimized"])
        try await run(.sessionCloseLayer, ["layer_id": lid])
        let window = try await client.newWindow(in: id, shell: shell)
        let wid = JSON.string(window.windowID)
        try await run(.sessionMoveWindow, ["window_id": wid, "before_window_id": .string(first.windowID)])
        try await run(.sessionFocusNextWindow)
        try await run(.sessionFocusPreviousWindow)
        try await run(.sessionFocusWindow, ["window_id": wid])
        try await run(.sessionTransferWindow, ["window_id": wid, "to_session_id": .string(other)])
        #expect(try await client.view(other).view.windows?.count == 2)
        try await client.call(.sessionCloseWindow, ["session_id": .string(other), "window_id": wid])
        try await client.destroy(id)
        try await client.destroy(other)
        await client.close()
    }

    @Test func terminalControls() async throws {
        let client = try await open()
        let target = try await client.create(shell: shell).terminal
        try await client.attach(target.sessionID)
        _ = try await client.claim(target)
        for method: BlockMethod in [
            .terminalModes, .terminalPorts, .terminalInputMode, .terminalSize, .terminalTitle,
            .terminalProcess, .terminalProgramStatus, .terminalProgramResumeRecords, .terminalListDir,
        ] {
            try await client.call(method, on: target)
        }
        _ = try await client.workingDirectory(target)
        try await client.call(.terminalSetTheme, on: target, ["background": "#001122", "scheme": "dark"])
        try await client.send(.key(["key": "key_a", "text": "a", "action": "press"]), to: target)
        try await client.send(.mouse(["action": "press", "button": "left", "x": 1, "y": 1]), to: target)
        try await client.send(.mouse(["action": "release", "button": "left", "x": 1, "y": 1]), to: target)
        try await client.send(.wheel(["x": 1, "y": 1, "delta_y": 1]), to: target)
        try await client.call(
            .clientKey,
            [
                "session_id": .string(target.sessionID), "block_id": .string(target.blockID),
                "key": ["key": "key_b", "text": "b", "action": "press"],
            ])
        try await client.write("\n", to: target)
        try await client.call(.terminalClear, on: target)
        try await client.call(.terminalReset, on: target)
        let tunnel = try await client.newBlock(
            in: target.sessionID, flavor: "com.superlogical.tunnel.dial",
            options: ["host": "127.0.0.1", "port": 8080])
        #expect(try await client.call(.tunnelInfo, on: tunnel).payload["flavor"] == "dial")
        try await client.destroy(target.sessionID)
        await client.close()
    }
}

extension LiveTests {
    @Test func clientActions() async throws {
        let sender = try await open()
        let recipient = try await open()
        let id = try #require(recipient.welcome.clientID)
        let events = try await recipient.events()
        async let request = sender.call(
            .clientPerform, ["client_id": .string(id), "action": "example", "timeout_ms": 2000])
        try await withDeadline(.seconds(3)) {
            for try await event in events where event.kind == .clientPerformRequested {
                let callID = try #require(event.payload["call_id"])
                try await recipient.call(.clientReply, ["call_id": callID, "result": ["example": true]])
                return
            }
            Issue.record("No request received")
        }
        _ = try await request
        try await sender.call(.clientSetScript, ["scripts": []])
        let target = try await sender.create(shell: shell).terminal
        try await sender.attach(target.sessionID)
        try await sender.call(.sessionHelp, ["session_id": .string(target.sessionID)])
        try await sender.call(
            .clientAction,
            [
                "session_id": .string(target.sessionID), "block_id": .string(target.blockID),
                "action": "com.superlogical.terminal.reset",
            ])
        try await sender.call(.sessionDestroy, ["session_id": .string(target.sessionID), "undoable": true])
        try await sender.call(.clientUndoClose)
        try await sender.attach(target.sessionID)
        try await sender.destroy(target.sessionID)
        await recipient.close()
        await sender.close()
    }

    @Test func longCapture() async throws {
        let client = try await open()
        var program = Shell(command: [
            "/bin/sh", "-c",
            "i=0; while [ $i -lt 3000 ]; do echo 'abcdefghijklmnop 文字'; i=$((i+1)); done; echo END",
        ])
        program.shell = "none"
        program.keepOpen = true
        let target = try await client.create(shell: program).terminal
        try await client.attach(target.sessionID)
        var text = ""
        for _ in 0..<50 {
            text = try await client.capture(target)
            if text.contains("END") { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(text.contains("END"))
        #expect(text.components(separatedBy: "文字").count == 3001)
        await #expect(throws: RexError.limitExceeded) { try await client.capture(target, maximumBytes: 128) }
        try await client.destroy(target.sessionID)
        await client.close()
    }
}
