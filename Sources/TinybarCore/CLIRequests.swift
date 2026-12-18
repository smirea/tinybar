import Foundation

/// One short-lived CLI process exchanging newline-delimited JSON requests and numbered replies.
/// Keep stdin open until the last reply, since closing it cancels pending ACP requests.
func withCLIRequests<T>(
    executable: String, arguments: [String], name: String, timeout: TimeInterval,
    environment: [String: String] = [:], directory: URL? = nil,
    _ body: (_ send: ([String: Any]) throws -> Void, _ response: (Int) throws -> [String: Any]) throws -> T
) throws -> T {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    var env = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
    process.environment = env
    let stdin = Pipe(), stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
        throw ProviderError.unexpected("Could not prepare \(name) input")
    }

    do { try process.run() } catch { throw ProviderError.unexpected("Could not launch \(name): \(error.localizedDescription)") }
    // Process creates its own group on macOS; include the npm launcher's native child.
    let pid = process.processIdentifier
    let target = getpgid(pid) == pid ? -pid : pid
    defer {
        try? stdin.fileHandleForWriting.close()
        kill(target, SIGKILL)
        process.waitUntilExit()
    }

    // SIGTERM can be ignored; kill the group so inherited stdout handles close too.
    let watchdog = DispatchWorkItem { kill(target, SIGKILL) }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
    defer { watchdog.cancel() }

    func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        do { try stdin.fileHandleForWriting.write(contentsOf: data) }
        catch { throw ProviderError.unexpected("\(name) closed its input") }
    }

    var reader = LineReader(handle: stdout.fileHandleForReading, name: name)
    func response(id: Int) throws -> [String: Any] {
        while let line = try reader.next() {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  (obj["id"] as? NSNumber)?.intValue == id
            else { continue }
            if obj["error"] is [String: Any] {
                // CLI errors can include upstream response bodies or credential details.
                throw ProviderError.unexpected("\(name) request failed")
            }
            return obj
        }
        throw ProviderError.unexpected("\(name) exited without answering")
    }

    return try body(send, response)
}

/// Minimal blocking newline reader over a pipe.
struct LineReader {
    let handle: FileHandle
    let name: String
    private var buffer = Data()

    init(handle: FileHandle, name: String) {
        self.handle = handle
        self.name = name
    }

    mutating func next() throws -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return Data(line)
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                guard !buffer.isEmpty else { return nil }
                defer { buffer.removeAll() }
                return buffer
            }
            buffer.append(chunk)
            guard buffer.count <= 1 << 20 else { throw ProviderError.unexpected("\(name) response is too large") }
        }
    }
}
