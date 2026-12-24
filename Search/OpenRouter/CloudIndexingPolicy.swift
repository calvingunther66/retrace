import Foundation

/// What may leave the device when frames are sent to OpenRouter for visual indexing.
///
/// Two independent rules, both pure functions so they can be tested against realistic inputs:
///
/// 1. **Denylist.** Frames from password managers (native apps and their web vaults) are never
///    uploaded. The built-in list is deliberately small and conservative: only credential
///    stores whose entire UI is secrets. Categories that are a matter of personal policy
///    (banking, health, messaging) are NOT shipped here; users cover those with the existing
///    per-app exclusion setting (`AppFilterPolicy`). Frames with a `redactionReason` never
///    reach this layer: the pending-frame queries already exclude them.
///
/// 2. **URL scrubbing.** Query strings, fragments and `user:password@` userinfo are removed from
///    URLs in the text metadata (browser URL, window title) that accompanies an upload. Those
///    parts routinely carry session tokens, magic-link codes, OAuth codes and search terms.
///    Path segments are kept (they usually identify the page), so a token embedded in a path
///    survives; and the screenshot pixels themselves are not touched, so a URL bar visible in
///    the image still reaches the provider. The denylist, not scrubbing, protects those cases.
public enum CloudIndexingPolicy {

    public enum Denial: Equatable, Sendable {
        case app(String)
        case host(String)

        /// Short label for metrics.
        public var kind: String {
            switch self {
            case .app: return "app"
            case .host: return "host"
            }
        }
    }

    // MARK: - Denylist

    /// Exact bundle identifiers (compared case-insensitively).
    static let deniedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.agilebits.onepassword4",
        "com.bitwarden.desktop",
        "com.lastpass.lastpass",
        "com.dashlane.dashlanephonefinal",
        "org.keepassxc.keepassxc",
        "com.apple.passwords",
        "com.apple.keychainaccess",
    ]

    /// Lowercased fragments of a bundle ID or app name that identify a password manager even when
    /// the exact ID above is not known (new releases, beta/helper bundles).
    static let deniedNameFragments: [String] = [
        "1password", "onepassword", "bitwarden", "lastpass", "keepass", "dashlane", "enpass",
    ]

    /// Web vault hosts. A host matches itself and any subdomain.
    static let deniedHosts: [String] = [
        "1password.com",
        "1password.eu",
        "1password.ca",
        "bitwarden.com",
        "bitwarden.eu",
        "lastpass.com",
        "dashlane.com",
        "keepersecurity.com",
        "passwords.google.com",
    ]

    /// Returns why a frame must not be uploaded, or nil when it may be.
    public static func denial(bundleID: String?, appName: String? = nil, browserURL: String?) -> Denial? {
        for candidate in [bundleID, appName] {
            guard let name = candidate?.lowercased(), !name.isEmpty else { continue }
            if deniedBundleIDs.contains(name) {
                return .app(name)
            }
            if let fragment = deniedNameFragments.first(where: { name.contains($0) }) {
                return .app(fragment)
            }
        }
        if let host = host(of: browserURL) {
            for denied in deniedHosts where host == denied || host.hasSuffix("." + denied) {
                return .host(denied)
            }
        }
        return nil
    }

    /// Lowercased host of a URL string, tolerating a missing scheme ("vault.bitwarden.com/#/vault").
    static func host(of urlString: String?) -> String? {
        guard var rest = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !rest.isEmpty else {
            return nil
        }
        if let schemeRange = rest.range(of: "://") {
            rest = String(rest[schemeRange.upperBound...])
        }
        if let end = rest.firstIndex(where: { "/?#".contains($0) }) {
            rest = String(rest[..<end])
        }
        if let at = rest.lastIndex(of: "@") {
            rest = String(rest[rest.index(after: at)...])
        }
        if let colon = rest.firstIndex(of: ":") {
            rest = String(rest[..<colon])
        }
        let host = rest.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host.isEmpty ? nil : host
    }

    // MARK: - URL scrubbing

    // scheme://..., up to whitespace or a character that normally closes a URL in prose.
    private static let urlPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"[A-Za-z][A-Za-z0-9+.\-]*://[^\s<>"'\)\]]+"#
    )

    /// Removes query string, fragment and userinfo from every URL found in `text`.
    /// Text with no URL is returned unchanged; applying it twice gives the same result.
    public static func scrubURLs(in text: String) -> String {
        guard text.contains("://"), let urlPattern else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in urlPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            // Sentence punctuation that happens to follow a URL is not part of it: keep it.
            var token = ns.substring(with: match.range)
            var trailing = ""
            while let last = token.last, ",.;:!?".contains(last) {
                trailing.insert(last, at: trailing.startIndex)
                token.removeLast()
            }
            result += scrubSingleURL(token) + trailing
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    /// Scrubs a field that is itself a URL (the frame's browser URL). Unlike `scrubURLs(in:)` this
    /// also handles a value with no scheme ("github.com/org/repo?tab=readme#top").
    public static func scrubURLField(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") { return scrubURLs(in: trimmed) }
        let placeholderScheme = "scheme://"
        return String(scrubSingleURL(placeholderScheme + trimmed).dropFirst(placeholderScheme.count))
    }

    private static func scrubSingleURL(_ url: String) -> String {
        guard let schemeRange = url.range(of: "://") else { return url }
        let scheme = url[..<schemeRange.upperBound]
        var rest = String(url[schemeRange.upperBound...])

        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            rest = String(rest[..<cut])
        }
        // Userinfo can only precede the first "/" of the authority.
        let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
        if let at = rest[..<authorityEnd].lastIndex(of: "@") {
            rest = String(rest[rest.index(after: at)...])
        }
        return scheme + rest
    }
}
