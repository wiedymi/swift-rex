import Foundation
import RexClient
import RexCore
import RexTransport
import Testing

extension LiveTests {
    @Test func transfer() async throws {
        let client = try await open()
        let target = try await client.create(shell: shell).terminal
        try await client.attach(target.sessionID)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture")
        let fixture = Data(repeating: 0x41, count: 150000)
        try fixture.write(to: file)
        let (stream, size) = try await client.download(file.path, from: target)
        #expect(size == 150000)
        var received = Data()
        while let data = try await stream.read() { received.append(data) }
        try await stream.waitForCompletion()
        #expect(received == fixture)
        let fs = try await client.newBlock(in: target.sessionID, flavor: "com.superlogical.fs.fs")
        let download = try await client.call(
            .fsDownloadBegin, on: fs,
            ["ref": .string("download:" + UUID().uuidString.lowercased()), "paths": [.string(file.path)]])
        let ticket = try #require(download.payload["ticket"]?.string)
        let source = try await client.bytes(ticket: ticket)
        var archive = Data()
        while let data = try await source.read() { archive.append(data) }
        try await source.waitForCompletion()
        let destination = folder.appendingPathComponent("copy")
        let upload = try await client.call(
            .fsUploadBegin, on: fs,
            [
                "ref": .string("upload:" + UUID().uuidString.lowercased()), "roots": 1, "entries": 1,
                "size": 150000, "path": .string(destination.path),
            ])
        let uploadTicket = try #require(upload.payload["ticket"]?.string)
        let sink = try await client.bytes(ticket: uploadTicket)
        try await sink.write(archive)
        try await sink.endInput()
        try await sink.waitForCompletion()
        #expect(try Data(contentsOf: destination) == received)
        try await client.destroy(target.sessionID)
        await client.close()
    }
}
