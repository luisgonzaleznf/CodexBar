import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One cookie of a persisted NaN Builders dashboard session. `domain` is stored in HTTPCookie form
/// (leading dot for domain-scoped cookies), so rebuilding the cookie preserves the browser's scope and
/// `NanBuildersCookieHeader.selection(from:for:now:)` re-applies domain, path, secure, and expiry checks
/// per request.
public struct NanBuildersCachedCookie: Codable, Equatable, Sendable {
    public let name: String
    public let value: String
    public let domain: String
    public let path: String
    public let expires: Date?
    public let isSecure: Bool
    public let isHTTPOnly: Bool

    public init(
        name: String,
        value: String,
        domain: String,
        path: String,
        expires: Date?,
        isSecure: Bool,
        isHTTPOnly: Bool)
    {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
    }

    public init(cookie: HTTPCookie) {
        self.init(
            name: cookie.name,
            value: cookie.value,
            domain: cookie.domain,
            path: cookie.path,
            expires: cookie.expiresDate,
            isSecure: cookie.isSecure,
            isHTTPOnly: cookie.isHTTPOnly)
    }

    public func makeHTTPCookie() -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .domain: self.domain,
            .path: self.path,
            .name: self.name,
            .value: self.value,
            .secure: self.isSecure,
        ]
        if let originURL =
            URL(string: "https://\(self.domain.hasPrefix(".") ? String(self.domain.dropFirst()) : self.domain)")
        {
            properties[.originURL] = originURL
        }
        if self.isHTTPOnly {
            properties[.init("HttpOnly")] = "TRUE"
        }
        if let expires = self.expires {
            properties[.expires] = expires
        }
        return HTTPCookie(properties: properties)
    }
}

/// A persisted NaN Builders dashboard session as cookie records. Cached sessions keep path and expiry
/// metadata so a replayed session is re-filtered per endpoint (a cookie scoped to `/api/usage` never
/// reaches billing, an expired cookie is dropped) instead of replaying one flat header everywhere.
public struct NanBuildersCachedSession: Codable, Equatable, Sendable {
    public let cookies: [NanBuildersCachedCookie]

    public init(cookies: [NanBuildersCachedCookie]) {
        self.cookies = cookies
    }

    /// Encoded for the `CookieHeaderCache` entry's `cookieHeader` field (same convention as ZoomMate's
    /// `encodedForStorage()`), so the existing cache infrastructure needs no changes.
    public func encodedForStorage() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(bytes: data, encoding: .utf8)
    }

    /// Decodes a persisted session. Anything that is not session JSON with at least one cookie (for
    /// example a flat `Cookie:` header) decodes to nil and the caller treats it as a cache miss.
    public static func decode(_ stored: String) -> NanBuildersCachedSession? {
        guard let data = stored.data(using: .utf8),
              let session = try? JSONDecoder().decode(NanBuildersCachedSession.self, from: data),
              !session.cookies.isEmpty
        else { return nil }
        return session
    }

    /// Builds records from imported cookies that belong to NaN Builders cookie domains, so the cache only
    /// ever holds NaN Builders cookies.
    public static func records(from cookies: [HTTPCookie]) -> NanBuildersCachedSession? {
        let domains = NanBuildersEndpoints.cookieDomains
        var records: [NanBuildersCachedCookie] = []
        for cookie in cookies {
            let host = cookie.domain.lowercased()
            let base = host.hasPrefix(".") ? String(host.dropFirst()) : host
            guard domains.contains(where: { base == $0 || base.hasSuffix("." + $0) }) else { continue }
            records.append(NanBuildersCachedCookie(cookie: cookie))
        }
        guard !records.isEmpty else { return nil }
        return NanBuildersCachedSession(cookies: records)
    }

    /// Rebuilds cookies for the session transport, including expired ones: the per-request selection
    /// excludes and reports them by name, so the verbose boundary trace shows the exclusion.
    public func makeHTTPCookies() -> [HTTPCookie] {
        self.cookies.compactMap { $0.makeHTTPCookie() }
    }
}
