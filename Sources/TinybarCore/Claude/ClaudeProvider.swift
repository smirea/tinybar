import Foundation

/// Claude limits, read through Claude Code itself, and its Banked Resets (SPEC §4, fork ADR 3). With `folder`, the login
/// in that config folder (SPEC §15).
public struct ClaudeProvider: UsageProvider {
    public let id = ProviderID.claude
    private let folder: URL?

    public init(folder: URL? = nil) {
        self.folder = folder
    }

    public func isConfigured() -> Bool {
        ClaudeCredentials.hasStoredLogin(folder: folder)
    }

    public func identity() -> LoginIdentity? {
        ClaudeCredentials.identity(folder: folder)
    }

    public func fetch() async throws -> ProviderSnapshot {
        var snapshot = try await ClaudeCLIUsage.fetch(folder: folder)
        // `get_usage` leaves Banked Resets out. The CLI has just renewed the login if it had to, so
        // the token is fresh; without one, or on any failure, the limits show as they are.
        if snapshot.bankedResets == nil {
            let folder = folder
            let who = identity()
            let login = [folder?.path, who?.email, who?.organization].map { $0 ?? "" }.joined(separator: "\n")
            snapshot.bankedResets = await ClaudeResetGrants.shared.available(for: login) {
                let token = await Task.detached(priority: .utility) { ClaudeCredentials.accessToken(folder: folder) }.value
                guard let token else { throw ProviderError.loginExpired }
                return try await ClaudeUsageAPI.fetchResetGrants(accessToken: token, session: .tinybar)
            }
        }
        return snapshot
    }
}

/// Each login's last known reset grants. The usage endpoint is tightly rate limited and the CLI's own
/// limits come from it too, so the grants, which rarely change, are asked for far less than every poll.
actor ClaudeResetGrants {
    static let shared = ClaudeResetGrants()
    static let interval: TimeInterval = 30 * 60
    static let retryInterval: TimeInterval = 10 * 60

    private var known: [String: ClaudeUsageAPI.ResetGrants] = [:]
    private let backoff = HTTP.Backoff()

    /// The resets usable at `now`, or nil without any. A failed request keeps the last answer.
    func available(
        for login: String, now: Date = Date(),
        fetch: @Sendable () async throws -> ClaudeUsageAPI.ResetGrants?) async -> [BankedReset]?
    {
        if await backoff.permitsRequest(at: now, for: login) {
            // Set before asking, so checks that overlap ask once.
            await backoff.deferRequests(until: now.addingTimeInterval(Self.retryInterval), for: login)
            do {
                known[login] = try await fetch()
                await backoff.deferRequests(until: now.addingTimeInterval(Self.interval), for: login)
            } catch ProviderError.rateLimited(let retryAfter?) {
                await backoff.deferRequests(until: now.addingTimeInterval(retryAfter), for: login)
            } catch {}
        }
        let resets = known[login]?.available(at: now) ?? []
        return resets.isEmpty ? nil : resets
    }
}
