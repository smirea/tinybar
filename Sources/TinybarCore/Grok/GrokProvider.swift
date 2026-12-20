import Foundation

/// Grok limits from `grok usage --json`, the report Grok Build 2.0 prints for its own `/usage`
/// (fork ADR 5). The CLI signs in through cursor.com and renews that login itself, so Tinybar never
/// reads a token, and the x.ai login older CLIs kept is no longer renewed by anything.
public struct GrokProvider: UsageProvider {
    public let id = ProviderID.grok
    private let logins: GrokLogins

    public init() {
        self.init(logins: GrokLogins())
    }

    init(logins: GrokLogins) {
        self.logins = logins
    }

    public func isConfigured() -> Bool {
        logins.cli() != nil && logins.find() != nil
    }

    public func identity() -> LoginIdentity? {
        logins.find().flatMap { login in
            login.email.map { LoginIdentity(email: $0, organization: login.team?.id, organizationName: login.team?.name) }
        }
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let grok = logins.cli(), logins.find() != nil else { throw ProviderError.notConfigured }
        let home = logins.home.path
        let output = try await Task.detached(priority: .utility) {
            do {
                var env = ProcessInfo.processInfo.environment
                env["GROK_HOME"] = home
                return try UsageCommand.run(grok, ["usage", "--json"], name: "grok", environment: env)
            } catch let failure as UsageCommand.Failure {
                throw GrokUsage.failure(failure)
            }
        }.value
        return try GrokUsage.snapshot(fromReport: output)
    }
}

enum GrokUsage {
    static let periodEnded = ProviderError.unexpected("Grok reported a usage period that has already ended")

    /// `status` names what kind of report it is. Only `ok` carries a limit; the others are the
    /// account kinds the CLI 2.0 binary names, none of which has a plan to show.
    struct Report: Decodable {
        var status: String
        var plan: String?
        var period: String?
        var usedPercent: Double?
        var resetsAt: String?
        var payAsYouGo: PayAsYouGo?

        struct PayAsYouGo: Decodable {
            var mode: String?
            var usedCents: Double?
            var limitCents: Double?
        }
    }

    static func snapshot(fromReport data: Data, now: Date = Date()) throws -> ProviderSnapshot {
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else {
            throw ProviderError.unexpected("Unexpected Grok usage report (update the Grok CLI)")
        }
        switch report.status {
        case "ok": break
        case "managedByTeam": throw ProviderError.unexpected("Grok usage is managed by your team")
        case "apiKey": throw ProviderError.unexpected("Grok is signed in with an API key, which has no plan limit")
        case "modelEndpoint": throw ProviderError.unexpected("Grok uses a custom model endpoint, which has no plan limit")
        case "selfMetered": throw ProviderError.unexpected("Grok reports no plan limit for this account")
        case "noBillingData": throw ProviderError.unexpected("Grok has no usage data for this account yet")
        default: throw ProviderError.unexpected("Unexpected Grok usage report: \(report.status.prefix(40))")
        }
        guard let used = report.usedPercent, used.isFinite else {
            throw ProviderError.unexpected("Grok reports no usage limit for this account")
        }
        let resetsAt = report.resetsAt.flatMap(parseISODate)
        // With one Account, nothing else catches this: it would look like a fresh reading resetting "now".
        if let resetsAt, resetsAt <= now { throw periodEnded }
        let window: LimitWindow = switch report.period {
        case "monthly":
            LimitWindow(id: "monthly", title: "Monthly", usedPercent: min(max(used, 0), 100), resetsAt: resetsAt,
                        durationSeconds: LimitWindow.monthSeconds(endingAt: resetsAt))
        default:
            LimitWindow(id: "weekly", title: "Weekly", usedPercent: min(max(used, 0), 100), resetsAt: resetsAt,
                        durationSeconds: 7 * 86400)
        }
        return ProviderSnapshot(provider: .grok, plan: report.plan, windows: [window],
                                extraUsage: extraUsage(report.payAsYouGo), source: .cliProcess, fetchedAt: now)
    }

    /// Pay-as-you-go spend past the plan, in US cents. `disabled` and `noPersonalLimit` have none to show.
    private static func extraUsage(_ payAsYouGo: Report.PayAsYouGo?) -> ExtraUsageSpend? {
        guard let payAsYouGo, payAsYouGo.mode == "limited" || payAsYouGo.mode == "unlimited" else { return nil }
        let used = max(payAsYouGo.usedCents ?? 0, 0) / 100
        let limit = payAsYouGo.mode == "limited" ? payAsYouGo.limitCents.map { max($0, 0) / 100 } : nil
        guard used > 0 || (limit ?? 0) > 0 else { return nil }
        return ExtraUsageSpend(used: used, limit: limit, currency: "USD")
    }

    /// Why `grok usage` printed no report: it says so on stderr and exits non-zero.
    static func failure(_ failure: UsageCommand.Failure) -> ProviderError {
        if failure.stderr.localizedCaseInsensitiveContains("not signed in") { return .loginExpired }
        let line = failure.firstLine
        return .unexpected(line.isEmpty ? "grok exited without a usage report" : "grok usage: \(line)")
    }
}

/// Whose Grok login a folder holds. Only who it is: the CLI reads and renews the tokens itself.
struct GrokLogins: Sendable {
    struct Login: Equatable {
        struct Team: Equatable {
            var id: String
            var name: String?
        }

        var email: String?
        var team: Team?
    }

    /// Grok Build 2.0's cursor.com login, then the x.ai logins the 1.x CLI kept. 2.0 still writes the
    /// x.ai one beside its own, and only that one carries the email.
    static let scopes = ["cursor::session", "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828", "https://accounts.x.ai/sign-in"]

    var home: URL

    func find() -> Login? {
        guard let raw = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let entries = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        else { return nil }
        let logins = Self.scopes.compactMap { entries[$0] as? [String: Any] }.filter { Self.text($0["key"]) != nil }
        guard !logins.isEmpty else { return nil }
        let email = logins.lazy.compactMap { Self.text($0["email"]) }.first
        // As the 1.x CLI told them apart. Every x.ai account has a `team_id`, its own personal one included.
        let team = logins.lazy.compactMap { entry -> Login.Team? in
            guard Self.text(entry["principal_type"])?.caseInsensitiveCompare("team") == .orderedSame,
                  let id = Self.text(entry["team_id"]) else { return nil }
            return Login.Team(id: id, name: Self.text(entry["team_name"]))
        }.first
        return Login(email: email, team: team)
    }

    /// The installer's copy in this folder, then the default folder's, then the login shell's PATH.
    func cli() -> String? {
        let installed = [home, Paths.home.appendingPathComponent(".grok")].map { $0.appendingPathComponent("bin/grok").path }
        return installed.first(where: FileManager.default.isExecutableFile) ?? Paths.locateCLI("grok")
    }

    static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

extension GrokLogins {
    init(env: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(home: Paths.grokHome(env: env))
    }
}
