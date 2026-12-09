import Foundation
@testable import TinybarCore
import Testing

// `grok usage --json` as CLI 2.0.15 printed it for an Ultra plan on 2026-12-09. The other statuses
// and pay-as-you-go modes are the names in the 2.0.15 binary.

private let now = parseISODate("2026-12-09T14:30:00Z")!

private func report(_ fields: String) throws -> ProviderSnapshot {
    try GrokUsage.snapshot(fromReport: Data("{\(fields)}".utf8), now: now)
}

private let live = #""status":"ok","plan":"Ultra","period":"weekly","usedPercent":0.039714775701778136,"resetsAt":"2026-12-16T09:21:03Z","payAsYouGo":{"mode":"disabled"},"partialFailure":null"#

@Test func grokUsageReportIsOneWindowForThePlan() throws {
    let s = try report(live)
    #expect(s.plan == "Ultra" && s.windows.count == 1 && s.extraUsage == nil)
    let w = try #require(s.windows.first)
    #expect(w.id == "weekly" && w.durationSeconds == 7 * 86400)
    #expect(abs(w.usedPercent - 0.0397) < 0.001, "usedPercent is a percent, not a fraction")
    #expect(w.resetsAt == parseISODate("2026-12-16T09:21:03Z"))
    let monthly = try report(#""status":"ok","period":"monthly","usedPercent":140,"resetsAt":"2026-12-31T00:00:00Z""#)
    #expect(monthly.windows.first?.id == "monthly" && monthly.windows.first?.usedPercent == 100)
}

@Test func grokReportsWithoutAPlanLimitAreNoReading() {
    for status in ["managedByTeam", "apiKey", "modelEndpoint", "selfMetered", "noBillingData", "somethingNew"] {
        #expect(throws: ProviderError.self, "\(status)") { try report(#""status":"\#(status)""#) }
    }
    #expect(throws: ProviderError.self) { try report(#""status":"ok","period":"weekly""#) }
    #expect(throws: ProviderError.self) { try GrokUsage.snapshot(fromReport: Data("Weekly limit: 0%".utf8), now: now) }
}

@Test func anEndedGrokPeriodIsNoReading() {
    #expect(throws: GrokUsage.periodEnded) {
        try report(#""status":"ok","period":"weekly","usedPercent":3,"resetsAt":"2026-12-09T14:00:00Z""#)
    }
}

@Test func grokPayAsYouGoSpendIsInCents() throws {
    let limited = try report(#""status":"ok","period":"weekly","usedPercent":100,"payAsYouGo":{"mode":"limited","usedCents":1250,"limitCents":5000}"#)
    #expect(limited.extraUsage == ExtraUsageSpend(used: 12.5, limit: 50, currency: "USD"))
    let unlimited = try report(#""status":"ok","period":"weekly","usedPercent":100,"payAsYouGo":{"mode":"unlimited","usedCents":300}"#)
    #expect(unlimited.extraUsage == ExtraUsageSpend(used: 3, limit: nil, currency: "USD"))
    let none = try report(#""status":"ok","period":"weekly","usedPercent":1,"payAsYouGo":{"mode":"noPersonalLimit"}"#)
    #expect(none.extraUsage == nil)
}

@Test func grokSignedOutIsAnExpiredLogin() {
    let stderr = "Error: Not signed in. To authenticate without a browser, run:\n  grok login --device-code\n"
    #expect(GrokUsage.failure(UsageCommand.Failure(stderr: stderr)) == .loginExpired)
    #expect(GrokUsage.failure(UsageCommand.Failure(stderr: "")) != .loginExpired)
}

@Test func grokBuildsOwnLoginCountsAndTheEmailComesFromWhicheverHasIt() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let logins = GrokLogins(home: home)
    #expect(logins.find() == nil)
    func write(_ entries: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: entries).write(to: home.appendingPathComponent("auth.json"))
    }
    try write(["cursor::session": ["key": "c", "email": NSNull()]])
    #expect(logins.find() == GrokLogins.Login(email: nil, team: nil))
    try write(["cursor::session": ["key": "c"],
               GrokLogins.scopes[1]: ["key": "x", "email": "me@example.com", "principal_type": "User", "team_id": "t"]])
    #expect(logins.find() == GrokLogins.Login(email: "me@example.com", team: nil))
    try write(["cursor::session": ["key": ""], "other": ["key": "x"]])
    #expect(logins.find() == nil)
}

// MARK: Status page

private let statusBase = URL(string: "https://status.x.ai")!

private func statusPage(grokCom: String = "available", imagine: String = "available") -> Data {
    Data(#"""
    {"updated_at":"2026-11-02T13:42:02.855Z","overall":{"status":"available"},"products":[
     {"id":"grok","name":"Grok","status":"available","components":[
       {"id":"grok-com","name":"grok.com","status":"\#(grokCom)"},
       {"id":"ios-app","name":"Grok (iOS)","status":"available"},
       {"id":"imagine","name":"Imagine","status":"\#(imagine)"}]},
     {"id":"api","name":"API","status":"available","components":[{"id":"api-global","name":"Global (api.x.ai)","status":"available"}]}]}
    """#.utf8)
}

@Test func grokIsAProvider() {
    #expect(ProviderID.allCases.last == .grok, "new Providers go last, keeping tab shortcuts")
    #expect(StatusFeed.hasFeed(.grok) && !ProviderID.grok.hasActivity)
    #expect(ProviderID.grok.displayName == "Grok" && ProviderID.grok.cliCommand == "grok")
    #expect(Paths.grokHome(env: ["GROK_HOME": "/tmp/g"]).path == "/tmp/g")
    #expect(Paths.grokHome(env: [:]).lastPathComponent == ".grok")
}

@Test func onlyGrokComCounts() throws {
    #expect(try StatusFeed.xAI(statusPage(), base: statusBase).isEmpty)
    #expect(try StatusFeed.xAI(statusPage(imagine: "major_outage"), base: statusBase).isEmpty, "image generation isn't coding")
    let incident = try #require(try StatusFeed.xAI(statusPage(grokCom: "degraded"), base: statusBase).first)
    #expect(incident.severity == .degraded && incident.provider == .grok && incident.components == ["grok.com"])
    #expect(incident.title == "grok.com: degraded" && incident.page == "status.x.ai")
    #expect(incident.updatedAt != nil)
}

@Test func readsTheWordsOtherPagesUse() throws {
    let expected: [(String, Incident.Severity)] = [
        ("degraded_performance", .degraded), ("partial_outage", .partialOutage), ("major_outage", .majorOutage),
        ("outage", .majorOutage), ("unavailable", .majorOutage), ("under_maintenance", .maintenance),
    ]
    for (word, severity) in expected {
        #expect(try StatusFeed.xAI(statusPage(grokCom: word), base: statusBase).first?.severity == severity, "\(word)")
    }
    #expect(try StatusFeed.xAI(statusPage(grokCom: "operational"), base: statusBase).isEmpty)
}

/// A page that can't be read keeps its last answer, so a word nobody knows isn't an all-clear.
@Test func anUnknownPageIsNoAnswer() {
    #expect(throws: (any Error).self) { try StatusFeed.xAI(statusPage(grokCom: "wobbly"), base: statusBase) }
    #expect(throws: (any Error).self) { try StatusFeed.xAI(Data(#"{"products":[]}"#.utf8), base: statusBase) }
    #expect(throws: (any Error).self) { try StatusFeed.xAI(Data("<html>".utf8), base: statusBase) }
}
