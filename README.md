# swift-rex

A Swift 6 client for [Rex Server](https://www.superlogical.com/rex/docs). Supports iOS 16 and macOS 13 or later. Uses Foundation, Network and CryptoKit. The package has no external dependencies.

## Connect

Add this repository in Xcode with **File → Add Package Dependencies**. Select the products your target imports. Pin a tested revision.

| Product | API |
| --- | --- |
| RexCore | JSON, errors, events and the [method catalog](Sources/RexCore/Catalog.swift) |
| RexTransport | Secure WebSockets, Unix sockets and injected byte channels |
| RexClient | Sessions, windows, blocks, events, input, transfers and control requests |
| RexTerminal | Ghostty snapshot framing, terminal output, metadata and stream resume |

The example executable lists sessions on a running local server. Supply the socket path reported by `rex server status --json`.

```sh
swift run rex-sessions /path/to/server.sock
```

For a direct network connection, use a [Rex endpoint](https://www.superlogical.com/rex/docs/linux/remote-access) that authenticates the caller, such as a private Tailscale HTTPS listener. The client uses system certificate validation. The server controls access. Never expose an anonymous listener to an untrusted network.

```swift
import RexClient
import RexCore
import RexTransport

func listSessions(host: String) async throws -> [Session] {
    let endpoint = try Endpoint.secure(host: host)
    let client = try await RexClient.connect(to: endpoint)
    do {
        let sessions = try await client.sessions()
        await client.close()
        return sessions
    } catch {
        await client.close()
        throw error
    }
}
```

Use `Endpoint.unix(path:)` for a local socket. For SSH, supply `Endpoint(tunnel:)` with a factory that opens a fresh binary channel to the server socket for each connection. The application verifies the host key and authenticates the user. The channel must preserve byte order, support simultaneous reads and writes, and interrupt pending operations on cancellation or close. Do not allocate a PTY.

## Control sessions

Use full IDs. Labels can change and can match multiple sessions. Creating a session starts its first program. Attach separately to receive events and open streams.

```swift
import RexTerminal

func openTerminal(_ client: RexClient) async throws -> (Block, TerminalStream) {
    let window = try await client.create(label: "example")
    let block = window.terminal
    try await client.attach(block.sessionID)
    _ = try await client.claim(block, mode: .request)
    try await client.resize(block, columns: 100, rows: 30)
    return (block, try await client.terminal(block))
}
```

- Use `client.events()` before attaching. Apply the returned view, then events whose sequence exceeds the reply sequence. Refresh on a gap or a server drop notice. A slow subscriber gets an error when its buffer fills.
- Use `newWindow`, `split`, `blocks`, `focus` and `view` to manage the layout. A block can move to another session. Resolve its current session again if it moves.
- Await each write before sending dependent input. Use `send(.paste(text), to: block)` for paste and `write(_:to:)` for terminal text. A resize takes effect when the server grants size ownership. The resize event carries the effective dimensions.
- Close the stream and detach to leave the program running. Call `destroy` only to end the entire session. Closing the control connection ends its subscriptions.

The client requests API revision 31. Servers must support that revision. The catalog includes 82 control methods, 25 built-in block methods and 30 event names. Common operations have Swift helpers. Use JSON arguments for the full [control API](https://www.superlogical.com/rex/docs/reference/api), block extensions and new methods.

```swift
let status = try await client.call(.serverStatus)
let title = try await client.call(.terminalTitle, on: block)
let response = try await client.request("session.view", ["session_id": .string(block.sessionID)])
```

Inspect `rex api describe METHOD --json` for arguments and results. Treat server events, requests for client actions, clipboard data and filenames as untrusted. The library never executes a requested client action automatically. Keep tickets, reconnect tokens, command text and terminal content out of logs.

## Stream data

Use one reader per stream. Call `try await stream.next()` until it returns nil. Apply each batch in order. The first chunks contain a binary [Ghostty snapshot](https://lib.ghostty.org/vt/guide-snapshots.html). Pass those original bytes to a compatible snapshot decoder. The library checks the version, record sizes, CRC32C and checkpoint order. The renderer validates and restores the terminal state. After the snapshot, process output, resize, theme and child exit updates in order. Discard partial state after a decoding error.

The default snapshot limit is 256 MiB. Chunks arrive incrementally. The control message limit is the smaller of 1 MiB and the server limit. The client permits up to 32 outstanding requests. A text capture defaults to a 64 MiB limit.

For downloads, read the returned byte stream until EOF and check `waitForCompletion()`. For uploads, write the bytes and call `endInput()` before waiting for completion. File system blocks transfer tar data. The application selects paths, checks archive entries and handles local storage. See the [round trip test](Tests/RexTests/ByteTests.swift).

## Recover a connection

1. Stop the old reader. Use `suspend()` for planned interruptions.
2. Use `client.reconnect()` to obtain a replacement client. Subscribe again and refresh views. If `welcome.resumed` is false, attach again.
3. Resume a surviving terminal stream with `stream.resume()` while the server retains it. If the server rejects resume, open a fresh stream and restore its snapshot.
4. Check the server state after a timeout. A lost reply can mean the action already ran. Reuse a creation retry key only for the same operation during the server's retry window. Never replay user input automatically.

Reconnect state stays in memory. The application owns retry timing, credentials, rendering and UI. The package does not implement the Rex device pairing network, an SSH client or a Rex server.

## Tests

```sh
swift test
scripts/test-live.sh
scripts/test-live.sh swift test -c release
```

The first command runs offline tests. Live tests require a compatible Rex executable on PATH or in `REX_BIN`. The script creates a private server, empty configuration and temporary state. It stops the server and removes the temporary directory on exit. It accepts a custom test command for a simulator.

```sh
scripts/test-live.sh xcodebuild -scheme swift-rex-Package \
    -destination 'platform=iOS Simulator,id=SIMULATOR_ID' -parallel-testing-enabled NO test
```

Offline tests check request routing for every catalog entry. Live tests compare method names against the server schema and exercise sessions, layouts, multi-client actions, terminal streams, input, resume and file transfers. They do not exercise every administrative operation or remote network configuration.
