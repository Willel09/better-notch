import Foundation
import Security
import SwiftUI

enum CHProvider: String, CaseIterable, Identifiable, Sendable {
    case github, gitlab, bitbucket, jira
    var id: String { rawValue }
    var title: String {
        switch self {
        case .github: "GitHub"
        case .gitlab: "GitLab"
        case .bitbucket: "Bitbucket"
        case .jira: "Jira"
        }
    }
    var badge: String {
        switch self {
        case .github: "GH"
        case .gitlab: "GL"
        case .bitbucket: "BB"
        case .jira: "JI"
        }
    }
    var tint: Color {
        switch self {
        case .github: Color(white: 0.85)
        case .gitlab: Color(red: 0.99, green: 0.43, blue: 0.15)
        case .bitbucket: Color(red: 0.16, green: 0.52, blue: 1)
        case .jira: Color(red: 0.3, green: 0.6, blue: 1)
        }
    }
}

/// A pull/merge request or a Jira issue.
struct PRItem: Identifiable, Sendable {
    let id: String
    let provider: CHProvider
    /// Repository full name, or the Jira project key.
    let repo: String
    /// "#12", "!34" or "ABC-12".
    let ref: String
    let title: String
    let author: String
    let created: Date
    let url: URL
    var ci: String = ""      // SUCCESS, FAILURE, PENDING, ERROR, EXPECTED, "" (none)
    var review: String = ""  // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, MERGEABLE, ""
    var draft: Bool = false
    let mine: Bool
    // Jira
    var issueKey: String? = nil
    var status: String = ""
    /// Jira status category key: "new", "indeterminate", "done".
    var statusCategory: String = ""
    var issueType: String = ""
    var priority: String = ""
    // Optional extras (GitHub GraphQL)
    var avatarURL: URL? = nil
    var commits: Int? = nil
    var additions: Int? = nil
    var deletions: Int? = nil
    var changedFiles: Int? = nil
}

struct JiraTransition: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let to: String
}

struct JiraDetail: Sendable {
    let key: String
    let summary: String
    let description: String
    let status: String
    let assignee: String
    let reporter: String
    let priority: String
    let issueType: String
    let updated: Date?
    let url: URL
}

// MARK: - URL safety

/// Validation for every URL that receives credentials or is opened in the browser.
enum CHURL {
    private static let hostChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
    private static let pathChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
    /// Unreserved characters only; everything else in a path segment is percent-encoded.
    private static let segmentChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func isValidHost(_ h: String) -> Bool {
        guard !h.isEmpty, h.count <= 253, h.unicodeScalars.allSatisfy({ hostChars.contains($0) }),
              !h.hasPrefix("."), !h.hasSuffix("."), !h.hasPrefix("-"), !h.contains("..") else { return false }
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") }
    }

