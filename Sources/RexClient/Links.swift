import Foundation
import RexCore

extension RexClient {
    /// Check one saved connection without attaching, changing focus or creating a session.
    public func matchingSession(for link: SessionLink) async throws -> Session? {
        if let instance = link.instanceID {
            let status = try await call(.serverStatus).payload
            guard status["instance_id"]?.string == instance else { return nil }
        }
        return try await sessions().first { $0.id == link.sessionID }
    }
}

extension SessionView {
    /// Resolve a link in a cached view after checking the server instance.
    public func resolve(_ link: SessionLink) -> Block? {
        guard sessionID == link.sessionID else { return nil }
        for window in windows ?? [] {
            if let id = link.windowID {
                guard id == window.id else { continue }
            } else if link.blockID == nil && window.id != activeWindowID {
                continue
            }
            guard let id = link.blockID ?? window.focusedBlockID else { continue }
            if window.layers?.contains(where: { $0.blocks?.contains(where: { $0.id == id }) == true }) == true {
                return Block(sessionID: sessionID, blockID: id)
            }
        }
        return nil
    }
}
