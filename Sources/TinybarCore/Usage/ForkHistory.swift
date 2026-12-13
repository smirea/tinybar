import Foundation

/// One response's usage from a history the upstream app doesn't read: Grok Build 2.0's sessions (fork ADR 5).
struct HistoryRecord: Sendable {
    var keys: [String]
    var timestamp: Date
    /// 2 for the response's own time, 1 for its conversation's, 0 for the file's.
    var timestampQuality: Int
    var model: String
    var cwd: String?
    var tokens: TokenCounts
    /// Model calls in `tokens`. A Grok turn sums several, so its Context Band is a call's share.
    var calls: Int64 = 1
}

/// More than any response could use. Keeps a corrupt count from overflowing the sums.
private let maxTokens: Int64 = 1 << 40

// MARK: Antigravity

/// Extra conversation roots beyond upstream's default (`~/.gemini/antigravity-cli`) and added folders:
/// `ANTIGRAVITY_DATA_DIR`, other local Antigravity folders, and T3 Code's Antigravity profiles (fork ADR 4).
enum AntigravityHistory {
    static func extraConversationRoots(
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = Paths.home
    ) -> [URL] {
        let configured = (env["ANTIGRAVITY_DATA_DIR"] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        var roots = configured.isEmpty
            ? ["antigravity", "antigravity-ide", "antigravity-backup"].map { home.appendingPathComponent(".gemini/\($0)", isDirectory: true) }
                + [home.appendingPathComponent(".config/antigravity", isDirectory: true)]
            : configured
        let t3 = home.appendingPathComponent(".t3/userdata/providers/antigravity", isDirectory: true)
        for profile in (try? FileManager.default.contentsOfDirectory(atPath: t3.path)) ?? [] {
            roots.append(t3.appendingPathComponent("\(profile)/antigravity-acp", isDirectory: true))
        }
        let configuredPaths = Set(configured.map(\.path))
        var seen = Set<String>()
        return roots.compactMap { root in
            let nested = root.appendingPathComponent("conversations", isDirectory: true)
            let dir: URL
            if isDirectory(nested) {
                dir = nested
            } else if configuredPaths.contains(root.path), isDirectory(root) {
                dir = root
            } else {
                return nil
            }
            let real = dir.resolvingSymlinksInPath()
            return seen.insert(real.path).inserted ? real : nil
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

// MARK: Grok Build 2.0

/// Grok Build 2.0 (CLI 2.0) keeps each session in `$GROK_HOME/agent-host/sessions/<id>`, its usage
/// in `usage.json`, rewritten whole after each turn, and its folder in `meta.json`. A subagent's
/// usage is its own entry there, a fork copies the turns it carries with their ids, and a 1.x
/// session resumed in 2.0 starts a new file holding only the new turns. No cost is recorded.
enum GrokBuildHistory {
    static func sessionsRoot(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        Paths.grokHome(env: env).appendingPathComponent("agent-host/sessions", isDirectory: true).resolvingSymlinksInPath()
    }

    static func usageFiles(in root: URL) -> [String] {
        let sessions = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return sessions.filter { !$0.hasPrefix(".") }.map { root.appendingPathComponent("\($0)/usage.json").path }
            .filter { FileManager.default.fileExists(atPath: $0) }.sorted()
    }

    private struct Usage: Decodable {
        var turns: [Turn]?

        struct Turn: Decodable {
            var turnId: String?
            var endedAt: String?
            var primaryModelId: String?
            var modelUsage: [String: Tokens]?
        }

        struct Tokens: Decodable {
            var inputTokens: Int64?
            var outputTokens: Int64?
            var cachedReadTokens: Int64?
            var cacheCreationTokens: Int64?
            var modelCalls: Int64?
        }
    }

    private struct Meta: Decodable {
        var workspacePaths: [String]?
    }

    /// Nil when `usage.json` isn't the report expected, so a changed format reads as nothing new.
    static func records(usage: Data, meta: Data?) -> [HistoryRecord]? {
        guard let turns = (try? JSONDecoder().decode(Usage.self, from: usage))?.turns else { return nil }
        let cwd = meta.flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }?.workspacePaths?.first
        var out: [HistoryRecord] = []
        for turn in turns {
            guard let ended = turn.endedAt, let time = parseISODate(ended), let id = turn.turnId ?? turn.endedAt else { continue }
            for (model, t) in turn.modelUsage ?? [:] {
                func count(_ value: Int64?) -> Int64 { min(max(value ?? 0, 0), maxTokens) }
                // Input counts the cached part too, as in the 1.x logs.
                let read = count(t.cachedReadTokens), write = count(t.cacheCreationTokens)
                let tokens = TokenCounts(input: max(0, count(t.inputTokens) - read - write), output: count(t.outputTokens),
                                         cacheWrite: write, cacheRead: read)
                guard !tokens.isZero else { continue }
                out.append(HistoryRecord(
                    keys: ["grok2:\(id):\(model)"], timestamp: time, timestampQuality: 2,
                    model: model.isEmpty ? turn.primaryModelId ?? "grok" : model, cwd: cwd, tokens: tokens,
                    calls: max(t.modelCalls ?? 1, 1)))
            }
        }
        return out
    }

    static func read(usageFile path: String) -> [HistoryRecord]? {
        guard let usage = FileManager.default.contents(atPath: path) else { return nil }
        let meta = FileManager.default.contents(atPath: (path as NSString).deletingLastPathComponent + "/meta.json")
        return records(usage: usage, meta: meta)
    }
}
