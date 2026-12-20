import Foundation

/// Gemini limits via the Antigravity CLI (`agy`). Google stopped serving Gemini CLI OAuth to
/// individual, AI Pro and Ultra accounts in June 2026; Antigravity is where those quotas live now.
///
/// Source: a short-lived `agy usage --json`, the quota probe Antigravity added in 1.5.22. No model
/// turn, no tokens spent; it uses and refreshes the CLI's own login and exits. Same shape as the
/// `codex app-server` fallback: Tinybar never touches Google tokens itself. The older `agy -p /usage`
/// route opens an interactive Google sign-in when logged out instead of failing.
public struct GeminiProvider: UsageProvider {
    public let id = ProviderID.gemini

    public init() {}

    public func isConfigured() -> Bool {
        AntigravityCLI.locate() != nil
            && FileManager.default.fileExists(atPath: AntigravityCLI.stateDir.path)
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let executable = AntigravityCLI.locate() else { throw ProviderError.notConfigured }
        return try await Task.detached(priority: .utility) {
            try AntigravityCLI.readSnapshot(executable: executable)
        }.value
    }
}

enum AntigravityCLI {
    static var stateDir: URL { Paths.home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true) }

    static func locate() -> String? {
        Paths.locateCLI("agy")
    }

    static func readSnapshot(
        executable: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ProviderSnapshot {
        var env = environment
        let fileOnly = env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] != nil || env["AGY_ACP_FORCE_FILE_STORAGE"] != nil
        var snapshot: ProviderSnapshot
        do {
            snapshot = try runUsage(executable: executable, environment: env)
        } catch ProviderError.loginExpired where fileOnly {
            // Launching from an Antigravity agent can force file storage even when the CLI's
            // renewable login is in Keychain. Let agy try its normal store before asking for sign-in.
            env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = nil
            env["AGY_ACP_FORCE_FILE_STORAGE"] = nil
            // T3 Code also sets this sentinel to force file storage on older CLIs.
            if env["SSH_CONNECTION"] == "127.0.0.1 0 127.0.0.1 0" { env["SSH_CONNECTION"] = nil }
            snapshot = try runUsage(executable: executable, environment: env)
        }
        // Only ask ACP after usage confirms a login. Older CLIs can report limits without a tier.
        snapshot.plan = try? readPlan(executable: executable, environment: env)
        return snapshot
    }

    /// ACP returns the tier with authentication, before any session or model turn.
    private static func readPlan(executable: String, environment: [String: String]) throws -> String? {
        var env = environment
        env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
        return try StdioRPC.run(
            name: "agy acp", executable: executable, arguments: ["acp", "--disable-telemetry"],
            environment: env, directory: FileManager.default.temporaryDirectory, timeout: 5
        ) { rpc in
            try rpc.send(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                          "params": ["protocolVersion": 1, "clientCapabilities": [String: Any]()]])
            _ = try rpc.response(id: 1)
            try rpc.send(["jsonrpc": "2.0", "id": 2, "method": "authenticate",
                          "params": ["methodId": "oauth-personal"]])
            guard let result = try rpc.response(id: 2)["result"] as? [String: Any],
                  let meta = result["_meta"] as? [String: Any],
                  let agy = meta["antigravity"] as? [String: Any],
                  let tier = agy["tier"] as? [String: Any] else { return nil }
            return planName(id: tier["id"] as? String, name: tier["name"] as? String)
        }
    }

    static func planName(id: String?, name: String?) -> String? {
        // Both Ultra subscriptions have the same display name.
        switch id {
        case "g1-ultra-tier": "Google AI Ultra 20x"
        case "g1-ultra-lite-tier": "Google AI Ultra 5x"
        case "g1-pro-tier": "Google AI Pro"
        case "g1-plus-tier": "Google AI Plus"
        case "free-tier": "Free"
        default: name
        }
    }

    // MARK: Report

    struct Report: Decodable {
        var status: String?
        var response: String?
        var command: Command?

        struct Command: Decodable {
            var name: String?
            var data: DataBlock?
        }

        struct DataBlock: Decodable {
            var groups: [Group]?
        }

        struct Group: Decodable {
            var name: String
            var buckets: [Bucket]?
        }

        struct Bucket: Decodable {
            var id: String?
            var name: String?
            var window: String?
            var remainingFraction: Double?
            var resetTime: String?

            enum CodingKeys: String, CodingKey {
                case id, name, window
                case remainingFraction = "remaining_fraction"
                case resetTime = "reset_time"
            }
        }
    }

    /// Groups as Antigravity reports them: "Gemini Models" is the Gemini quota; "Claude and GPT
    /// models" is Antigravity's separate allowance for third-party models, shown as model-specific.
    static func snapshot(fromUsageReport data: Data, now: Date = Date()) throws -> ProviderSnapshot {
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else {
            throw ProviderError.unexpected("agy returned no usage report (update Antigravity CLI)")
        }
        guard report.status == "SUCCESS", report.command?.name == "usage",
              let groups = report.command?.data?.groups, !groups.isEmpty
        else {
            let text = (report.response ?? "").lowercased()
            if ["sign in", "log in", "login", "auth", "credential"].contains(where: text.contains) {
                throw ProviderError.loginExpired
            }
            throw ProviderError.unexpected("agy usage report failed")
        }

        var windows: [LimitWindow] = []
        for group in groups {
            let isGemini = group.name.lowercased().hasPrefix("gemini")
            let prefix = isGemini ? nil : "third-party"
            let label = isGemini ? nil : "Claude & GPT"
            for bucket in group.buckets ?? [] {
                guard let fraction = bucket.remainingFraction else { continue }
                let seconds: Int? = switch bucket.window {
                case "5h": 5 * 3600
                case "weekly": 7 * 86400
                default: nil
                }
                let kind = WindowKind(durationSeconds: seconds)
                // A bucket nobody has used yet reports the Unix epoch: its window hasn't started.
                let resetsAt = bucket.resetTime.flatMap(parseISODate).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                let base = kind.idComponent ?? bucket.id ?? bucket.window ?? "limit"
                let title = WindowKind.title(durationSeconds: seconds)
                windows.append(LimitWindow(
                    id: prefix.map { "\($0)-\(base)" } ?? base,
                    title: label.map { "\($0) \(title)" } ?? title,
                    usedPercent: min(max((1 - fraction) * 100, 0), 100),
                    resetsAt: resetsAt,
                    durationSeconds: seconds,
                    isModelSpecific: !isGemini))
            }
        }
        // Gemini first, 5-hour before weekly, like the other cards.
        windows.sort { a, b in
            if a.isModelSpecific != b.isModelSpecific { return !a.isModelSpecific }
            return (a.durationSeconds ?? .max) < (b.durationSeconds ?? .max)
        }
        return ProviderSnapshot(provider: .gemini, plan: nil, windows: windows, source: .cliProcess, fetchedAt: now)
    }

    // MARK: Process

    static let minimumVersion = "1.5.22"

    /// Reads why `agy usage` printed no report: it says so on stderr and exits non-zero.
    static func failure(stderr: String) -> ProviderError {
        if stderr.localizedCaseInsensitiveContains("please sign in") { return .loginExpired }
        if stderr.contains(#"unexpected argument "usage""#) {
            return .unexpected("Update Antigravity CLI to \(minimumVersion) or newer to see limits")
        }
        let line = stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return .unexpected(line.isEmpty ? "agy exited without a usage report" : "agy usage: \(line.prefix(200))")
    }

    static func runUsage(
        executable: String, environment: [String: String] = ProcessInfo.processInfo.environment, timeout: TimeInterval = 45
    ) throws -> ProviderSnapshot {
        do {
            // The log flag is a global one, so it has to come before the subcommand; agy otherwise
            // writes a per-run log file on every poll.
            let data = try UsageCommand.run(
                executable, ["--log-file", "/dev/null", "usage", "--json"], name: "agy", environment: environment, timeout: timeout)
            return try snapshot(fromUsageReport: data)
        } catch let failure as UsageCommand.Failure {
            throw Self.failure(stderr: failure.stderr)
        }
    }
}
