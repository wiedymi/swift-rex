import Foundation
import RexCore

/// Snapshot chunks contain the original bytes, including headers and checkpoints.
/// Validate the terminal's internal state with the renderer's Ghostty decoder.
public enum TerminalUpdate: Equatable, Sendable {
    case snapshot(Data)
    case ready
    case snapshotComplete
    case output(Data)
    case resize(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int, owner: String?)
    case theme(JSON)
    case childExited(Int)
}

public struct TerminalDecoder: Sendable {
    private enum Phase: Sendable {
        case magic, header
        case payload(remaining: Int, expected: UInt32, crc: UInt32)
        case live
    }
    private var phase: Phase = .magic
    private var header = Data()
    private var snapshotSize = 0
    private var ready = false
    private let nonce: String
    private let maximumSnapshotBytes: Int
    private var control = Data()
    private static let prefix = Array("\u{1b}_rex1;".utf8)
    private static let crcTable: [UInt32] = (0..<256).map { i in
        var value = UInt32(i)
        for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0x82f6_3b78) }
        return value
    }
    private static func crc(_ start: UInt32, _ bytes: Data) -> UInt32 {
        bytes.reduce(start) { crc, byte in (crc >> 8) ^ crcTable[Int(UInt8(truncatingIfNeeded: crc) ^ byte)] }
    }
    public init(nonce: UInt64, maximumSnapshotBytes: Int = 256 << 20) throws {
        guard nonce != 0, maximumSnapshotBytes >= 30 else { throw RexError.invalidArgument }
        self.nonce = String(nonce)
        self.maximumSnapshotBytes = maximumSnapshotBytes
    }

    /// Consume a single data message. On a parse error discard the decoder and request a fresh stream.
    public mutating func consume(_ bytes: Data) throws -> [TerminalUpdate] {
        guard bytes.count <= 65536 else { throw RexError.limitExceeded }
        var result = [TerminalUpdate]()
        var index = bytes.startIndex
        var chunkStart = index
        while index < bytes.endIndex {
            switch phase {
            case .magic, .header:
                let n = min(10 - header.count, bytes.endIndex - index)
                guard n <= maximumSnapshotBytes - snapshotSize else { throw RexError.limitExceeded }
                header.append(bytes[index..<(index + n)])
                index += n
                snapshotSize += n
                if header.count != 10 { continue }
                defer { header.removeAll(keepingCapacity: true) }
                if case .magic = phase {
                    guard header.starts(with: "GHOSTSNP".utf8), header[8] == 1, header[9] == 0 else {
                        throw RexError.invalidSnapshot
                    }
                    phase = .header
                    continue
                }
                let tag = header.little(0, UInt16.self)
                let length = Int(header.little(2, UInt32.self))
                let expected = header.little(6, UInt32.self)
                let crc = Self.crc(.max, header.prefix(6))
                guard length <= maximumSnapshotBytes - snapshotSize else { throw RexError.limitExceeded }
                if tag == 5 || tag == 6 {
                    guard length == 0, ~crc == expected, ready == (tag == 6) else {
                        throw RexError.invalidSnapshot
                    }
                    result.append(.snapshot(Data(bytes[chunkStart..<index])))
                    chunkStart = index
                    ready = true
                    result.append(tag == 5 ? .ready : .snapshotComplete)
                    phase = tag == 5 ? .header : .live
                } else if length > 0 {
                    phase = .payload(remaining: length, expected: expected, crc: crc)
                } else if ~crc != expected {
                    throw RexError.invalidSnapshot
                }
            case .payload(let remaining, let expected, let previous):
                let n = min(remaining, bytes.endIndex - index)
                let crc = Self.crc(previous, bytes[index..<(index + n)])
                index += n
                snapshotSize += n
                if remaining == n {
                    guard ~crc == expected else { throw RexError.invalidSnapshot }
                    phase = .header
                } else {
                    phase = .payload(remaining: remaining - n, expected: expected, crc: crc)
                }
            case .live:
                try parseLive(bytes[index...], into: &result)
                return result
            }
        }
        if chunkStart < index { result.append(.snapshot(Data(bytes[chunkStart..<index]))) }
        return result
    }

    public mutating func finish() throws -> [TerminalUpdate] {
        guard case .live = phase else { throw RexError.invalidSnapshot }
        guard control.count < Self.prefix.count else { throw RexError.invalidMessage }
        defer { control.removeAll() }
        return control.isEmpty ? [] : [.output(control)]
    }

    private mutating func parseLive(_ bytes: Data, into result: inout [TerminalUpdate]) throws {
        var output = Data()
        for byte in bytes {
            if control.count >= Self.prefix.count {
                // CAN and SUB cancel an APC. ESC starts a new sequence unless it ends this one.
                if byte == 0x18 || byte == 0x1a {
                    control.removeAll(keepingCapacity: true)
                    continue
                }
                if control.last == 0x1b, byte != 0x5c {
                    control.removeAll(keepingCapacity: true)
                    control.append(0x1b)
                }
            }
            if control.count < Self.prefix.count {
                if byte == Self.prefix[control.count] {
                    control.append(byte)
                    continue
                }
                if !control.isEmpty {
                    output.append(control)
                    control.removeAll(keepingCapacity: true)
                }
                if byte == 27 { control.append(byte) } else { output.append(byte) }
                continue
            }
            guard control.count < 1 << 20 else { throw RexError.limitExceeded }
            if byte == 92, control.last == 27 {
                defer { control.removeAll(keepingCapacity: true) }
                let body = control.dropFirst(Self.prefix.count).dropLast()
                guard let split = body.firstIndex(of: 59), body[..<split].elementsEqual(nonce.utf8) else {
                    continue
                }
                let data = try JSONDecoder().decode(JSON.self, from: body[(split + 1)...])
                guard let type = data["type"]?.string else { throw RexError.invalidMessage }
                if !output.isEmpty {
                    result.append(.output(output))
                    output.removeAll()
                }
                switch type {
                case "resize":
                    func size(_ key: String, optional: Bool = false) throws -> Int {
                        if optional, data[key] == nil { return 0 }
                        guard let n = data[key]?.uint, n <= 65535, optional || n > 0 else {
                            throw RexError.invalidMessage
                        }
                        return Int(n)
                    }
                    result.append(
                        .resize(
                            columns: try size("cols"), rows: try size("rows"),
                            cellWidth: try size("cell_width_px", optional: true),
                            cellHeight: try size("cell_height_px", optional: true),
                            owner: data["owner"]?.string))
                case "theme": result.append(.theme(data))
                case "child_exited":
                    guard case .integer(let code) = data["exit_code"], let value = Int(exactly: code) else {
                        throw RexError.invalidMessage
                    }
                    result.append(.childExited(value))
                default: break
                }
            } else {
                control.append(byte)
            }
        }
        if !output.isEmpty { result.append(.output(output)) }
    }
}