    /// Normalised https base URL (scheme, lower-cased host, optional port and path) or nil.
    /// Rejects other schemes, embedded user/password, queries, fragments and odd hosts.
    static func base(_ raw: String, allowPath: Bool) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "https://" + s }
        guard let c = URLComponents(string: s), c.scheme?.lowercased() == "https",
              let host = c.host, isValidHost(host),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return nil }
        if let port = c.port, !(1...65535).contains(port) { return nil }
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        guard path.unicodeScalars.allSatisfy({ pathChars.contains($0) }), !path.contains("/../"), !path.hasSuffix("/..") else { return nil }
        if !allowPath && !path.isEmpty { return nil }
        var out = URLComponents()
        out.scheme = "https"
        out.host = host.lowercased()
        out.port = c.port
        out.percentEncodedPath = path
        return out.url
    }

    /// "https://host[:port]" — what a stored secret is bound to.
    static func origin(_ u: URL) -> String? {
        guard u.scheme?.lowercased() == "https", let h = u.host?.lowercased(), isValidHost(h) else { return nil }
        return u.port.map { "https://\(h):\($0)" } ?? "https://\(h)"
    }

    /// Builds base + path (already composed of `segment` pieces) + query.
    static func endpoint(_ base: URL, _ path: String, _ query: [URLQueryItem] = []) -> URL? {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false), c.scheme == "https" else { return nil }
        c.percentEncodedPath = c.percentEncodedPath + path
        c.queryItems = query.isEmpty ? nil : query
        guard let u = c.url, origin(u) == origin(base) else { return nil }
        return u
    }

    static func segment(_ s: String) -> String? {
        guard !s.isEmpty, s != ".", s != ".." else { return nil }
        return s.addingPercentEncoding(withAllowedCharacters: segmentChars)
    }

    /// Links from API responses: https only, valid host, no credentials.
    static func link(_ value: Any?) -> URL? {
        guard let s = value as? String, let c = URLComponents(string: s), c.scheme?.lowercased() == "https",
              let h = c.host, isValidHost(h), c.user == nil, c.password == nil, let u = c.url else { return nil }
        return u
    }

    static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) == s.startIndex..<s.endIndex
    }
    static func isRepo(_ s: String) -> Bool { matches(s, #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#) && !s.split(separator: "/").contains { $0 == "." || $0 == ".." } }
    static func isGitLabPath(_ s: String) -> Bool { matches(s, #"^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+$"#) && !s.split(separator: "/").contains { $0 == "." || $0 == ".." } }
    static func isCommit(_ s: String) -> Bool { matches(s, #"^[0-9a-fA-F]{7,64}$"#) }
    static func isJiraKey(_ s: String) -> Bool { matches(s, #"^[A-Za-z][A-Za-z0-9_]{0,49}-[0-9]{1,12}$"#) }

    static let githubAPI = URL(string: "https://api.github.com")
    static let bitbucketAPI = URL(string: "https://api.bitbucket.org")
}

// MARK: - Keychain

/// Secrets live in the Keychain only, stored with the origin they were saved for.
/// GitHub keeps its original item so existing tokens survive.
enum CHKeychain {
    struct Stored: Codable, Sendable {
        var secret: String
        /// "https://host[:port]" the secret may be sent to.
        var origin: String?
    }

    enum Read: Sendable {
        case none
        case value(Stored)
        case failure(OSStatus)
    }

    private static func service(_ p: CHProvider) -> String { p == .github ? "BetterNotch.GitHub" : "BetterNotch.CodeHosting" }
    private static func account(_ p: CHProvider) -> String { p == .github ? "token" : p.rawValue }
    private static func base(_ p: CHProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service(p), kSecAttrAccount as String: account(p)]
    }

    static func read(_ p: CHProvider) -> Read {
        var q = base(p)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return .none }
        guard st == errSecSuccess, let d = out as? Data else { return .failure(st == errSecSuccess ? errSecDecode : st) }
        if let s = try? JSONDecoder().decode(Stored.self, from: d) { return s.secret.isEmpty ? .none : .value(s) }
        // Older plain-text item: no origin attached.
        let raw = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? .none : .value(Stored(secret: raw, origin: nil))
    }

    static func presence(_ p: CHProvider) -> Result<Bool, CHError> {
        let status = SecItemCopyMatching(base(p) as CFDictionary, nil)
        if status == errSecItemNotFound { return .success(false) }
        if status == errSecSuccess { return .success(true) }
        return .failure(CHError(message: "couldn't check the saved token: \(describe(status))."))
    }

    /// Updates in place (never delete-then-add, so a failed write keeps the old secret).
    @discardableResult
    static func write(_ p: CHProvider, _ value: Stored) -> OSStatus {
        guard let data = try? JSONEncoder().encode(value) else { return errSecParam }
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let st = SecItemUpdate(base(p) as CFDictionary, attrs as CFDictionary)
        if st != errSecItemNotFound { return st }
        var add = base(p)
        add.merge(attrs) { $1 }
        return SecItemAdd(add as CFDictionary, nil)
    }

    @discardableResult
    static func delete(_ p: CHProvider) -> OSStatus {
        let st = SecItemDelete(base(p) as CFDictionary)
        return st == errSecItemNotFound ? errSecSuccess : st
    }

    static func describe(_ st: OSStatus) -> String {
        let msg = SecCopyErrorMessageString(st, nil) as String? ?? "error"
        return "\(msg) (\(st))"
    }
}

/// Non-secret settings, read straight from defaults so background fetches can use a copy.
struct CHConfig: Equatable, Sendable {
    var includeMine: Bool
    var repoFilter: [String]
    var gitlabURL: String
    var bitbucketUser: String
    var bitbucketRepos: [String]
    var jiraSite: String
    var jiraEmail: String
    var jiraJQL: String
    var enabled: Set<CHProvider>

    static let defaultJQL = "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"

    static func key(_ k: String) -> String { prefKey("codehosting", k) }

    static func list(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func nonEmpty(_ d: UserDefaults, _ k: String) -> String? {
        guard let v = d.string(forKey: key(k))?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    static var current: CHConfig {
        let d = UserDefaults.standard
        var enabled: Set<CHProvider> = []
        for p in CHProvider.allCases {
            let on = d.object(forKey: key("enabled.\(p.rawValue)")) as? Bool ?? (p == .github)
            if on { enabled.insert(p) }
        }
        return CHConfig(
            includeMine: d.bool(forKey: key("includeMine")),
            repoFilter: list(d.string(forKey: key("repoFilter")) ?? ""),
            gitlabURL: nonEmpty(d, "gitlabURL") ?? "https://gitlab.com",
            bitbucketUser: d.string(forKey: key("bitbucketUser"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            bitbucketRepos: list(d.string(forKey: key("bitbucketRepos")) ?? ""),
            jiraSite: nonEmpty(d, "jiraSite") ?? "",
            jiraEmail: d.string(forKey: key("jiraEmail"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            jiraJQL: nonEmpty(d, "jiraJQL") ?? defaultJQL,
            enabled: enabled)
    }

    /// Validated https base for GitLab (a sub-path such as /gitlab is allowed).
    var gitlabBase: URL? { CHURL.base(gitlabURL, allowPath: true) }
    /// Validated https base for Jira Cloud (host only).
    var jiraBase: URL? { CHURL.base(jiraSite, allowPath: false) }

    /// The only origin a provider's secret may be sent to under the current settings.
    func origin(for p: CHProvider) -> String? {
        switch p {
        case .github: CHURL.githubAPI.flatMap(CHURL.origin)
        case .bitbucket: CHURL.bitbucketAPI.flatMap(CHURL.origin)
        case .gitlab: gitlabBase.flatMap(CHURL.origin)
        case .jira: jiraBase.flatMap(CHURL.origin)
        }
    }

    /// Returns the Keychain secret only when it was saved for the origin configured now.
    /// nil = nothing stored. Editing or importing a different URL never re-targets a stored secret.
    func boundSecret(_ p: CHProvider) -> Result<String?, CHError> {
        switch CHKeychain.read(p) {
        case .none: return .success(nil)
        case .failure(let st):
            return .failure(CHError(message: "\(p.title): couldn't read the token from the Keychain: \(CHKeychain.describe(st)). Nothing was changed."))
        case .value(let stored):
            guard let want = origin(for: p) else {
                return .failure(CHError(message: "\(p.title): the URL in Settings must be a valid https address."))
            }
            switch p {
            case .github, .bitbucket:
                // Fixed hosts: legacy items without an origin are fine.
                if let o = stored.origin, o != want { return .failure(CHError(message: "\(p.title): the saved token belongs to another host. Save it again.")) }
            case .gitlab, .jira:
                guard let o = stored.origin else {
                    return .failure(CHError(message: "\(p.title): the saved token isn't tied to a host. Save it again."))
                }
                guard o == want else {
                    return .failure(CHError(message: "\(p.title): the saved token was saved for \(o), not \(want). Save it again to use it there."))
                }
            }
            return .success(stored.secret)
        }
    }

    func passesFilter(_ repo: String) -> Bool {
        repoFilter.isEmpty || repoFilter.contains { repo.lowercased().hasPrefix($0.lowercased()) }
    }
}

struct CHError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
