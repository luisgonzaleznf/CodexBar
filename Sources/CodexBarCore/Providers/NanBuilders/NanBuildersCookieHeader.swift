import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one pasted credential the NaN Builders provider will use for a fetch: its normalized header, the
/// raw pre-normalization text (so a cURL capture's host can be checked), and where it came from. Selected
/// in exactly one place so a manual paste and an environment cookie can never both be consulted.
public struct NanBuildersCredentialSelection: Sendable, Equatable {
    public enum Origin: String, Sendable, Equatable {
        case manual
        case environment
    }

    public let cookieHeader: String
    public let rawCapture: String
    public let origin: Origin

    public init(cookieHeader: String, rawCapture: String, origin: Origin) {
        self.cookieHeader = cookieHeader
        self.rawCapture = rawCapture
        self.origin = origin
    }
}

/// Per-request cookie selection with name-only diagnostics. Values never appear in diagnostics.
public struct NanBuildersCookieSelection: Sendable, Equatable {
    public let header: String?
    public let included: [String]
    public let expired: [String]
    public let pathExcluded: [String]
    public let hostExcluded: [String]
}

public enum NanBuildersCookieHeader {
    /// Selects the single pasted credential for this fetch: `.off` → nil; a manual source with a
    /// normalizable header → manual; otherwise `NAN_BUILDERS_COOKIE`/`nan_builders_cookie` with a
    /// normalizable header → environment. An empty manual value is not a credential, so selection falls
    /// through to the environment credential.
    public static func selectCredential(context: ProviderFetchContext) -> NanBuildersCredentialSelection? {
        self.selectCredential(
            cookieSource: context.settings?.nanbuilders?.cookieSource,
            manualCookieHeader: context.settings?.nanbuilders?.manualCookieHeader,
            environment: context.env)
    }

    public static func selectCredential(
        cookieSource: ProviderCookieSource?,
        manualCookieHeader: String?,
        environment: [String: String]) -> NanBuildersCredentialSelection?
    {
        if cookieSource == .off {
            return nil
        }
        if cookieSource == .manual,
           let header = CookieHeaderNormalizer.normalize(manualCookieHeader)
        {
            return NanBuildersCredentialSelection(
                cookieHeader: header,
                rawCapture: manualCookieHeader ?? "",
                origin: .manual)
        }
        // The reader accepts both spellings; uppercase wins so callers that export both stay consistent.
        let raw = environment[NanBuildersSettingsReader.cookieHeaderEnvironmentKey]
            ?? environment[NanBuildersSettingsReader.cookieHeaderEnvironmentKey.lowercased()]
        if let header = CookieHeaderNormalizer.normalize(raw) {
            return NanBuildersCredentialSelection(cookieHeader: header, rawCapture: raw ?? "", origin: .environment)
        }
        return nil
    }

    /// The host a pasted cURL capture was taken from when it is not a NaN Builders host. A capture from
    /// another site is refused instead of being replayed to NaN Builders; a bare `Cookie:` header names no
    /// host and passes.
    public static func foreignCaptureHost(in raw: String) -> String? {
        let hosts = self.urls(in: raw).compactMap { $0.host?.lowercased() }
        guard !hosts.isEmpty, !hosts.contains(where: NanBuildersEndpoints.isNanBuildersHost) else { return nil }
        return hosts.first
    }

    /// Builds the request header for `url` with per-cookie boundary diagnostics: cookies for another host,
    /// expired cookies, and path-mismatched cookies are excluded and reported by name, never by value;
    /// a secure cookie is never sent over plain HTTP.
    public static func selection(
        from cookies: [HTTPCookie],
        for url: URL,
        now: Date = Date()) -> NanBuildersCookieSelection
    {
        guard let host = url.host?.lowercased() else {
            return NanBuildersCookieSelection(
                header: nil,
                included: [],
                expired: [],
                pathExcluded: [],
                hostExcluded: [])
        }
        let requestPath = url.path.isEmpty ? "/" : url.path
        let isHTTPS = url.scheme?.lowercased() == "https"

        var included: [String] = []
        var expired: [String] = []
        var pathExcluded: [String] = []
        var hostExcluded: [String] = []
        var matching: [HTTPCookie] = []
        for cookie in cookies.sorted(by: Self.cookieOrder) {
            guard self.domain(cookie.domain, matches: host) else {
                hostExcluded.append(cookie.name)
                continue
            }
            guard !cookie.isSecure || isHTTPS else { continue }
            if cookie.expiresDate.map({ $0 <= now }) == true {
                expired.append(cookie.name)
                continue
            }
            guard self.path(cookie.path, matches: requestPath) else {
                pathExcluded.append(cookie.name)
                continue
            }
            included.append(cookie.name)
            matching.append(cookie)
        }

        let header = matching.isEmpty ? nil : matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return NanBuildersCookieSelection(
            header: header,
            included: included,
            expired: expired,
            pathExcluded: pathExcluded,
            hostExcluded: hostExcluded)
    }

    public static func header(from cookies: [HTTPCookie], for url: URL, now: Date = Date()) -> String? {
        self.selection(from: cookies, for: url, now: now).header
    }

    private static func cookieOrder(_ lhs: HTTPCookie, _ rhs: HTTPCookie) -> Bool {
        if lhs.path.count != rhs.path.count {
            return lhs.path.count > rhs.path.count
        }
        if lhs.name != rhs.name {
            return lhs.name < rhs.name
        }
        return lhs.domain < rhs.domain
    }

    private static func domain(_ cookieDomain: String, matches host: String) -> Bool {
        let normalized = cookieDomain.lowercased()
        if normalized.hasPrefix(".") {
            let base = String(normalized.dropFirst())
            return host == base || host.hasSuffix("." + base)
        }
        return host == normalized
    }

    private static func path(_ cookiePath: String, matches requestPath: String) -> Bool {
        let normalized = cookiePath.isEmpty ? "/" : cookiePath
        guard requestPath.hasPrefix(normalized) else { return false }
        if requestPath.count == normalized.count || normalized.hasSuffix("/") {
            return true
        }
        let boundary = requestPath.index(requestPath.startIndex, offsetBy: normalized.count)
        return requestPath[boundary] == "/"
    }

    private static func urls(in raw: String) -> [URL] {
        raw.split { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "'" || $0 == "\"" || $0 == "\\" }
            .map(String.init)
            .compactMap { token in
                let lowered = token.lowercased()
                guard lowered.hasPrefix("http://") || lowered.hasPrefix("https://") else { return nil }
                return URL(string: token)
            }
    }
}
