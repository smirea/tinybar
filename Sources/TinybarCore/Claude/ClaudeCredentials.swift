import Foundation

/// Where Claude Code keeps its login, only to tell whether there is one and whose it is. The token
/// itself is never read: limits come through the CLI (fork ADR 3).
public enum ClaudeCredentials {
    static let keychainService = "Claude Code-credentials"

    /// The Keychain item of a login in another config folder. Claude Code names it with a hash of
    /// the `CLAUDE_CONFIG_DIR` it ran with; this isn't documented, so a change would hide the folder.
    static func keychainService(folder: URL) -> String {
        keychainService(spelling: folder.path)
    }

    /// Claude Code hashes `CLAUDE_CONFIG_DIR` as written, only NFC-normalized: `~/x/` and `~/x` name
    /// different items.
    static func keychainService(spelling: String) -> String {
        "\(keychainService)-\(sha256Hex(spelling.precomposedStringWithCanonicalMapping).prefix(8))"
    }

    /// The Keychain items a login may be in, each with the config folder it belongs to. Claude Code
    /// run with `CLAUDE_CONFIG_DIR` set names the default login's item after that folder too, never
    /// the plain one.
    static func keychainItems(folder: URL?, env: [String: String] = ProcessInfo.processInfo.environment) -> [(service: String, folder: URL)] {
        if let folder { return [(keychainService(folder: folder), folder)] }
        guard let entries = Paths.claudeConfigDirEntries(env: env) else { return [(keychainService, Paths.claudeConfigDirs(env: env)[0])] }
        return entries.map { (keychainService(spelling: $0.spelling), $0.folder) }
    }

    /// With `folder`, a login in that config folder; without, the default login.
    public static func hasStoredLogin(folder: URL? = nil) -> Bool {
        if credentialFiles(folder: folder).contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
        // Attribute-only lookup: never touches the secret, never prompts. Bounded, as for the read,
        // so a stalled `security` can't hold up startup.
        return keychainItems(folder: folder).contains { service, _ in
            ChildProcess.output(of: "/usr/bin/security", ["find-generic-password", "-s", service], timeout: 5) != nil
        }
    }

    static func credentialFiles(folder: URL? = nil) -> [URL] {
        (folder.map { [$0] } ?? Paths.claudeConfigDirs()).map { $0.appendingPathComponent(".credentials.json") }
    }

    /// Who is signed in, from the `oauthAccount` Claude Code keeps beside its settings. nil when it
    /// can't be told.
    public static func identity(folder: URL? = nil, env: [String: String] = ProcessInfo.processInfo.environment) -> LoginIdentity? {
        // The folder Claude Code reads its login from, so limits are filed under whose they are.
        let dirs = folder.map { [$0] } ?? Paths.claudeConfigDirs(env: env)
        let custom = env["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces).isEmpty == false
        let configHome = dirs.first { FileManager.default.isReadableFile(atPath: $0.appendingPathComponent(".credentials.json").path) } ?? dirs[0]
        let base = folder ?? (custom ? configHome : Paths.home)
        // An older config file wins while it holds anything, as it does in Claude Code.
        let legacy = configHome.appendingPathComponent(".config.json")
        let size = (try? legacy.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let file = size > 0 ? legacy : base.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        return identity(fromConfig: data)
    }

    static func identity(fromConfig data: Data) -> LoginIdentity? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = json["oauthAccount"] as? [String: Any],
              let email = (account["emailAddress"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty
        else { return nil }
        return LoginIdentity(
            email: email,
            organization: account["organizationUuid"] as? String,
            organizationName: account["organizationName"] as? String)
    }
}
