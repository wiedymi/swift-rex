# swift-rex

A Swift client for [Rex](https://www.superlogical.com/rex/docs) on macOS and iOS. Use it to build a terminal app, reconnect to a running shell, or automate a workspace. Rex runs the programs on the server. Your app decides how to display them.

**Swift 6 · macOS 13+ · iOS 16+ · Rex API revision 31 · No Swift package dependencies**

[Quick start](#quick-start) · [Sessions](#sessions-tabs-and-panes) · [Terminal I/O](#terminal-input-and-output) · [Links](#open-a-session-link) · [Pairing](#pair-devices) · [Files](#transfer-files) · [API reference](API.md)

## Install

In Xcode, choose **File → Add Package Dependencies** and enter `https://github.com/wiedymi/swift-rex.git`. Select the products you import.

| Product | Use it for |
| --- | --- |
| `RexClient` | Connections, sessions, input, screen capture, file transfers and pairing |
| `RexTerminal` | Live terminal output, snapshots and stream resume |
| `RexTransport` | HTTPS, Unix sockets, custom tunnels and paired connections |
| `RexCore` | Links, QR codes, JSON, events, errors and method names |

<details>
<summary>Swift Package Manager configuration</summary>

Add this dependency to your `Package.swift`. The revision pins the library version used by these examples.

```swift
.package(
    url: "https://github.com/wiedymi/swift-rex.git",
    revision: "5575aa7549e6012dc95b97891ebe2e835abc088e"
)
```

Add the products you need to your target's `dependencies` array.

```swift
.product(name: "RexClient", package: "swift-rex"),
.product(name: "RexTransport", package: "swift-rex"),
.product(name: "RexCore", package: "swift-rex"),
.product(name: "RexTerminal", package: "swift-rex")
```

</details>

## Quick start

To try the [example program](Examples/ListSessions/ListSessions.swift) on a Mac, start Rex, clone this repository and run these commands from its root. Use the socket path reported by the first command.

```sh
rex server status --json
swift run rex-sessions /path/to/server.sock
```

Here is the same read-only operation in Swift. It lists sessions and closes the connection even if the request fails.

```swift
import RexClient
import RexTransport

func listSessions(at endpoint: Endpoint) async throws -> [Session] {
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

Choose how to reach the server.

| Connection | Endpoint |
| --- | --- |
| Local socket | `try Endpoint.unix(path: "/path/to/server.sock")` |
| Private HTTPS | `try Endpoint.secure(host: "studio.example.com", port: 443)` |
| SSH | `Endpoint(tunnel: openChannel)` with your own [SSH channel factory](API.md#connections) |
| Already paired | `try Endpoint.paired(host.address, via: localSocket)` |

HTTPS uses system certificate validation. Pass a DNS name without a URL scheme. Configure [server access](https://www.superlogical.com/rex/docs/linux/remote-access) before connecting. Keep anonymous listeners off untrusted networks.

The examples below assume you have an open client. Keep it alive while you work and call `await client.close()` when you finish.

## Sessions, tabs and panes

A **session** is a workspace. A **window** is a tab in that workspace. A **block** can be a terminal pane or a service such as a file transfer.

To open another tab in an existing session, attach to its full ID and call `newWindow`. This example splits the new tab into two panes.

```swift
import RexClient

func addTab(_ client: RexClient, to session: Session) async throws -> CreatedWindow {
    try await client.attach(session.id)
    let tab = try await client.newWindow(in: session.id)
    _ = try await client.split(tab.terminal, toward: .right, ratio: 0.4)
    return tab
}
```

| Goal | Call |
| --- | --- |
| Start a separate workspace | `let first = try await client.create(label: "Build")` |
| Attach to it | `try await client.attach(first.terminal.sessionID)` |
| Inspect the attached layout | `try await client.view(first.terminal.sessionID).view` |
| Leave programs running | `try await client.detach(first.terminal.sessionID)` |
| Close one pane | `try await client.closeBlock(first.terminal)` |
| End the entire session | `try await client.destroy(first.terminal.sessionID)` |

Use IDs for selection. Labels can change or repeat. For a live session browser, [subscribe to events before attaching](API.md#events).

## Terminal input and output

For a one-time screen capture, call `try await client.capture(block)`. Choose `.text`, `.html` or `.vt` with the `format` argument.

For an interactive terminal, open a stream with `let stream = try await client.terminal(block)` after attaching. Pass each update to your renderer in order.

```swift
import RexTerminal

func render(_ stream: TerminalStream, apply: @Sendable (TerminalUpdate) throws -> Void) async throws {
    while let batch = try await stream.next() {
        for update in batch {
            try apply(update)
        }
    }
}
```

Run the reader in one task and send input from another. Call `await stream.close()` when finished.

The initial `.snapshot` chunks contain binary [Ghostty snapshot data](https://lib.ghostty.org/vt/guide-snapshots.html). Your renderer restores that state. After `.snapshotComplete`, feed `.output` bytes to the terminal emulator. See [all update types](API.md#terminal-streams).

When a user takes control of a shared pane, claim it before resizing. The server reports the effective size in a `.resize` update.

```swift
import RexClient
import RexCore

func takeControl(_ client: RexClient, of block: Block) async throws {
    let owner = try await client.claim(block, mode: .take)
    guard let owner, owner == client.welcome.clientID else { return }
    try await client.resize(block, columns: 100, rows: 30)
}
```

Use `try await client.send(.paste(text), to: block)` for a paste and `try await client.write(text, to: block)` for raw text. Await each write before sending dependent input. [More input examples](API.md#input-and-screen-capture)

## Open a session link

A `rex://session` link identifies a session and can select a tab or pane. Check the user's saved connections. Parsing a link never connects to a new host.

```swift
import RexClient
import RexCore

func findPane(_ link: SessionLink, on client: RexClient) async throws -> Block? {
    guard let session = try await client.matchingSession(for: link) else { return nil }
    let snapshot = try await client.attach(session.id)
    return snapshot.view.resolve(link)
}
```

Parse pasted text with `try RexLink(text)` and pass the value from `.session(let link)` to `findPane`. Once a session matches, this example leaves it attached even if the requested pane has closed. [Create and resolve links](API.md#links)

## Pair devices

A `rex://pair` invitation contains a one-time secret. Keep the URL and QR image out of logs and saved settings.

1. **On the server**, call `let invite = try await client.openPairing(name: "Studio")`. Display `try invite.link.qrCode()`.
2. **On the joining Mac**, use `try RexLink(qrCode: image)` or `try RexLink(text)`. Start the pairing request and show the six-digit code.
3. **On the server**, poll `pairingStatus()` once per second while the invitation is open. Compare the code with the joining device before approving it.
4. **After approval**, call `pairedHosts()` on the joining server. Use the saved `pair://` address for future connections.

**Platform support** — Both platforms can parse links, read QR images and manage invitations through an authorized socket. Joining from Swift uses the official Rex CLI on macOS. The CLI receives the secret in its process arguments, which local observers may see. iOS has no standalone pairing tunnel in this package.

[Pairing examples and version requirements](API.md#device-pairing) · [How Rex relays work](https://www.superlogical.com/rex/docs/security/privacy#pairing)

## Transfer files

Use `download(_:from:)` to read a file in chunks without loading the entire file into memory. Supply a destination that your app has already opened for writing.

```swift
import Foundation
import RexClient
import RexCore

func download(_ path: String, from block: Block, using client: RexClient,
              to destination: FileHandle) async throws {
    let (stream, _) = try await client.download(path, from: block)
    do {
        while let chunk = try await stream.read() {
            try destination.write(contentsOf: chunk)
        }
        try await stream.waitForCompletion()
    } catch {
        await stream.close()
        throw error
    }
}
```

The caller closes the file and handles partial downloads. For uploads and directories, see [byte streams and archives](API.md#file-transfers).

## Where to go next

- [API reference](API.md) — Swift methods, data types, defaults and limits.
- [Reconnect after a network change](API.md#recovery) — Replace the client and resume retained streams.
- [Call the Rex API directly](API.md#control-and-block-methods) — Inspect processes, manage hosts, send client actions and use server extensions.
- [Run the tests](API.md#tests) — Offline tests, local server tests, iOS Simulator and optional live pairing.
