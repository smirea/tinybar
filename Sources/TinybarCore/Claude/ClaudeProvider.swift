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
            let token = await Task.detached(priority: .utility) { ClaudeCredentials.accessToken(folder: folder) }.value
            if let token { snapshot.bankedResets = try? await ClaudeUsageAPI.fetchBankedResets(accessToken: token, session: .tinybar) }
        }
        return snapshot
    }
}
