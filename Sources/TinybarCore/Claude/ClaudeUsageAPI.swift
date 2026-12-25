import Foundation

/// Read-only calls to the endpoints Claude Code itself uses for `/usage`.
enum ClaudeUsageAPI {
    static let baseURL = URL(string: "https://api.anthropic.com")!
    static let betaHeader = "oauth-2025-04-20"

    // MARK: Wire types

    struct UsageResponse: Decodable {
        var fiveHour: Window?
        var sevenDay: Window?
        var sevenDayOpus: Window?
        var sevenDaySonnet: Window?
        var extraUsage: ExtraUsage?
        var limits: [LimitEntry]?
        /// Saved "Reset for free" grants, present when asked for with `cedar_ember=1`.
        var resetGrants: ResetGrants?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
            case extraUsage = "extra_usage"
            case limits
            case resetGrants = "cedar_ember"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fiveHour = try? c.decodeIfPresent(Window.self, forKey: .fiveHour)
            sevenDay = try? c.decodeIfPresent(Window.self, forKey: .sevenDay)
            sevenDayOpus = try? c.decodeIfPresent(Window.self, forKey: .sevenDayOpus)
            sevenDaySonnet = try? c.decodeIfPresent(Window.self, forKey: .sevenDaySonnet)
            extraUsage = try? c.decodeIfPresent(ExtraUsage.self, forKey: .extraUsage)
            limits = (try? c.decodeIfPresent([CodexUsageAPI.Lossy<LimitEntry>].self, forKey: .limits))?.compactMap(\.value)
            resetGrants = try? c.decodeIfPresent(ResetGrants.self, forKey: .resetGrants)
        }
    }

    /// Claude's Banked Resets. Grant ids are redemption handles, sent back only when the user uses one.
    struct ResetGrants: Decodable, Sendable {
        var eligible: Bool
        var grants: [CodexUsageAPI.Lossy<Grant>]

        struct Grant: Decodable, Sendable {
            var id: String?
            var label: String?
            /// The windows it refills, by their usage keys.
            var clears: [String]?
            var usableNow: Bool?
            var resetsLeft: Int
            var startsAt: String?
            var endsAt: String?
            /// Required: a grant whose pause state is unknown isn't counted.
            var paused: Bool

            enum CodingKeys: String, CodingKey {
                case id, label, clears
                case usableNow = "usable_now"
                case resetsLeft = "resets_left"
                case startsAt = "starts_at"
                case endsAt = "ends_at"
                case paused
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                // Display text only: a malformed label must not drop the reset.
                label = try? c.decodeIfPresent(String.self, forKey: .label)
                id = (try? c.decodeIfPresent(String.self, forKey: .id))
                    .flatMap { $0.range(of: "^[a-z0-9_-]{1,40}$", options: .regularExpression) == nil ? nil : $0 }
                clears = try? c.decodeIfPresent([String].self, forKey: .clears)
                usableNow = try? c.decodeIfPresent(Bool.self, forKey: .usableNow)
                resetsLeft = try c.decode(Int.self, forKey: .resetsLeft)
                startsAt = try c.decodeIfPresent(String.self, forKey: .startsAt)
                endsAt = try c.decodeIfPresent(String.self, forKey: .endsAt)
                paused = try c.decode(Bool.self, forKey: .paused)
            }
        }

        mutating func spend(_ grantID: String, all: Bool = false) {
            for i in grants.indices where grants[i].value?.id == grantID {
                let left = grants[i].value?.resetsLeft ?? 0
                grants[i].value?.resetsLeft = all ? 0 : left - 1
            }
        }

        /// One entry per reset still usable at `now`: a grant with two left counts twice.
        func available(at now: Date) -> [BankedReset] {
            guard eligible else { return [] }
            var out: [BankedReset] = []
            for case let grant? in grants.map(\.value) where !grant.paused && grant.resetsLeft > 0 {
                let starts = grant.startsAt.flatMap(parseISODate)
                let ends = grant.endsAt.flatMap(parseISODate)
                if grant.startsAt != nil && starts == nil || grant.endsAt != nil && ends == nil { continue }
                if let starts, starts > now { continue }
                if let ends, ends <= now { continue }
                // An implausible count is malformed rather than a reason to draw 10,000 rows.
                guard grant.resetsLeft <= 50 - out.count else { return [] }
                let plain = grant.clears?.contains { $0 == "five_hour" || $0 == "seven_day" } ?? true
                for n in 0..<grant.resetsLeft {
                    out.append(BankedReset(
                        // Stable while others are used, so a row keeps its state.
                        id: grant.id.map { "\($0)#\(n)" } ?? "claude-\(out.count)",
                        title: grant.label, status: "available", expiresAt: ends,
                        grantID: grant.usableNow == true ? grant.id : nil, isModelSpecific: !plain))
                }
            }
            return out
        }
    }

    struct Window: Decodable {
        /// Already a percentage, 0–100.
        var utilization: Double?
        var resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    /// Newer shape for model-scoped weekly limits.
    struct LimitEntry: Decodable {
        var kind: String?
        var group: String?
        var percent: Double?
        var resetsAt: String?
        var scope: Scope?

        /// The model the limit is scoped to. Nil without one, and for "All models", which is the
        /// plain weekly window again.
        var modelName: String? {
            guard let model = scope?.model else { return nil }
            let id = model.id ?? ""
            if model.displayName?.lowercased() == "all models" || id == "all-models" || id.hasSuffix("-all-models") {
                return nil
            }
            return [model.displayName, model.id]
                .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
        }

        struct Scope: Decodable {
            var model: Model?
        }

        struct Model: Decodable {
            var id: String?
            var displayName: String?
            enum CodingKeys: String, CodingKey {
                case id
                case displayName = "display_name"
            }
        }

        enum CodingKeys: String, CodingKey {
            case kind, group, percent, scope
            case resetsAt = "resets_at"
        }
    }

    struct ExtraUsage: Decodable {
        var isEnabled: Bool?
        var monthlyLimit: Double?
        var usedCredits: Double?
        var currency: String?

        enum CodingKeys: String, CodingKey {
            case isEnabled = "is_enabled"
            case monthlyLimit = "monthly_limit"
            case usedCredits = "used_credits"
            case currency
        }
    }

    // MARK: Requests

    static func fetchUsage(accessToken: String, session: URLSession) async throws -> UsageResponse {
        let data = try await withResetGrants(usageURL) { url, passing in
            try await HTTP.send(usageRequest(url, accessToken: accessToken), session: session, providerName: "Claude", passing: passing)
        }
        do {
            return try JSONDecoder().decode(UsageResponse.self, from: data)
        } catch {
            throw ProviderError.unexpected("Unexpected Claude usage response")
        }
    }

    /// Only the Banked Resets, for a login whose limits come from the CLI.
    static func fetchResetGrants(accessToken: String, session: URLSession) async throws -> ResetGrants? {
        let data = try await HTTP.send(
            usageRequest(resetGrantsURL(usageURL), accessToken: accessToken), session: session, providerName: "Claude")
        return try JSONDecoder().decode(UsageResponse.self, from: data).resetGrants
    }

    private struct ClaimResponse: Decodable {
        var result: String
    }

    /// Uses one Banked Reset, with the request Claude Code's `/limit-reset` sends. `attempt` lets a
    /// retried request count once.
    static func useBankedReset(
        grantID: String, organization: String, attempt: UUID, accessToken: String, session: URLSession) async throws -> BankedResetOutcome
    {
        let url = baseURL.appendingPathComponent("api/organizations").appendingPathComponent(organization)
            .appendingPathComponent("reset_rate_limits")
        var request = usageRequest(url, accessToken: accessToken)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(
            ["program": "cedar_ember", "grant_id": grantID, "request_id": attempt.uuidString.lowercased()])
        let data = try await HTTP.send(request, session: session, providerName: "Claude")
        switch (try? JSONDecoder().decode(ClaimResponse.self, from: data))?.result {
        case "reset": return .reset
        case "not_limited": return .nothingToReset
        case "already_used": return .alreadyRedeemed
        case "ineligible": return .noCredit
        case "cooldown": return .coolingDown
        default: throw ProviderError.unexpected("Couldn't confirm the reset. Check your limits, then try again.")
        }
    }

    private static let usageURL = baseURL.appendingPathComponent("api/oauth/usage")

    private static func usageRequest(_ url: URL, accessToken: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func resetGrantsURL(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "cedar_ember", value: "1")]
        return components.url!
    }

    /// Asks a usage endpoint to include Banked Resets (`cedar_ember=1`, as claude.ai does). An
    /// account the query isn't open to gets 400 or 403; then the plain request is sent once, so
    /// the limits still show. `send` throws `HTTP.Status` for the codes it's given.
    static func withResetGrants(
        _ url: URL, send: (URL, Set<Int>) async throws -> Data) async throws -> Data
    {
        do {
            return try await send(resetGrantsURL(url), [400, 403])
        } catch is HTTP.Status {
            return try await send(url, [])
        }
    }

    /// Matches the official CLI's User-Agent, using the installed Claude Code version when known.
    /// The server reads the surface from it: any other shape gets `cedar_ember` back as
    /// ineligible (`"ineligible_reason": "surface"`), with no grants.
    static var userAgent: String {
        "claude-cli/\(ClaudeCodeVersion.installed ?? "2.1.0") (external, cli)"
    }

    // MARK: Mapping

    static func snapshot(from usage: UsageResponse, plan: String?, now: Date = Date()) -> ProviderSnapshot {
        var windows: [LimitWindow] = []

        func add(_ w: Window?, id: String, title: String, seconds: Int, modelSpecific: Bool) {
            guard let w, let util = w.utilization else { return }
            windows.append(LimitWindow(
                id: id, title: title,
                usedPercent: min(max(util, 0), 100),
                resetsAt: w.resetsAt.flatMap(parseISODate),
                durationSeconds: seconds,
                isModelSpecific: modelSpecific))
        }

        add(usage.fiveHour, id: "session", title: "5-hour", seconds: 5 * 3600, modelSpecific: false)
        add(usage.sevenDay, id: "weekly", title: "Weekly", seconds: 7 * 86400, modelSpecific: false)

        // Prefer the newer scoped `limits` list; fall back to the flat per-model fields. As in
        // CodexBar, `is_active` isn't a filter: Fable's weekly limit is enforced yet reports false.
        var scopedIDs: Set<String> = []
        for entry in usage.limits ?? [] where entry.kind == "weekly_scoped" {
            guard let name = entry.modelName, let used = entry.percent else { continue }
            let id = "\(name.lowercased().replacingOccurrences(of: " ", with: "-"))-weekly"
            guard scopedIDs.insert(id).inserted else { continue }
            windows.append(LimitWindow(
                id: id, title: "\(name) Weekly",
                usedPercent: min(max(used, 0), 100),
                resetsAt: entry.resetsAt.flatMap(parseISODate),
                durationSeconds: 7 * 86400,
                isModelSpecific: true))
        }
        if scopedIDs.isEmpty {
            add(usage.sevenDayOpus, id: "opus-weekly", title: "Opus Weekly", seconds: 7 * 86400, modelSpecific: true)
            add(usage.sevenDaySonnet, id: "sonnet-weekly", title: "Sonnet Weekly", seconds: 7 * 86400, modelSpecific: true)
        }

        var extra: ExtraUsageSpend?
        if let e = usage.extraUsage, e.isEnabled == true, let used = e.usedCredits {
            // The API reports credits in cents.
            extra = ExtraUsageSpend(used: used / 100, limit: e.monthlyLimit.map { $0 / 100 }, currency: e.currency ?? "USD")
        }
        let banked = usage.resetGrants?.available(at: now) ?? []
        return ProviderSnapshot(
            provider: .claude, plan: plan, windows: windows,
            bankedResets: banked.isEmpty ? nil : banked, extraUsage: extra, fetchedAt: now)
    }
}

/// Claude Code's version from its install, for the User-Agent. Read once, no process spawn.
enum ClaudeCodeVersion {
    static let installed: String? = {
        let fm = FileManager.default
        // Native installer keeps versions under ~/.local/share/claude/versions/<semver>.
        let versionsDir = Paths.home.appendingPathComponent(".local/share/claude/versions")
        if let names = try? fm.contentsOfDirectory(atPath: versionsDir.path) {
            let versions = names.filter { $0.first?.isNumber == true }
            if let newest = versions.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) {
                return newest
            }
        }
        // npm global install.
        for prefix in ["/opt/homebrew/lib", "/usr/local/lib"] {
            let pkg = URL(fileURLWithPath: "\(prefix)/node_modules/@anthropic-ai/claude-code/package.json")
            if let data = try? Data(contentsOf: pkg),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let v = json["version"] as? String
            {
                return v
            }
        }
        return nil
    }()
}
