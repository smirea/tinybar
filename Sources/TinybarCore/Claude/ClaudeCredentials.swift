import Foundation
import Security

/// Where Claude Code keeps its login, to tell whether there is one and whose it is. Limits come
/// through the CLI; the token is read only to ask for Banked Resets, which the CLI leaves out (fork ADR 3).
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

    // MARK: Token, for Banked Resets only

    /// The access token of an unexpired login, or nil. Never shows a Keychain dialog: an item that
    /// could is skipped.
    static func accessToken(folder: URL?, now: Date = Date()) -> String? {
        for file in credentialFiles(folder: folder) {
            if let data = try? Data(contentsOf: file), let token = accessToken(from: data, now: now) { return token }
        }
        for (service, _) in keychainItems(folder: folder) where readsSilently(service: service) {
            if let json = ChildProcess.output(of: securityTool, ["find-generic-password", "-s", service, "-w"], timeout: 5),
               let token = accessToken(from: Data(json.utf8), now: now) { return token }
        }
        return nil
    }

    static func accessToken(from data: Data, now: Date) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, HTTP.isHeaderSafe(token)
        else { return nil }
        if let expires = (oauth["expiresAt"] as? NSNumber)?.doubleValue, expires / 1000 <= now.timeIntervalSince1970 { return nil }
        return token
    }

    private static let securityTool = "/usr/bin/security"

    /// Whether `security` can read the item without macOS asking: the Keychain is unlocked and the
    /// item's access list lets that tool decrypt it, as it does for items Claude Code writes with it.
    /// Reads only the item's metadata, which never asks. The SecKeychain calls are deprecated, but
    /// nothing newer reads an access list.
    private static func readsSilently(service: String) -> Bool {
        var found: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecReturnRef: true]
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let found,
              CFGetTypeID(found) == SecKeychainItemGetTypeID() else { return false }
        let item = found as! SecKeychainItem
        var keychain: SecKeychain?
        var status = SecKeychainStatus()
        var access: SecAccess?
        guard SecKeychainItemCopyKeychain(item, &keychain) == errSecSuccess,
              SecKeychainGetStatus(keychain, &status) == errSecSuccess, status & kSecUnlockStateStatus != 0,
              SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access,
              let lists = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL]
        else { return false }
        return lists.contains { list in
            var apps: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(list, &apps, &description, &prompt) == errSecSuccess,
                  !prompt.contains(.requirePassphase) else { return false }
            return (apps as? [SecTrustedApplication] ?? []).contains { app in
                var path: CFData?
                guard SecTrustedApplicationCopyData(app, &path) == errSecSuccess, let path else { return false }
                return String(decoding: path as Data, as: UTF8.self).trimmingCharacters(in: .controlCharacters) == securityTool
            }
        }
    }
}
