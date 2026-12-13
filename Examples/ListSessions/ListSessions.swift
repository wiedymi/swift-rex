import Foundation
import RexClient
import RexTransport

/// Read-only example. The server must already be running.
@main struct ListSessions {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else {
            print("Usage: rex-sessions /path/to/server.sock")
            return
        }
        let endpoint = try Endpoint.unix(path: CommandLine.arguments[1])
        let client = try await RexClient.connect(to: endpoint, identity: ["kind": "cli", "name": "rex-sessions"])
        do {
            for session in try await client.sessions() {
                print(session.id, session.label.debugDescription)
            }
            await client.close()
        } catch {
            await client.close()
            throw error
        }
    }
}
