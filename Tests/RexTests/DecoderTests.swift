import Foundation
import RexCore
import RexTerminal
import Testing

@testable import RexTransport

private let magic = Data("GHOSTSNP".utf8) + Data([1, 0])

private func record(_ tag: UInt8, _ data: Data = Data()) -> Data {
    let prefix = Data([tag, 0, UInt8(data.count), 0, 0, 0])
    var crc = UInt32.max
    for byte in prefix + data {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = crc & 1 == 0 ? crc >> 1 : (crc >> 1) ^ 0x82f6_3b78 }
    }
    return prefix + withUnsafeBytes(of: (~crc).littleEndian) { Data($0) } + data
}

private let snapshot = magic + record(1, Data([27, 92, 0])) + record(5) + record(6)

@Test func everySplitPoint() throws {
    let output = "hi\u{1b}[31m世界\u{1b}[0m"
    let control = "\u{1b}_rex1;42;{\"type\":\"resize\",\"cols\":80,\"rows\":24}\u{1b}\\"
    let invalid = "\u{1b}_rex1;123;{\"type\":\"child_exited\",\"exit_code\":10}\u{1b}\\"
    let other = "\u{1b}_rex1;42;{\"type\":\"future\"}\u{1b}\\"
    let bytes = snapshot + Data((output + invalid + control + other + "more").utf8)
    for split in 0...bytes.count {
        var parser = try TerminalDecoder(nonce: 42)
        let events =
            try parser.consume(bytes.prefix(split)) + parser.consume(bytes.dropFirst(split)) + parser.finish()
        var metadata = [TerminalUpdate]()
        var original = Data()
        var raw = Data()
        for event in events {
            switch event {
            case .snapshot(let data): original.append(data)
            case .output(let data): raw.append(data)
            default: metadata.append(event)
            }
        }
        #expect(original == snapshot)
        #expect(raw == Data((output + "more").utf8))
        #expect(
            metadata == [
                .ready, .snapshotComplete, .resize(columns: 80, rows: 24, cellWidth: 0, cellHeight: 0, owner: nil),
            ])
    }
}

@Test func oneByteMessages() throws {
    var parser = try TerminalDecoder(nonce: 1)
    let wire =
        snapshot
        + Data(
            "\u{1b}_rex1;1;{\"type\":\"theme\",\"scheme\":\"dark\"}\u{1b}\\\u{1b}_rex1;1;{\"type\":\"child_exited\",\"exit_code\":0}\u{1b}\\\u{1b}"
                .utf8)
    let updates = try wire.flatMap { try parser.consume(Data([$0])) }
    #expect(updates.contains(.theme(["type": "theme", "scheme": "dark"])))
    #expect(updates.contains(.childExited(0)))
    #expect(try parser.finish() == [.output(Data([27]))])
}

@Test func invalidSnapshot() throws {
    var bad = snapshot
    bad[21] ^= 1
    for input in [bad, magic + record(6), magic + record(5) + record(5), Data(repeating: 0, count: 10)] {
        var parser = try TerminalDecoder(nonce: 2)
        #expect(throws: RexError.invalidSnapshot) { try parser.consume(input) }
    }
    var parser = try TerminalDecoder(nonce: 2, maximumSnapshotBytes: 32)
    #expect(throws: RexError.limitExceeded) {
        try parser.consume(magic + Data([1, 0, 255, 255, 255, 255, 0, 0, 0, 0]))
    }
    var partial = try TerminalDecoder(nonce: 2)
    _ = try partial.consume(snapshot.dropLast())
    #expect(throws: RexError.invalidSnapshot) { try partial.finish() }
}

@Test func ticketAndResumeEncoding() throws {
    #expect(throws: RexError.invalidHandshake) { try DataWelcome.hello(ticket: "bad") }
    #expect(throws: RexError.rejected(3)) { try DataWelcome(Data([130, 3])) }
    #expect(throws: RexError.invalidHandshake) { try DataWelcome(Data([129]) + Data(repeating: 0, count: 31)) }
    let token = Data(0..<16)
    let welcome = try DataWelcome(
        Data([129]) + token + Data(repeating: 0, count: 7) + Data([1, 0, 0, 0, 0, 0, 0, 0]))
    #expect(welcome.nonce == 1)
    #expect(welcome.resume(at: 0x102) == Data([2]) + token + Data([2, 1, 0, 0, 0, 0, 0, 0]))
    #expect(try DataWelcome.hello(ticket: "AAECAwQFBgcICQoLDA0ODw") == Data([1]) + token)
}

@Test func interruptedControlPreservesOutputAndExit() throws {
    let partial = "\u{1b}_rex1;0;cancelled"
    let exit = "\u{1b}_rex1;42;{\"type\":\"child_exited\",\"exit_code\":0}\u{1b}\\"
    for (interrupt, visible) in [
        ("\u{18}", "VISIBLE"), ("\u{1a}", "VISIBLE"), ("", "\u{1b}[0mVISIBLE"), ("", ""),
    ] {
        let bytes = Data((partial + interrupt + visible + exit).utf8)
        var parser = try TerminalDecoder(nonce: 42)
        _ = try parser.consume(snapshot)
        let updates = try bytes.flatMap { try parser.consume(Data([$0])) } + parser.finish()
        let output = updates.reduce(into: Data()) { data, update in
            if case .output(let bytes) = update { data.append(bytes) }
        }
        #expect(output == Data(visible.utf8))
        #expect(updates.last == .childExited(0))
    }
}
