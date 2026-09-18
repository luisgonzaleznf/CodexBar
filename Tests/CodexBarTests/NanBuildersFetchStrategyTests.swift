import Foundation
import Testing
@testable import CodexBarCore

/// The native adapter around the bundled script: credential selection, validated caching, rejection
/// recovery, and the per-endpoint cookie scope, run through the real script and session transport with a
/// stub in place of the wire client. Every test that touches `CookieHeaderCache` lives in this serialized
/// suite because the cache is process-global.
@Suite(.serialized)
struct NanBuildersFetchStrategyTests {
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []

        func append(_ line: String) {
            self.lock.withLock { self.stored.append(line) }
        }

        var all: [String] {
            self.lock.withLock { self.stored }
        }
    }

    private static let quotaBody = #"""
    {"periodStart":"2026-09-01","models":[
      {"model":"glm5.3-flash","cap":2000000000,"tokensUsed":500000000,"periodEnd":"2026-10-01T00:00:00Z"}
    ]}
    """#
    private static let billingBody = #"{"subscription":{"status":"active","premium":false}}"#
    private static let farFuture = Date(timeIntervalSince1970: 1_900_000_000)
    private static let sourceLabel = "Chrome Profile 1 (Test)"

    // MARK: - Pasted credentials

    @Test
    func `a manual header goes only to the API origin and never touches the cache`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([Self.record("cached_session", "cached")])
            let stub = Self.dashboardStub()
            let context = Self.context(settings: .init(cookieSource: .manual, manualCookieHeader: "nan_session=pasted"))

            let result = try await Self.fetch(context, stub: stub)

            #expect(result.sourceLabel == "web")
            #expect(result.usage.primary?.usedPercent == 25)
            let requests = await stub.requests()
            #expect(requests.map { $0.url?.host } == ["cloud-api.nan.builders", "cloud-api.nan.builders"])
            #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == "nan_session=pasted" })
            #expect(Self.cachedSession()?.cookies.map(\.name) == ["cached_session"])
        }
    }

    @Test
    func `an environment cookie is used when no manual header is set`() async throws {
        try await self.withTestCache {
            let stub = Self.dashboardStub()
            let context = Self.context(env: ["NAN_BUILDERS_COOKIE": "Cookie: nan_session=from-env"])

            _ = try await Self.fetch(context, stub: stub)

            #expect(await stub.requests().first?.value(forHTTPHeaderField: "Cookie") == "nan_session=from-env")
            #expect(Self.cachedSession() == nil)
        }
    }

    @Test
    func `a capture from another site is refused before any request`() async throws {
        try await self.withTestCache {
            let stub = Self.dashboardStub()
            let capture = "curl 'https://cloud-api.helmcode.com/api/usage/quota' -H 'Cookie: session=abc'"
            let context = Self.context(settings: .init(cookieSource: .manual, manualCookieHeader: capture))

            await #expect(throws: NanBuildersUsageError.foreignCapture("cloud-api.helmcode.com")) {
                _ = try await Self.fetch(context, stub: stub)
            }
            #expect(await stub.requests().isEmpty)
        }
    }

    @Test
    func `a NaN Builders capture is accepted`() async throws {
        try await self.withTestCache {
            let stub = Self.dashboardStub()
            let capture = "curl 'https://cloud-api.nan.builders/api/usage/quota' -H 'Cookie: nan_session=abc'"
            let context = Self.context(settings: .init(cookieSource: .manual, manualCookieHeader: capture))

            _ = try await Self.fetch(context, stub: stub)

            #expect(await stub.requests().first?.value(forHTTPHeaderField: "Cookie") == "nan_session=abc")
        }
    }

    @Test
    func `off mode is unavailable and ignores environment cookies`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([Self.record("nan_session", "cached")])
            let context = Self.context(
                env: ["NAN_BUILDERS_COOKIE": "nan_session=from-env"],
                settings: .init(cookieSource: .off, manualCookieHeader: nil))
            let strategy = NanBuildersWebFetchStrategy()

            #expect(await strategy.isAvailable(context) == false)
            await #expect(throws: NanBuildersUsageError.missingCookies) {
                _ = try await Self.fetch(context, stub: Self.dashboardStub())
            }
        }
    }

    // MARK: - Cached sessions

    @Test
    func `a cached session is reused in the CLI without a browser read`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([Self.record("nan_session", "cached")])
            let stub = Self.dashboardStub()
            let context = Self.context(runtime: .cli)

            #expect(await NanBuildersWebFetchStrategy().isAvailable(context))
            let importer: @Sendable () -> [NanBuildersCookieImporter.SessionInfo] = {
                Issue.record("The CLI must not read browser cookies")
                return []
            }
            let result = try await NanBuildersWebFetchStrategy.$sessionImporterOverrideForTesting.withValue(importer) {
                try await Self.fetch(context, stub: stub)
            }

            #expect(result.usage.primary?.usedPercent == 25)
            #expect(await stub.requests().map { $0.value(forHTTPHeaderField: "Cookie") } == [
                "nan_session=cached", "nan_session=cached",
            ])
        }
    }

    @Test
    func `a rejected cached session is evicted and never replayed`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([Self.record("nan_session", "revoked")])
            let lines = Lines()
            let stub = Self.dashboardStub(quotaStatus: 401)
            let context = Self.context(runtime: .cli)

            await #expect(throws: NanBuildersUsageError.invalidSession) {
                _ = try await Self.fetch(context, stub: stub, lines: lines)
            }
            #expect(Self.cachedSession() == nil)
            #expect(await stub.requests().count == 1)
            #expect(lines.all.contains(
                "nanbuilders: candidate cache rejected (invalid session), evicting cached session"))

            // The next refresh has nothing to replay: no request carries the rejected session.
            await #expect(throws: NanBuildersUsageError.missingCookies) {
                _ = try await Self.fetch(context, stub: stub)
            }
            #expect(await stub.requests().count == 1)
            #expect(await NanBuildersWebFetchStrategy().isAvailable(context) == false)
        }
    }

    @Test
    func `a redirected quota request rejects and evicts the session without following`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([Self.record("nan_session", "redirected")])
            let lines = Lines()
            let stub = Self.dashboardStub(quotaStatus: 302, location: "https://cloud.nan.builders/login")

            await #expect(throws: NanBuildersUsageError.invalidSession) {
                _ = try await Self.fetch(Self.context(runtime: .cli), stub: stub, lines: lines)
            }
            #expect(await stub.requests().compactMap(\.url?.path) == ["/api/usage/quota"])
            #expect(Self.cachedSession() == nil)
            #expect(lines.all.contains(
                "nanbuilders: redirect refused cloud-api.nan.builders/api/usage/quota -> cloud.nan.builders/login"))
        }
    }

    @Test
    func `cached cookies keep their path and expiry scope per endpoint`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([
                Self.record("nan_session", "root"),
                Self.record("usage_only", "usage", path: "/api/usage"),
                Self.record("billing_only", "billing", path: "/api/billing"),
                Self.record("stale", "old", expires: Date(timeIntervalSince1970: 1_000_000_000)),
            ])
            let lines = Lines()
            let stub = Self.dashboardStub()

            _ = try await Self.fetch(Self.context(runtime: .cli), stub: stub, lines: lines)

            #expect(await stub.requests().map { $0.value(forHTTPHeaderField: "Cookie") } == [
                "usage_only=usage; nan_session=root",
                "billing_only=billing; nan_session=root",
            ])
            #expect(lines.all == [
                "nanbuilders: candidate cache",
                "nanbuilders: GET cloud-api.nan.builders/api/usage/quota cookies=[usage_only, nan_session] " +
                    "excluded-expired=[stale] excluded-path=[billing_only] excluded-host=[]",
                "nanbuilders: GET cloud-api.nan.builders/api/billing cookies=[billing_only, nan_session] " +
                    "excluded-expired=[stale] excluded-path=[usage_only] excluded-host=[]",
            ])
        }
    }

    @Test
    func `a session without a quota cookie is evicted without a request`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([
                Self.record("billing_only", "billing", path: "/api/billing"),
                Self.record("stale", "old", expires: Date(timeIntervalSince1970: 1_000_000_000)),
            ])
            let stub = Self.dashboardStub()

            await #expect(throws: NanBuildersUsageError.missingCookies) {
                _ = try await Self.fetch(Self.context(runtime: .cli), stub: stub)
            }
            #expect(await stub.requests().isEmpty)
            #expect(Self.cachedSession() == nil)
        }
    }

    @Test
    func `an unreadable cache entry is evicted as a miss`() async throws {
        try await self.withTestCache {
            CookieHeaderCache.store(
                provider: .nanbuilders,
                scope: NanBuildersWebFetchStrategy.cacheScope,
                cookieHeader: "nan_session=flat-header",
                sourceLabel: Self.sourceLabel)
            let stub = Self.dashboardStub()

            await #expect(throws: NanBuildersUsageError.missingCookies) {
                _ = try await Self.fetch(Self.context(runtime: .cli), stub: stub)
            }
            #expect(await stub.requests().isEmpty)
            #expect(CookieHeaderCache
                .load(provider: .nanbuilders, scope: NanBuildersWebFetchStrategy.cacheScope) == nil)
        }
    }

    // MARK: - Browser import

    #if os(macOS)
    @Test
    func `import validates each session and caches only the one that succeeded`() async throws {
        try await self.withTestCache {
            let lines = Lines()
            let stub = Self.dashboardStub(rejectingCookie: "nan_session=revoked")
            let sessions = [Self.session("revoked"), Self.session("fresh")]

            let result = try await Self.userInitiatedImport(sessions) {
                try await Self.fetch(Self.context(runtime: .app), stub: stub, lines: lines)
            }

            #expect(result.usage.primary?.usedPercent == 25)
            #expect(Self.cachedSession()?.cookies.map(\.value) == ["fresh"])
            #expect(lines.all
                .contains(
                    "nanbuilders: candidate import (\(Self.sourceLabel)) rejected (invalid session), trying next"))
            #expect(lines.all.last == "nanbuilders: cached validated session cookies=[nan_session]")
        }
    }

    @Test
    func `import stops at a non-credential failure without caching`() async throws {
        try await self.withTestCache {
            let stub = Self.dashboardStub(quotaStatus: 500)
            let sessions = [Self.session("first"), Self.session("second")]

            await #expect(throws: ProviderFetchClassifiedError.self) {
                _ = try await Self.userInitiatedImport(sessions) {
                    try await Self.fetch(Self.context(runtime: .app), stub: stub)
                }
            }
            // One quota attempt plus its single transient retry, all for the first session.
            #expect(await stub.requests().allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == "nan_session=first" })
            #expect(Self.cachedSession() == nil)
        }
    }

    @Test
    func `a rejected cache falls through to a validated import in the same refresh`() async throws {
        try await self.withTestCache {
            Self.storeCachedSession([Self.record("nan_session", "revoked")])
            let stub = Self.dashboardStub(rejectingCookie: "nan_session=revoked")

            _ = try await Self.userInitiatedImport([Self.session("fresh")]) {
                try await Self.fetch(Self.context(runtime: .app), stub: stub)
            }

            #expect(await stub.requests().map { $0.value(forHTTPHeaderField: "Cookie") } == [
                "nan_session=revoked", "nan_session=fresh", "nan_session=fresh",
            ])
            #expect(Self.cachedSession()?.cookies.map(\.value) == ["fresh"])
        }
    }

    @Test
    func `the cache keeps only NaN Builders cookie domains`() async throws {
        try await self.withTestCache {
            let session = NanBuildersCookieImporter.SessionInfo(
                cookies: [
                    Self.record("nan_session", "fresh").makeHTTPCookie(),
                    Self.record("session", "other-site", domain: "helmcode.com").makeHTTPCookie(),
                ].compactMap(\.self),
                sourceLabel: Self.sourceLabel)

            _ = try await Self.userInitiatedImport([session]) {
                try await Self.fetch(Self.context(runtime: .app), stub: Self.dashboardStub())
            }

            #expect(Self.cachedSession()?.cookies.map(\.name) == ["nan_session"])
        }
    }

    @Test
    func `browser import needs a user initiated app refresh`() async throws {
        try await self.withTestCache {
            let importer: @Sendable () -> [NanBuildersCookieImporter.SessionInfo] = {
                Issue.record("Background and CLI refreshes must not read browser cookies")
                return [Self.session("fresh")]
            }
            for runtime in [ProviderRuntime.app, .cli] {
                let context = Self.context(runtime: runtime)
                try await NanBuildersWebFetchStrategy.$sessionImporterOverrideForTesting.withValue(importer) {
                    #expect(await NanBuildersWebFetchStrategy().isAvailable(context) == false)
                    await #expect(throws: NanBuildersUsageError.missingCookies) {
                        _ = try await Self.fetch(context, stub: Self.dashboardStub())
                    }
                }
            }
        }
    }
    #endif

    @Test
    func `descriptor routes the dashboard and CLI to NaN Builders`() {
        let descriptor = ProviderDescriptorRegistry.descriptor(for: .nanbuilders)

        #expect(descriptor.metadata.displayName == "NaN Builders")
        #expect(descriptor.metadata.dashboardURL == "https://cloud.nan.builders/dashboard")
        #expect(descriptor.metadata.defaultEnabled == false)
        #expect(descriptor.cli.name == "nanbuilders")
        #expect(descriptor.fetchPlan.sourceModes == [.auto, .web])
    }

    // MARK: - Helpers

    private func withTestCache<T>(_ operation: () async throws -> T) async rethrows -> T {
        KeychainCacheStore.setTestStoreForTesting(true)
        CookieHeaderCache.clearAllScopes(provider: .nanbuilders)
        defer {
            CookieHeaderCache.clearAllScopes(provider: .nanbuilders)
            KeychainCacheStore.setTestStoreForTesting(false)
        }
        return try await operation()
    }

    /// A user-initiated app refresh whose Chrome import returns `sessions` instead of reading Chrome.
    private static func userInitiatedImport<T>(
        _ sessions: [NanBuildersCookieImporter.SessionInfo],
        _ operation: () async throws -> T) async rethrows -> T
    {
        let importer: @Sendable () -> [NanBuildersCookieImporter.SessionInfo] = { sessions }
        return try await ProviderInteractionContext.$current.withValue(.userInitiated) {
            try await NanBuildersWebFetchStrategy.$sessionImporterOverrideForTesting.withValue(importer) {
                try await operation()
            }
        }
    }

    private static func fetch(
        _ context: ProviderFetchContext,
        stub: ProviderHTTPTransportStub,
        lines: Lines? = nil) async throws -> ProviderFetchResult
    {
        try await NanBuildersWebFetchStrategy.$transportOverrideForTesting.withValue(stub) {
            try await NanBuildersWebFetchStrategy.$verboseSinkForTesting.withValue(lines.map { lines in
                { @Sendable line in lines.append(line) }
            }) {
                try await NanBuildersWebFetchStrategy().fetch(context)
            }
        }
    }

    private static func context(
        runtime: ProviderRuntime = .cli,
        env: [String: String] = [:],
        settings: NanBuildersProviderSettings? = nil) -> ProviderFetchContext
    {
        let browserDetection = BrowserDetection(cacheTTL: 0)
        return ProviderFetchContext(
            runtime: runtime,
            sourceMode: .web,
            includeCredits: false,
            includeOptionalUsage: false,
            webTimeout: 15,
            webDebugDumpHTML: false,
            verbose: false,
            env: env,
            settings: settings.map { ProviderSettingsSnapshot.make(nanbuilders: $0) },
            fetcher: UsageFetcher(),
            claudeFetcher: ClaudeUsageFetcher(browserDetection: browserDetection),
            browserDetection: browserDetection)
    }

    /// The dashboard API as the wire client would see it. Requests carrying `rejectingCookie` get a 401.
    private static func dashboardStub(
        quotaStatus: Int = 200,
        location: String? = nil,
        rejectingCookie: String? = nil) -> ProviderHTTPTransportStub
    {
        ProviderHTTPTransportStub { request in
            let url = try #require(request.url)
            #expect(url.host == "cloud-api.nan.builders")
            var status = 200
            let body: String
            switch url.path {
            case "/api/usage/quota":
                status = quotaStatus
                body = Self.quotaBody
            case "/api/billing":
                body = Self.billingBody
            default:
                Issue.record("Unexpected request path: \(url.path)")
                throw URLError(.badURL)
            }
            if let rejectingCookie, request.value(forHTTPHeaderField: "Cookie") == rejectingCookie {
                status = 401
            }
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: location.map { ["Location": $0] }))
            return (Data((status == 200 ? body : #"{"error":"unauthenticated"}"#).utf8), response)
        }
    }

    private static func record(
        _ name: String,
        _ value: String,
        domain: String = "nan.builders",
        path: String = "/",
        expires: Date? = farFuture) -> NanBuildersCachedCookie
    {
        NanBuildersCachedCookie(
            name: name,
            value: value,
            domain: "." + domain,
            path: path,
            expires: expires,
            isSecure: true,
            isHTTPOnly: true)
    }

    private static func storeCachedSession(_ cookies: [NanBuildersCachedCookie]) {
        CookieHeaderCache.store(
            provider: .nanbuilders,
            scope: NanBuildersWebFetchStrategy.cacheScope,
            cookieHeader: NanBuildersCachedSession(cookies: cookies).encodedForStorage() ?? "",
            sourceLabel: self.sourceLabel)
    }

    private static func cachedSession() -> NanBuildersCachedSession? {
        CookieHeaderCache.load(provider: .nanbuilders, scope: NanBuildersWebFetchStrategy.cacheScope)
            .flatMap { NanBuildersCachedSession.decode($0.cookieHeader) }
    }

    private static func session(_ value: String) -> NanBuildersCookieImporter.SessionInfo {
        NanBuildersCookieImporter.SessionInfo(
            cookies: [self.record("nan_session", value).makeHTTPCookie()].compactMap(\.self),
            sourceLabel: self.sourceLabel)
    }
}
