import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The final-I/O credential boundary for the bundled NaN Builders script. The script builds requests and
/// never sees the dashboard session; this transport is the only place it is attached. Every request must
/// target the NaN Builders API origin, receives a Cookie header built for its exact URL (domain, path,
/// secure, and expiry re-applied per request), and goes out through an ephemeral client with no cookie
/// storage that refuses every redirect, so a 3xx surfaces to the script instead of being followed.
struct NanBuildersSessionTransport: ProviderHTTPTransport {
    enum Credential: @unchecked Sendable {
        /// A pasted or environment Cookie header, sent as-is to the API origin.
        case header(String)
        /// Imported or cached cookie records, filtered per request.
        case cookies([HTTPCookie])
    }

    enum BoundaryError: LocalizedError, Equatable {
        case outsideAPIOrigin
        case noCookieForRequest(String)

        var errorDescription: String? {
            switch self {
            case .outsideAPIOrigin:
                "NaN Builders session transport refused a request outside \(NanBuildersEndpoints.apiHost)."
            case let .noCookieForRequest(path):
                "No NaN Builders dashboard cookie applies to \(path)."
            }
        }
    }

    /// Ephemeral, no cookie storage or credential store, and every redirect refused — including a
    /// same-origin HTTPS redirect, which the shared guard would otherwise follow with the Cookie attached.
    static let wireSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return ProviderHTTPClient.redirectGuardedSession(configuration: configuration, refusesAllRedirects: true)
    }()

    static let wireTransport = ProviderHTTPClient(session: NanBuildersSessionTransport.wireSession)

    let credential: Credential
    let base: any ProviderHTTPTransport
    let now: @Sendable () -> Date
    let verbose: (@Sendable (String) -> Void)?

    init(
        credential: Credential,
        base: any ProviderHTTPTransport = NanBuildersSessionTransport.wireTransport,
        now: @escaping @Sendable () -> Date = { Date() },
        verbose: (@Sendable (String) -> Void)? = nil)
    {
        self.credential = credential
        self.base = base
        self.now = now
        self.verbose = verbose
    }

    /// Whether the credential yields a Cookie header for `url`, checked before the script runs so a
    /// session with no quota cookie is a missing credential rather than a failed request.
    func hasCredential(for url: URL) -> Bool {
        switch self.credential {
        case let .header(value):
            CookieHeaderNormalizer.normalize(value) != nil
        case let .cookies(cookies):
            NanBuildersCookieHeader.header(from: cookies, for: url, now: self.now()) != nil
        }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, NanBuildersEndpoints.isAPIOrigin(url) else {
            self.verbose?("nanbuilders: refused request outside \(NanBuildersEndpoints.apiHost)")
            throw BoundaryError.outsideAPIOrigin
        }
        let target = "\(url.host ?? "")\(url.path)"
        let header: String?
        switch self.credential {
        case let .header(value):
            header = CookieHeaderNormalizer.normalize(value)
            self.verbose?("nanbuilders: GET \(target) credential=header")
        case let .cookies(cookies):
            let selection = NanBuildersCookieHeader.selection(from: cookies, for: url, now: self.now())
            header = selection.header
            self.verbose?(
                "nanbuilders: GET \(target) cookies=[\(selection.included.joined(separator: ", "))] " +
                    "excluded-expired=[\(selection.expired.joined(separator: ", "))] " +
                    "excluded-path=[\(selection.pathExcluded.joined(separator: ", "))] " +
                    "excluded-host=[\(selection.hostExcluded.joined(separator: ", "))]")
        }
        guard let header else {
            self.verbose?("nanbuilders: GET \(target) not sent (no cookie applies)")
            throw BoundaryError.noCookieForRequest(url.path)
        }

        var request = request
        // Only this transport sets Cookie; the script cannot supply or override it.
        request.setValue(header, forHTTPHeaderField: "Cookie")
        let response = try await self.base.response(for: request, retryPolicy: .transientIdempotent)
        if 300...399 ~= response.statusCode {
            let location = response.response.value(forHTTPHeaderField: "Location")
            let destination = location.flatMap { URL(string: $0, relativeTo: url) }
            self.verbose?(
                "nanbuilders: redirect refused \(target) -> " +
                    "\(destination.map { "\($0.host ?? "")\($0.path)" } ?? location ?? "?")")
        }
        return (response.data, response.response)
    }
}
