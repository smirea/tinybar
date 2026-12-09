import Foundation

/// A CLI's own usage report, read by running it once (fork ADR 3). Antigravity's `agy usage --json`
/// and Grok's `grok usage --json` both settle their own login, print one JSON report and exit.
enum UsageCommand {
    static let maxOutput = 1 << 20

    struct Failure: Error {
        var stderr: String

        var firstLine: String {
            stderr.split(whereSeparator: \.isNewline).first.map { String($0.prefix(200)) } ?? ""
        }
    }

    /// Runs in a private empty directory, with stdin closed and stderr in a file there (so a chatty
    /// stderr can't block stdout), and kills the whole process group if it hangs. Throws `Failure`
    /// when it exits non-zero or prints nothing.
    static func run(
        _ executable: String, _ arguments: [String], name: String, environment: [String: String] = [:],
        timeout: TimeInterval = 45) throws -> Data
    {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybar-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = workDir
        var env = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
        process.environment = env
        let stdout = Pipe()
        let stderrURL = workDir.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderr.close() }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr

        do { try process.run() } catch { throw ProviderError.unexpected("Could not launch \(name): \(error.localizedDescription)") }
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        // Kill the whole CLI group, including descendants that inherited stdout.
        let watchdog = DispatchWorkItem { kill(target, SIGKILL) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            kill(target, SIGKILL)
            process.waitUntilExit()
        }

        var output = Data()
        let handle = stdout.fileHandleForReading
        while output.count <= maxOutput {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            output.append(chunk)
        }
        guard output.count <= maxOutput else { throw ProviderError.unexpected("\(name) usage report is too large") }
        process.waitUntilExit()
        guard process.terminationReason == .exit else {
            throw ProviderError.unexpected("\(name) usage did not finish in \(Int(timeout))s")
        }
        guard process.terminationStatus == 0, !output.isEmpty else {
            let text = (try? Data(contentsOf: stderrURL)).map { String(decoding: $0.prefix(16 * 1024), as: UTF8.self) } ?? ""
            throw Failure(stderr: text)
        }
        return output
    }
}
