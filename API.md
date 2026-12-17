# Swift API reference

[Back to the quick start](README.md#quick-start)

| Task | Start here |
| --- | --- |
| Connect to a server | [Connections](#connections) · [Recovery](#recovery) · [Errors and limits](#errors-and-limits) |
| Work with a session | [Sessions and layout](#sessions-and-layout) · [Events](#events) · [Links](#links) |
| Build a terminal | [Input and screen capture](#input-and-screen-capture) · [Terminal streams](#terminal-streams) |
| Connect devices or move files | [Device pairing](#device-pairing) · [File transfers](#file-transfers) |
| Work with the protocol | [Control and block methods](#control-and-block-methods) · [WebSockets](#websockets) |
| Check your setup | [Tests](#tests) |

Examples use these imports. Method tables show Swift argument labels. Use `try await` for client requests and `await` for actor methods that do not throw.

```swift
import Foundation
import RexCore
import RexTransport
import RexClient
import RexTerminal
```

## Connections

`RexClient` is an actor. Each instance manages one control connection. Use the same client for several sessions. Terminal and file streams open separate connections to the same endpoint.

| [Endpoint](Sources/RexTransport/Endpoint.swift) | What to supply |
| --- | --- |
| `Endpoint.unix(path:)` | Absolute socket path, fewer than 104 UTF-8 bytes, accessible to the app. |
| `Endpoint.secure(host:port:)` | DNS name and a `UInt16` port, default 443. Uses system TLS validation. |
| `Endpoint(tunnel:)` | A factory that opens a new `ByteChannel` for each connection. |
| `Endpoint.paired(_:via:)` | A saved `pair://` address and the joining server's socket or socket tunnel. |

For SSH, your app verifies the host key, authenticates and forwards each channel to the Rex socket without a PTY. The package supplies the [`ByteChannel` interface](Sources/RexTransport/Endpoint.swift), so you can reuse your SSH client.

```swift
func connectOverSSH(
    openChannel: @escaping @Sendable () async throws -> any ByteChannel
) async throws -> RexClient {
    let endpoint = Endpoint(tunnel: openChannel)
    return try await RexClient.connect(
        to: endpoint, identity: ["kind": "app", "name": "Example"]
    )
}
```

A `ByteChannel` must be `Sendable`. Implement these three methods.

| Method | Contract |
| --- | --- |
| `read(maximum:)` | Return 1 to `maximum` bytes as `Data`. Throw on disconnect. |
| `write(_:)` | Accept `Data` and complete writes in order. |
| `close()` | Interrupt pending work and release the connection. |

Allow simultaneous reads and writes. Honor task cancellation during setup and I/O.

[`RexClient.connect(to:identity:)`](Sources/RexClient/Client.swift) defaults to `["kind": "app", "name": "swift-rex"]`. Identity describes the client. The server decides who can connect.

Read `client.welcome` without `await`. It exposes the negotiated `revision` (31), `serverRevision`, optional `clientID`, `resumed`, `features` and `maximumMessageBytes`.

## Sessions and layout

A [`Session`](Sources/RexClient/Sessions.swift) has an `id` and a `label`. A `CreatedWindow` gives you a `windowID` and its first `terminal`. A `Block(sessionID:blockID:)` identifies a target for input and block methods. If a pane moves to another session, use its new session ID.

| On `RexClient` | Result and effect |
| --- | --- |
| `sessions()` | `[Session]` on this server, including sessions created by other clients. |
| `create(label:shell:retryKey:)` | `CreatedWindow` in a new session. Attach separately. |
| `attach(_:)` | Subscribe to a session and return `(sequence: UInt64, view: SessionView)`. |
| `view(_:)` | Refresh the same tuple for an attached session. |
| `blocks(in:)` | `[SessionView.Pane]`, including detached blocks. |
| `rename(_:to:)` | Change the session label. |
| `newWindow(in:shell:focus:retryKey:)` | `CreatedWindow` in an existing session. |
| `split(_:toward:ratio:shell:focus:retryKey:)` | New `Block` to the `.left`, `.right`, `.above` or `.below`. Ratio defaults to 0.5 and must be strictly between 0 and 1. |
| `newBlock(in:flavor:options:retryKey:)` | New `Block` of a server-supported flavor. Options default to an empty JSON dictionary. |
| `focus(_:)` | Focus an existing block. |
| `closeBlock(_:)` | Close one block. |
| `detach(_:)` | Stop receiving session events. Programs keep running. |
| `destroy(_:)` | End the session and its programs. |

Windows and splits take focus by default. Pass `focus: false` to leave focus where it is. Creation methods accept an optional retry key. Reuse it only for the same operation within the server's retry window.

### Start a program

`Shell()` uses the server defaults. Use `Shell(command:directory:)` for a specific program. Set `command`, `directory`, `environment`, `shell`, `label` and `keepOpen` as needed. `layout` returns the corresponding JSON for lower-level calls.

```swift
func startJob(_ client: RexClient) async throws -> Block {
    var job = Shell(command: ["/bin/echo", "Build complete"], directory: "/tmp")
    job.shell = "none"
    job.keepOpen = true
    let first = try await client.create(label: "Build", shell: job)
    try await client.attach(first.terminal.sessionID)
    return first.terminal
}
```

The command and directory must exist on the server. The example keeps the pane open after the command exits.

### Read a layout

Use `SessionView.activeWindowID` to find the selected tab and `Window.focusedBlockID` to find the selected pane. Some fields are optional.

| Type | Fields |
| --- | --- |
| `SessionView` | `sessionID`, `revision`, `label`, `activeWindowID`, `windows` |
| `SessionView.Window` | `id`, `label`, `focusedBlockID`, `zoomedBlockID`, `tiledZoomedBlockID`, `layers` |
| `SessionView.Layer` | `id`, `kind`, `blocks`, `layout`, `bounds`, `state` |
| `SessionView.Pane` | `id`, `label`, `creator`, `flavor`, `owner`, `windowID`, `placement` |

## Events

Subscribe before you attach so you can account for events that arrive while the request is in flight. Apply the initial view, then process events newer than the reply's sequence number.

```swift
func watchSession(
    _ id: String, on client: RexClient,
    show: @Sendable (SessionView) -> Void, handle: @Sendable (Event) -> Void
) async throws {
    let events = try await client.events()
    let initial = try await client.attach(id)
    show(initial.view)
    for try await event in events where event.sequence > initial.sequence {
        if event.kind == .eventDropped { throw RexError.eventGap }
        handle(event)
    }
}
```

- `events(capacity:)` returns `AsyncThrowingStream<Event, Error>`. Each subscriber has its own buffer of 128 events by default.
- A connection can carry events from several sessions. Check the payload before updating a specific session. Use `SessionView.revision` to compare views of the same session.
- `Event` exposes `sequence`, `name`, `payload` and optional `kind`. Unknown names still reach the caller. See [all 30 event kinds](Sources/RexCore/Catalog.swift#L117).
- A slow subscriber can lose its subscription. On `eventGap`, subscribe again and fetch fresh views. If the connection ended, [reconnect](#recovery) first.

## Input and screen capture

| On `RexClient` | When to use it |
| --- | --- |
| `claim(_:mode:)` | Ask for size ownership with `.request` (default) or take it with `.take`. Returns the optional owner ID. |
| `release(_:)` | Give up size ownership. |
| `resize(_:columns:rows:cellWidth:cellHeight:)` | Set columns and rows from 1 through 65,535. Omit both cell dimensions or provide both in pixels in the same range. |
| `write(_:to:)` | Send raw text. The client checks the UTF-8 byte count reported by Rex. |
| `send(_:to:)` | Send an [`Input`](Sources/RexClient/Input.swift) event. |
| `workingDirectory(_:)` | Read the reported working directory as `String?`. |
| `capture(_:format:trim:maximumBytes:)` | Return a `String`. Defaults to trimmed `.text` with a 64 MiB limit. Also accepts `.vt` and `.html`. |

These are separate input examples. Use the one that corresponds to a user action.

```swift
func sendExampleInput(_ client: RexClient, to block: Block) async throws {
    try await client.send(.focus(true), to: block)
    try await client.send(.key(["key": "key_a", "text": "a", "action": "press"]), to: block)
    try await client.send(.paste("sample text"), to: block)
    try await client.send(.mouse(["action": "press", "button": "left", "x": 1, "y": 1]), to: block)
    try await client.send(.mouse(["action": "release", "button": "left", "x": 1, "y": 1]), to: block)
    try await client.send(.wheel(["x": 1, "y": 1, "delta_y": 1]), to: block)
    try await client.send(.focus(false), to: block)
}
```

`focus(block)` selects a pane in Rex. `send(.focus(true), to: block)` tells the terminal that it gained focus.

## Terminal streams

Import `RexTerminal` to add `terminal(_:maximumSnapshotBytes:)` to `RexClient`. Attach first. Opening a [`TerminalStream`](Sources/RexTerminal/Terminal.swift) leaves size ownership unchanged.

Use one reader. Each `try await stream.next()` returns an ordered batch of [`TerminalUpdate`](Sources/RexTerminal/TerminalDecoder.swift) values. An empty batch means the decoder needs more bytes. Only `nil` ends the loop.

| Update | What the renderer should do |
| --- | --- |
| `.snapshot(Data)` | Pass the original bytes, headers and checkpoints to a compatible Ghostty snapshot decoder. |
| `.ready` | Handle the first checkpoint. More snapshot data can follow. |
| `.snapshotComplete` | Finish restoring the snapshot. |
| `.output(Data)` | Process live terminal bytes in order. A chunk can split a UTF-8 character or escape sequence. |
| `.resize(columns:rows:cellWidth:cellHeight:owner:)` | Apply the reported size and optional owner ID. |
| `.theme(JSON)` | Apply the server's theme metadata. |
| `.childExited(Int)` | Show the program's exit status. A pane can stay open. |

If you already receive Rex terminal messages, use `TerminalDecoder(nonce:maximumSnapshotBytes:)` directly. Pass a nonzero handshake nonce. Call `consume(_:)` for each message and `finish()` at normal EOF. Both return updates. The decoder checks framing, CRC32C, size and checkpoint order. Your renderer validates the terminal state. Discard a failed decoder and request a fresh snapshot.

## Links

| Interface | Purpose |
| --- | --- |
| `RexLink(_:)`, `RexLink(url:)`, `RexLink(qrCode:)` | Parse text, a URL or a `CGImage` with one QR code. Returns `.session(SessionLink)` or `.pairing(PairingLink)`. |
| `SessionLink(sessionID:instanceID:windowID:blockID:)` | Build a link from full Rex IDs. Only `sessionID` is required. Read `url` to share it. |
| `client.matchingSession(for:)` | Look up a `Session?` without attaching. If present, `instanceID` must match the running server. |
| `view.resolve(_:)` | Return the target `Block?` in this view. A session-only link selects the focused pane in the active tab. |

```swift
func tabURL(_ tab: CreatedWindow) throws -> URL {
    try SessionLink(sessionID: tab.terminal.sessionID, windowID: tab.windowID).url
}

func parseTab(_ url: URL) throws -> SessionLink {
    guard case .session(let link) = try RexLink(url: url) else {
        throw RexError.invalidArgument
    }
    return link
}
```

A link with an instance ID stops matching after the server restarts. If the specified tab or pane has gone, `resolve(_:)` returns `nil`. [Link format](Sources/RexCore/Links.swift) · [Resolution rules](Sources/RexClient/Links.swift)

## Device pairing

The two sides have different requirements. The **inviting server** can use revision 31. The **joining machine** needs a running Rex server with the revision 34 paired dial route and a CLI that supports `rex pair LINK`. The remote control connection still negotiates revision 31.

### Invite and approve

Use the inviting server's authorized local socket. [Pairing controls](Sources/RexClient/Pairing.swift) return the latest server state.

| On `RexClient` | Result |
| --- | --- |
| `openPairing(name:)` | `(link: PairingLink, status: PairingStatus)`. The optional name labels the server. A new invitation replaces the old one and lasts up to five minutes. |
| `pairingStatus()` | `PairingStatus?`. A missing value means the server or connection does not expose pairing controls. |
| `confirmPairing(_:codeFromDevice:)` | Approve the pending request after checking the six digits. Closes the invitation. |
| `rejectPairing(_:)` | Reject a request and leave the invitation open. |
| `closePairing()` | Stop new requests. Existing paired devices stay paired. |
| `removePairedDevice(_:)` | Revoke a device's access. |

`PairingStatus` contains `state` (`.off`, `.starting`, `.on`), `error`, `openUntil`, `request` and `devices`. A request includes `deviceID`, `name`, `code` and `requestedAt`. A device includes `id`, `name`, `pairedAt` and `connected`.

Poll once per second while the invitation is open. Show the request to the owner. Call this function only after the owner approves the device. Pass the code read from the joining device as a string so leading zeros survive.

```swift
func approve(_ request: PairingStatus.Request, on owner: RexClient,
             codeFromDevice: String) async throws -> PairingStatus {
    try await owner.confirmPairing(request, codeFromDevice: codeFromDevice)
}
```

### Join on macOS

`PairingLink.name` is an optional display name. Both `url` and the `CGImage` returned by `qrCode()` contain a secret. The [CLI helper](Sources/RexClient/PairingCLI.swift) `pairUsingCLI(executable:name:onCode:)` passes the link in process arguments. Use a trusted executable on a trusted Mac. Keep the arguments private.

```swift
#if os(macOS)
func join(_ text: String, executable: URL,
          showCode: @escaping @Sendable (String) -> Void) async throws {
    guard case .pairing(let invitation) = try RexLink(text) else {
        throw RexError.invalidArgument
    }
    try await invitation.pairUsingCLI(
        executable: executable, name: "Studio", onCode: showCode
    )
}
#endif
```

The callback receives six digits. Dispatch UI updates to the main actor. The call waits for the CLI to finish. Rex manages the key and saves the host after approval. The package has no standalone iOS relay client.

### Open a saved pairing

Call `try await joiningClient.pairedHosts()` to list `PairedHost` values with `id`, `label` and `address`. Let the user select a host. The local socket must lead to the server that holds the device key.

```swift
func connectToPairedHost(_ host: PairedHost, localSocket: Endpoint) async throws -> RexClient {
    let endpoint = try Endpoint.paired(host.address, via: localSocket)
    return try await RexClient.connect(to: endpoint)
}
```

A `rex://pair` URL invites a new device. A saved `pair://` address refers to a pairing that already exists. See the [two-server test](Tests/RexTests/PairingLiveTests.swift).

## File transfers

[`ByteStream`](Sources/RexClient/ByteStream.swift) supports one reader and one writer. Each ticket opens one connection.

| Method | What it does |
| --- | --- |
| `client.download(_:from:)` | Begin a terminal file download. Returns `(stream: ByteStream, size: UInt64)`. |
| `client.bytes(ticket:)` | Open a one-use ticket from a block method. |
| `stream.read()` | Return `Data?`. Read until `nil` for end of output. |
| `stream.write(_:)` | Send `Data`. The stream splits large writes into 64 KiB messages. |
| `stream.endInput()` | Signal that the last upload byte has been sent. |
| `stream.waitForCompletion()` | Check the final server status after the transfer. EOF alone does not prove success. |
| `stream.close()` | Stop a transfer early. |

The [download example](README.md#transfer-files) reads plain file bytes. A file system block uses tar archives. This example accepts a block created with `client.newBlock(in: sessionID, flavor: "com.superlogical.fs.fs")` and an archive containing one regular file. Supply the file's size before archiving.

```swift
func uploadOneFile(_ archive: Data, fileSize: UInt64, to path: String,
                   using fs: Block, on client: RexClient) async throws {
    let reply = try await client.call(.fsUploadBegin, on: fs, [
        "ref": .string("upload:" + UUID().uuidString.lowercased()),
        "roots": 1, "entries": 1, "size": .unsigned(fileSize), "path": .string(path)
    ])
    guard let ticket = reply.payload["ticket"]?.string else {
        throw RexError.invalidMessage
    }
    let stream = try await client.bytes(ticket: ticket)
    do {
        try await stream.write(archive)
        try await stream.endInput()
        try await stream.waitForCompletion()
    } catch {
        await stream.close()
        throw error
    }
}
```

For large archives, write successive chunks before calling `endInput()`. Close the file system block when you finish using it. The app chooses paths and validates archive entries before extraction. See the [download and upload round trip](Tests/RexTests/ByteTests.swift).

## Control and block methods

Use these three [client methods](Sources/RexClient/Client.swift) when you need access beyond the Swift helpers. Each accepts a final `timeout: Duration` argument and returns a `Response` with `sequence` and `payload`.

| Interface | Use it for |
| --- | --- |
| `call(_:_:timeout:)` | A [`RexMethod`](Sources/RexCore/Catalog.swift#L2) and a dictionary of arguments. |
| `call(_:on:_:timeout:)` | A [`BlockMethod`](Sources/RexCore/Catalog.swift#L88), a `Block` and block arguments. The client adds the target IDs and wraps the arguments. |
| `request(_:_:timeout:)` | An exact wire method name and its full argument dictionary. The server must support it at the negotiated revision. |

```swift
func inspect(_ block: Block, on client: RexClient) async throws -> (JSON, JSON, SessionView) {
    let status = try await client.call(.serverStatus)
    let process = try await client.call(.terminalProcess, on: block)
    let view = try await client.request("session.view", [
        "session_id": .string(block.sessionID)
    ])
    return (status.payload, process.payload, try view.payload.decode(SessionView.self))
}
```

[`JSON`](Sources/RexCore/JSON.swift) supports objects, arrays, strings, booleans, signed and unsigned integers, floating-point numbers and null. Use `payload["key"]`, `.string`, `.uint`, `.array` or `decode(_:)` with a `Decodable` type.

### Method catalog

The [catalog](Sources/RexCore/Catalog.swift) maps every Swift case to its wire name. Browse `RexMethod.allCases`, `BlockMethod.allCases` and `EventKind.allCases` in code. Revision 31 has 82 control methods, 25 built-in block methods and 30 known event names.

| Area | Examples |
| --- | --- |
| Sessions and layout | `.sessionBootstrap`, `.sessionMoveWindow`, `.sessionTransferWindow`, `.sessionResizePane`, `.sessionZoomBlock`, `.sessionFloatBlock`, `.sessionNewLayer` |
| Clients and actions | `.clientList`, `.clientPerform`, `.clientReply`, `.clientKeymap`, `.clientSetScript`, `.clientUndoClose` |
| Host list and server | `.hostsList`, `.hostsPut`, `.hostsRemove`, `.serverVersion`, `.serverWhoami`, `.serverConfigReload`, `.serverApplePrivacyStatus` |
| Remote access | `.serverPairingOpen`, `.serverPairingRemove`, `.serverTailscaleEnable`, `.serverTailscaleLogin` |
| Discovery and targeting | `.helpAll`, `.blockCreatorList`, `.targetComplete`, `.targetResolve`, `.focusHistoryReverse` |
| Terminal state | `.terminalTitle`, `.terminalSize`, `.terminalModes`, `.terminalPorts`, `.terminalProgramStatus`, `.terminalProgramResumeRecords` |
| Terminal actions | `.terminalClear`, `.terminalReset`, `.terminalSetTheme`, `.terminalClipboardRead`, `.terminalListDir` |
| Files and other blocks | `.fsDownloadBegin`, `.fsUploadBegin`, `.terminalDownloadBegin`, `.terminalUploadBegin`, `.tunnelInfo`, `.onboardingState` |

Use the running server to check arguments and response fields. The [Rex API documentation](https://www.superlogical.com/rex/docs/reference/api) may describe newer revisions.

```sh
rex api list
rex api describe session.new_window --json
rex api describe server.pairing.open --json
```

The client never executes incoming actions automatically. Check the requester and action before sending a reply. [Control tests](Tests/RexTests/ControlTests.swift) show how two clients exchange an action and how to move panes, change layers and undo a close.

## WebSockets

Most apps can use `RexClient` directly. For custom protocol work, [`WebSocket.connect(to:service:)`](Sources/RexTransport/WebSocket.swift) opens a WebSocket for `.control`, `.terminal` or `.bytes`. You provide the Rex handshake for that service.

- `send(_:)` takes `WebSocket.Message.text(String)` or `.binary(Data)`.
- `receive(maximum:)` returns one message. Use a single reader. The default and maximum are 1 MiB.
- `close()` starts a normal close. `abort()` interrupts the connection.

## Recovery

A planned pause and a permanent close have different effects.

1. **Pause.** Stop the reader. Call `await stream.suspend()` on a terminal stream and `await client.suspend()` on the control client. Both keep resume information in memory.
2. **Reconnect.** Use `let replacement = try await client.reconnect()` after suspension or disconnection. Switch to the returned client. A successful reconnect consumes the old client's token.
3. **Resubscribe.** Create a new event subscription. Refresh each attached view. If `replacement.welcome.resumed` is false, attach again.
4. **Resume output.** Call `try await stream.resume()` while the server retains the stream. Read `await stream.retentionMilliseconds` for its retention period. If resume fails, open a new stream and restore a fresh snapshot.

Call `await stream.close()` and `await client.close()` when you are finished. Closing discards the option to resume. If no reconnect token is available, open a new client.

## Errors and limits

The library throws [`RexError`](Sources/RexCore/Protocol.swift). Network, decoding and cancellation errors can also reach the caller.

| Error | What to check |
| --- | --- |
| `invalidArgument` | IDs, link format, dimensions, split ratio and buffer sizes. |
| `server(code:status:message:)` | The server's error code and status. Check permissions and API support. |
| `busy` | A second reader, overlapping work or too many pending requests. |
| `timedOut` | Check server state before retrying. A request may have taken effect. Never replay uncertain terminal input. |
| `eventGap` | Refresh the event subscription and session views. |
| `disconnected`, `closed(code:reason:)` | Check the connection and resume state. |
| `rejected(_:)` | The data handshake failed. Request a fresh ticket or stream. |
| `invalidHandshake`, `invalidMessage`, `invalidSnapshot` | Check protocol compatibility. Discard incomplete decoder state. |
| `limitExceeded` | Check the limits below. Stream large results where possible. |

| Resource | Limit or default |
| --- | --- |
| Pending control requests | 32 per client |
| Control message | Smaller of 1 MiB and the server's advertised limit |
| Request timeout | 15 seconds by default. `openPairing` allows 35 seconds. |
| Events per subscriber | 128 by default, configurable from 1 to 4,096 |
| Screen capture | 64 MiB by default |
| Terminal snapshot | 256 MiB by default |
| Terminal or byte stream data message | 64 KiB |

Keep reconnect tokens, transfer tickets, pairing links, program arguments and terminal content out of logs.

## Tests

Run these commands from the package root.

```sh
swift test
scripts/test-live.sh
scripts/test-live.sh swift test -c release
```

`swift test` runs offline by default. [Local tests](scripts/test-live.sh) use a temporary server, an empty configuration and a private socket. Set `REX_BIN` to the executable path if `rex` is outside your `PATH`.

For iOS, replace `SIMULATOR_ID` with an available simulator ID.

```sh
scripts/test-live.sh xcodebuild -scheme swift-rex-Package \
    -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -parallel-testing-enabled NO test
```

The optional macOS [pairing test](scripts/test-pairing.sh) contacts public relays. It starts two temporary servers, compares the test codes, exchanges terminal data and revokes the device. Set `REX_BIN` to a pairing-capable CLI. Use `REX_OWNER_BIN` to test a different inviting server.

[Back to the README](README.md)
