import CoreGraphics
import Darwin
import Foundation

/// Keeps complete text lines apart from partial input so only full lines count.
struct GuardLineReader {
    private var buffer = Data()

    mutating func append(_ chunk: Data) -> [String] {
        buffer.append(chunk)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            lines.append(String(decoding: lineData, as: UTF8.self))
        }
        return lines
    }
}

/// Client side of the restore guard: starts this executable with `--guard`
/// and writes the full set of disabled display IDs over a stdin pipe.
final class RestoreGuard: RestoreGuardControlling {
    private var process: Process?
    private var pipe: Pipe?

    var isRunning: Bool {
        process?.isRunning ?? false
    }

    func start() throws {
        if process?.isRunning == true { return }
        shutdown()
        guard let executable = Bundle.main.executableURL else {
            throw LumoffError.guardExecutableMissing
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--guard"]
        let pipe = Pipe()
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // A dead guard must not kill the app with SIGPIPE on the next write.
        let writeDescriptor = pipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try process.run()
        } catch {
            throw LumoffError.guardLaunchFailed(error.localizedDescription)
        }
        self.process = process
        self.pipe = pipe
    }

    func record(disabledIDs: Set<CGDirectDisplayID>) throws {
        try start()
        guard let pipe, process?.isRunning == true else {
            throw LumoffError.guardNotRunning
        }
        var line = Self.encode(disabledIDs)
        line.append("\n")
        do {
            try pipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        } catch {
            throw LumoffError.guardWriteFailed(error.localizedDescription)
        }
    }

    /// Closes the pipe. The guard sees EOF and re-enables the last set it read.
    func shutdown() {
        try? pipe?.fileHandleForWriting.close()
        pipe = nil
        process = nil
    }

    static func encode(_ ids: Set<CGDirectDisplayID>) -> String {
        ids.sorted().map(String.init).joined(separator: ",")
    }

    static func parse(line: String) -> Set<CGDirectDisplayID> {
        var result = Set<CGDirectDisplayID>()
        for part in line.split(separator: ",", omittingEmptySubsequences: true) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = UInt32(trimmed) {
                result.insert(value)
            }
        }
        return result
    }

    /// Body of the `--guard` child process. Reads full lines from stdin, keeps
    /// the last full line, and at EOF re-enables that set for up to 10 s.
    static func runGuardProcess() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let displaySystem = LiveDisplaySystem()
        var reader = GuardLineReader()
        var lastSet = Set<CGDirectDisplayID>()

        while true {
            let chunk = FileHandle.standardInput.readData(ofLength: 4096)
            if chunk.isEmpty { break }
            for line in reader.append(chunk) {
                lastSet = parse(line: line)
            }
        }

        if !lastSet.isEmpty {
            let deadline = Date().addingTimeInterval(10)
            var pending = lastSet
            while !pending.isEmpty && Date() < deadline {
                for id in pending {
                    _ = displaySystem.setEnabled(id, true)
                }
                let attemptEnd = min(deadline, Date().addingTimeInterval(0.5))
                repeat {
                    pending = pending.filter { !displaySystem.isActive($0) }
                    if pending.isEmpty { break }
                    // Let CoreGraphics deliver display changes, so isActive is current.
                    CFRunLoopRunInMode(.defaultMode, 0.05, false)
                    Thread.sleep(forTimeInterval: 0.05)
                } while Date() < attemptEnd
            }
        }
        exit(0)
    }
}
