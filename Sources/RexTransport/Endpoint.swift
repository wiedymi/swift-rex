import Foundation
import Network
import RexCore

/// A connected full-duplex channel. Writes must complete in order. Closing must
/// interrupt pending operations. Reads and writes must honor task cancellation.
/// Each call to the factory must open a new channel.
public protocol ByteChannel: Sendable {
    func read(maximum: Int) async throws -> Data
    func write(_ data: Data) async throws
    func close() async
}

public struct Endpoint: Sendable {
    enum Route: Sendable { case socket, secure(String), paired(String) }
    let route: Route
    let open: @Sendable () async throws -> any ByteChannel

    /// Supply a tunnel to the remote server's socket, without a PTY.
    public init(tunnel: @escaping @Sendable () async throws -> any ByteChannel) {
        self.route = .socket
        self.open = tunnel
    }

    public static func unix(path: String) throws -> Self {
        guard path.hasPrefix("/"), path.utf8.count < 104, !path.utf8.contains(0) else {
            throw RexError.invalidArgument
        }
        return Self { NetworkChannel(.unix(path: path), parameters: .tcp) }
    }

    /// A DNS name and port for a server with a trusted certificate.
    public static func secure(host: String, port: UInt16 = 443) throws -> Self {
        guard !host.isEmpty, host.utf8.count <= 253,
            host.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46
            }), port > 0, let service = NWEndpoint.Port(rawValue: port)
        else { throw RexError.invalidArgument }
        return Self(route: .secure(port == 443 ? host : "\(host):\(port)")) {
            NetworkChannel(.hostPort(host: .init(host), port: service), parameters: .tls)
        }
    }

    /// Reach an already paired host using the local Rex server's shared tunnel (revision 34+).
    public static func paired(_ address: String, via local: Endpoint) throws -> Self {
        let prefix = "pair://"
        let id = address.dropFirst(prefix.count)
        guard case .socket = local.route, address.hasPrefix(prefix), id.utf8.count == 32,
            id.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw RexError.invalidArgument }
        return Self(route: .paired(id.lowercased()), open: local.open)
    }

    private init(route: Route, open: @escaping @Sendable () async throws -> any ByteChannel) {
        self.route = route
        self.open = open
    }
}

private final class NetworkChannel: ByteChannel {
    private let connection: NWConnection
    init(_ endpoint: NWEndpoint, parameters: NWParameters) {
        connection = NWConnection(to: endpoint, using: parameters)
        connection.start(queue: .global(qos: .userInitiated))
    }
    func close() async { connection.cancel() }
    func write(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        if let error { c.resume(throwing: error) } else { c.resume() }
                    })
            }
        } onCancel: {
            self.connection.cancel()
        }
    }
    func read(maximum: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { bytes, _, _, error in
                    if let bytes, !bytes.isEmpty {
                        c.resume(returning: bytes)
                    } else if let error {
                        c.resume(throwing: error)
                    } else {
                        c.resume(throwing: RexError.disconnected)
                    }
                }
            }
        } onCancel: {
            self.connection.cancel()
        }
    }
}

/// The injected channel must respond to cancellation during connection setup.
package func withDeadline<T: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> T)
    async throws -> T
{
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw RexError.timedOut
        }
        defer { group.cancelAll() }
        guard let value = try await group.next() else { throw CancellationError() }
        return value
    }
}
