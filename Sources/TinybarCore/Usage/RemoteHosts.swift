import Foundation

/// Machines whose Claude Code, Codex, Grok and Antigravity usage counts as if it ran here, read over `ssh <host>`.
/// Each is a host from ~/.ssh/config that connects without a prompt.
public enum RemoteHosts {
    /// None under the test runner, so a test's store never reads a real host. `TINYBAR_REMOTE_HOSTS`
    /// (comma-separated, empty for none) replaces the list, as `Scripts/verify-grok.py` does for its scratch store.
    public static let all: [String] = {
        if let hosts = ProcessInfo.processInfo.environment["TINYBAR_REMOTE_HOSTS"] {
            return hosts.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        return NSClassFromString("XCTestCase") == nil ? ["mini", "devbox"] : []
    }()
    /// The machine of usage read from this Mac's own logs.
    public static let thisMac = ""

    public static func displayName(_ machine: String) -> String {
        machine == thisMac ? "This Mac" : machine
    }
}
