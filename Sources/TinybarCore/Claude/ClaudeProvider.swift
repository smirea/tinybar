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
            snapshot.bankedResets = await ClaudeResetGrants.shared.available(for: loginKey(identity())) {
                guard let token = await accessToken() else { throw ProviderError.loginExpired }
                return try await ClaudeUsageAPI.fetchResetGrants(accessToken: token, session: .tinybar)
            }
        }
        return snapshot
    }

    /// Uses one of this login's Banked Resets (fork ADR 1). No CLI command does this without a
    /// terminal, so it is the one request that changes state Tinybar sends itself.
    public func useBankedReset(grantID: String, attempt: UUID) async throws -> BankedResetOutcome {
        let who = identity()
        guard let organization = who?.organization, !organization.isEmpty else { throw ProviderError.loginExpired }
        var token = await accessToken()
        if token == nil {
            // Has the CLI renew the login.
            _ = try await ClaudeCLIUsage.fetch(folder: folder)
            token = await accessToken()
        }
        guard let token else { throw ProviderError.loginExpired }
        let outcome = try await ClaudeUsageAPI.useBankedReset(
            grantID: grantID, organization: organization, attempt: attempt, accessToken: token, session: .tinybar)
        await ClaudeResetGrants.shared.record(outcome, grantID: grantID, for: loginKey(who))
        return outcome
    }

    private func accessToken() async -> String? {
        let folder = folder
        return await Task.detached(priority: .utility) { ClaudeCredentials.accessToken(folder: folder) }.value
    }

    private func loginKey(_ who: LoginIdentity?) -> String {
        [folder?.path, who?.email, who?.organization].map { $0 ?? "" }.joined(separator: "\n")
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

    /// Takes a used reset off the known ones, rather than spend a request on asking again.
    func record(_ outcome: BankedResetOutcome, grantID: String, for login: String) {
        switch outcome {
        case .reset: known[login]?.spend(grantID)
        case .alreadyRedeemed, .noCredit: known[login]?.spend(grantID, all: true)
        case .nothingToReset, .coolingDown: break
        }
    }
}
