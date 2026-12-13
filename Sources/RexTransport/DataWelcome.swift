import Foundation
import RexCore

package struct DataWelcome: Sendable {
    let token: Data
    package let retentionMilliseconds: UInt32
    package let nonce: UInt64
    init(_ bytes: Data) throws {
        let data = Data(bytes)
        if data.count == 2, data[0] == 0x82 { throw RexError.rejected(data[1]) }
        guard data.count == 32, data[0] == 0x81, data[17...19].allSatisfy({ $0 == 0 }) else {
            throw RexError.invalidHandshake
        }
        token = Data(data[1..<17])
        retentionMilliseconds = data.little(20, UInt32.self)
        nonce = data.little(24, UInt64.self)
        guard nonce != 0 else { throw RexError.invalidHandshake }
    }
    package static func hello(ticket: String) throws -> Data {
        let base64 = ticket.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard ticket.utf8.count == 22, let data = Data(base64Encoded: base64 + "=="), data.count == 16 else {
            throw RexError.invalidHandshake
        }
        return Data([1]) + data
    }
    package func resume(at offset: UInt64) -> Data {
        var data = Data([2]) + token
        withUnsafeBytes(of: offset.littleEndian) { data.append(contentsOf: $0) }
        return data
    }
}

extension DataWelcome {
    package static func connect(_ endpoint: Endpoint, service: WebSocket.Service, _ hello: Data) async throws -> (
        WebSocket, DataWelcome
    ) {
        let ws = try await WebSocket.connect(to: endpoint, service: service)
        do {
            return try await withDeadline(.seconds(5)) {
                try await ws.send(.binary(hello))
                guard case .binary(let data) = try await ws.receive(maximum: 32) else {
                    throw RexError.invalidHandshake
                }
                return (ws, try DataWelcome(data))
            }
        } catch {
            await ws.abort()
            throw error
        }
    }

}
extension Data {
    package func little<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
