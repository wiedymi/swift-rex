#if os(macOS)
import Foundation
import RexCore

extension PairingLink {
    /// Start a pairing request with an installed Rex CLI that supports 'rex pair LINK'.
    /// Rex manages the device key and saves the host. The CLI requires the temporary
    /// invitation in its process arguments, which local process observers may see.
    /// Use a trusted executable and a trusted machine. Never log the arguments.
    public func pairUsingCLI(
        executable: URL, name: String, onCode: @escaping @Sendable (String) -> Void
    ) async throws {
        guard executable.isFileURL, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            name.utf8.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw RexError.invalidArgument }

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--autostart=false", "--color=never", "pair", "--name", name, url.absoluteString,
        ]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let (exit, completion) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = {
            completion.yield($0.terminationStatus)
            completion.finish()
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do { try process.run() } catch { throw RexError.disconnected }
            defer {
                if process.isRunning { process.terminate() }
                try? output.fileHandleForReading.close()
            }
            try Task.checkCancellation()
            var receivedCode = false
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                // The joining command has no JSON mode. Do not forward raw command output.
                guard !receivedCode, line.hasPrefix("Code: ") else { continue }
                let code = line.dropFirst(6).filter { $0 != " " }
                guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
                    throw RexError.invalidMessage
                }
                receivedCode = true
                onCode(code)
            }
            var iterator = exit.makeAsyncIterator()
            let status = await iterator.next()
            try Task.checkCancellation()
            guard status == 0, receivedCode else { throw RexError.disconnected }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
#endif
