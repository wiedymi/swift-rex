import Foundation
import RexCore

public struct PairingStatus: Sendable, Decodable {
    public enum State: String, Sendable { case off, starting, on }

    public struct Device: Identifiable, Sendable, Decodable {
        public let id: String
        public let name: String?
        public let pairedAt: String?
        public var connected: Bool { isConnected ?? false }
        private let isConnected: Bool?
        enum CodingKeys: String, CodingKey {
            case id, name
            case pairedAt = "paired_at"
            case isConnected = "connected"
        }
    }

    public struct Request: Sendable, Decodable, CustomStringConvertible {
        public let deviceID: String
        public let name: String?
        public let code: String
        public let requestedAt: String
        public var description: String { "Pairing request (code redacted)" }
        enum CodingKeys: String, CodingKey {
            case deviceID = "device_id"
            case name, code
            case requestedAt = "requested_at"
        }
    }

    public let state: State
    public let error: String?
    public let openUntil: String?
    public let request: Request?
    public let devices: [Device]

    enum CodingKeys: String, CodingKey {
        case state, error
        case openUntil = "open_until"
        case request, devices
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        state = State(rawValue: try fields.decode(String.self, forKey: .state)) ?? .starting
        error = try fields.decodeIfPresent(String.self, forKey: .error)
        openUntil = try fields.decodeIfPresent(String.self, forKey: .openUntil)
        request = try fields.decodeIfPresent(Request.self, forKey: .request)
        devices = try fields.decodeIfPresent([Device].self, forKey: .devices) ?? []
        if let request {
            guard !request.deviceID.isEmpty, request.code.utf8.count == 6,
                request.code.utf8.allSatisfy({ (48...57).contains($0) })
            else { throw RexError.invalidMessage }
        }
    }
}

extension RexClient {
    /// Only a local administrator sees pairing status. Poll once per second while the invitation is open.
    public func pairingStatus() async throws -> PairingStatus? {
        try await call(.serverStatus).payload["pairing"]?.decode(PairingStatus.self)
    }

    /// Opens a new five-minute window and invalidates any previous invitation.
    public func openPairing(name: String? = nil) async throws -> (link: PairingLink, status: PairingStatus) {
        var args: [String: JSON] = [:]
        args["name"] = name.map(JSON.string)
        let payload = try await call(.serverPairingOpen, args, timeout: .seconds(35)).payload
        guard let text = payload["link"]?.string, case .pairing(let link) = try? RexLink(text),
            let status = payload["pairing"]
        else { throw RexError.invalidMessage }
        return (link, try status.decode(PairingStatus.self))
    }

    /// Require the six digits shown on the joining device. A device name is not proof of identity.
    public func confirmPairing(_ request: PairingStatus.Request, codeFromDevice code: String) async throws
        -> PairingStatus
    {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }), request.code == code
        else { throw RexError.invalidArgument }
        return try await changePairing(.serverPairingConfirm, deviceID: request.deviceID)
    }

    public func rejectPairing(_ request: PairingStatus.Request) async throws -> PairingStatus {
        try await changePairing(.serverPairingReject, deviceID: request.deviceID)
    }

    public func removePairedDevice(_ device: PairingStatus.Device) async throws -> PairingStatus {
        try await changePairing(.serverPairingRemove, deviceID: device.id)
    }

    public func closePairing() async throws -> PairingStatus {
        try await changePairing(.serverPairingClose)
    }

    private func changePairing(_ method: RexMethod, deviceID: String? = nil) async throws -> PairingStatus {
        var args: [String: JSON] = [:]
        args["device_id"] = deviceID.map(JSON.string)
        guard let status = try await call(method, args).payload["pairing"] else { throw RexError.invalidMessage }
        return try status.decode(PairingStatus.self)
    }
}

public struct PairedHost: Sendable, Identifiable {
    public let id: String
    public let label: String
    public let address: String
}

extension RexClient {
    /// Saved hosts with a pair:// endpoint. Keys stay on the device where pairing took place.
    public func pairedHosts() async throws -> [PairedHost] {
        let payload = try await call(.hostsList).payload
        guard let hosts = payload["hosts"] else { throw RexError.invalidMessage }
        if hosts == .null { return [] }
        guard let records = hosts.array else { throw RexError.invalidMessage }
        return records.compactMap { record in
            guard let id = record["id"]?.string, let label = record["label"]?.string,
                let address = record["endpoints"]?.array?.compactMap(\.string).first(where: { $0.hasPrefix("pair://") })
            else { return nil }
            return PairedHost(id: id, label: label, address: address)
        }
    }
}
